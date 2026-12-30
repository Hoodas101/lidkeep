//! AppleSMC MSLD lid-state reader (zero subprocess overhead, verified 80-byte ABI).

use std::env;
use std::mem::{size_of, zeroed};

const SMC_CMD_READ_BYTES: u8 = 5;
const SMC_CMD_READ_KEYINFO: u8 = 9;
const KERNEL_INDEX_SMC: u32 = 2;

#[repr(C)]
#[derive(Clone, Copy)]
struct SmcVers {
    major: u8,
    minor: u8,
    build: u8,
    reserved: u8,
    release: u16,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct SmcPLimitData {
    version: u16,
    length: u16,
    cpu_p_limit: u32,
    gpu_p_limit: u32,
    mem_p_limit: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct SmcKeyInfo {
    data_size: u32,
    data_type: u32,
    data_attributes: u8,
}

/// Exact 80-byte AppleSMC user-client struct layout (`offset(key_info)=28`,
/// `offset(result)=40`, `offset(data8)=42`, `offset(data32)=44`, `offset(bytes)=48`).
/// Note: in C/Rust `#[repr(C)]`, `SmcKeyInfo` is already padded to 12 bytes (align 4),
/// so no extra `padding: u16` field is needed (unlike Swift's non-C struct packing).
#[repr(C)]
#[derive(Clone, Copy)]
struct SmcKeyData {
    key: u32,
    vers: SmcVers,
    p_limit_data: SmcPLimitData,
    key_info: SmcKeyInfo,
    result: u8,
    status: u8,
    data8: u8,
    data32: u32,
    bytes: [u8; 32],
}

// Compile-time ABI guard: AppleSMC rejects any struct size != 80 bytes.
const _: () = assert!(size_of::<SmcKeyData>() == 80);

#[cfg(target_os = "macos")]
mod iokit {
    use std::ffi::c_void;
    pub type MachPort = u32;
    pub type IoObject = u32;
    pub type IoConnect = u32;
    pub type IoIterator = u32;
    pub type KernReturn = i32;
    pub const KERN_SUCCESS: KernReturn = 0;

    extern "C" {
        pub static mach_task_self_: MachPort;
        pub fn IOServiceMatching(name: *const libc::c_char) -> *mut c_void;
        pub fn IOServiceGetMatchingServices(
            main_port: MachPort,
            matching: *mut c_void,
            existing: *mut IoIterator,
        ) -> KernReturn;
        pub fn IOIteratorNext(iterator: IoIterator) -> IoObject;
        pub fn IOObjectRelease(object: IoObject) -> KernReturn;
        pub fn IOServiceOpen(
            service: IoObject,
            owning_task: MachPort,
            r#type: u32,
            connect: *mut IoConnect,
        ) -> KernReturn;
        pub fn IOServiceClose(connect: IoConnect) -> KernReturn;
        pub fn IOConnectCallStructMethod(
            connection: IoConnect,
            selector: u32,
            input_struct: *const c_void,
            input_struct_cnt: usize,
            output_struct: *mut c_void,
            output_struct_cnt: *mut usize,
        ) -> KernReturn;
    }
}

/// Returns `Some(true)` if lid is closed, `Some(false)` if open, `None` if unavailable.
/// Honors `LK_SIMULATE_LID_CLOSED` test hook identically to Swift `SMC.swift`.
pub fn lid_closed() -> Option<bool> {
    if let Ok(sim) = env::var("LK_SIMULATE_LID_CLOSED") {
        let v = sim.to_ascii_lowercase();
        return Some(matches!(v.as_str(), "1" | "yes" | "true" | "closed"));
    }
    read_smc_msld()
}

#[cfg(target_os = "macos")]
fn read_smc_msld() -> Option<bool> {
    use iokit::*;
    use std::ffi::c_void;

    unsafe {
        let matching = IOServiceMatching(b"AppleSMC\0".as_ptr() as *const libc::c_char);
        if matching.is_null() {
            return None;
        }
        let mut iter: IoIterator = 0;
        if IOServiceGetMatchingServices(0, matching, &mut iter) != KERN_SUCCESS {
            return None;
        }
        let device = IOIteratorNext(iter);
        IOObjectRelease(iter);
        if device == 0 {
            return None;
        }
        let mut conn: IoConnect = 0;
        let rc = IOServiceOpen(device, mach_task_self_, 0, &mut conn);
        IOObjectRelease(device);
        if rc != KERN_SUCCESS {
            return None;
        }

        let key = u32::from_be_bytes(*b"MSLD");
        let mut input: SmcKeyData = zeroed();
        let mut output: SmcKeyData = zeroed();
        let mut out_size = size_of::<SmcKeyData>();

        input.key = key;
        input.data8 = SMC_CMD_READ_KEYINFO;
        let r1 = IOConnectCallStructMethod(
            conn,
            KERNEL_INDEX_SMC,
            &input as *const _ as *const c_void,
            size_of::<SmcKeyData>(),
            &mut output as *mut _ as *mut c_void,
            &mut out_size,
        );
        if r1 != KERN_SUCCESS || output.key_info.data_size == 0 {
            IOServiceClose(conn);
            return None;
        }

        input.key_info.data_size = output.key_info.data_size;
        input.data8 = SMC_CMD_READ_BYTES;
        out_size = size_of::<SmcKeyData>();
        let r2 = IOConnectCallStructMethod(
            conn,
            KERNEL_INDEX_SMC,
            &input as *const _ as *const c_void,
            size_of::<SmcKeyData>(),
            &mut output as *mut _ as *mut c_void,
            &mut out_size,
        );
        IOServiceClose(conn);
        if r2 != KERN_SUCCESS {
            return None;
        }
        Some(output.bytes[0] == 1)
    }
}

#[cfg(not(target_os = "macos"))]
fn read_smc_msld() -> Option<bool> {
    None
}
