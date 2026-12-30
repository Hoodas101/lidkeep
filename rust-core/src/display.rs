//! Built-in display backlight control via dynamic DisplayServices.framework lookup.

use std::sync::OnceLock;

#[cfg(target_os = "macos")]
mod cg {
    pub type CGDirectDisplayID = u32;
    extern "C" {
        pub fn CGMainDisplayID() -> CGDirectDisplayID;
        pub fn CGGetOnlineDisplayList(
            max_displays: u32,
            online_displays: *mut CGDirectDisplayID,
            display_count: *mut u32,
        ) -> i32;
        pub fn CGDisplayIsBuiltin(display: CGDirectDisplayID) -> i32;
    }
}

type GetBrightnessFn = unsafe extern "C" fn(u32, *mut f32) -> i32;
type SetBrightnessFn = unsafe extern "C" fn(u32, f32) -> i32;

struct DisplayServicesFns {
    get: GetBrightnessFn,
    set: SetBrightnessFn,
}

static DISPLAY_FNS: OnceLock<Option<DisplayServicesFns>> = OnceLock::new();

fn resolve_fns() -> Option<&'static DisplayServicesFns> {
    DISPLAY_FNS
        .get_or_init(|| unsafe {
            let path = b"/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices\0";
            let handle = libc::dlopen(path.as_ptr() as *const libc::c_char, libc::RTLD_LAZY);
            if handle.is_null() {
                return None;
            }
            let g = libc::dlsym(handle, b"DisplayServicesGetBrightness\0".as_ptr() as *const libc::c_char);
            let s = libc::dlsym(handle, b"DisplayServicesSetBrightness\0".as_ptr() as *const libc::c_char);
            if g.is_null() || s.is_null() {
                return None;
            }
            Some(DisplayServicesFns {
                get: std::mem::transmute::<*mut libc::c_void, GetBrightnessFn>(g),
                set: std::mem::transmute::<*mut libc::c_void, SetBrightnessFn>(s),
            })
        })
        .as_ref()
}

#[cfg(target_os = "macos")]
pub fn builtin_display_id() -> u32 {
    unsafe {
        let mut ids = [0u32; 16];
        let mut count: u32 = 0;
        if cg::CGGetOnlineDisplayList(16, ids.as_mut_ptr(), &mut count) == 0 {
            for &id in &ids[..count.min(16) as usize] {
                if cg::CGDisplayIsBuiltin(id) != 0 {
                    return id;
                }
            }
        }
        cg::CGMainDisplayID()
    }
}

#[cfg(not(target_os = "macos"))]
pub fn builtin_display_id() -> u32 {
    0
}

pub fn get_brightness() -> Option<f32> {
    let fns = resolve_fns()?;
    let id = builtin_display_id();
    let mut val: f32 = 0.0;
    let rc = unsafe { (fns.get)(id, &mut val) };
    if rc == 0 { Some(val.clamp(0.0, 1.0)) } else { None }
}

pub fn set_brightness(val: f32) -> bool {
    let Some(fns) = resolve_fns() else { return false };
    let id = builtin_display_id();
    let clamped = val.clamp(0.0, 1.0);
    unsafe { (fns.set)(id, clamped) == 0 }
}
