//! In-process macOS process inspection, ownership checks, remote-app detection,
//! and kqueue EVFILT_PROC/NOTE_EXIT wait (zero fork+exec overhead).

use std::ffi::CStr;
use std::path::Path;

const OUR_EXEC_NAMES: &[&str] = &["lidkeep", "LidKeep"];

const REMOTE_APP_SIGNATURES: &[(&str, &str)] = &[
    ("todesk", "ToDesk"),
    ("sunlogin", "Sunlogin"),
    ("oray", "Sunlogin"),
    ("anydesk", "AnyDesk"),
    ("teamviewer", "TeamViewer"),
    ("rustdesk", "RustDesk"),
    ("parsec", "Parsec"),
    ("nomachine", "NoMachine"),
    ("splashtop", "Splashtop"),
    ("jumpdesktop", "Jump Desktop"),
    ("screensharingd", "Screen Sharing"),
];

#[cfg(target_os = "macos")]
mod darwin {
    pub const PROC_ALL_PIDS: u32 = 1;
    pub const PROC_PIDTBSDINFO: libc::c_int = 3;
    pub const PROC_PIDPATHINFO_MAXSIZE: u32 = 4096;

    extern "C" {
        pub fn proc_listpids(
            r#type: u32,
            typeinfo: u32,
            buffer: *mut libc::c_void,
            buffersize: libc::c_int,
        ) -> libc::c_int;
        pub fn proc_pidpath(
            pid: libc::c_int,
            buffer: *mut libc::c_void,
            buffersize: u32,
        ) -> libc::c_int;
        pub fn proc_pidinfo(
            pid: libc::c_int,
            flavor: libc::c_int,
            arg: u64,
            buffer: *mut libc::c_void,
            buffersize: libc::c_int,
        ) -> libc::c_int;
    }
}

#[cfg(target_os = "macos")]
pub fn proc_executable_path(pid: i32) -> Option<String> {
    if pid <= 0 {
        return None;
    }
    let mut buf = vec![0u8; darwin::PROC_PIDPATHINFO_MAXSIZE as usize];
    let n = unsafe {
        darwin::proc_pidpath(pid, buf.as_mut_ptr() as *mut libc::c_void, buf.len() as u32)
    };
    if n <= 0 {
        return None;
    }
    let cstr = CStr::from_bytes_until_nul(&buf[..(n as usize + 1).min(buf.len())]).ok()?;
    Some(cstr.to_string_lossy().into_owned())
}

#[cfg(not(target_os = "macos"))]
pub fn proc_executable_path(_pid: i32) -> Option<String> {
    None
}

fn basename(path: &str) -> &str {
    Path::new(path)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("")
}

pub fn is_our_executable(pid: i32) -> bool {
    proc_executable_path(pid)
        .map(|p| OUR_EXEC_NAMES.contains(&basename(&p)))
        .unwrap_or(false)
}

pub fn is_caffeinate(pid: i32) -> bool {
    proc_executable_path(pid)
        .map(|p| basename(&p) == "caffeinate")
        .unwrap_or(false)
}

pub fn is_probably_ours(pid: i32) -> bool {
    match proc_executable_path(pid) {
        Some(p) => OUR_EXEC_NAMES.contains(&basename(&p)),
        None => {
            let alive = unsafe { libc::kill(pid, 0) };
            if alive != 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM) {
                return false;
            }
            true
        }
    }
}

/// Parent PID via in-process `proc_pidinfo(PROC_PIDTBSDINFO)` (no `/bin/ps` spawn).
#[cfg(target_os = "macos")]
pub fn proc_ppid(pid: i32) -> Option<i32> {
    if pid <= 0 {
        return None;
    }
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
    let got = unsafe {
        darwin::proc_pidinfo(
            pid,
            darwin::PROC_PIDTBSDINFO,
            0,
            &mut info as *mut _ as *mut libc::c_void,
            size,
        )
    };
    if got >= size {
        Some(info.pbi_ppid as i32)
    } else {
        None
    }
}

#[cfg(not(target_os = "macos"))]
pub fn proc_ppid(_pid: i32) -> Option<i32> {
    None
}

#[cfg(target_os = "macos")]
pub fn all_pids() -> Vec<i32> {
    let need = unsafe { darwin::proc_listpids(darwin::PROC_ALL_PIDS, 0, std::ptr::null_mut(), 0) };
    if need <= 0 {
        return Vec::new();
    }
    let cap = (need as usize / std::mem::size_of::<i32>()) + 64;
    let mut buf = vec![0i32; cap];
    let got = unsafe {
        darwin::proc_listpids(
            darwin::PROC_ALL_PIDS,
            0,
            buf.as_mut_ptr() as *mut libc::c_void,
            (cap * std::mem::size_of::<i32>()) as libc::c_int,
        )
    };
    if got <= 0 {
        return Vec::new();
    }
    let count = (got as usize) / std::mem::size_of::<i32>();
    buf.truncate(count);
    buf.retain(|&p| p > 0);
    buf
}

#[cfg(not(target_os = "macos"))]
pub fn all_pids() -> Vec<i32> {
    Vec::new()
}

/// Detect running third-party remote desktop apps in-process (~160x faster than 11x pgrep).
pub fn detect_remote_apps() -> Vec<&'static str> {
    let mut found: Vec<&'static str> = Vec::new();
    for pid in all_pids() {
        let Some(path) = proc_executable_path(pid) else { continue };
        let lower = path.to_ascii_lowercase();
        for &(needle, label) in REMOTE_APP_SIGNATURES {
            if lower.contains(needle) && !found.contains(&label) {
                found.push(label);
            }
        }
    }
    found
}

/// Wait for `pid` to exit using kqueue EVFILT_PROC/NOTE_EXIT (zero polling).
#[cfg(target_os = "macos")]
pub fn wait_for_exit(pid: i32, timeout_ms: i32) -> bool {
    if pid <= 0 {
        return true;
    }
    if (unsafe { libc::kill(pid, 0) } != 0)
        && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
    {
        return true;
    }
    let kq = unsafe { libc::kqueue() };
    if kq < 0 {
        return false;
    }
    let ev = libc::kevent {
        ident: pid as usize,
        filter: libc::EVFILT_PROC,
        flags: libc::EV_ADD | libc::EV_ONESHOT,
        fflags: libc::NOTE_EXIT,
        data: 0,
        udata: std::ptr::null_mut(),
    };
    let mut out: libc::kevent = unsafe { std::mem::zeroed() };
    let ms = timeout_ms.max(0) as i64;
    let ts = libc::timespec {
        tv_sec: (ms / 1000) as libc::time_t,
        tv_nsec: (ms % 1000) * 1_000_000,
    };
    let r = unsafe { libc::kevent(kq, &ev, 1, &mut out, 1, &ts) };
    unsafe { libc::close(kq) };
    if r > 0 {
        return true;
    }
    (unsafe { libc::kill(pid, 0) } != 0)
        && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
}

#[cfg(not(target_os = "macos"))]
pub fn wait_for_exit(_pid: i32, _timeout_ms: i32) -> bool {
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_ppid_is_positive() {
        let my_pid = std::process::id() as i32;
        let ppid = proc_ppid(my_pid);
        assert!(ppid.is_some() && ppid.unwrap() > 0);
    }
}
