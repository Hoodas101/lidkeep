import Foundation
import CoreGraphics
import Carbon.HIToolbox
import IOKit.ps
import Darwin

// MARK: - 系统状态的读写（Bar 与 CLI 共用的唯一一份实现）
//
// 这里放的都是「问系统 / 叫系统做事」的东西：路径、屏幕亮度、电池、提权助手、按键表。
//
// 为什么必须合成一份：这些查询在两个 target 里都被调用，历史上各写一遍，
// 于是同一条路径、同一个判定在两处慢慢长歪 —— 实测已经出现过按键表不一致
// （菜单栏 App 认识 F5，CLI 把同一个键显示成 `keyCode 96`）。
// 两份实现的唯一好处是「改起来自由」，代价是「总有一份是错的」，不值。

// MARK: - 路径
let fm = FileManager.default
let home = NSHomeDirectory()
/// 配置与状态文件的根目录（config.json / 日志 / pid / 状态文件都在这里）。
///
/// `LIDKEEP_DATA_DIR` 显式指定时用它，否则用标准位置。存在的唯一理由是**测试隔离**。
///
/// 开发脚本要反复改 config.json 才能验证「配置往返」「非法值被拒」这类行为，而这份
/// config.json 是用户真实在用的。改它会被常驻 App 在 15 秒内当作「外部改动」吸收进
/// 内存；脚本末尾 `cp` 回去只改得动文件、改不动 App 的内存，于是 App 下一次写盘
/// （换电源、任何一次配置变更）就把脏值固化回来。实测的后果：用户的合盖命令
/// （一条 301 字符的 launchctl 循环）被擦成 `echo on`，且下一次跑脚本备份到的
/// 已是脏值 —— 污染跨次累积，用户毫无察觉。
///
/// 有了这个开关，脚本把配置复制到临时目录再指过来，用户那份就完全不在测试射程里。
///
/// 只在**显式设置且非空**时生效：默认路径必须与没有这个变量时逐字相同。用户从终端
/// 敲 App 二进制时终端里任何残留变量都会改变它读哪份配置，这个口子必须窄到只认
/// 一个明确的名字。
let base: String = {
    if let o = ProcessInfo.processInfo.environment["LIDKEEP_DATA_DIR"], !o.isEmpty {
        return o
    }
    return home + "/Library/Application Support/LidKeep"
}()
let stateFile = base + "/brightness.state"     // 存在即表示处于黑屏（同时保存待恢复亮度）
let serviceFile = base + "/service.pid"        // 常驻进程（菜单栏 App 或 CLI 服务）的 pid
let configFile = base + "/config.json"
/// 配置写锁的载体。**永不删除**，也永不 rename。
///
/// 一旦 unlink 或换名字，两个进程会锁到不同 inode，互斥**静默失效** —— 没有报错，
/// 只是不再互斥。这与锁文件本身的权限无关，是 flock 的语义决定的。
let configLockFile = base + "/config.lock"
let logPath = base + "/LidKeep.log"

/// 追加一行日志；超过 256 KiB 时把整份轮转到 `.old`。
///
/// Bar 的 `blog` 与 CLI 的 `log` 历史上各写了一份**逐字相同**的实现（连阈值、`.old`
/// 后缀、`FileHandle` 写法都一样）。下沉到这里的直接动机是 `saveConfig` 也要记日志，
/// 而它在 Shared 里、拿不到那两端各自私有的函数——再抄第三份正是这个仓库反复踩过的坑
/// （见 CONTRIBUTING「两端共用的能力一律下沉 Sources/Shared/」）。
///
/// 两端的同名函数保留为一行转发，调用点一个都不用动。
/// 目录懒创建：调用方（尤其 CLI）可能在 base 还不存在时就落盘。
func appendLogLine(_ s: String) {
    try? fm.createDirectory(atPath: base, withIntermediateDirectories: true)
    if let a = try? fm.attributesOfItem(atPath: logPath),
       let size = a[.size] as? UInt64, size > 262_144 {
        try? fm.removeItem(atPath: logPath + ".old")
        try? fm.moveItem(atPath: logPath, toPath: logPath + ".old")
    }
    let line = "\(Date()) \(s)\n"
    if let h = FileHandle(forWritingAtPath: logPath) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
    else { fm.createFile(atPath: logPath, contents: line.data(using: .utf8)) }
}
let commandFile = base + "/command"            // CLI → 菜单栏 App 的指令文件（比信号可靠）
let rejectFile = base + "/reject"              // 关屏被拒（电量过低 / 亮度接口不可用）时回传原因
let nosleepPidFile = base + "/nosleep.pid"     // 防睡眠守护进程
/// 守护写的状态行路径。CLI 侧历史上有一份自己的本地定义（nosleepStateFile），
/// 两者必须保持同一字符串，所以在这里加了断言，见 main.swift。
let nosleepStateFilePath = base + "/nosleep.state"
/// 电量仿真钩子（仅测试用）。内容同 `LK_SIMULATE_BATTERY`：`电量,batt|ac,discharging|charging`。
/// 环境变量只在进程启动时读一次，测「运行中拔插电源」必须靠一个能被外部改写的位置；
/// 而且由 App 拉起的守护拿不到 App 的环境变量。文件不存在时完全走真实 pmset。
///
/// **只在 `LIDKEEP_DATA_DIR` 显式设置时才读这个文件**（见 `batteryStatus`）。
/// 它曾经在生产路径下也生效，于是「同用户往配置目录写一个文件」就能改变产品行为 ——
/// 这类「调试钩子泄漏到发布版」的问题，任何下游检查都发现不了，只能在读取处收窄。
let simBatteryFile = base + "/_sim-battery"
// 防睡眠 Level 2（覆盖电池与合盖）所需：caffeinate -s 按 man page 明写「仅 AC 有效」，
// 电池与合盖只能靠 pmset disablesleep，而它需要 root。
let helperPath = "/Library/PrivilegedHelperTools/com.lidkeep.pmset"
let sudoersPath = "/etc/sudoers.d/lidkeep"

// MARK: - 通用子进程调用
/// 捕获 stdout。必须先读再 waitUntilExit：子进程输出超过管道缓冲时，
/// 先等待会与子进程互相阻塞形成死锁。
///
/// stderr 一律**丢弃**（nullDevice），不要接一个从不读取的 Pipe ——
/// 那正是同一个死锁的另一种写法：子进程把 stderr 写满缓冲后卡在 write 上，
/// waitUntilExit 永远不返回，调用方（App 或 CLI）就此整体挂死。
/// 本函数只消费 stdout，没有任何调用方解析 stderr。
///
/// **必须有超时**：pmset 被电量守卫、热保护、电源切换高频调用，sudo -n 在等授权时
/// 也会停住。没有超时时一次挂起就把主循环整体卡死 —— 表现为菜单无响应、黑屏期间漏光。
/// 超时后返回 nil，让调用方按「拿不到信息」降级，而不是陪着一起挂。
func runCapture(_ exe: String, _ a: [String], timeout: TimeInterval = 5.0) -> String? {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = a
    p.standardInput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    let pipe = Pipe(); p.standardOutput = pipe
    do { try p.run() } catch { return nil }

    // 读取放到后台队列：主线程只等到超时为止。
    // 若在主线程里 readDataToEndOfFile()，一个挂住的子进程就会把主线程焊死，
    // 而超时判断永远没机会执行 —— 那样就等于没有超时。
    var out = Data()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        out = pipe.fileHandleForReading.readDataToEndOfFile()
        done.signal()
    }
    let readOK = done.wait(timeout: .now() + timeout) == .success

    guard waitExitWithTimeout(p, timeout: readOK ? timeout : 0) else {
        // 超时（或子进程不肯退出）：杀掉，按「拿不到信息」返回 nil
        p.terminate()
        _ = done.wait(timeout: .now() + 0.3)      // 给读取线程一点时间收尾
        if p.isRunning {
            kill(p.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 0.3)
        }
        return nil
    }
    // 进程退了但读取还没结束（理论上不会）：给最后一点时间，别丢输出
    if !readOK { _ = done.wait(timeout: .now() + 0.5) }
    return String(data: out, encoding: .utf8)
}

/// 在超时内等进程退出。true = 已退出，false = 仍在跑。
/// timeout = 0 表示「已经等过了，只查一次」。
private func waitExitWithTimeout(_ p: Process, timeout: TimeInterval) -> Bool {
    if !p.isRunning { return true }
    if timeout <= 0 { return false }
    let end = Date().addingTimeInterval(timeout)
    while p.isRunning {
        if Date() >= end { return false }
        usleep(20_000)                    // 20ms 粒度，比 100ms 的 waitUntil 更快响应
    }
    return true
}

/// 只跑不管输出，返回退出状态。用于「执行一个副作用动作，只关心成没成」的场合
/// （拉起/停止守护、复位 disablesleep 之类）。
///
/// 超时后返回 -1，与「非零退出码」区分开：调用方据此知道「没跑成」而不是「跑了但失败」。
///
/// `env` 传 nil 时继承当前进程环境（多数调用点如此）；显式传入用于执行**用户配置的
/// 命令**——守护由菜单栏 App 拉起，继承来的 PATH 未必包含 /opt/homebrew/bin，
/// 用户写的 `ollama stop` 这类命令会「明明装了却找不到」。
@discardableResult
func sh(_ exe: String, _ a: [String], timeout: TimeInterval = 10.0, env: [String: String]? = nil) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = a
    if let env { p.environment = env }
    p.standardOutput = nil; p.standardError = nil; p.standardInput = nil
    try? p.run()
    if !waitExitWithTimeout(p, timeout: timeout) {
        p.terminate()
        if !waitExitWithTimeout(p, timeout: 0.5) { kill(p.processIdentifier, SIGKILL) }
        return -1
    }
    return p.terminationStatus
}

// MARK: - 测试钩子的边界

/// 冒烟测试靠一批 `LK_SIMULATE_*` 环境变量构造物理上无法构造的状态（合盖、低电量、过热）。
/// 它们的**读取点**散落在两端，而**派生子进程**的两处 —— App 拉起 CLI / 守护、
/// 守护拉起用户配置的合盖命令 —— 必须把它们剔掉。
///
/// 钩子的设计前提是「只在测试脚本里内联设置」。一旦经由环境继承流进真实运行的守护，
/// 后果严重且完全静默：`LK_SIMULATE_LID_CLOSED=1` 让守护**永远认为盖子合着**
/// （该钩子无条件覆盖真实 SMC，见 SMC.swift），于是熄屏后永不恢复、合盖命令只 on 不 off，
/// 而日志里看不出任何异常 —— 守护认为自己一切正常。
/// 触发路径是「从终端启动 App 时终端里恰好留着调试用的变量」。
///
/// 按**前缀**剔除而不是枚举三个键：将来新增钩子时不必记得回来同步这张表。
/// 先 filter 出快照再删，避免在遍历字典的过程中改动它。
func stripSimulationEnv(_ e: [String: String]) -> [String: String] {
    var out = e
    for k in out.keys.filter({ $0.hasPrefix("LK_SIMULATE_") }) { out.removeValue(forKey: k) }
    return out
}

// MARK: - 亮度读写（DisplayServices 私有框架）
let dsHandle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
typealias DSGet = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
typealias DSSet = @convention(c) (UInt32, Float) -> Int32

/// DisplayServices 是可移除的私有框架：一旦 Apple 在新系统里拿掉它，所有亮度操作都会静默失效。
/// 显式暴露可用状态，让 status / 关屏入口都能明确报错，而不是「命令成功但屏幕没变化」。
var dsAvailable: Bool {
    guard let h = dsHandle else { return false }
    return dlsym(h, "DisplayServicesGetBrightness") != nil
        && dlsym(h, "DisplayServicesSetBrightness") != nil
}

/// 所有在线显示器。只操作 CGMainDisplayID() 会漏掉外接屏——用户要的是「关屏」，即全部。
func onlineDisplays() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [CGMainDisplayID()] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetOnlineDisplayList(count, &ids, &count)
    return ids.prefix(Int(count)).isEmpty ? [CGMainDisplayID()] : Array(ids.prefix(Int(count)))
}

/// 上一次设置亮度时失败的显示器（多数HDMI/DVI/DP 外接屏不支持软件亮度）。
/// 这类屏关不掉，必须让用户看见，而不是让他以为一切正常。
var lastFailedDisplays: [CGDirectDisplayID] = []

/// 上一次设置亮度时**成功**的显示器。恢复时按它逐块还原 ——
/// 只读主屏却写所有屏，会把外接屏的亮度一起改成主屏的旧值。
var lastSetDisplays: [CGDirectDisplayID] = []

func setOneBrightness(_ id: CGDirectDisplayID, _ v: Float) -> Bool {
    guard let h = dsHandle, let p = dlsym(h, "DisplayServicesSetBrightness") else { return false }
    return unsafeBitCast(p, to: DSSet.self)(id, v) == 0
}

/// 读**指定**显示器的亮度。返回 -1 = 读不到（外接屏通常不给接口）。
func readBrightness(_ id: CGDirectDisplayID) -> Float {
    guard let h = dsHandle, let p = dlsym(h, "DisplayServicesGetBrightness") else { return -1 }
    let f = unsafeBitCast(p, to: DSGet.self)
    var v: Float = -1
    return f(id, &v) == 0 ? v : -1
}

/// 读主屏亮度。仅用于「当前亮度是多少」这类展示。
///
/// 读取**不能**跟着写入一起遍历所有屏然后取任意一个成功值：外接屏作主屏时
/// 主屏可能读不到，而某块外接屏读得到 —— 那样显示出来的亮度不是用户的内屏亮度。
/// 读不到就返回 -1，让调用方明确知道「不知道」，而不是拿一个错的数字当兜底。
func readBrightness() -> Float {
    readBrightness(CGMainDisplayID())
}

/// 返回 false = 设置失败（实测成功时返回 0）。失败必须可见，否则用户会以为关屏成功、
/// 实际屏幕还亮着。遍历所有在线显示器：只关主屏会让外接屏继续亮着，等于没关。
@discardableResult
func setBrightness(_ v: Float) -> Bool {
    var ok = false
    var failed: [CGDirectDisplayID] = []
    var done: [CGDirectDisplayID] = []
    for id in onlineDisplays() {
        if setOneBrightness(id, v) { ok = true; done.append(id) } else { failed.append(id) }
    }
    lastFailedDisplays = failed
    lastSetDisplays = done
    return ok
}

/// 恢复必须尽最大努力成功：失败意味着用户永远看不见屏幕，因此多次重试而非「设一次走吧」。
/// 部分成功即视为成功（至少有一块屏回来了），失败的那些记进 lastFailedDisplays 供上层提示。
@discardableResult
func restoreBrightness(_ v: Float) -> Bool {
    for i in 0..<6 {
        var ok = false
        var failed: [CGDirectDisplayID] = []
        var done: [CGDirectDisplayID] = []
        for id in onlineDisplays() {
            if setOneBrightness(id, v) { ok = true; done.append(id) } else { failed.append(id) }
        }
        lastFailedDisplays = failed
        lastSetDisplays = done
        if ok { return true }
        usleep(UInt32(150_000 * (i + 1)))
    }
    return false
}

/// 上一次操作里没能关掉（或没能恢复）的显示器。
/// 空数组 = 全部成功。非空时**必须**让用户看见 —— 他看到的是「已经黑屏了」，
/// 而实际有一块屏还亮着，或亮度还停在错误值上。
func failedDisplayNames() -> [String] {
    lastFailedDisplays.map { "CGDisplay \(String($0))" }
}

// MARK: - 内屏亮度（合盖熄屏专用，只动内屏，不碰外接屏）
//
// 合盖熄屏绝不能用 setBrightness(0)：那会把外接显示器也熄掉，而外接场景
// （clamshell 模式）下用户可能正盯着外接屏工作。只操作内建显示器。
//
// 这一组原在 CLI/main.swift，下沉到这里是因为 Bar 也要用同一份：合盖守护退出时
// 留下的「待恢复亮度」由 App 侧消费（见下方），两端各写一份实现迟早分叉。
func builtinDisplays() -> [CGDirectDisplayID] {
    onlineDisplays().filter { CGDisplayIsBuiltin($0) != 0 }
}

@discardableResult
func setBuiltinBrightness(_ v: Float) -> Bool {
    var ok = false
    for id in builtinDisplays() { if setOneBrightness(id, v) { ok = true } }
    return ok
}

func builtinBrightness() -> Float {
    guard let id = builtinDisplays().first,
          let h = dsHandle, let p = dlsym(h, "DisplayServicesGetBrightness") else { return -1 }
    var v: Float = -1
    return unsafeBitCast(p, to: DSGet.self)(id, &v) == 0 ? v : -1
}

// MARK: - 待恢复的内屏亮度（跨进程交接）
//
// 场景：合盖守护在「盖子仍然合着」的时候退出 —— 电源来源切换、电量触底、
// 合盖超时、手动关闭都会走到这里。此时若照旧把亮度调回去，等于点亮一块合着的内屏；
// 若系统又因第三方防睡眠断言（远控软件、互联服务）无法入睡，这一亮就是整夜。
//
// 但也不能就此不管：亮度是经 DisplayServices 直接写进显示控制器的，守护走后没人
// 恢复，用户开盖会看到黑屏。于是退出时把目标亮度落盘，交给下一个 LidKeep 进程
// 在**确认已开盖**之后恢复。走文件而不是内存，是因为守护马上就退出了。
let pendingBrightnessFile = base + "/pending-brightness"

func writePendingBrightness(_ v: Float) {
    try? String(v).write(toFile: pendingBrightnessFile, atomically: true, encoding: .utf8)
}

func clearPendingBrightness() {
    try? fm.removeItem(atPath: pendingBrightnessFile)
}

/// 存在待恢复亮度、且此刻**确认已开盖**时，恢复它并清除标记。
/// 返回 true = 本次真的恢复了一次（调用方据此记日志）。
///
/// 读不到 SMC（台式机 / 虚拟机）或仍处于合盖时**一律不消费**：判断不了盖子状态时
/// 宁可把标记留着等下次，也不要在合盖状态下把屏幕点亮 —— 那正是本机制要防的事。
///
/// 首次读失败会重连一次再读。本函数几乎总在**系统唤醒之后**被调用，而 SMC 的
/// IOService 连接恰恰在睡眠 / 唤醒后常常失效 —— 不重连的话，用户开盖那一刻的恢复
/// 会落空，要干等下一轮（App 侧 15 秒；CLI 侧要等用户下次敲命令），
/// 表现就是「开盖后屏幕还黑着」。守护侧的 `lidClosedHealing()` 早有这套重连，
/// 这里缺了它是不该有的不一致：同一个「读合盖状态」的需求，不该有两套健壮性。
@discardableResult
func consumePendingBrightness() -> Bool {
    guard let s = try? String(contentsOfFile: pendingBrightnessFile, encoding: .utf8),
          let v = Float(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
    let lid = SMCLid()
    var closed: Bool?
    for _ in 0..<2 {
        if lid.open(), let c = lid.lidClosed() { closed = c; break }
        lid.close()
    }
    // nil = 两次都读不到 → 不消费；true = 仍合盖 → 不消费。
    guard let isClosed = closed, isClosed == false else { return false }
    guard setBuiltinBrightness(v) else { return false }
    clearPendingBrightness()
    return true
}

// MARK: - 合盖超时的交接标记
//
// 合盖守护到点自动放开后会退出，而菜单栏 App 的巡检一旦发现「方案要求合盖不睡、
// 守护却没在跑」，会在 15 秒内把它重新拉起来 —— 时限就这样被当场撤销，
// 用户看到的是「设了 30 分钟，实际一直不睡」，而且日志里只有一次「自动放开」。
//
// 所以超时放开时落一个标记，巡检看到它就跳过拉起，直到确认已经开盖才清除。
// 带失效期：万一 App 长时间没运行（没人负责清除），标记不能把用户的设置永久冻结。
let lidTimeoutFiredFile = base + "/lid-timeout-fired"
let lidTimeoutFiredTTL: TimeInterval = 24 * 3600

func markLidTimeoutFired() {
    try? String(Date().timeIntervalSince1970)
        .write(toFile: lidTimeoutFiredFile, atomically: true, encoding: .utf8)
}

func clearLidTimeoutFired() {
    try? fm.removeItem(atPath: lidTimeoutFiredFile)
}

/// 本次合盖周期是否已因超时放开。超过失效期的残留视为无效，并顺手清掉。
func lidTimeoutFired() -> Bool {
    guard let s = try? String(contentsOfFile: lidTimeoutFiredFile, encoding: .utf8),
          let t = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
    guard Date().timeIntervalSince1970 - t < lidTimeoutFiredTTL else {
        clearLidTimeoutFired()
        return false
    }
    return true
}

// MARK: - 电池状态（pmset -g batt，免授权）
///
/// `percentKnown` 回答的是「这个数字是真读到的，还是只是默认值」。
/// 它必须有：默认100% 会被当成「电量充足」，于是所有 `percent <= batteryFloor`
/// 的守卫全部失效，而界面还显示「电量 100%」，用户与程序都看不出保护已失效。
struct Battery {
    var onBattery = false
    var discharging = false
    var percent = 100
    /// 百分比是否真的读到了。false 时 percent 不可作为判据（见 belowFloor）。
    var percentKnown = false
}

func batteryStatus() -> Battery {
    var b = Battery()
    // 测试钩子：优先环境变量，再读文件钩子（两者格式相同）。
    // 例: LK_SIMULATE_BATTERY="15,batt,discharging" lidkeep off
    // 仅供验证电量保护路径（插电的机器无法真实触发），正式使用不读取它。
    //
    // 文件钩子额外要求 `LIDKEEP_DATA_DIR` 已显式设置：生产路径下它**根本不读**。
    // 这不是洁癖 —— `_sim-battery` 是配置目录里一个普通文件，同用户的任何进程都能写。
    // 若它在生产路径下也生效，「往文件里写 15,batt,discharging」就等于替用户触发电量保护，
    // 而日志里只会显示一次正常的低电量放手。测试用隔离目录，产品路径不留这个口子。
    let env = ProcessInfo.processInfo.environment
    let isolated = (env["LIDKEEP_DATA_DIR"].map { !$0.isEmpty }) ?? false
    let simFromFile = isolated ? (try? String(contentsOfFile: simBatteryFile, encoding: .utf8)) : nil
    let sims = [env["LK_SIMULATE_BATTERY"], simFromFile]
    for case let sim? in sims {
        let parts = sim.lowercased().split(separator: ",").map(String.init)
        if let p = parts.first, let v = Int(p), (0...100).contains(v) {
            b.percent = v
            b.percentKnown = true
            b.onBattery = parts.contains("batt")
            b.discharging = parts.contains("discharging")
            return b
        }
    }
    // 优先走 IOKit 进程内查询（~0.1ms，免 fork/exec pmset），仅在 IOKit 不可用时回退 pmset
    if let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
        let providingType = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String?
        if let providingType {
            b.onBattery = (providingType == kIOPSBatteryPowerValue)
        }
        if let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                guard let desc = IOPSGetPowerSourceDescription(snapshot, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
                let type = desc[kIOPSTypeKey] as? String
                if type == kIOPSInternalBatteryType || list.count == 1 {
                    if let state = desc[kIOPSPowerSourceStateKey] as? String {
                        b.onBattery = (state == kIOPSBatteryPowerValue)
                    }
                    let isCharging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
                    let isCharged  = (desc[kIOPSIsChargedKey] as? Bool) ?? false
                    b.discharging = b.onBattery && !isCharging && !isCharged
                    if let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                       let maxCap = desc[kIOPSMaxCapacityKey] as? Int, maxCap > 0 {
                        let pct = min(100, max(0, (cur * 100) / maxCap))
                        b.percent = pct
                        b.percentKnown = true
                    }
                    break
                }
            }
        }
        if b.onBattery && !b.percentKnown { b.percent = 0 }
        return b
    }
    guard let out = runCapture("/usr/bin/pmset", ["-g", "batt"]), !out.isEmpty else {
        // 连 pmset 都没跑起来：按「在电池上且已放空」处理，让保护生效。
        // 宁可误拦一次关屏（用户会看到提示），也不要让它以为有电而放行。
        b.onBattery = true; b.discharging = true; b.percent = 0
        return b
    }
    b.onBattery = out.contains("Battery Power")
    b.discharging = out.range(of: "discharging", options: .caseInsensitive) != nil
    for tok in out.split(whereSeparator: { " \t\n;".contains($0) }) {
        if tok.hasSuffix("%"), let v = Int(tok.dropLast()), (0...100).contains(v) {
            b.percent = v; b.percentKnown = true; break
        }
    }
    // 识别为电池供电、却读不到百分比：按放空处理（见上面 percentKnown 的理由）。
    // 台式机走不到这里——它的输出里既没有 "Battery Power" 也没有百分数，
    // onBattery 为 false，下面这条不生效。
    if b.onBattery && !b.percentKnown { b.percent = 0 }
    return b
}

// MARK: - 提权助手（pmset disablesleep 的唯一通道）
/// 两个文件齐全才算已安装。只查文件会出现「装了一半」却静默降级的情况。
/// 注意 sudoers 只判存在、不能读内容：0440 root:wheel 对普通用户不可读，读会误判未安装。
func helperInstalled() -> Bool {
    fm.isExecutableFile(atPath: helperPath) && fm.fileExists(atPath: sudoersPath)
}

/// 经 sudo -n 调用 helper。arg 走白名单，杜绝参数注入。
/// 返回 nil = 不可用（未安装 / 授权失效 / pmset 已移除该选项），调用方必须据此降级并告知用户。
func helperExec(_ arg: String) -> String? {
    guard ["on", "off", "status", "detect"].contains(arg), helperInstalled() else { return nil }
    return runCapture("/usr/bin/sudo", ["-n", helperPath, arg])?
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// 提权助手**现在能不能跑通**，而不是「装没装」。
///
/// 与 `helperInstalled` 的分工必须分开：
///   helperInstalled —— 文件齐不齐，用于界面显示「已安装 / 未安装」；
///   helperUsable    —— 现在能不能执行，用于判断失败原因、决定重试节奏。
///
/// 合在一起会出事：助手文件装好后长期存在，但授权可能失效（改过 sudoers、
/// 系统升级重置过权限、目录被清理）。此时按「已安装」归因，失败就被错记成电量问题，
/// 而电量问题的重试条件是「不再低于下限」，接电源时恒成立 —— 巡检于是每 15 秒
/// 清一次退避、每 15 秒重拉一次、每拉一次弹一条通知。本机实测：2 分钟内 8 轮。
func helperUsable() -> Bool {
    helperExec("status") != nil
}

/// 系统级防睡眠当前是否真的生效（回读真实状态，不靠自己记的标志）。
///
/// 直接读 `pmset -g`（普通用户就能读），**不要改成问提权助手**：助手必须经 `sudo`，
/// 而受限环境（含本机 `make test`）会拒绝执行 setuid 程序 —— 那条路一旦走不通，
/// 这里就恒为 false，于是 doctor 对着一个真的开着（`SleepDisabled 1`）的系统
/// 报「系统级开关: 关闭」，`recoverStaleNosleep` 也永远不去复位残留的 disablesleep。
/// 口诀：**读事实走无权限通道，改事实才需要 root**（改的那一步仍旧走 helperExec）。
/// 三态，而不是布尔。**nil 不是 false**。
///
/// 原先两处「读不到」都返回 `false`：`pmset` 没跑起来算 false，输出里没有
/// `SleepDisabled` 行也算 false。调用方据此判定「系统级开关没开」，于是降级到
/// `caffeinate`（仅 AC 有效）—— **而机器可能仍处于 `disablesleep=1`**，留下一个
/// 没人记账的全局开关：界面说已降级、实际永不睡眠，正是这个程序最想避免的状态。
///
/// 所以判据分成三种，调用方必须显式区分：
///   true  —— 确认开着
///   false —— 确认关着（读到了 0）
///   nil   —— 读不出可判定的状态（命令失败 / 输出里没有该字段）
///
/// 各处对 nil 的处理一律**保守**：不宣称成功、不宣称失败、不据此做不可逆动作。
func systemSleepDisabled() -> Bool? {
    guard let out = runCapture("/usr/bin/pmset", ["-g"]) else { return nil }
    for line in out.split(separator: "\n") where line.contains("SleepDisabled") {
        // 形如 ` SleepDisabled\t\t1`；取最后一个字段，非 0 即为「已禁用睡眠」
        guard let v = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).last else { return nil }
        return String(v) != "0"
    }
    return nil   // 该系统已移除 disablesleep（未文档化选项）→ 读不出，不是「关着」
}

/// 人类可读的三态描述。doctor 与状态行共用，避免两处各写一遍（历史上正是这样分叉的）。
func systemSleepDisabledText() -> String {
    switch systemSleepDisabled() {
    case true?:  return L("开启（系统当前不会睡眠）")
    case false?: return L("关闭")
    case nil:    return L("未知（pmset 未给出可判定的状态）")
    }
}

/// 提权助手版本是否过旧：带「持有者记账」的版本 detect 输出会带 owners= 字段。
/// 旧版没有记账 —— 关屏联动与手动防睡眠会互相踩掉对方的 disablesleep，需要重装助手。
func helperOutdated() -> Bool {
    guard helperInstalled(), let d = helperExec("detect") else { return false }
    return !d.contains("owners=")
}

// MARK: - 按键表（菜单栏与 CLI 必须认同一个键名）
/// 支持作为全局热键的按键。**只此一份**：曾经两端各有一张表，菜单栏那份是全的，
/// CLI 那份只到 A–Z + F13 + Space —— 于是同一个 `⌃⌥F5` 在菜单里叫「F5」，
/// 在 `lidkeep doctor` 里叫「keyCode 96」，用户以为设置坏了。
let keyTable: [(String, Int64)] = [
    ("A", 0), ("B", 11), ("C", 8), ("D", 2), ("E", 14), ("F", 3), ("G", 5), ("H", 4),
    ("I", 34), ("J", 38), ("K", 40), ("L", 37), ("M", 46), ("N", 45), ("O", 31), ("P", 35),
    ("Q", 12), ("R", 15), ("S", 1), ("T", 17), ("U", 32), ("V", 9), ("W", 13), ("X", 7),
    ("Y", 16), ("Z", 6),
    ("F1", 122), ("F2", 120), ("F3", 99), ("F4", 118), ("F5", 96), ("F6", 97),
    ("F7", 98), ("F8", 100), ("F9", 101), ("F10", 109), ("F11", 103), ("F12", 111),
    ("F13", 105), ("F14", 107), ("F15", 113), ("F16", 106), ("F17", 64), ("F18", 79),
    ("F19", 80), ("F20", 90),
    ("0", 29), ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("5", 23),
    ("6", 22), ("7", 26), ("8", 28), ("9", 25),
    ("-", 27), ("=", 24), ("[", 33), ("]", 30), ("\\", 42), (";", 41),
    ("'", 39), (",", 43), (".", 47), ("/", 44), ("`", 50),
    ("←", 123), ("→", 124), ("↓", 125), ("↑", 126),
    ("Home", 115), ("End", 119), ("PgUp", 116), ("PgDn", 121),
    ("Space", 49), ("Esc", 53), ("Return", 36), ("Tab", 48), ("Delete", 51)
]

func keyName(_ code: Int64) -> String { keyTable.first { $0.1 == code }?.0 ?? "keyCode \(code)" }

func modsText(_ flags: UInt64) -> String {
    var s = ""
    if flags & MOD_CTRL  != 0 { s += "⌃" }
    if flags & MOD_ALT   != 0 { s += "⌥" }
    if flags & MOD_SHIFT != 0 { s += "⇧" }
    if flags & MOD_CMD   != 0 { s += "⌘" }
    return s.isEmpty ? L("（无修饰键）") : s
}

// MARK: - 全局热键：Carbon Event Manager（唯一的注册实现）
//
// 说明（important）：本程序此前用 CGEventTap 监听全局按键，那条链路强制要求
// 「输入监控 / 辅助功能」授权；而二进制是 ad-hoc 签名（无 Team ID），每次重新
// 编译 cdhash 都会变化，TCC 授权随之失效，导致用户反复勾选仍无效。
// Carbon RegisterEventHotKey 由 WindowServer 直接派发，不需要任何 TCC 权限，
// 因此作为热键主路径。
//
// 这一段也必须是同一份：两端各写一遍时已经长出差异（CLI 那份注册失败后没有清空
// `carbonHotKeyRef`，Bar 那份清了）。注册动作本身不依赖任何一端的日志实现 ——
// 它只返回 OSStatus，由调用方决定怎么记录，所以能安全地共享。
var carbonHotKeyRef: EventHotKeyRef?
var carbonHandlerRef: EventHandlerRef?
var carbonFire: (() -> Void)?        // 热键按下时执行的动作
var carbonProbe: (() -> Void)?       // 自检旁路，只记录不执行动作
let hotKeySignature: OSType = 0x424C4E4B        // 'BLNK'

/// NSEvent 修饰键位 -> Carbon 修饰键位
func carbonModifiers(_ flags: UInt64) -> UInt32 {
    var m: UInt32 = 0
    if flags & MOD_CMD   != 0 { m |= UInt32(cmdKey) }
    if flags & MOD_SHIFT != 0 { m |= UInt32(shiftKey) }
    if flags & MOD_ALT   != 0 { m |= UInt32(optionKey) }
    if flags & MOD_CTRL  != 0 { m |= UInt32(controlKey) }
    return m
}

/// 注册全局热键，返回 OSStatus（`noErr` = 成功）。事件处理器只装一次，之后复用。
@discardableResult
func registerCarbonHotKey(keyCode: Int64, modFlags: UInt64) -> OSStatus {
    if carbonHandlerRef == nil {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let st = InstallEventHandler(GetEventDispatcherTarget(),
            { _, _, _ -> OSStatus in
                // Carbon 回调在事件线程，切回主线程执行 UI / 亮度操作
                DispatchQueue.main.async { carbonProbe?(); carbonFire?() }
                return noErr
            }, 1, &spec, nil, &carbonHandlerRef)
        guard st == noErr else { return st }
    }
    if let old = carbonHotKeyRef { UnregisterEventHotKey(old); carbonHotKeyRef = nil }
    let hid = EventHotKeyID(signature: hotKeySignature, id: 1)
    let st = RegisterEventHotKey(UInt32(keyCode), carbonModifiers(modFlags), hid,
                                 GetEventDispatcherTarget(), 0, &carbonHotKeyRef)
    if st != noErr { carbonHotKeyRef = nil }
    return st
}

/// 注销全局热键（用户关掉「启用全局热键」时调用）。
/// 只摘掉热键本身，事件处理器留着复用。
func unregisterCarbonHotKey() {
    if let old = carbonHotKeyRef { UnregisterEventHotKey(old); carbonHotKeyRef = nil }
}

/// OSStatus -> 人话。注册结果只在这一处措辞，两端提示才不会各说各的。
func carbonStatusText(_ st: OSStatus) -> String {
    switch st {
    case noErr:                               return L("已注册")
    case OSStatus(eventHotKeyExistsErr):      return L("已被系统或其他 App 占用，请换一个组合")
    case OSStatus(eventHotKeyInvalidErr):     return L("组合无效（全局热键需要至少一个修饰键）")
    default:                                  return (L("注册失败（OSStatus ") + "\(st)" + L("）"))
    }
}
