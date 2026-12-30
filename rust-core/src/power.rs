//! Native IOKit power assertions (replaces /usr/bin/caffeinate subprocesses)
//! and native IOPS battery status queries.

use std::env;
use std::fs;
use std::path::Path;

#[derive(Debug, Clone, Copy)]
pub struct BatteryInfo {
    pub percentage: i32,  // 0..100, or -1 if unavailable
    pub on_ac: i32,       // 1 = AC, 0 = battery, -1 = unknown
    pub is_charging: i32, // 1 = charging, 0 = not charging
}

#[repr(u32)]
#[derive(Debug, Clone, Copy)]
pub enum AssertionKind {
    Display = 0,     // PreventUserIdleDisplaySleep (caffeinate -d)
    IdleSystem = 1,  // PreventUserIdleSystemSleep (caffeinate -i)
    System = 2,      // PreventSystemSleep (caffeinate -s)
}

#[cfg(target_os = "macos")]
mod iopm {
    use std::ffi::c_void;
    pub type CFTypeRef = *const c_void;
    pub type CFStringRef = *const c_void;
    pub type CFArrayRef = *const c_void;
    pub type CFDictionaryRef = *const c_void;
    pub type CFNumberRef = *const c_void;
    pub type CFBooleanRef = *const c_void;
    pub type CFIndex = isize;
    pub type IOReturn = i32;
    pub const K_IO_RETURN_SUCCESS: IOReturn = 0;
    pub const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    pub const K_CF_NUMBER_SINT32_TYPE: i32 = 3;
    pub const K_IOPM_ASSERTION_LEVEL_ON: u32 = 255;

    extern "C" {
        pub fn CFStringCreateWithCString(
            alloc: CFTypeRef,
            c_str: *const libc::c_char,
            encoding: u32,
        ) -> CFStringRef;
        pub fn CFRelease(cf: CFTypeRef);
        pub fn IOPMAssertionCreateWithName(
            assertion_type: CFStringRef,
            assertion_level: u32,
            assertion_name: CFStringRef,
            assertion_id: *mut u32,
        ) -> IOReturn;
        pub fn IOPMAssertionRelease(assertion_id: u32) -> IOReturn;

        pub fn IOPSCopyPowerSourcesInfo() -> CFTypeRef;
        pub fn IOPSCopyPowerSourcesList(blob: CFTypeRef) -> CFArrayRef;
        pub fn IOPSGetPowerSourceDescription(blob: CFTypeRef, ps: CFTypeRef) -> CFDictionaryRef;
        pub fn CFArrayGetCount(arr: CFArrayRef) -> CFIndex;
        pub fn CFArrayGetValueAtIndex(arr: CFArrayRef, idx: CFIndex) -> CFTypeRef;
        pub fn CFDictionaryGetValue(dict: CFDictionaryRef, key: CFTypeRef) -> CFTypeRef;
        pub fn CFNumberGetValue(num: CFNumberRef, the_type: i32, val_ptr: *mut c_void) -> bool;
        pub fn CFBooleanGetValue(b: CFBooleanRef) -> bool;
        pub fn CFStringCompare(s1: CFStringRef, s2: CFStringRef, opts: usize) -> CFIndex;
    }

    pub unsafe fn cf_str(s: &[u8]) -> CFStringRef {
        CFStringCreateWithCString(
            std::ptr::null(),
            s.as_ptr() as *const libc::c_char,
            K_CF_STRING_ENCODING_UTF8,
        )
    }
}

/// Create an in-process IOKit power assertion (0.05 ms vs ~20 ms fork+exec caffeinate).
#[cfg(target_os = "macos")]
pub fn create_assertion(kind: AssertionKind, reason: &str) -> Option<u32> {
    use iopm::*;
    let ty_bytes: &[u8] = match kind {
        AssertionKind::Display => b"PreventUserIdleDisplaySleep\0",
        AssertionKind::IdleSystem => b"PreventUserIdleSystemSleep\0",
        AssertionKind::System => b"PreventSystemSleep\0",
    };
    let mut reason_buf = reason.as_bytes().to_vec();
    reason_buf.push(0);

    unsafe {
        let cf_ty = cf_str(ty_bytes);
        let cf_name = cf_str(&reason_buf);
        let mut id: u32 = 0;
        let rc = IOPMAssertionCreateWithName(cf_ty, K_IOPM_ASSERTION_LEVEL_ON, cf_name, &mut id);
        if !cf_ty.is_null() { CFRelease(cf_ty); }
        if !cf_name.is_null() { CFRelease(cf_name); }
        if rc == K_IO_RETURN_SUCCESS && id != 0 { Some(id) } else { None }
    }
}

#[cfg(not(target_os = "macos"))]
pub fn create_assertion(_kind: AssertionKind, _reason: &str) -> Option<u32> {
    None
}

#[cfg(target_os = "macos")]
pub fn release_assertion(id: u32) -> bool {
    if id == 0 { return false; }
    unsafe { iopm::IOPMAssertionRelease(id) == iopm::K_IO_RETURN_SUCCESS }
}

#[cfg(not(target_os = "macos"))]
pub fn release_assertion(_id: u32) -> bool {
    false
}

/// Parse simulated battery string: `percentage,batt|ac,discharging|charging`
fn parse_sim_battery(raw: &str) -> Option<BatteryInfo> {
    let parts: Vec<&str> = raw.trim().split(',').collect();
    if parts.len() < 2 { return None; }
    let pct = parts[0].trim().parse::<i32>().ok()?.clamp(0, 100);
    let on_ac = if parts[1].trim().eq_ignore_ascii_case("ac") { 1 } else { 0 };
    let charging = parts.get(2)
        .map(|s| if s.trim().eq_ignore_ascii_case("charging") { 1 } else { 0 })
        .unwrap_or(0);
    Some(BatteryInfo { percentage: pct, on_ac, is_charging: charging })
}

/// Query battery status via native IOPS APIs (or isolated test hook when `LIDKEEP_DATA_DIR` is set).
pub fn battery_status() -> BatteryInfo {
    if let Ok(raw) = env::var("LK_SIMULATE_BATTERY") {
        if let Some(info) = parse_sim_battery(&raw) {
            return info;
        }
    }
    if let Ok(dir) = env::var("LIDKEEP_DATA_DIR") {
        if !dir.is_empty() {
            let sim_path = Path::new(&dir).join("_sim-battery");
            if let Ok(content) = fs::read_to_string(sim_path) {
                if let Some(info) = parse_sim_battery(&content) {
                    return info;
                }
            }
        }
    }
    query_iops_battery()
}

#[cfg(target_os = "macos")]
fn query_iops_battery() -> BatteryInfo {
    use iopm::*;
    use std::ffi::c_void;

    let unknown = BatteryInfo { percentage: -1, on_ac: -1, is_charging: 0 };
    unsafe {
        let blob = IOPSCopyPowerSourcesInfo();
        if blob.is_null() { return unknown; }
        let list = IOPSCopyPowerSourcesList(blob);
        if list.is_null() {
            CFRelease(blob);
            return unknown;
        }
        let count = CFArrayGetCount(list);
        let mut res = unknown;

        let k_cur = cf_str(b"Current Capacity\0");
        let k_max = cf_str(b"Max Capacity\0");
        let k_state = cf_str(b"Power Source State\0");
        let k_charging = cf_str(b"Is Charging\0");
        let v_ac = cf_str(b"AC Power\0");

        for i in 0..count {
            let ps = CFArrayGetValueAtIndex(list, i);
            let desc = IOPSGetPowerSourceDescription(blob, ps);
            if desc.is_null() { continue; }

            let mut cur: i32 = 0;
            let mut max: i32 = 0;
            let p_cur = CFDictionaryGetValue(desc, k_cur);
            let p_max = CFDictionaryGetValue(desc, k_max);
            if !p_cur.is_null() && !p_max.is_null()
                && CFNumberGetValue(p_cur, K_CF_NUMBER_SINT32_TYPE, &mut cur as *mut _ as *mut c_void)
                && CFNumberGetValue(p_max, K_CF_NUMBER_SINT32_TYPE, &mut max as *mut _ as *mut c_void)
                && max > 0
            {
                res.percentage = ((cur as i64 * 100) / max as i64).clamp(0, 100) as i32;
            }

            let p_state = CFDictionaryGetValue(desc, k_state);
            if !p_state.is_null() {
                res.on_ac = if CFStringCompare(p_state, v_ac, 0) == 0 { 1 } else { 0 };
            }

            let p_chg = CFDictionaryGetValue(desc, k_charging);
            if !p_chg.is_null() {
                res.is_charging = if CFBooleanGetValue(p_chg) { 1 } else { 0 };
            }
            break;
        }

        for k in [k_cur, k_max, k_state, k_charging, v_ac] {
            if !k.is_null() { CFRelease(k); }
        }
        CFRelease(list);
        CFRelease(blob);
        res
    }
}

#[cfg(not(target_os = "macos"))]
fn query_iops_battery() -> BatteryInfo {
    BatteryInfo { percentage: -1, on_ac: -1, is_charging: 0 }
}
