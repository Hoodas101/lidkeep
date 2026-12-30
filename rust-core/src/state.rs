//! Fault-tolerant RuntimeState persistence with flock + atomic 0600 write (fsync + rename).
//! Zero external JSON crate dependencies with strict top-level JSON scanning and legacy migration.

use std::env;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct RuntimeState {
    pub lid_awake: bool,
    pub last_update_check_at: f64,
}

pub fn default_data_dir() -> PathBuf {
    if let Ok(dir) = env::var("LIDKEEP_DATA_DIR") {
        if !dir.is_empty() {
            return PathBuf::from(dir);
        }
    }
    let home = env::var("HOME").unwrap_or_else(|_| "/tmp".to_string());
    PathBuf::from(home).join("Library/Application Support/LidKeep")
}

/// Execute `f` while holding an exclusive `flock` on `config.lock` (never unlinked or renamed).
pub fn with_config_lock<T>(data_dir: &Path, f: impl FnOnce() -> T) -> T {
    let _ = fs::create_dir_all(data_dir);
    let lock_path = data_dir.join("config.lock");
    let file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(&lock_path);
    let _guard = file.ok().map(|fl| {
        unsafe { libc::flock(fl.as_raw_fd(), libc::LOCK_EX) };
        fl
    });
    let res = f();
    if let Some(fl) = _guard {
        unsafe { libc::flock(fl.as_raw_fd(), libc::LOCK_UN) };
    }
    res
}

/// Strict top-level JSON object scanner that skips nested structures and string literals,
/// returning the raw value token slice for a requested top-level key.
fn extract_top_level_value<'a>(json: &'a str, target_key: &str) -> Option<&'a str> {
    let b = json.as_bytes();
    let n = b.len();
    let mut i = 0;

    let skip_ws = |idx: &mut usize| {
        while *idx < n && matches!(b[*idx], b' ' | b'\t' | b'\n' | b'\r') {
            *idx += 1;
        }
    };
    let parse_string = |idx: &mut usize| -> Option<&'a str> {
        if *idx >= n || b[*idx] != b'"' {
            return None;
        }
        *idx += 1;
        let start = *idx;
        while *idx < n {
            if b[*idx] == b'\\' {
                *idx += 2;
                continue;
            }
            if b[*idx] == b'"' {
                let s = &json[start..*idx];
                *idx += 1;
                return Some(s);
            }
            *idx += 1;
        }
        None
    };

    skip_ws(&mut i);
    if i >= n || b[i] != b'{' {
        return None;
    }
    i += 1;

    while i < n {
        skip_ws(&mut i);
        if i >= n || b[i] == b'}' {
            break;
        }
        if b[i] == b',' {
            i += 1;
            continue;
        }
        let key = parse_string(&mut i)?;
        skip_ws(&mut i);
        if i >= n || b[i] != b':' {
            return None;
        }
        i += 1;
        skip_ws(&mut i);
        let val_start = i;

        // Scan one JSON value (string, object, array, or primitive)
        if i < n && b[i] == b'"' {
            let _ = parse_string(&mut i)?;
        } else if i < n && (b[i] == b'{' || b[i] == b'[') {
            let mut depth = 0i32;
            while i < n {
                match b[i] {
                    b'"' => {
                        let _ = parse_string(&mut i)?;
                        continue;
                    }
                    b'{' | b'[' => depth += 1,
                    b'}' | b']' => {
                        depth -= 1;
                        if depth == 0 {
                            i += 1;
                            break;
                        }
                    }
                    _ => {}
                }
                i += 1;
            }
        } else {
            while i < n && !matches!(b[i], b',' | b'}' | b' ' | b'\t' | b'\n' | b'\r') {
                i += 1;
            }
        }

        if key == target_key {
            return Some(&json[val_start..i]);
        }
    }
    None
}

/// Per-field fault-tolerant JSON parser matching `RuntimeState.swift` invariants:
/// - `lidAwake` accepts only literal JSON booleans (`true` / `false`)
/// - `lastUpdateCheckAt` accepts only finite non-negative JSON numbers
pub fn parse_runtime_json(json: &str) -> RuntimeState {
    let lid_awake = match extract_top_level_value(json, "lidAwake") {
        Some("true") => true,
        _ => false,
    };
    let last_update_check_at = extract_top_level_value(json, "lastUpdateCheckAt")
        .filter(|tok| !tok.starts_with('"'))
        .and_then(|tok| tok.parse::<f64>().ok())
        .filter(|v| v.is_finite() && *v >= 0.0)
        .unwrap_or(0.0);
    RuntimeState { lid_awake, last_update_check_at }
}

/// Load `runtime.json` with legacy fallback migration from `config.json` if `runtime.json` is absent.
pub fn load_runtime_state(data_dir: &Path) -> RuntimeState {
    let rt_path = data_dir.join("runtime.json");
    if let Ok(content) = fs::read_to_string(&rt_path) {
        return parse_runtime_json(&content);
    }
    let cfg_path = data_dir.join("config.json");
    if let Ok(content) = fs::read_to_string(&cfg_path) {
        return parse_runtime_json(&content);
    }
    RuntimeState::default()
}

/// Atomic 0600 write via O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC + fsync + rename under config.lock.
pub fn save_runtime_state(data_dir: &Path, state: RuntimeState) -> std::io::Result<()> {
    let clean_ts = if state.last_update_check_at.is_finite() && state.last_update_check_at >= 0.0 {
        state.last_update_check_at
    } else {
        0.0
    };
    let payload = format!(
        "{{\n  \"lidAwake\": {},\n  \"lastUpdateCheckAt\": {}\n}}\n",
        if state.lid_awake { "true" } else { "false" },
        clean_ts
    );

    with_config_lock(data_dir, || {
        fs::create_dir_all(data_dir)?;
        let pid = std::process::id();
        let target = data_dir.join("runtime.json");
        let nanos = std::time::UNIX_EPOCH
            .elapsed()
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let tmp = data_dir.join(format!(".runtime.{}.{}.tmp", pid, nanos));

        let mut f = OpenOptions::new()
            .write(true)
            .create_new(true) // O_CREAT | O_EXCL
            .custom_flags(libc::O_CLOEXEC)
            .mode(0o600)
            .open(&tmp)?;
        f.write_all(payload.as_bytes())?;
        f.sync_all()?;
        drop(f);
        fs::rename(&tmp, &target)?;
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn per_field_fault_tolerance() {
        let s1 = parse_runtime_json(r#"{"lidAwake": true, "lastUpdateCheckAt": 1700000000.5}"#);
        assert_eq!(s1, RuntimeState { lid_awake: true, last_update_check_at: 1700000000.5 });

        // Wrong type for lidAwake must not corrupt lastUpdateCheckAt
        let s2 = parse_runtime_json(r#"{"lidAwake": "true", "lastUpdateCheckAt": 42.0}"#);
        assert_eq!(s2, RuntimeState { lid_awake: false, last_update_check_at: 42.0 });

        // Overflow/negative timestamp falls back to 0 without losing lidAwake
        let s3 = parse_runtime_json(r#"{"lidAwake": true, "lastUpdateCheckAt": 1e999}"#);
        assert_eq!(s3, RuntimeState { lid_awake: true, last_update_check_at: 0.0 });

        // Nested or string-embedded spoofed keys are ignored
        let s4 = parse_runtime_json(r#"{"note": "\"lidAwake\":true", "nested": {"lidAwake": true}, "lidAwake": false}"#);
        assert_eq!(s4, RuntimeState { lid_awake: false, last_update_check_at: 0.0 });
    }
}
