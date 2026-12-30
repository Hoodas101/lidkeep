//! C ABI FFI exports matching `include/lidkeep_core.h` 1:1 for Swift interop.

use crate::{display, power, proc, smc, state};
use std::ffi::CStr;
use std::os::raw::c_char;
use std::path::Path;

static VERSION_CSTR: &[u8] = concat!(env!("CARGO_PKG_VERSION"), "\0").as_bytes();

#[repr(C)]
pub struct LkBatteryInfo {
    pub percentage: i32,
    pub on_ac: i32,
    pub is_charging: i32,
}

#[repr(C)]
pub struct LkRuntimeState {
    pub lid_awake: bool,
    pub last_update_check_at: f64,
}

#[no_mangle]
pub extern "C" fn lk_smc_lid_closed() -> i32 {
    match smc::lid_closed() {
        Some(true) => 1,
        Some(false) => 0,
        None => -1,
    }
}

#[no_mangle]
pub unsafe extern "C" fn lk_display_get_brightness(out_val: *mut f32) -> i32 {
    if out_val.is_null() {
        return -1;
    }
    match display::get_brightness() {
        Some(v) => {
            *out_val = v;
            0
        }
        None => -1,
    }
}

#[no_mangle]
pub extern "C" fn lk_display_set_brightness(val: f32) -> i32 {
    if display::set_brightness(val) { 0 } else { -1 }
}

#[no_mangle]
pub unsafe extern "C" fn lk_power_assertion_create(kind: u32, reason_utf8: *const c_char) -> u32 {
    let k = match kind {
        0 => power::AssertionKind::Display,
        1 => power::AssertionKind::IdleSystem,
        2 => power::AssertionKind::System,
        _ => return 0,
    };
    let reason = if reason_utf8.is_null() {
        "LidKeep"
    } else {
        CStr::from_ptr(reason_utf8).to_str().unwrap_or("LidKeep")
    };
    power::create_assertion(k, reason).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn lk_power_assertion_release(assertion_id: u32) -> i32 {
    if power::release_assertion(assertion_id) { 0 } else { -1 }
}

#[no_mangle]
pub unsafe extern "C" fn lk_battery_status(out_info: *mut LkBatteryInfo) -> i32 {
    if out_info.is_null() {
        return -1;
    }
    let info = power::battery_status();
    *out_info = LkBatteryInfo {
        percentage: info.percentage,
        on_ac: info.on_ac,
        is_charging: info.is_charging,
    };
    if info.percentage >= 0 || info.on_ac >= 0 { 0 } else { -1 }
}

#[no_mangle]
pub extern "C" fn lk_proc_is_our_executable(pid: i32) -> bool {
    proc::is_our_executable(pid)
}

#[no_mangle]
pub extern "C" fn lk_proc_is_probably_ours(pid: i32) -> bool {
    proc::is_probably_ours(pid)
}

#[no_mangle]
pub extern "C" fn lk_proc_is_caffeinate(pid: i32) -> bool {
    proc::is_caffeinate(pid)
}

#[no_mangle]
pub extern "C" fn lk_proc_ppid(pid: i32) -> i32 {
    proc::proc_ppid(pid).unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn lk_proc_wait_exit(pid: i32, timeout_ms: i32) -> bool {
    proc::wait_for_exit(pid, timeout_ms)
}

#[no_mangle]
pub unsafe extern "C" fn lk_proc_detect_remote_apps(out_buf: *mut c_char, out_cap: usize) -> i32 {
    let apps = proc::detect_remote_apps();
    if !out_buf.is_null() && out_cap > 0 {
        let joined = apps.join(",");
        let bytes = joined.as_bytes();
        let n = bytes.len().min(out_cap - 1);
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf as *mut u8, n);
        *(out_buf.add(n)) = 0;
    }
    apps.len() as i32
}

#[no_mangle]
pub unsafe extern "C" fn lk_runtime_load(
    data_dir_utf8: *const c_char,
    out_state: *mut LkRuntimeState,
) -> i32 {
    if out_state.is_null() {
        return -1;
    }
    let dir = if data_dir_utf8.is_null() {
        state::default_data_dir()
    } else {
        match CStr::from_ptr(data_dir_utf8).to_str() {
            Ok(s) if !s.is_empty() => Path::new(s).to_path_buf(),
            _ => state::default_data_dir(),
        }
    };
    let st = state::load_runtime_state(&dir);
    *out_state = LkRuntimeState {
        lid_awake: st.lid_awake,
        last_update_check_at: st.last_update_check_at,
    };
    0
}

#[no_mangle]
pub unsafe extern "C" fn lk_runtime_save(
    data_dir_utf8: *const c_char,
    in_state: *const LkRuntimeState,
) -> i32 {
    if in_state.is_null() {
        return -1;
    }
    let dir = if data_dir_utf8.is_null() {
        state::default_data_dir()
    } else {
        match CStr::from_ptr(data_dir_utf8).to_str() {
            Ok(s) if !s.is_empty() => Path::new(s).to_path_buf(),
            _ => state::default_data_dir(),
        }
    };
    let st = state::RuntimeState {
        lid_awake: (*in_state).lid_awake,
        last_update_check_at: (*in_state).last_update_check_at,
    };
    if state::save_runtime_state(&dir, st).is_ok() { 0 } else { -1 }
}

#[no_mangle]
pub extern "C" fn lk_core_version() -> *const c_char {
    VERSION_CSTR.as_ptr() as *const c_char
}
