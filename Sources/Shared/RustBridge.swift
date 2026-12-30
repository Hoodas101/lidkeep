import Foundation

// MARK: - Swift ↔ Rust Core FFI 极薄桥接层（链接 liblidkeep_core.a + lidkeep_core.h）
// 保持原有 Swift AppKit UI 稳定不变，将 SMC / 亮度 / IOKit 防睡眠断言 / 电池 / 进程检测
// 全部下沉至零依赖 Rust 核心，彻底消除子进程 fork+exec 开销。

enum RustCore {
    static var version: String {
        String(cString: lk_core_version())
    }

    // MARK: SMC 合盖检测
    static func smcLidClosed() -> Bool? {
        switch lk_smc_lid_closed() {
        case 1:  return true
        case 0:  return false
        default: return nil
        }
    }

    // MARK: 内屏背光控制（DisplayServices）
    static func getBrightness() -> Float? {
        var val: Float = 0
        return lk_display_get_brightness(&val) == 0 ? val : nil
    }

    @discardableResult
    static func setBrightness(_ value: Float) -> Bool {
        lk_display_set_brightness(value) == 0
    }

    // MARK: 原生 IOKit 防睡眠断言（替代 /usr/bin/caffeinate 子进程）
    enum AssertionKind: UInt32 {
        case display = 0     // PreventUserIdleDisplaySleep (-d)
        case idleSystem = 1  // PreventUserIdleSystemSleep (-i)
        case system = 2      // PreventSystemSleep (-s)
    }

    static func createAssertion(_ kind: AssertionKind, reason: String = "LidKeep") -> UInt32? {
        let id = reason.withCString { lk_power_assertion_create(kind.rawValue, $0) }
        return id > 0 ? id : nil
    }

    @discardableResult
    static func releaseAssertion(_ id: UInt32) -> Bool {
        lk_power_assertion_release(id) == 0
    }

    // MARK: 原生 IOPS 电池状态
    static func batteryStatus() -> (percentage: Int, onAC: Bool, charging: Bool)? {
        var info = lk_battery_info_t(percentage: -1, on_ac: -1, is_charging: 0)
        guard lk_battery_status(&info) == 0 else { return nil }
        return (Int(info.percentage), info.on_ac == 1, info.is_charging == 1)
    }

    // MARK: 进程归属 & 远程桌面软件检测（进程内零 fork）
    static func isOurExecutable(_ pid: Int32) -> Bool { lk_proc_is_our_executable(pid) }
    static func isProbablyOurs(_ pid: Int32) -> Bool { lk_proc_is_probably_ours(pid) }
    static func isCaffeinate(_ pid: Int32) -> Bool { lk_proc_is_caffeinate(pid) }
    static func ppid(_ pid: Int32) -> Int32? {
        let p = lk_proc_ppid(pid)
        return p >= 0 ? p : nil
    }
    static func waitForExit(_ pid: Int32, timeoutMs: Int32) -> Bool {
        lk_proc_wait_exit(pid, timeoutMs)
    }
    static func detectRemoteApps() -> [String] {
        var buf = [CChar](repeating: 0, count: 1024)
        let n = lk_proc_detect_remote_apps(&buf, buf.count)
        guard n > 0 else { return [] }
        return String(cString: buf).split(separator: ",").map(String.init)
    }

    // MARK: 容错 RuntimeState 原子持久化
    static func loadRuntimeState(dataDir: String? = nil) -> (lidAwake: Bool, lastUpdateCheckAt: Double) {
        var st = lk_runtime_state_t(lid_awake: false, last_update_check_at: 0)
        if let dir = dataDir {
            _ = dir.withCString { lk_runtime_load($0, &st) }
        } else {
            _ = lk_runtime_load(nil, &st)
        }
        return (st.lid_awake, st.last_update_check_at)
    }

    @discardableResult
    static func saveRuntimeState(lidAwake: Bool, lastUpdateCheckAt: Double, dataDir: String? = nil) -> Bool {
        var st = lk_runtime_state_t(lid_awake: lidAwake, last_update_check_at: lastUpdateCheckAt)
        if let dir = dataDir {
            return dir.withCString { lk_runtime_save($0, &st) == 0 }
        }
        return lk_runtime_save(nil, &st) == 0
    }
}
