import Foundation
import IOKit

// MARK: - 合盖检测（SMC MSLD 键）
//
// 为什么需要它：pmset disablesleep 只阻止「睡眠」这件事本身。合盖后系统不睡了，
// 但 macOS 也不会替我们熄灭内屏背光——屏幕在包里一直亮着（v1.5.1 及之前的缺陷）。
// 防睡眠守护必须自己知道盖子何时合上：合盖 → 熄灭内屏，开盖 → 恢复亮度。
//
// SMC 的 MSLD 键是固件维护的合盖状态（1=合盖，0=开盖，Asahi Linux 内核驱动
// macsmc-hid 即读它上报 SW_LID）。结构体与调用约定照搬 exelban/stats 的
// 实现——SMC 用户客户端的字节级布局多年来只被证明在这份定义下正确。
//
// 放在 Shared 而不是 CLI 里：Bar 侧也要判断「现在盖子合着没有」——
// 合盖守护退出时留下的待恢复亮度标记，只有在**确认已开盖**之后才允许消费
// （见 SystemState.swift 的 consumePendingBrightness）。两端各写一份的话，
// 这类判定迟早会分叉。
struct SMCKeyData_t {
    struct vers_t {
        var major: CUnsignedChar = 0
        var minor: CUnsignedChar = 0
        var build: CUnsignedChar = 0
        var reserved: CUnsignedChar = 0
        var release: CUnsignedShort = 0
    }
    struct LimitData_t {
        var version: UInt16 = 0
        var length: UInt16 = 0
        var cpuPLimit: UInt32 = 0
        var gpuPLimit: UInt32 = 0
        var memPLimit: UInt32 = 0
    }
    struct keyInfo_t {
        var dataSize: IOByteCount32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
    }
    var key: UInt32 = 0
    var vers = vers_t()
    var pLimitData = LimitData_t()
    var keyInfo = keyInfo_t()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
               (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}

final class SMCLid {
    private var conn: io_connect_t = 0
    private(set) var opened = false

    /// 连接 AppleSMC。失败（台式机 / 虚拟机 / SMC 不可见）不致命，调用方降级即可。
    func open() -> Bool {
        guard !opened else { return true }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSMC"), &iterator) == kIOReturnSuccess else { return false }
        let device = IOIteratorNext(iterator)
        IOObjectRelease(iterator)
        guard device != 0 else { return false }
        defer { IOObjectRelease(device) }
        guard IOServiceOpen(device, mach_task_self_, 0, &conn) == kIOReturnSuccess else { return false }
        opened = true
        return true
    }

    func close() {
        guard opened else { return }
        IOServiceClose(conn)
        conn = 0
        opened = false
    }

    deinit { close() }

    private func call(_ input: inout SMCKeyData_t, _ output: inout SMCKeyData_t) -> kern_return_t {
        var outputSize = MemoryLayout<SMCKeyData_t>.stride
        return withUnsafeMutablePointer(to: &input) { ip in
            withUnsafeMutablePointer(to: &output) { op in
                IOConnectCallStructMethod(conn, 2, ip, MemoryLayout<SMCKeyData_t>.stride, op, &outputSize)
            }
        }
    }

    /// 读 1 字节 SMC 键。返回 nil = 键不存在 / SMC 不响应。
    private func readKeyByte(_ name: String) -> UInt8? {
        guard name.utf8.count == 4 else { return nil }
        var input = SMCKeyData_t()
        var output = SMCKeyData_t()
        input.key = name.utf8.reduce(0) { $0 << 8 | UInt32($1) }
        input.data8 = 9                              // SMC_CMD_READ_KEYINFO
        guard call(&input, &output) == kIOReturnSuccess, output.keyInfo.dataSize > 0 else { return nil }
        input.keyInfo.dataSize = output.keyInfo.dataSize
        input.data8 = 5                              // SMC_CMD_READ_BYTES
        guard call(&input, &output) == kIOReturnSuccess else { return nil }
        return output.bytes.0
    }

    /// 合盖状态：true = 已合盖。nil = 本机无法检测（台式机 / 虚拟机属正常）。
    ///
    /// 测试钩子：LK_SIMULATE_LID_CLOSED=1/0 强行指定合盖状态。
    /// 仅供冒烟测试在「盖子无法物理开合」的环境里驱动熄屏/恢复路径，正式使用不读取。
    func lidClosed() -> Bool? {
        if let sim = ProcessInfo.processInfo.environment["LK_SIMULATE_LID_CLOSED"] {
            let v = sim.lowercased()
            return v == "1" || v == "yes" || v == "true" || v == "closed"
        }
        guard opened, let v = readKeyByte("MSLD") else { return nil }
        return v == 1
    }
}
