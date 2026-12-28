// LidKeep —— lidkeep 的菜单栏控制器 + 可视化设置
//
// 与 CLI 的协作方式:
//   - 共用 ~/Library/Application Support/LidKeep/ 下的 config.json 与状态文件
//   - 本 App 接管 service.pid，因此 `lidkeep off / on / status`
//     会自动识别为常驻服务，通过 SIGUSR1 / SIGUSR2 控制本进程，两边状态永远一致
//   - 本 App 可直接由 launchd 拉起实现开机自启（不依赖 CLI 的 service install）
import Foundation
import Cocoa
import CoreGraphics
import Carbon.HIToolbox
import Darwin
import IOKit.ps

// MARK: - 路径（与 CLI 完全一致）

/// 登录项 plist 路径。**是否真的生效以 launchd 的注册状态为准**：
/// 文件在而没 bootstrap 时，开机并不会启动（见 isLoginItemEnabled）。
let barPlist = home + "/Library/LaunchAgents/com.lidkeep.bar.plist"

/// CLI 二进制路径：合盖模式以独立的 CLI 守护进程持有 disablesleep，
/// 从而在持有者账本里与黑屏联动（App 自身 pid）互不干扰。
let cliCandidates = ["/opt/homebrew/bin/lidkeep", "/usr/local/bin/lidkeep"]
func findCLIBinary() -> String? { cliCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) }
let cliPath: String = findCLIBinary() ?? cliCandidates[0]

/// 后台异步调用 CLI 并返回合并输出（供设置面板与菜单栏共用，避免重复实现）
func runCLIAsync(cli: String, args: [String], onDone: @escaping (String) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
        let p = Process(); p.executableURL = URL(fileURLWithPath: cli); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        var out = ""
        if (try? p.run()) != nil {
            out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            p.waitUntilExit()
        } else { out = L("无法启动 ") + cli }
        DispatchQueue.main.async { onDone(out) }
    }
}

/// 统一启动 caffeinate 子进程（-w 绑定本进程，异常退出自动回收）
func spawnCaffeinate(_ flags: String) -> Process? {
    let c = Process()
    c.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
    c.arguments = [flags, "-w", String(ProcessInfo.processInfo.processIdentifier)]
    return (try? c.run()) != nil ? c : nil
}

private var cachedLoginState: (value: Bool, at: Date)?
/// 以 launchd 实际注册状态为准，带 5s 缓存与 plist 存在性快路径，避免主线程频繁 fork launchctl
func isLoginItemEnabled(forceRefresh: Bool = false) -> Bool {
    if !forceRefresh, let c = cachedLoginState, Date().timeIntervalSince(c.at) < 5.0 { return c.value }
    guard fm.fileExists(atPath: barPlist) else {
        cachedLoginState = (false, Date())
        return false
    }
    let ok = sh("/bin/launchctl", ["print", "gui/\(getuid())/\(barLabel)"]) == 0
    cachedLoginState = (ok, Date())
    return ok
}

/// 注册或注销登录自启 LaunchAgent（设置面板与菜单栏共用）
@discardableResult
func applyLoginAgent(enabled: Bool, kickstart: Bool = false) -> Int32 {
    cachedLoginState = nil
    let gui = "gui/\(getuid())"
    guard enabled else {
        sh("/bin/launchctl", ["bootout", "\(gui)/\(barLabel)"])
        try? fm.removeItem(atPath: barPlist)
        cachedLoginState = (false, Date())
        return 0
    }
    try? loginItemPlist().write(toFile: barPlist, atomically: true, encoding: .utf8)
    sh("/bin/launchctl", ["bootout", "\(gui)/\(barLabel)"])
    var r = sh("/bin/launchctl", ["bootstrap", gui, barPlist])
    if r != 0 { r = sh("/bin/launchctl", ["load", "-w", barPlist]) }
    if kickstart { sh("/bin/launchctl", ["kickstart", "-k", "\(gui)/\(barLabel)"]) }
    cachedLoginState = (r == 0, Date())
    return r
}
let barLabel = "com.lidkeep.bar"

/// 登录项 plist。KeepAlive 用 SuccessfulExit=false：只有崩溃 / 被强杀才重启，
/// 正常退出（菜单「退出」、SIGTERM）不再拉起。
/// 原因：无条件 KeepAlive 会与 App 内部的单实例接管互相残杀 —— launchd 不停
/// 拉起新实例，新实例又杀掉旧实例，进程陷入重启竞赛，热键注册随进程不断消亡。
func loginItemPlist() -> String {
    let bundle = Bundle.main.bundlePath
    let exe = bundle.hasSuffix(".app")
        ? bundle + "/Contents/MacOS/LidKeep"
        : "/Applications/LidKeep.app/Contents/MacOS/LidKeep"
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key><string>\(barLabel)</string>
        <key>ProgramArguments</key><array><string>\(exe)</string></array>
        <key>RunAtLoad</key><true/>
        <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    </dict>
    </plist>
    """
}
try? fm.createDirectory(atPath: base, withIntermediateDirectories: true)

/// 转发到 Shared 的唯一实现（`appendLogLine`）。保留这个名字是因为它在本文件里有
/// 86 处调用点；真正的写入逻辑不再在这里，也不该在 CLI 里再有一份。
func blog(_ s: String) { appendLogLine(s) }

// MARK: - 配置（结构与版本号见 Sources/Shared/Config.swift，两端同一份）

// MARK: - 电源方案：真值是两套 PowerPlan，布尔只是「当前生效值」的投影
//
// 接电与用电池是两种场景，各自保存一套方案（planAC / planBattery），
// 由当前电源来源决定哪一套生效。底层仍保留 autoNosleep / keepDisplayOn 两个布尔
// ——它们表示「此刻实际生效什么」，每次由方案推导（syncPlanToActive），
// 不做单独持久化，因此不存在两份真值漂移；CLI 侧也仍照旧读这两个布尔。
//
// 合盖模式标志（lidAwake）不在其中：它是**机器状态**（守护是否该按方案跑）而不是
// 用户设置，住在 runtime.json。投影因此把它作为返回值带出来，由调用方单独写 ——
// 混进 `Config` 就意味着「改一个状态字段要重写全部设置」，那是 2026-10-13 事故的通道。

/// 当前是否由电池供电（测试钩子 LK_SIMULATE_BATTERY 见 batteryStatus）
///
/// 1 秒短缓存：`activePlan` 与 `refreshUI` 都要问「现在是不是电池」，而每次提问都会
/// spawn 一个 `pmset -g batt` 进程 —— 打开一次菜单因此创建约 3 个进程，
/// 对一个以省电为卖点的常驻工具来说，这笔开销本不该有。同一次 UI 刷新里的重复提问
/// 间隔只有微秒，缓存 1 秒足以把它们合并掉。
///
/// 刻意**不做更长**：`_sim-battery` 文件钩子会在运行中被测试改写（拔插电源的端到端用例），
/// 读旧值会让那些用例得到与事实相反的结论；而真实的拔插电源是人工动作，
/// 电源轮询本身就是 15 秒一次，1 秒的滞后无感。
private var cachedOnBattery: (value: Bool, at: Date)?
func onBatteryNow() -> Bool {
    if let c = cachedOnBattery, Date().timeIntervalSince(c.at) < 1.0 { return c.value }
    let v = batteryStatus().onBattery
    cachedOnBattery = (v, Date())
    return v
}

/// 电源来源的名字，用于菜单与日志
func powerSourceTitle(battery: Bool) -> String { battery ? L("使用电池") : L("接通电源") }

/// 当前应当生效的那套方案
func activePlan(_ c: Config) -> PowerPlan { onBatteryNow() ? c.planBattery : c.planAC }

/// 菜单里那一行状态摘要，例：`状态：电源保持唤醒` / `状态：电池不干预`。
///
/// 电源来源在这里压成两个字（电源 / 电池）——完整叫法（接通电源 / 使用电池）留给
/// 设置面板与通知；菜单栏那一行要的是一眼扫完，不是把「接通电源方案」这类字全堆上去。
/// buildMenu 的初始标题与 refreshUI 都走这里，两处各写一遍必然有一次会漂移。
func planStatusTitle(_ plan: PowerPlan, battery: Bool) -> String {
    // 连写规则中英不同：中文「状态：电源保持唤醒」可以直连，
    // 英文直连会连成 "Status: PowerKeep awake"，必须留分隔。
    let sep = L10n.needsWordSeparator ? " · " : ""
    return L("状态：") + (battery ? L("电池") : L("电源")) + sep + plan.summary
}

/// 把方案投影到生效值（纯计算，不落盘、不产生副作用）。
///
/// 返回值 = 投影后的「合盖模式」标志。它住在 runtime.json，不在 `Config` 里，
/// 所以不能像另两个布尔那样原地写回 —— 由调用方决定何时 `updateRuntime`。
@discardableResult
func projected(_ c: inout Config, from p: PowerPlan) -> Bool {
    c.autoNosleep   = p.keepAwake
    c.keepDisplayOn = p.displayOn
    return p.lid == .nothing
}

/// 启动时按当前电源来源对齐生效值。
/// 上次退出时接着电源、这次开机用电池，三布尔还停在上一次的方案上——
/// 不同步就会出现「配置写着一套、机器按另一套跑」。
@discardableResult
func syncPlanToActive() -> Config {
    var c = loadConfig()
    let rt = loadRuntime()
    let p = activePlan(c)
    let before = (c.autoNosleep, c.keepDisplayOn, rt.lidAwake)
    let lidAfter = projected(&c, from: p)
    if before != (c.autoNosleep, c.keepDisplayOn, lidAfter) {
        blog("bar: 按「\(powerSourceTitle(battery: onBatteryNow()))」方案对齐生效值"
             + "（息屏保持唤醒=\(p.keepAwake) 屏幕常亮=\(p.displayOn) 合盖=\(p.lid.rawValue)）")
        // 两份文件各写各的：没变的那份不碰。整份覆盖写是这两份文件的既定代价，
        // 少写一次就少一个「另一端正好读到中间态」的窗口。
        if before.2 != lidAfter { updateRuntime { $0.lidAwake = lidAfter } }
        if before.0 != c.autoNosleep || before.1 != c.keepDisplayOn {
            ScreenController.shared.writeConfig(c)
        }
    }
    return c
}

/// 保存两套方案，并让生效值与「当前电源来源对应的那套」对齐。菜单与设置面板共用这一处。
/// 改的不是当前生效的那套时，只落盘不改动运行状态——否则会在接电时误关掉电池的守护。
/// 返回 false = 前置条件不满足（缺提权助手 / 电量低于下限），此时方案**仍然落盘**，
/// 但合盖那一项按失败处理并告知用户，避免 UI 显示已开启而实际没开。
@discardableResult
func commitPlans(_ plans: (ac: PowerPlan, battery: PowerPlan)) -> Bool {
    let ctl = ScreenController.shared
    var c = loadConfig()
    c.planAC = plans.ac
    c.planBattery = plans.battery
    let p = activePlan(c)
    let lidAfter = projected(&c, from: p)
    let wasOurs = ctl.rt.lidAwake      // 必须在状态被投影覆盖之前取：投影后的值恒等于方案意图
    ctl.writeConfig(c)
    ctl.cfg = c                  // 先落盘并让归属判断看到新方案，再动合盖守护
    // 状态在设置落盘之后单独写：设置被拒（盘上那份读不出来）时不该让状态先行，
    // 否则盘上会留下「状态说合盖不睡、方案却写着 sleep」的分歧。
    if wasOurs != lidAfter { updateRuntime { $0.lidAwake = lidAfter } }
    ctl.rt = loadRuntime()
    ctl.syncKeepDisplayOn()
    ctl.syncKeepAwake()
    let lidOK = ctl.reconcileLidDaemon(want: p.lid == .nothing, why: "切换电源方案",
                                       wasOurs: wasOurs, force: true)
    // 开不起来**不**回滚方案：方案是用户的意图，电量低/助手未装都是临时状态，
    // 抹掉它等于让用户每次插电、每次装完助手都要重新设一遍。
    // 改为让 UI 说真话——菜单与面板会标注「未生效」，巡检在条件满足后自动补起。
    // 切走「息屏后保持唤醒」时，正由它拉起的黑屏防睡眠一并解除
    if !c.autoNosleep && ctl.nosleepOn && ctl.nosleepAuto { ctl.stopNosleep(L("切换运行方案")) }
    return lidOK
}

/// 电源来源变化时的自动切换。返回是否真的切换了来源。
/// 轮询而非 IOKit 通知：拔插电源本就是低频事件，15 秒的延迟无感，
/// 换来的是不依赖 IOKit 的 PowerSources 私有通知链路，更稳。
@discardableResult
func switchPlanIfPowerSourceChanged() -> Bool {
    let isBattery = onBatteryNow()
    if isBattery == lastPowerSourceWasBattery { return false }
    lastPowerSourceWasBattery = isBattery
    blog("bar: 电源来源切换为\(isBattery ? "电池" : "电源适配器")，按对应方案重新生效")
    var c = loadConfig()
    let p = activePlan(c)
    let lidAfter = projected(&c, from: p)
    let ctl = ScreenController.shared
    let wasOurs = ctl.rt.lidAwake      // 取值须在状态被覆盖之前，见 reconcileLidDaemon 注释
    ctl.writeConfig(c)
    ctl.cfg = c
    if wasOurs != lidAfter { updateRuntime { $0.lidAwake = lidAfter } }
    ctl.rt = loadRuntime()
    ctl.syncKeepDisplayOn()
    ctl.syncKeepAwake()
    // 失败不回滚方案：拔电源后电量低于下限属临时状态，退回「睡眠」会丢掉用户设置。
    // 周期巡检会在电量回升、助手就绪后自动补起守护。
    let lidOK = ctl.reconcileLidDaemon(want: p.lid == .nothing, why: "电源来源切换", wasOurs: wasOurs)
    if !p.keepAwake && ctl.nosleepOn && ctl.nosleepAuto { ctl.stopNosleep(L("切换电源方案")) }
    // 不弹通知。用户拔插电源时在做别的事，而菜单父项标题（「状态：xxx」）
    // 已经反映了当前生效的那套方案 —— 通知只是把同一件事再说一遍。
    // 笔记本一天插拔十几次就是十几条通知，这是「经常弹」的主要来源之一。
    if p.lid == .nothing && !lidOK {
        blog("bar: 合盖不睡未生效（电源方案切换），将在条件满足后自动重试")
    }
    return true
}
var lastPowerSourceWasBattery: Bool? = nil

// loadConfig() / saveConfig() / updateConfig() 见 Sources/Shared/Config.swift

// MARK: - 键位表（table 与 keyName / modsText 见 Sources/Shared/SystemState.swift）
func hotkeyText(_ c: Config) -> String { modsText(c.modFlags) + keyName(c.keyCode) }

// MARK: - 全局热键：Carbon（实现见 Sources/Shared/SystemState.swift）

// MARK: - 用户通知（osascript，免授权）
//
/// 弹一条用户通知。`key` 非 nil 时走闸门：同一问题在 `window` 内只弹一次。
///
/// 怎么选 key：
///   用户主动操作的结果（点菜单开了某项、关屏被拒）→ key 传 nil，每次都该有反馈；
///   后台发现的持续性问题（缺助手、过热、恢复失败）→ 传稳定的语义 key，
///   否则周期巡检会把同一条通知按轮次灌进通知中心。
func notifyUser(_ msg: String, key: String? = nil, window: TimeInterval = notifyWindow) {
    if let k = key, !notifyGateOpen(k, window: window) {
        blog("bar: 通知已抑制（同一问题 \(Int(window / 3600)) 小时内提醒过）：\(msg)")
        return
    }
    guard !quietMode else {
        blog("bar: 通知已静默（后台拉起）：\(msg)")
        return
    }
    let safe = msg.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "display notification \"\(safe)\" with title \"LidKeep\""]
    try? p.run()
}

/// 后台 spawn CLI 时的统一环境。
///
/// 带 `LIDKEEP_QUIET=1`，子进程全程不弹通知 —— 否则一次失败会同时从本进程
/// 和它 spawn 的 CLI 各弹一条，用户看到成对出现的重复通知。
/// 后台动作的对错一律由本进程统一呈现。
///
/// 除了标记「静默」，还必须**剔除所有测试钩子**（`LK_SIMULATE_*`）——
/// 理由与完整论证见 `stripSimulationEnv`：App 是非交互的生产入口，
/// 一旦从终端启动时继承了调试变量，守护会永远认为盖子合着且日志毫无异常。
/// `LIDKEEP_LANG` 不在剔除之列 —— 它是用户的偏好，App 与 CLI 必须保持一致。
func quietEnv() -> [String: String] {
    var e = stripSimulationEnv(ProcessInfo.processInfo.environment)
    e["LIDKEEP_QUIET"] = "1"
    return e
}

/// 合盖守护没能拉起来的原因。
///
/// 必须由 `setLidAwake` 明确回传，不能靠调用方事后猜。
/// 旧的写法是 `helperInstalled() ? "battery" : "helper"` —— 只问「助手装没装」，
/// 于是「装了但调不通」被归成电量问题。两种原因的重试条件完全不同：
/// 电量问题接上电源就好了，助手问题要用户去重装。
/// 归错的代价不是文案不准，而是巡检每 15 秒清一次退避、重拉一次、弹一条通知。
enum LidAwakeBlocker: String {
    case noCLI       = "no-cli"
    case noHelper    = "no-helper"      // 没装
    case helperDead  = "helper-dead"    // 装了但调不通（授权失效 / 竞态）
    case thermal     = "thermal"
    case battery     = "battery"
    case startFailed = "start"

    /// 这个原因会不会在用户什么都没做的情况下自行消失。
    ///
    /// 只有会自行消失的原因，巡检才允许清掉退避立刻重试。
    /// 助手类原因是**持久**的：用户不去重装，它就一直不通；
    /// 按「条件已恢复」反复清退避，换来的就是无限重试循环。
    var clearsOnItsOwn: Bool {
        switch self {
        case .thermal, .battery: return true
        case .noCLI, .noHelper, .helperDead, .startFailed: return false
        }
    }

    /// 重试间隔。会自行消失的原因等 1 分钟就够（插上电源是即刻的事），
    /// 需要用户动手的原因等 10 分钟 —— 既不让他觉得没反应，也不刷日志。
    var retryDelay: TimeInterval { clearsOnItsOwn ? 60 : 600 }

    /// 给用户看的一句话原因，用在菜单与设置面板的「未生效」标注里。
    var shortReason: String {
        switch self {
        case .noCLI:       return L("缺少命令行工具")
        case .noHelper:    return L("需要先安装提权助手")
        case .helperDead:  return L("提权助手失效，需重装")
        case .thermal:     return L("设备过热")
        case .battery:     return L("电量低于下限")
        case .startFailed: return L("启动失败")
        }
    }

    /// 是否值得打断用户（弹通知）。
    ///
    /// 判据是「用户能不能自己看出来」：电量低与过热在菜单上一眼可见，
    /// 弹通知只是重复；助手类问题不看日志根本看不出，才需要主动告知。
    var needsUserAction: Bool {
        switch self {
        case .noHelper, .helperDead, .noCLI: return true
        case .thermal, .battery, .startFailed: return false
        }
    }
}

var gotTerminate = false
// SIGTERM/SIGINT 由传统 handler 置位，再由 Timer 在主线程安全收尾

// MARK: - 屏幕控制器（与 CLI 常驻服务同一套语义）
final class ScreenController {
    static let shared = ScreenController()

    var cfg = loadConfig()
    /// 机器状态（合盖模式标志、上次检查更新时间）。与 `cfg` 分开存 —— 它是机器状态
    /// 而非用户设置，写在 runtime.json（理由见 Sources/Shared/RuntimeState.swift）。
    var rt = loadRuntime()
    var blacked = false
    var saved: Float = 0.5
    var caff: Process?
    // 一律用 AppKit 原生 Timer：AppKit run loop 对 GCD main queue 的 timer / signal
    // source 交付不可靠（实测延迟数秒且乱序），NSTimer 挂 .common 模式则稳定
    var pinTimer: Timer?
    var timeoutTimer: Timer?
    var battTimer: Timer?
    var powerTimer: Timer?       // 电源来源巡检兜底
    private var powerRunLoopSource: CFRunLoopSource?
    /// 合盖守护拉起失败后的退避时间与原因。
    ///
    /// 原因用枚举而不是字符串：巡检要靠它判断「这个原因会不会自行消失」，
    /// 字符串写错了编译期发现不了，而判断错的后果是无限重试。
    /// 退避值由 `LidAwakeBlocker.retryDelay` 给出（自愈类 1 分钟、需用户动手类 10 分钟）。
    var lidRetryAfter: Date? = nil
    var lidRetryBlocker: LidAwakeBlocker? = nil
    /// 同一轮低电量只提醒一次。30 秒一轮的检查会把通知中心刷满。
    private var battNotified = false
    var cmdTimer: Timer?
    var signalSources: [DispatchSourceSignal] = []
    var configMtime: Date? = nil
    /// `runtime.json` 的 mtime 基准。见 reloadRuntimeIfChanged。
    var runtimeMtime: Date? = nil
    /// 把自己刚写完的 config.json 记为「已知」。
    ///
    /// reloadConfigIfChanged 只认 mtime 变化，没法区分「CLI / 用户改的」与「自己刚写的」。
    /// 于是 Bar 每次落盘，0.3 秒后都会被自己当成外部改动，完整重放一遍
    /// installHotkey / syncKeepDisplayOn / syncKeepAwake / reconcileLidDaemon /
    /// 重建电量定时器 / 整片替换设置面板的编辑副本 —— 用户正在面板里改的东西被静默丢弃。
    /// 本机日志里6 秒内出现 3 次，全文累计 225 次。
    ///
    /// 必须在**每次** Bar 侧落盘后调用，一处漏掉那条路径就会重新开始自触发。
    /// 所以 Bar 侧一律走 writeConfig / patchConfig 这两个封装，不直接调 saveConfig / updateConfig。
    private func markConfigOurs() {
        if let a = try? fm.attributesOfItem(atPath: configFile),
           let m = a[.modificationDate] as? Date {
            configMtime = m
        }
    }

    /// Bar 侧落盘 + 打戳。见 markConfigOurs。
    func writeConfig(_ c: Config) {
        saveConfig(c)
        markConfigOurs()
    }

    /// Bar 侧的「重读 → 改 → 写」+ 打戳。见 markConfigOurs。
    func patchConfig(_ mutate: (inout Config) -> Void) {
        updateConfig(mutate)
        markConfigOurs()
    }

    /// 同时重读设置与状态。
    ///
    /// 拆成两份文件之后，「重读配置」不再顺带刷新 `rt`：只读一半会让界面按上一轮的
    /// 合盖标志显示（用户刚用 CLI 关掉合盖模式，菜单里还写着「开」）。
    /// 所有原本写 `cfg = loadConfig()` 的地方都该走这里。
    func reloadState() {
        cfg = loadConfig()
        rt = loadRuntime()
    }
    var selfTesting = false
    var onStateChange: (() -> Void)?
    /// config.json 被外部（CLI / 手动编辑）改动并已重载时回调。
    /// 用途：让已打开的设置面板刷新自己的编辑副本——面板里留着旧值的话，
    /// 用户下一次在面板里改动任何一项，提交时就会把外部改动整片盖掉。
    var onConfigReloaded: (() -> Void)?
    var restoreRetry: Timer?      // 亮度恢复失败后的持续重试（屏幕不能就此黑着）

    // MARK: 防睡眠
    //
    // 与关屏是两件事：关屏只让背光熄灭，防睡眠是阻止系统进入睡眠。
    // caffeinate -s 的断言仅 AC 有效（man page 明写），所以电池与合盖场景
    // 必须靠 pmset disablesleep（需 root、默认不安装）。
    var nosleepCaff: Process?
    var nosleepSystemOn = false
    var nosleepOn = false
    var nosleepAuto = false            // 由「关屏联动」开启时为 true，恢复显示时随之关闭

    // MARK: 合盖不睡眠（长期模式）
    //
    // 委托一个独立的 CLI 系统级守护（nosleep-daemon --system）持有 disablesleep：
    // 独立 pid = 持有者账本里的独立条目，与黑屏联动的 App 侧防睡眠互不干扰；
    // App 退出 / 重启都不影响它，重启电脑后由本函数按持久标志自动恢复。
    func lidDaemonPid() -> Int32? {
        guard let s = try? String(contentsOfFile: nosleepPidFile, encoding: .utf8),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)),
              kill(pid, 0) == 0 else { return nil }
        return pid
    }

    /// 守护写入的状态行：level|since|systemOn。用于确认合盖守护真的到达系统级。
    func nosleepInfoStatus() -> (level: String, systemOn: Bool)? {
        guard lidDaemonPid() != nil,
              let s = try? String(contentsOfFile: nosleepStateFilePath, encoding: .utf8) else { return nil }
        let p = s.split(separator: "|").map(String.init)
        return (level: p.count > 0 ? p[0] : "caffeinate",
                systemOn: p.count > 2 ? p[2] == "1" : false)
    }

    var lidOn: Bool { rt.lidAwake && lidDaemonPid() != nil }

    /// 开启 / 停止合盖守护，并把标志写回配置。
    ///
    /// 注意落盘方式：中途要 spawn CLI 进程（约 1 秒），所以**不能**在开头 loadConfig()
    /// 再在末尾把那份快照写回去——这一秒里 CLI 对方案的改动会被整份抹掉（真踩过）。
    /// 判断所需的值（电量下限等）在开头读一次即可，落盘统一走 updateConfig 在动作后重读。
    ///
    /// `persist = false` 供过热保护使用：停掉守护但**不改配置** —— 热量是瞬时状态，
    /// 降温后方案要能原样生效；若照电量那条路径把 `lidAwake` 写成 false，
    /// 一次编译过热就会永久抹掉用户设的「合盖时保持唤醒」。
    ///
    /// `touchPlan = false` 用于「按方案收尾」那条路径（方案里本来就是 sleep，
    /// 守护只是还没被停掉）。`persist` 管的是 `lidAwake` 这个派生标志，
    /// `touchPlan` 管的是 `planAC.lid` / `planBattery.lid` 这两个**用户设置**——
    /// 后者必须由用户在设置面板或 CLI 里亲自改。子进程 `nosleep off` 默认会把
    /// 当前电源那套方案的合盖项一起改成 sleep（clearLidAwake 的设计意图：
    /// 用户亲手敲的命令就该把设置一并归位），而 App 只是在对齐自己的守护状态，
    /// 照着跑就把用户的设置悄悄擦掉了。本机实测：把 planAC.lid 写回 nothing 后，
    /// 20 秒内就被改回 sleep，而日志里没有任何一条记录提到这次改动。
    /// 返回 nil = 成功；非 nil = 没拉起来的原因（供调用方决定重试节奏与是否提醒）。
    @discardableResult
    func setLidAwake(_ on: Bool, persist: Bool = true, touchPlan: Bool = true) -> LidAwakeBlocker? {
        let snapshot = loadConfig()
        guard let cli = fm.isExecutableFile(atPath: cliPath) ? cliPath : nil else {
            blog("bar: 合盖模式需要命令行工具")
            return .noCLI
        }
        if on {
            guard helperInstalled() else {
                blog("bar: 合盖模式需要提权助手（覆盖合盖睡眠必须 root）")
                return .noHelper
            }
            if thermalBlocksStart() {
                blog("bar: 设备过热（critical），暂不能开启合盖模式")
                return .thermal
            }
            if batteryBlocksStart(snapshot) {
                blog("bar: 电量 \(batteryStatus().percent)% 低于下限，暂不能开启合盖模式")
                return .battery
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: cli)
            p.arguments = ["nosleep", "on", "--system"]
            p.environment = quietEnv()
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            do { try p.run(); p.waitUntilExit() } catch {
                blog("bar: 启动合盖守护失败 \(error)")
                return .startFailed
            }
            guard lidDaemonPid() != nil else {
                blog("bar: 合盖守护启动未确认，详见 CLI 日志")
                return .startFailed
            }
            // 必须确认到达系统级：降级成进程级时合盖照样睡，用户会带着错误预期合盖
            if let info = nosleepInfoStatus(), info.level != "system" {
                blog("bar: 合盖守护降级为进程级（helper 调用失败），回滚")
                let q = Process()
                q.executableURL = URL(fileURLWithPath: cli)
                // --no-touch-plan：这次回滚是在撤掉一次**没成功**的开启，
                // 不是用户改主意。方案里用户的「合盖不睡」必须留着，
                // 巡检会在条件具备时自动补起。少了这个参数，
                // 每次 helper 调用失败都会把用户的设置擦成「合盖睡眠」。
                // --no-persist 同理：回滚不该碰配置。少了它，子进程把 lidAwake
                // 写成 false，本进程的投影又推回 true，配置每轮震荡一次
                // （日志里表现为「电源方案被外部改动」反复出现）。
                q.arguments = ["nosleep", "off", "--no-touch-plan", "--no-persist"]
                q.environment = quietEnv()
                q.standardOutput = FileHandle.nullDevice; q.standardError = FileHandle.nullDevice
                q.standardInput = FileHandle.nullDevice
                try? q.run(); q.waitUntilExit()
                return .helperDead
            }
            // 到这里进程动作已结束，才重读并只改自己这一个字段。
            // 合盖标志是状态，走 runtime.json：`patchConfig` 会整份重写设置，
            // 而这里只想改一个布尔。
            if persist { updateRuntime { $0.lidAwake = true } }
            reloadState()
            blog("bar: 合盖不睡眠已开启 pid=\(lidDaemonPid() ?? 0)")
        } else {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: cli)
            // `persist: false` 只保证**本进程**不写盘；这里 spawn 出去的 `nosleep off`
            // 默认会把持久标志一起清掉，等于把 persist 参数架空。必须把意图透传给子进程，
            // 否则过热保护「不动配置」的承诺会被自己的子进程破坏（实测踩到）。
            // `touchPlan` 同理：不让子进程碰用户的电源方案，理由见函数注释。
            p.arguments = ["nosleep", "off"]
                + (persist ? [] : ["--no-persist"])
                + (touchPlan ? [] : ["--no-touch-plan"])
            p.environment = quietEnv()
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            do { try p.run(); p.waitUntilExit() } catch { blog("bar: 停止合盖守护失败 \(error)") }
            if persist { updateRuntime { $0.lidAwake = false } }
            reloadState()
            blog("bar: 合盖不睡眠已关闭")
        }
        onStateChange?()
        return nil
    }

    /// 合盖时限是守护的**启动参数**（`--lid-timeout`），守护运行时不重读它 ——
    /// 改完必须先停后起才生效。`nosleep on` 见守护在跑会直接返回，所以「只起」
    /// 等于什么都没做。
    ///
    /// 两个调用点（面板改时限、外部改配置自动重载）共用这一个实现。只要有一处
    /// 自己写一份，那条路径上就是「配置/界面显示新值、机器仍按旧值跑」的最坏不一致 ——
    /// 而且日志里只有一次「配置已自动重载」，看不出任何异常。
    ///
    /// `touchPlan: false`：这是在重启同一个守护，不是用户改主意，绝不能让
    /// `nosleep off` 顺手把用户的电源方案归位（见 setLidAwake 的注释）。
    ///
    /// 延迟 1 秒再起：`nosleep off` 已经等到旧守护退出，但 pid 文件的接管窗口
    /// 刻意留了 3 秒，中间让出这段时间再起，免得新守护被当成「还没退干净的旧的」。
    ///
    /// 回调参数 = 重启是否成功（守护本来就没在跑也算成功，因为没有过时值需要换掉）。
    func restartLidDaemonForTimeoutChange(then: ((Bool) -> Void)? = nil) {
        guard lidDaemonPid() != nil else { then?(true); return }
        _ = setLidAwake(false, touchPlan: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            let ok = self.setLidAwake(true) == nil
            then?(ok)
        }
    }

    /// 让「合盖守护」与当前方案对齐，并区分守护的归属。
    ///
    /// 判断守护在不在，看的是 pid 文件**而不是** `rt.lidAwake`：后者只是状态文件里的标志，
    /// 与守护真实状态随时可能分叉（守护被外部杀掉、CLI 单独改了状态）。
    /// 用标志做开关条件会漏掉「该关却没关」——守护还在跑，却因标志已是 false 而跳过关闭动作。
    ///
    /// 归属判定：调用方通过 `wasOurs` 传入「变更**之前**守护是否属于本工具」。
    /// 这个值必须在投影/落盘之前取——投影后的标志恒等于方案意图，
    /// 之后再读就永远是「按方案该关」的值，于是「按方案该关的守护」一个也关不掉（实测踩过）。
    /// 用户手动 `lidkeep nosleep on --system` 起的守护，其 wasOurs 为 false，不该被方案切换误杀。
    ///
    /// `force = true` 用于用户主动操作：绕过拉起失败的退避窗口。
    /// 否则用户刚装好提权助手、点菜单要开合盖不睡，却因为几十秒前自动重试失败仍在退避期里
    /// 而毫无反应——点了没反应比报错更让人困惑。
    @discardableResult
    func reconcileLidDaemon(want: Bool, why: String, wasOurs: Bool = true, force: Bool = false) -> Bool {
        // 「开盖即清除」：这个标记只在**盖子仍合着**时有意义。放在最前面而不是塞进
        // want 分支里 —— 守护正好在跑时（例如用户手动起的）不会走到那个分支，
        // 标记就会一直留到下一次方案变更才失效，而用户已经开盖了。
        //
        // 已知限制：这里读的是**本进程**的环境，而 App 自身若继承了 LK_SIMULATE_LID_CLOSED
        // （用户从终端启动 App 时终端里留着调试变量），lidClosed() 会恒为「合盖」，
        // 于是一次都清不掉 —— 标记要等 24 小时失效期到，或用户改一次方案。
        // 不为此再加「全局钩子开关」这类新概念：触发条件是用户自己的调试场景，
        // 影响仅限「清除被推迟」，而 quietEnv 已保证**派生的守护**不再被污染（那才是
        // 会造成黑屏与不睡的那一半）。真要彻底解决，得让 SMCLid 能区分生产/测试进程，
        // 那是比收益大得多的改动。
        var timeoutFired = lidTimeoutFired()
        if timeoutFired {
            let smc = SMCLid()
            if smc.open(), smc.lidClosed() == false {
                clearLidTimeoutFired()
                timeoutFired = false
            }
        }
        let running = lidDaemonPid() != nil
        if want {
            if running {
                // 进程级守护挡不住合盖睡眠。方案要求「合盖不睡」时，**光有进程不算满足**：
                // 它可能是 `lidkeep nosleep on`（文档写明的「仅接电源时有效」模式）留下的，
                // 也可能是系统级开关被外部工具改回、守护自己降级之后的残骸。
                // 旧写法见进程在就 return，于是这类守护一直挂着，菜单说「开」而合盖就睡，
                // 只有重启 App 才会被启动路径修好。
                //
                // 判据只认**明确读到非 system**：读不出（文件缺失 / 半写）时不动手，
                // 否则一次读失败就会杀掉一个健康的守护。
                if let info = nosleepInfoStatus(), info.level != "system" {
                    blog("bar: 合盖守护停在 \(info.level) 级（\(why)），重启以恢复系统级")
                    // persist: false —— 这是修运行状态，不是改用户设置；
                    // touchPlan: false —— 同理，方案里用户的「合盖不睡」必须留着。
                    _ = setLidAwake(false, persist: false, touchPlan: false)
                } else {
                    return true
                }
            }
            // 自动路径不得撤销本轮「到点放开」。只挡周期巡检是不够的：插拔电源、
            // App 启动恢复、外部改配置这些**用户没做任何动作**的路径同样会把守护拉回来，
            // 于是用户设的「合盖满 N 分钟就放开」被无声重置，他看到的是一直不睡，
            // 而日志里只有一次「自动放开」。判据收口在这个唯一入口上。
            //
            // `force: true` 不挡：那是用户主动操作（改方案 / 菜单重试），属于新意图，
            // 重新计时是合理的。已有的 force 语义（绕过退避窗口）正好与之一致。
            if !force, timeoutFired { return false }
            // 过热期间不拉起。必须挡在这里而不是只挡 setLidAwake：
            // 否则失败会被记成「电量/助手」原因并写入退避窗口，
            // 用户插上电、装好助手之后仍要干等一个莫名其妙的 1~10 分钟。
            // 热是临时状态，不设退避 —— 下一轮巡检就能重试。
            if thermalBlocksStart() {
                lidRetryBlocker = .thermal
                lidRetryAfter = nil
                return false
            }
            if let t = lidRetryAfter, Date() < t, !force { return false }   // 退避中，不反复重试
            let failure = setLidAwake(true)
            if failure == nil {
                lidRetryAfter = nil
                lidRetryBlocker = nil
                // 真的起来了就开闸：下次再坏掉要能立刻提醒，而不是被上一次的静默窗口吞掉
                notifyGateReset("lid-blocked")
            } else {
                let blocker = failure!
                // 原因由 setLidAwake 回传，不再靠 helperInstalled() 现猜。
                // 猜的代价不是文案不准 —— 是巡检据此把「持久问题」当成「临时问题」，
                // 每 15 秒清一次退避、重拉一次、弹一条通知（本机实测 2 分钟 8 轮）。
                lidRetryBlocker = blocker
                lidRetryAfter = Date().addingTimeInterval(blocker.retryDelay)
                // 电量低、过热在菜单上一直写着，用户自己看得见，弹通知只是重复；
                // 助手类问题不看日志根本看不出，才值得打断一次。
                // 走闸门：同一原因 24 小时内只弹一次。
                if blocker.needsUserAction {
                    notifyUser(L("「合盖不睡」未能生效：") + blocker.shortReason + L("。点菜单可查看与重试。"),
                               key: "lid-blocked")
                }
                blog("bar: 合盖守护拉起失败（\(why)，原因=\(blocker.rawValue)），"
                     + "\(Int(blocker.retryDelay / 60)) 分钟内不再重试")
            }
            return failure == nil
        }
        guard running else { return true }
        guard wasOurs else {
            blog("bar: 合盖守护在跑但非本工具按方案开启（\(why)），保持不动")
            return true
        }
        blog("bar: 当前方案不要求合盖运行（\(why)），停止守护")
        // touchPlan: false —— 走到这里说明方案里本来就写着 sleep，
        // 守护只是还没跟着停。此刻若让子进程去归位方案，改的是**用户的设置**，
        // 而用户什么都没做。实测：本机把 planAC.lid 写回 nothing 后，
        // 30 秒内被这条路径无声改回 sleep，日志里只有「合盖不睡眠已关闭」。
        _ = setLidAwake(false, touchPlan: false)
        return true
    }

    /// 合盖运行无法生效（缺提权助手 / 电量低于下限）时，把当前电源那套方案的合盖项退回「睡眠」。
    /// 不退的话，方案里写着 nothing、菜单与面板都显示「合盖不睡」，而守护根本没在跑——
    /// 用户带着「合盖也不会睡」的预期把机器塞进包里，正是最贵的那种错觉。
    /// 电量触底「彻底放手」时，把当前电源来源那一套方案退回系统默认行为：
    /// 合盖睡眠 + 不再要求息屏保持唤醒 + 不再保持屏幕常亮。另一套保持不动——
    /// 用户可能只在接电时才需要它。
    ///
    /// 为什么必须连 keepAwake 一起清掉：只停断言的话，方案里仍写着「息屏后保持唤醒」，
    /// 下一次周期对齐（配置重载 / 电源切换）会立刻把断言装回去，
    /// 「电量触底彻底放手」等于没做，机器照样在包里耗到关机。
    /// displayOn 同理：它是四条耗电路径里最费电的一条，留着就等于没放手。
    func rollbackPlanToSystemDefaults(reason: String) {
        var c = loadConfig()
        if onBatteryNow() {
            guard c.planBattery.lid != .sleep || c.planBattery.keepAwake || c.planBattery.displayOn
            else { return }
            c.planBattery.lid = .sleep
            c.planBattery.keepAwake = false
            c.planBattery.displayOn = false
        } else {
            guard c.planAC.lid != .sleep || c.planAC.keepAwake || c.planAC.displayOn
            else { return }
            c.planAC.lid = .sleep
            c.planAC.keepAwake = false
            c.planAC.displayOn = false
        }
        projected(&c, from: activePlan(c))
        writeConfig(c)
        cfg = c
        blog("bar: 电量保护触发（\(reason)），当前方案已退回「合盖睡眠 + 不强制唤醒 + 不保持常亮」")
    }

    /// 「保持屏幕常亮」单独放手：停断言 **并且** 清掉当前电源方案里的 displayOn。
    ///
    /// 为什么不能只靠 rollbackPlanToSystemDefaults：那条路径同时清掉合盖与息屏保持唤醒，
    /// 而触底动作选「只恢复屏幕」的用户恰恰是想**保留**防睡眠、只把屏幕常亮放开。
    /// 两种意图不同，必须分开走。
    ///
    /// 为什么必须连方案一起清：只停断言的话，方案里仍写着 displayOn=true，
    /// 下一次周期对齐（配置重载 / 电源切换 / 巡检）会立刻把断言装回去，
    /// 「电量触底放手」等于没做 —— 屏幕照样整夜亮着放电到关机。
    /// 只动「当前电源来源」那套：用户可能只在接电时才需要常亮。
    func releaseKeepDisplayOn(reason: String) {
        var c = loadConfig()
        if onBatteryNow() {
            guard c.planBattery.displayOn else { return }
            c.planBattery.displayOn = false
        } else {
            guard c.planAC.displayOn else { return }
            c.planAC.displayOn = false
        }
        projected(&c, from: activePlan(c))
        writeConfig(c)
        cfg = c
        blog("bar: 电量保护触发（\(reason)），已关闭「保持屏幕常亮」")
        syncKeepDisplayOn()
    }

    /// 黑屏期间持有 caffeinate，阻止空闲/显示器睡眠（-w 保证退出即回收）
    private func startCaff() {
        guard caff == nil else { return }
        caff = spawnCaffeinate("-di")
    }

    @discardableResult
    func startNosleep(auto: Bool = false) -> Bool {
        guard !nosleepOn else { return true }
        // 过热同样强制生效：防睡眠是四条耗电路径里最容易把热量困在包里的一条
        // （合盖 + 不睡 = 散热口被盖住还在满负荷跑），所以排在电量之前先拦。
        if thermalBlocksStart() {
            return reject(L("设备过热：已暂停防睡眠以免持续升温；降温后自动恢复"))
        }
        // 电量下限对防睡眠同样强制生效：合盖 + 电池 + 不睡是最容易耗尽电量的组合，
        // 机器在包里一直跑到没电，用户却毫不知情。
        if batteryBlocksStart(cfg) {
            let b = batteryStatus()
            return reject((L("电量 ") + "\(b.percent)" + L("% 低于下限 ") + "\(cfg.batteryFloor)" + L("%，已取消开启防睡眠（避免耗尽电池）")))
        }
        nosleepCaff = spawnCaffeinate("-dis")
        nosleepOn = true
        // -dis 已覆盖 -d -i，不必再单独持有黑屏用的 caffeinate；
        // 同理「息屏后保持唤醒」的 -is 也被覆盖，留着就是两条重复断言
        caff?.terminate(); caff = nil
        stopKeepAwakeAssertion()

        if helperInstalled(), let r = helperExec("on"), r == "on", systemSleepDisabled() == true {
            nosleepSystemOn = true
            blog("bar: 防睡眠开启（系统级，覆盖电池与合盖）")
        } else {
            nosleepSystemOn = false
            blog("bar: 防睡眠开启（进程级，仅电源适配器时有效）")
        }
        nosleepAuto = auto
        scheduleBatteryGuard()
        onStateChange?()
        return true
    }

    /// 系统级开关是持久的，停止时必须显式复位，否则系统再也不会睡眠
    func stopNosleep(_ reason: String = L("手动关闭")) {
        guard nosleepOn else { return }
        if nosleepSystemOn { _ = helperExec("off"); nosleepSystemOn = false }
        nosleepCaff?.terminate(); nosleepCaff = nil
        nosleepOn = false
        nosleepAuto = false
        if blacked { startCaff() }      // 仍在黑屏则恢复黑屏所需的断言
        blog("bar: 防睡眠停止（\(reason)）")
        onStateChange?()
    }

    // MARK: 保持屏幕常亮（-d）
    //
    // 与「防睡眠」是两件事：防睡眠挡的是系统睡眠，这里只挡显示器睡眠。
    // 一个 caffeinate -d 即可，不需要 root——这正是它能作为独立模式存在的理由。
    // 注意与主动关屏不冲突：-d 挡的是「系统自动熄屏」，用户主动把亮度归零照样生效。
    var displayCaff: Process?

    /// 此刻是否真的持有「保持屏幕常亮」的断言（菜单与面板据此标注「未生效」）
    var keepDisplayOnActive: Bool { displayCaff != nil }

    func startKeepDisplayOn() {
        guard displayCaff == nil else { return }
        // 过热拦截：屏幕常亮本身就在发热，机器已经在降频时不该再压它。
        // 只记日志、不弹通知 —— 与下面电量那条同一取舍（本函数会被周期对齐反复调用）。
        if thermalBlocksStart() {
            blog("bar: 设备过热（critical），暂不开启「保持屏幕常亮」")
            onStateChange?()
            return
        }
        // 电量下限对「保持屏幕常亮」同样强制生效。它是本程序里唯一「屏幕整夜亮着」的
        // 形态，也是耗电最快的一条 —— 低于下限还去开，等于把「包里放电到关机」铺平。
        // 与另外三条耗电路径（关屏 / 防睡眠 / 息屏后保持唤醒）保持同一套拦截。
        // 只记日志、不弹通知：本函数会被周期对齐反复调用，弹窗会变成骚扰
        // （与 startKeepAwakeAssertion 的 notifyOnBlock 同一取舍）。
        if batteryBlocksStart(cfg) {
            let b = batteryStatus()
            blog("bar: " + L("电量 ") + "\(b.percent)" + L("% 低于下限 ") + "\(cfg.batteryFloor)"
                 + L("%，已取消「保持屏幕常亮」（避免耗尽电池）"))
            onStateChange?()
            return
        }
        displayCaff = spawnCaffeinate("-d")
        blog("bar: 保持屏幕常亮已开启（阻止显示器自动睡眠）")
        onStateChange?()
    }
    func stopKeepDisplayOn() {
        guard displayCaff != nil else { return }
        displayCaff?.terminate(); displayCaff = nil
        blog("bar: 保持屏幕常亮已关闭")
        onStateChange?()
    }
    /// 按配置对齐常亮状态：启动时恢复持久设置，配置变更后重新对齐。
    func syncKeepDisplayOn() {
        if cfg.keepDisplayOn { startKeepDisplayOn() } else { stopKeepDisplayOn() }
    }

    // MARK: 息屏后保持唤醒（caffeinate -is）
    //
    // 与上面的「防睡眠」是两件事，不能合并：
    //   黑屏联动 = 我们主动压黑屏幕，期间连显示器睡眠一起挡（-dis），屏幕由我们掌控；
    //   这里     = 屏幕交给系统照常熄灭，只挡**系统**睡眠（-is）。
    // 所以这里绝不能带 -d —— 带上之后显示器永远不会自动熄屏，与开关名字自相矛盾。
    //
    // 为什么必须单独有一条：黑屏联动只在用户点过「关闭显示器」的那段时间有效，
    // 而开启「息屏后保持唤醒」的人，最常见用法恰恰是不去点关屏、等系统自己熄屏。
    // 那条路径上过去一条断言都没有，机器照睡，开关等于空转。
    var keepCaff: Process?

    /// 返回 false = 电量低于下限，本次没有持有断言。
    /// notifyOnBlock 只在用户主动开启时传 true：周期对齐时弹通知会变成骚扰。
    @discardableResult
    func startKeepAwakeAssertion(notifyOnBlock: Bool = false) -> Bool {
        guard keepCaff == nil else { return true }
        // 黑屏联动的 -dis 已经覆盖系统睡眠，再叠一条纯属多一个进程
        guard !nosleepOn else { return true }
        if thermalBlocksStart() {
            let m = L("设备过热：已暂停防睡眠以免持续升温；降温后自动恢复")
            blog("bar: \(m)")
            if notifyOnBlock { notifyUser(m) }
            onStateChange?()
            return false
        }
        if batteryBlocksStart(cfg) {
            let b = batteryStatus()
            let m = (L("电量 ") + "\(b.percent)" + L("% 低于下限 ") + "\(cfg.batteryFloor)"
                     + L("%，已取消「息屏后保持唤醒」（避免耗尽电池）"))
            blog("bar: \(m)")
            if notifyOnBlock { notifyUser(m) }
            onStateChange?()
            return false
        }
        guard let c = spawnCaffeinate("-is") else {
            blog("bar: 息屏后保持唤醒启动失败")
            return false
        }
        keepCaff = c
        // 又出现了一个长期耗电的持有者，立刻把电量守卫重新计时。
        // 不重算的话守卫按上一次的节拍走，最长要等 30 秒才发现电量已经触底。
        scheduleBatteryGuard()
        blog("bar: 息屏后保持唤醒已生效（caffeinate -is，屏幕仍可自动熄灭）")
        onStateChange?()
        return true
    }

    func stopKeepAwakeAssertion() {
        guard keepCaff != nil else { return }
        keepCaff?.terminate(); keepCaff = nil
        blog("bar: 息屏后保持唤醒已解除")
        onStateChange?()
    }

    /// 按配置对齐。与 syncKeepDisplayOn 一样是纯对齐，供启动 / 方案变更 /
    /// 电源切换 / 外部改配置 / 黑屏结束各路径共用，避免四处各写一份判断。
    func syncKeepAwake() {
        if cfg.autoNosleep { _ = startKeepAwakeAssertion() } else { stopKeepAwakeAssertion() }
    }

    /// 此刻系统睡眠是否真的被挡住（黑屏联动持有的 -dis 也算）
    var systemSleepBlocked: Bool { keepCaff != nil || nosleepOn }

    /// 「息屏后保持唤醒」「保持屏幕常亮」没装上断言时，给用户看的一句话原因。
    ///
    /// 只可能返回这两条：它们是仅有的两个会主动拒绝的入口
    /// （见 startKeepAwakeAssertion / startKeepDisplayOn 里的守卫）。
    /// 实测在菜单打开的那一刻重算，比记住上次的拒绝原因准 ——
    /// 电量或温度在这中间可能已经回到正常，显示旧原因等于骗人。
    func assertionBlockReason() -> String {
        if thermalBlocksStart() { return L("设备过热") }
        if batteryBlocksStart(cfg) { return L("电量低于下限") }
        return L("正在重试")
    }

    /// 记录、通知并回传拒绝原因（CLI 从 rejectFile 读到后会给用户明确提示）
    private func reject(_ m: String) -> Bool {
        blog("bar: \(m)")
        notifyUser(m)
        try? m.write(toFile: rejectFile, atomically: true, encoding: .utf8)
        onStateChange?()
        return false
    }

    /// 返回 false = 没能进入黑屏（亮度接口不可用或电量过低）
    @discardableResult
    func blackout() -> Bool {
        guard !blacked else { return true }
        restoreRetry?.invalidate(); restoreRetry = nil
        guard dsAvailable else {
            return reject(L("亮度接口不可用（DisplayServices 缺失），无法关屏"))
        }
        // 关屏总是伴随一条阻止显示器睡眠的断言，机器在降频时再压它没有意义
        if thermalBlocksStart() {
            return reject(L("设备过热：已暂停防睡眠以免持续升温；降温后自动恢复"))
        }
        // 电量下限：黑屏 + 阻止睡眠的组合让人最容易忘记，耗尽电池会带走未保存的工作
        if batteryBlocksStart(cfg) {
            let b = batteryStatus()
            return reject((L("电量 ") + "\(b.percent)" + L("% 低于下限 ") + "\(cfg.batteryFloor)" + L("%，已取消关屏（避免耗尽电池）")))
        }
        try? fm.removeItem(atPath: rejectFile)
        let cur = max(readBrightness(), 0)
        saved = cur > 0.001 ? cur : saved
        // 状态文件是「处于黑屏中 + 该恢复到多少亮度」的唯一记录，写不进去就**不能**继续关屏。
        // 原先这里是 `try?`：磁盘满（或目录权限异常）时静默失败，进程照样把亮度设成 0，
        // 而没有留下任何记录 —— 下次启动的自愈路径读不到它，屏幕就真的黑在那了。
        // 宁可这次不关屏并说清原因，也不要关掉之后没人知道该恢复到哪。
        do {
            try String(saved).write(toFile: stateFile, atomically: true, encoding: .utf8)
        } catch {
            return reject(L("无法写入状态文件（磁盘可能已满），已取消关屏以免亮度无法恢复"))
        }
        blacked = true
        if !setBrightness(0.0) {
            blog("bar: 警告：首次设置亮度 0 失败")
        } else if !lastFailedDisplays.isEmpty {
            // 部分成功也算成功，但那块没关掉的屏必须让用户看见 ——
            // 他看到的提示是「已进入黑屏」，而实际有一块屏还亮着。
            let m = (L("部分屏幕未能熄屏：") + failedDisplayNames().joined(separator: L("、"))
                     + L("（外接显示器通常不支持软件调亮度）"))
            blog("bar: " + m); notifyUser(m)
        }
        startCaff()
        let t = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            if self?.blacked == true { setBrightness(0.0) }
        }
        RunLoop.main.add(t, forMode: .common)
        pinTimer = t
        scheduleTimeout()
        scheduleBatteryGuard()
        // 关屏与防睡眠联动：这是「屏幕黑着但机器保持可远程」的完整场景
        if cfg.autoNosleep { startNosleep(auto: true) }
        blog("bar: 进入黑屏，原亮度 \(saved)，电量下限 \(cfg.batteryFloor > 0 ? "\(cfg.batteryFloor)%" : "不限")")
        onStateChange?()
        return true
    }

    // 黑屏期间每 30s 复查电量，跌破下限立即恢复；这是硬保护，
    // 即使用户想保持黑屏也不放行——耗尽电池的代价比「被打断」大得多
    /// 电量守卫同时覆盖黑屏与防睡眠：合盖 + 电池 + 不睡眠是最容易耗尽电量的组合，
    /// 机器在包里持续发热直到没电，用户却毫不知情。
    /// 电池触底后的「彻底放手」：恢复屏幕 + 撤销防睡眠 + 退出合盖运行，
    /// 让 Mac 回到系统原本的省电行为（该睡就能睡）。
    /// 用户在设置里选「回到原本的电池行为」时走的就是这条路径。
    func releaseForBattery(_ reason: String) {
        blog("bar: \(reason) —— 撤销全部防睡眠，回到系统原本的电池行为")
        if blacked { restore() }
        stopNosleep(reason)
        if rt.lidAwake { _ = setLidAwake(false) }
        // 方案也要一起归位为「合盖睡眠」：只停守护的话，周期巡检会在 15 秒后
        // 按方案把守护重新拉起来，「电量触底彻底放手」等于没做，机器照样在包里耗到关机
        rollbackPlanToSystemDefaults(reason: reason)
        reloadState()               // setLidAwake / rollback 都写过盘，重读以免覆盖它们的结果
        syncKeepDisplayOn()
        syncKeepAwake()             // 方案里已清掉 keepAwake，这里会真正卸下断言
        onStateChange?()
    }

    /// 每 30s 复查电量，跌破下限后按用户选的动作处理。
    /// 覆盖黑屏、防睡眠与合盖运行——合盖 + 电池 + 不睡眠是最容易耗尽电量的组合，
    /// 机器在包里持续发热直到没电，用户却毫不知情。
    func scheduleBatteryGuard() {
        battTimer?.invalidate(); battTimer = nil
        battNotified = false
        guard cfg.batteryFloor > 0 else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            // 五种「正在耗电」的状态都要盯：漏掉任何一种，那条路径上的下限就形同虚设。
            // keepCaff 尤其容易漏——它是**独立于黑屏**长期持有的断言，
            // 掀盖息屏后机器会一直跑，正是最容易在包里放电到关机的形态。
            // displayCaff 同样独立于黑屏长期持有，且是唯一「屏幕整夜亮着」的形态：
            // 漏掉它的后果最直接——屏幕亮到电池耗尽、系统直接断电关机。
            guard let self = self,
                  self.blacked || self.nosleepOn || self.lidOn
                    || self.keepCaff != nil || self.displayCaff != nil else { return }
            let b = batteryStatus()
            guard b.onBattery && b.discharging, b.percent <= self.cfg.batteryFloor else {
                self.battNotified = false       // 插上电或充回来了，解除提醒锁
                return
            }
            guard !self.battNotified else { return }
            self.battNotified = true
            let m = (L("电量 ") + "\(b.percent)" + L("% 已达下限 ") + "\(self.cfg.batteryFloor)" + L("%，自动恢复"))
            blog("bar: \(m)")
            notifyUser(m)
            switch BatteryAction(rawValue: self.cfg.batteryAction) ?? .restoreOnly {
            case .restoreOnly:
                if self.blacked { self.restore() }
                // 「恢复屏幕」覆盖不到常亮：它本来就没黑屏，是独立于黑屏持有的断言。
                // 不在这里放手的话，默认动作在「只开了常亮」的场景下等于什么都没做 ——
                // 而那正是屏幕整夜亮着、放电到自动关机的那条路径。
                self.releaseKeepDisplayOn(reason: (L("电量已达下限 ") + "\(self.cfg.batteryFloor)" + "%"))
            case .restoreAndRelease:
                self.releaseForBattery((L("电量已达下限 ") + "\(self.cfg.batteryFloor)" + "%"))
            case .notifyOnly:
                break                            // 只提醒，状态原样保留
            }
        }
        RunLoop.main.add(t, forMode: .common)
        battTimer = t
    }

    // MARK: 过热保护（分级：serious 只提醒，critical 才放手）
    //
    // 与电量守卫的关键差别：电量是**配置驱动**的持久状态（下限写在配置里，触底要改方案），
    // 热量是**实时**状态 —— 降温就该自动恢复。因此这里刻意**不写任何配置**：
    // 只停断言与守护，方案原样保留，靠 thermalBlocksStart() 挡住重新拉起。
    // 若照搬电量那条「清方案」的路径，一次编译过热就会永久抹掉用户设的合盖运行。
    //
    // 分级而不是一律放手：Mac 在高负载下进入 serious 很常见，一热就停会频繁打断
    // 用户本想跑完的长任务；critical 才意味着系统已在重度降频、再撑下去是硬损伤。
    //
    // 读的是 ProcessInfo.thermalState —— 公开 API、无需任何授权，与项目「读事实走无权限通道」
    // 一致；也不用 powermetrics / pmset -g therm（前者要 root，后者要 spawn 进程）。
    var thermalTimer: Timer?
    private var thermalWarned = false      // 本轮 serious 已提醒过
    /// 热保护当前是否处于「已放手」状态。**必须与提醒锁分开**：
    /// 放手之后所有断言都停了，`drainingActive` 随之变成 false —— 若拿提醒锁兼职判断
    /// 「要不要恢复」，那个早退分支会把锁重置掉，于是永远等不到恢复（写完第一版实测踩到）。
    /// 这个标志只在温度真的回落到 nominal/fair 时才清除。
    private var thermalHeld = false

    /// 此刻是否有「正在耗电」的形态需要热守卫照看（与电量守卫同一集合）
    private var drainingActive: Bool {
        blacked || nosleepOn || lidOn || keepCaff != nil || displayCaff != nil
    }

    /// 常驻 30s 心跳。与电量守卫分开两条 Timer，而不是塞进同一个闭包：
    /// 电量守卫在 `batteryFloor == 0` 时整个不创建（用户关掉电量保护就零开销），
    /// 而热保护没有开关、必须常驻 —— 共用一个 Timer 会让「关掉电量保护」顺带关掉热保护。
    func scheduleThermalGuard() {
        thermalTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.checkThermal()
        }
        RunLoop.main.add(t, forMode: .common)
        thermalTimer = t
    }

    private func checkThermal() {
        let hot = thermalStateNow()
        if hot == .serious || hot == .critical {
            // 没有断言在跑时，热不热都不该由我们插手
            guard drainingActive else { thermalWarned = false; return }
            if hot == .serious {
                guard !thermalWarned, !thermalHeld else { return }
                thermalWarned = true
                blog("bar: 设备温度偏高（serious），保持现状并提醒用户")
                notifyUser(L("设备温度偏高（系统已开始降频）：仍保持防睡眠；若升到 critical 将自动暂停"))
            } else {
                guard !thermalHeld else { return }
                thermalHeld = true
                notifyUser(L("设备过热：已暂停防睡眠与关屏以免持续升温；降温后自动恢复，方案设置未改动"))
                releaseForThermal(L("设备过热"))
            }
            return
        }
        // 降温（nominal / fair）：无条件解除封锁并把被挡住的形态装回来。
        // ⚠️ 这里**不能**加 `guard drainingActive` —— 刚被 critical 放完手的那一刻
        // 恰恰是所有断言都停、drainingActive 为 false 的状态，早退就等于永远不恢复。
        // 合盖守护不必在这里动手，patrolLidDaemon 的 15s 巡检会自己补上。
        thermalWarned = false
        guard thermalHeld else { return }
        thermalHeld = false
        blog("bar: 设备温度已回落，按方案恢复生效")
        syncKeepAwake()
        syncKeepDisplayOn()
        onStateChange?()
    }

    /// 过热 critical：放掉全部耗电形态，让机器能降频、能睡、能散热。
    /// **不动配置** —— 见本节顶部注释；这也是它与 releaseForBattery 的唯一实质差别。
    func releaseForThermal(_ reason: String) {
        blog("bar: \(reason) —— 过热保护触发，暂停全部防睡眠与常亮（配置保留，降温后自动恢复）")
        if blacked { restore() }
        stopNosleep(reason)
        // 「息屏后保持唤醒」的 -is 断言**必须显式停**：
        // 后面那句 syncKeepAwake() 停不掉它 —— startKeepAwakeAssertion() 开头就是
        // `guard keepCaff == nil else { return true }`，断言已经持有时会直接早退。
        // 漏了这一句，热保护看着触发了（日志、通知都在），机器却仍被 caffeinate -is
        // 挡着不能睡，等于什么都没做（实测踩到：critical 注入后 -is 进程依然存活）。
        stopKeepAwakeAssertion()
        stopKeepDisplayOn()
        // 合盖守护是独立进程，必须显式停掉才会真正放开 disablesleep；
        // persist: false 保证方案不被抹掉。
        // 条件用 rt.lidAwake 而非「守护在不在」，与 releaseForBattery 同一套归属语义：
        // 用户手动 `lidkeep nosleep on --system` 起的守护不归方案管，不该被热保护误杀。
        if rt.lidAwake { _ = setLidAwake(false, persist: false) }
        reloadState()
        syncKeepAwake()          // thermalBlocksStart() 会挡住重新装回
        syncKeepDisplayOn()
        onStateChange?()
    }

    func restore() {
        guard blacked else { return }
        blacked = false
        pinTimer?.invalidate(); pinTimer = nil
        timeoutTimer?.invalidate(); timeoutTimer = nil
        // 电量守卫**不**随恢复显示一起撤掉：它管的还有防睡眠与合盖守护，
        // 后两者的寿命长于一次黑屏。撤掉的话，用户「黑屏 → 手动恢复 → 合盖运行」时
        // 下限就没人看着了。守卫自己会判断该不该动作，闲置时零开销。
        // 联动开启的防睡眠随黑屏一起结束；用户手动开启的保持不动
        if nosleepAuto { stopNosleep(L("已恢复显示")) }
        // 防睡眠属于「黑屏期间」的临时断言，但「息屏后保持唤醒」是持久设置：
        // 屏幕回来了它依然要挡系统睡眠，所以这里必须把它的断言接回来
        syncKeepAwake()
        let target = cfg.restoreFixed ?? saved
        blog("bar: 恢复显示 \(target)")
        // 恢复失败不能就此罢休：屏幕会一直黑着。持续重试直到真的亮回来。
        if !restoreBrightness(target) {
            blog("bar: 错误：亮度恢复失败，转入持续重试")
            // 走闸门：这条会在每次恢复失败时触发，24 小时内提醒一次就够 ——
            // 它说的是「屏幕可能回不来了」这一件持续事实，不是每次都不同的新情况。
            notifyUser(L("亮度恢复失败，正在持续重试"), key: "restore-failed")
            restoreRetry?.invalidate()
            let rt = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] t in
                guard let self = self else { t.invalidate(); return }
                if restoreBrightness(target) {
                    blog("bar: 重试成功，亮度已恢复 \(target)")
                    t.invalidate(); self.restoreRetry = nil
                    // 修好了就开闸：下次再坏掉要能立刻提醒
                    notifyGateReset("restore-failed")
                }
            }
            RunLoop.main.add(rt, forMode: .common)
            restoreRetry = rt
        }
        caff?.terminate(); caff = nil
        try? fm.removeItem(atPath: stateFile)
        onStateChange?()
    }

    func toggle() { if blacked { restore() } else { _ = blackout() } }

    func scheduleTimeout() {
        timeoutTimer?.invalidate(); timeoutTimer = nil
        guard cfg.timeout > 0 else { return }
        let t = Timer.scheduledTimer(withTimeInterval: cfg.timeout, repeats: false) { [weak self] _ in
            blog("bar: 兜底超时，自动恢复")
            self?.restore()
        }
        RunLoop.main.add(t, forMode: .common)
        timeoutTimer = t
    }

    // MARK: 热键
    var hotkeyReady = false                  // Carbon 全局热键是否已注册成功
    var lastHotkeyStatus: OSStatus = noErr
    private var lastLoggedStatus: OSStatus = noErr

    func installHotkey() {
        carbonFire = { [weak self] in
            guard self?.selfTesting != true else { return }
            self?.toggle()
        }
        // 用户可以整个关掉热键：此时不注册，也不该报「注册失败」的警示
        guard cfg.hotkeyEnabled else {
            unregisterCarbonHotKey()
            hotkeyReady = false
            lastHotkeyStatus = noErr
            blog("bar: 全局热键已按设置停用")
            return
        }
        let st = registerCarbonHotKey(keyCode: cfg.keyCode, modFlags: cfg.modFlags)
        hotkeyReady = (st == noErr)
        lastHotkeyStatus = st
        if hotkeyReady {
            lastLoggedStatus = noErr
            blog("bar: 全局热键已注册 \(hotkeyText(cfg))（Carbon 链路，无需授权）")
        } else if st != lastLoggedStatus {
            lastLoggedStatus = st
            blog("bar: 全局热键注册失败 \(hotkeyText(cfg)) —— \(carbonStatusText(st))")
        }
    }

    func reloadHotkey() { installHotkey() }

    // MARK: 自检：验证真实按键能否送达本程序
    /// 先合成一次组合键自动验证（App 自身有事件循环，合成事件能走完真实链路），
    /// 通过则无需用户手动按键
    func selfTest(completion: @escaping (Bool) -> Void) {
        guard hotkeyReady else { completion(false); return }
        var got = false
        selfTesting = true                 // 自检期间只记录，不真的开关屏幕
        carbonProbe = { got = true }
        postSyntheticHotkey()
        let deadline = Date().addingTimeInterval(2.5)
        let t = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            if got || Date() > deadline {
                timer.invalidate()
                self.selfTesting = false
                carbonProbe = nil
                blog("bar: 热键自检 \(got ? "通过" : "未收到按键") \(hotkeyText(self.cfg))")
                completion(got)
            }
        }
        RunLoop.main.add(t, forMode: .common)
    }

    /// 合成一次配置中的组合键（自动化自检用）
    private func postSyntheticHotkey() {
        let src = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(cfg.keyCode), keyDown: true),
              let up   = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(cfg.keyCode), keyDown: false)
        else { return }
        var f = CGEventFlags()
        if cfg.modFlags & MOD_CMD   != 0 { f.insert(.maskCommand) }
        if cfg.modFlags & MOD_SHIFT != 0 { f.insert(.maskShift) }
        if cfg.modFlags & MOD_ALT   != 0 { f.insert(.maskAlternate) }
        if cfg.modFlags & MOD_CTRL  != 0 { f.insert(.maskControl) }
        down.flags = f
        up.flags = f
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    // MARK: 生命周期
    func start() {
        cleanConfigTempFiles()   // 清掉历次异常退出留下的孤儿 tmp
        takeoverServiceSlot()
        killSiblingInstances()   // 用 NSRunningApplication 枚举，不依赖 ps
        // 自愈：上次异常退出遗留的黑屏状态
        if let s = try? String(contentsOfFile: stateFile, encoding: .utf8),
           let v = Float(s.trimmingCharacters(in: .whitespacesAndNewlines)), v > 0.001 {
            blog("bar: 发现遗留黑屏状态，自愈恢复到 \(v)")
            restoreBrightness(v)
        }
        try? fm.removeItem(atPath: stateFile)
        try? String(ProcessInfo.processInfo.processIdentifier).write(toFile: serviceFile, atomically: true, encoding: .utf8)
        try? fm.removeItem(atPath: commandFile)
        installHotkey()

        // 先按当前电源来源把方案投影到生效值：上次退出时接着电源、这次开机用电池，
        // 三布尔还停在上一次的方案上，不投影就会「配置写着一套、机器按另一套跑」
        cfg = syncPlanToActive()
        rt = loadRuntime()          // syncPlanToActive 可能刚把合盖标志投影落盘
        lastPowerSourceWasBattery = onBatteryNow()

        // 合盖模式是持久标志：App 重启 / 电脑重启后自动恢复守护；
        // 助手缺失（如被手动卸载）则停用标志并明确告知，不留「以为开着其实没开」的状态
        if rt.lidAwake {
            if let info = nosleepInfoStatus(), lidDaemonPid() != nil, info.level != "system" {
                // 守护在跑却是进程级：进程级 caffeinate 挡不住合盖睡眠，
                // 「合盖后不睡眠」此时名存实亡。常见成因是守护启动时 helper
                // 调用失败（授权过期 / 竞态）。重启一次把它拉回系统级，
                // 否则用户会一直带着「以为开着其实没开」的错觉合盖。
                blog("bar: 合盖守护降级为进程级（挡不住合盖睡眠），重启以恢复系统级")
                // touchPlan: false：这是修进程状态，不是改设置。方案里用户的
                // 「合盖不睡」必须原样保留，否则一次竞态就把设置擦了。
                _ = setLidAwake(false, touchPlan: false)
                _ = setLidAwake(true)
            } else {
                // 缺助手 / 电量低都在这里被拦下并告知；方案保持不动，
                // 用户装好助手或插上电后由周期巡检自动补起，不必重新设置
                _ = ScreenController.shared.reconcileLidDaemon(want: true, why: "启动恢复")
            }
        } else if lidDaemonPid() != nil {
            // 当前方案不要求合盖运行，守护却还活着——可能是上一次在另一个电源来源下开的，
            // 也可能是用户手动 `lidkeep nosleep on --system` 起的。
            // 归属语义：以方案为准（对齐是既定行为），但**不能静默**撤销 ——
            // 手动敲的命令被 GUI 启动悄悄翻掉，用户只会认为「设置不管用」，
            // 而且他没有任何线索知道该去哪里改回来。
            blog("bar: 当前电源方案不要求合盖运行，停止遗留的合盖守护")
            _ = setLidAwake(false, touchPlan: false)
            reloadState()
            // 这里不弹通知：动作是**按用户自己的方案**做的，用户什么都没操作，
            // 结果也已经在菜单里（合盖那项显示为「睡眠」）。弹一条 40 字的解释
            // 只是把「打开软件就弹通知」这件事坐实 —— 属于最该去掉的那类打扰。
        }

        // 「保持屏幕常亮」同样是持久标志：重启后按配置恢复，否则用户会以为还开着
        syncKeepDisplayOn()
        // 「息屏后保持唤醒」同理。这条必须由 App 自己持有：黑屏联动只在关屏期间
        // 才拉起断言，不点关屏就没人挡系统睡眠，开关等于空转。
        syncKeepAwake()
        startPowerSourceWatcher()
        // 电量守卫必须在这里就位，不能只在「黑屏」和「开始防睡眠」时才装。
        // 合盖守护是独立进程，App 重启带不走它：启动时它可能已经在跑，
        // 那条路径上若没有守卫，「电池掉到下限」就永远不会被触发——
        // 机器在包里一路放电到关机，而用户以为下限在保护他（实测踩过）。
        // 守卫自身每 30s 检查 blacked/nosleepOn/lidOn，都没有时直接返回，常驻无成本。
        scheduleBatteryGuard()
        // 热守卫与电量守卫同理必须在启动时就位：合盖守护是独立进程，App 重启带不走它，
        // 启动时它可能已经在跑 —— 那条路径上没有守卫的话，机器在包里持续升温就没人管。
        // 与电量守卫不同，它没有开关、无条件常驻（闲置时每 30s 一次闭包调用，成本可忽略）。
        scheduleThermalGuard()

        // 指令走命令文件：SIGUSR1/USR2 必须显式忽略（默认行为是终止进程），
        // 真正的开关动作由下方 Timer 轮询 command 文件完成
        for sig in [SIGUSR1, SIGUSR2, SIGHUP] { signal(sig, SIG_IGN) }
        signal(SIGTERM) { _ in gotTerminate = true }
        signal(SIGINT)  { _ in gotTerminate = true }

        let ct = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            self?.pumpCommand()
        }
        RunLoop.main.add(ct, forMode: .common)
        cmdTimer = ct
        blog("bar: 服务已启动 pid=\(ProcessInfo.processInfo.processIdentifier)")
    }

    /// 电源来源监听：拔掉 / 插上电源时自动切到对应的那套方案。
    /// 与电量守卫共用同一套 Timer 约定（挂 .common 模式），避免菜单滚动时停摆。
    private func startPowerSourceWatcher() {
        // IOKit 电源来源事件回调：拔插电源毫秒级即时切换方案，不再等待 15 秒轮询
        if powerRunLoopSource == nil {
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            if let src = IOPSNotificationCreateRunLoopSource({ ptr in
                guard let ptr else { return }
                let ctl = Unmanaged<ScreenController>.fromOpaque(ptr).takeUnretainedValue()
                DispatchQueue.main.async {
                    cachedOnBattery = nil
                    if switchPlanIfPowerSourceChanged() { ctl.onStateChange?() }
                }
            }, ctx)?.takeRetainedValue() {
                CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
                powerRunLoopSource = src
            }
        }
        powerTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            guard let self else { return }
            if switchPlanIfPowerSourceChanged() { self.onStateChange?() }
            if consumePendingBrightness() { blog("bar: 已恢复上次合盖退出时保留的内屏亮度") }
            self.patrolLidDaemon()
        }
        RunLoop.main.add(t, forMode: .common)
        powerTimer = t
    }

    /// 周期巡检合盖守护。只补不关：
    /// 守护可能被外部杀掉、或在电量触底时被停掉、或上次拉起失败（无助手），
    /// 而方案依然写着「合盖不睡」——不补的话用户合盖就睡，还以为设置生效着。
    /// 关闭动作交给方案变更路径，避免把用户手动 `lidkeep nosleep on` 起的守护误杀。
    private func patrolLidDaemon() {
        let p = activePlan(cfg)
        guard p.lid == .nothing else {
            // 方案不再要求合盖运行：超时标记已无意义，清掉，
            // 免得用户下次把方案改回「合盖不睡」时被一个陈旧标记挡住。
            clearLidTimeoutFired()
            return
        }
        // 「本轮已因超时放开 → 开盖前不再拉起」的判据不在这里，而在
        // reconcileLidDaemon —— 那个唯一入口同时挡住插拔电源、App 启动恢复、
        // 外部改配置这些**自动**路径。只挡巡检的话，插一次电源就把时限重置了。
        // 上次失败的原因若已消失（插上电了 / 助手装好了），就地清掉退避、立刻重试。
        // 不这样的话用户插上电还要干等退避结束，观感就是「设置不管用」。
        //
        // 关键在于**判据必须对准那个原因本身**。旧写法是拿 helperInstalled() 现猜，
        // 而助手装了却调不通（授权失效）时原因被归成电量问题、电量条件在接电源时
        // 恒为「已恢复」—— 于是每 15 秒清一次退避、重拉一次、弹一条通知。
        // 本机实测 2 分钟 8 轮，用户侧的观感就是「这软件老在弹通知」。
        if lidRetryAfter != nil, let b = lidRetryBlocker {
            let cleared: Bool
            switch b {
            case .battery:     cleared = !batteryBlocksStart(cfg)
            case .thermal:     cleared = !thermalBlocksStart()
            case .noHelper:    cleared = helperInstalled()
            case .helperDead:  cleared = helperUsable()
            case .noCLI:       cleared = fm.isExecutableFile(atPath: cliPath)
            // 启动失败没有可查的外部条件，只能等退避到期。
            // 留这一支是为了让 switch 穷尽：将来加原因时编译器会逼着在这里想一次。
            case .startFailed: cleared = false
            }
            if cleared { lidRetryAfter = nil; lidRetryBlocker = nil }
        }
        if reconcileLidDaemon(want: true, why: "周期巡检") { onStateChange?() }
    }

    /// 指定 pid 名下的 caffeinate 子进程（强杀旧实例前记录，事后清理）。
    ///
    /// 进程内枚举（`allPids` + `procPpid`），不 spawn `pgrep -P`/`ps`：
    /// 受限环境（含本机 `make test`）拒绝执行 setuid 程序，`ps` 被拒时这里会静默返回空 ——
    /// 于是「旧实例遗留的 caffeinate」永远清理不掉，它带着 `-w <旧 pid>` 一直阻止系统睡眠。
    private func childCaffeinatePids(of parent: Int32) -> [Int32] {
        allPids().filter { procPpid($0) == parent && pidIsCaffeinate($0) }
    }

    /// 终止同 bundle 的其他实例 —— 比 takeoverServiceSlot 更彻底：
    /// 走 NSRunningApplication（进程内），不依赖 ps，也不依赖 service.pid 文件是否干净。
    ///
    /// 这里只杀**同 bundle 的菜单栏 App**。合盖守护是独立的 CLI 进程（bundle id 不同），
    /// 不在这批枚举里，也不会被误杀 —— 它要活过 App 的重启（rt.lidAwake 的设计前提）。
    /// 但它持有 disablesleep 期间，旧 App 被强杀就没人能复位那个开关。
    /// 所以强杀之后必须做一次状态收尾，见 reapOrphanedNosleepState()。
    private func killSiblingInstances() {
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: "com.lidkeep.bar")
            .filter { $0.processIdentifier != me }
        for app in others {
            let oldPid = app.processIdentifier
            blog("bar: 终止同 bundle 旧实例 pid=\(oldPid)")
            // 先记下旧实例的 caffeinate 子进程：SIGKILL 无法触发其清理逻辑
            let kids = childCaffeinatePids(of: oldPid)
            // 记下旧实例是否在持有系统级开关：被 SIGKILL 的进程不会跑 stopNosleep
            let heldSystemSwitch = systemSleepDisabled() == true
            app.terminate()
            _ = waitForPidExit(oldPid, timeoutMs: 500)
            if app.isTerminated == false {
                blog("bar: 旧实例未响应，强制终止 pid=\(oldPid)")
                app.forceTerminate()
            }
            for k in kids where kill(k, 0) == 0 {
                blog("bar: 清理旧实例遗留的 caffeinate pid=\(k)")
                kill(k, SIGTERM)
            }
            if heldSystemSwitch { reapOrphanedNosleepState() }
        }
    }

    /// 旧实例被强杀（没机会跑清理）后的状态收尾。
    ///
    /// 只在「本进程确实不持有 disablesleep」时才复位 —— 若合盖守护正在系统级运行，
    /// 复位它等于把用户「合盖不睡」的配置当场作废，那比留着不变糟糕得多。
    /// 这时宁可留下 disablesleep=1（用户可 `lidkeep nosleep off` 手动复位），
    /// 也不要让 App 重启顺手关掉他正在用的功能。
    private func reapOrphanedNosleepState() {
        guard systemSleepDisabled() == true else { return }
        guard lidDaemonPid() == nil else {
            // 守护在跑：开关是它的，不能动。顺手把 state 文件对齐到守护的实况，
            // 否则 doctor 会因为 state 与 pmset 不一致而报一个查不出来的故障。
            blog("bar: 系统级开关由合盖守护持有，保留现状")
            return
        }
        if let r = helperExec("off"), r == "off" {
            blog("bar: 旧实例遗留的 disablesleep 已复位")
        } else {
            blog("bar: 警告：旧实例遗留的 disablesleep 复位失败，请手动执行 lidkeep nosleep off")
        }
        try? fm.removeItem(atPath: nosleepStateFilePath)
    }

    private func takeoverServiceSlot() {
        guard let s = try? String(contentsOfFile: serviceFile, encoding: .utf8),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid != ProcessInfo.processInfo.processIdentifier, kill(pid, 0) == 0 else { return }
        // 归属只能看可执行文件本身（proc_pidpath），不能看命令行——理由见 Sources/Shared/Ownership.swift。
        // 这里是在**给 pid 发信号**，判错就是误杀：pid 被系统复用后，任何「命令行里恰好提到过
        // LidKeep 路径」的进程（跑调试脚本的 shell、终端里的 grep）都会被当成本程序旧实例干掉。
        guard pidIsOurExecutable(pid) else {
            blog("bar: service.pid 记录的 pid=\(pid) 已不属于 lidkeep（pid 被复用或为无关进程），不接管")
            return
        }
        // 旧实例可能是 CLI daemon，也可能是上一个 LidKeep 实例——都应接管（单实例语义）
        let name = ((procExecutablePath(pid) ?? "") as NSString).lastPathComponent
        let which = (name == "LidKeep") ? L("上一个 LidKeep 实例") : "lidkeep daemon"
        blog("bar: 接管 service.pid，终止旧 \(which) pid=\(pid)")
        kill(pid, SIGTERM)
        if !waitForPidExit(pid, timeoutMs: 800) {
            kill(pid, SIGKILL)
            _ = waitForPidExit(pid, timeoutMs: 200)   // 顽固时升级
        }
    }

    /// config.json 被改动（包括用 CLI 修改）时自动重载，无需重启
    ///
    /// 判据是 mtime 变化，且严格大于上次记录的基准。**必须是严格大于**：
    /// 若改成「不等于」，同一秒内两次写入会被反复当成外部改动（见 markConfigOurs）。
    private func reloadConfigIfChanged() {
        guard let a = try? fm.attributesOfItem(atPath: configFile),
              let m = a[.modificationDate] as? Date else { return }
        if let old = configMtime, m > old {
            var newCfg = loadConfig()
            // 读不出来时**放弃这一轮重载**，而不是把内存里的真实配置换成兜底值。
            //
            // 兜底值是「出厂默认」，不是用户的意图。拿它走完下面的对齐流程，会把
            // 「方案要求合盖不睡」判成「不需要」，于是 reconcileLidDaemon 停掉守护、
            // syncKeepAwake 关掉防睡眠 —— 用户看到的是「合盖之后不再降耗」，恰恰是
            // 这个功能存在的理由被抹掉，而日志里只留一句「配置已自动重载」。
            // 实测：2026-10-13 01:15 本机验证时复现，守护被停、`disablesleep` 被复位。
            //
            // 只跳过这一轮：configMtime 不推进，15 秒后文件若已修好就会正常重载；
            // 期间内存里保留的是上一次成功读到的真实配置，机器照旧按它跑。
            if configOnDiskUnreadable { return }
            // hotkeyEnabled 也算「需要重装热键」——installHotkey() 正是用它决定注不注册。
            // 只比 keyCode/modFlags 的话，`lidkeep config --hotkey off` 改完盘、App 也重载了
            // 配置，却不会去注销那个已注册的热键：用户以为关掉了，热键仍然生效，
            // 菜单栏也不会给出任何异常提示（hotkeyReady 仍为 true）。
            let keyChanged = newCfg.keyCode != cfg.keyCode || newCfg.modFlags != cfg.modFlags
                || newCfg.hotkeyEnabled != cfg.hotkeyEnabled
            // 合盖时限是守护的**启动参数**，改完不重启守护就不生效。面板那条路径
            // 自己会重启，而这里是**唯一**会静默漏掉它的入口：`lidkeep config
            // --lid-timeout N`、手改 config.json 都落在这条路径上，日志里却只有一次
            // 「配置已自动重载」，用户看到的是「设了时限却从不生效」。
            let lidTimeoutChanged = newCfg.lidTimeout != cfg.lidTimeout
            // 外部（CLI / 手动编辑）可能改动了方案。三布尔是方案的投影，
            // 由常驻进程按自己的电源判断重新推导——否则两端判断不一致时
            // 就会留下「配置写着一套、机器按另一套跑」的分叉状态。
            let p = activePlan(newCfg)
            let before = (newCfg.autoNosleep, newCfg.keepDisplayOn, rt.lidAwake)
            let lidAfter = projected(&newCfg, from: p)
            let wasOurs = rt.lidAwake      // 取值须在状态被覆盖之前，见 reconcileLidDaemon 注释
            if before != (newCfg.autoNosleep, newCfg.keepDisplayOn, lidAfter) {
                blog("bar: 电源方案被外部改动，按当前电源来源重新对齐生效值")
                if before.2 != lidAfter { updateRuntime { $0.lidAwake = lidAfter } }
                if before.0 != newCfg.autoNosleep || before.1 != newCfg.keepDisplayOn {
                    writeConfig(newCfg)
                }
            }
            cfg = newCfg
            rt = loadRuntime()
            if keyChanged { installHotkey() }
            syncKeepDisplayOn()
            syncKeepAwake()
            reconcileLidDaemon(want: p.lid == .nothing, why: "外部改动配置", wasOurs: wasOurs)
            // 必须放在 reconcile 之后：它见守护在跑会直接返回，不会为了一个新参数重启它。
            // 也只在「方案仍要求合盖不睡」时才重启 —— `want` 为假时上面已经把守护停掉了，
            // 没有过时值需要换掉。`lidDaemonPid()` 一并判在这里，是为了不让日志出现
            // 「重启守护」而其实一个守护都没有的假线索。
            if lidTimeoutChanged, p.lid == .nothing, lidDaemonPid() != nil {
                blog("bar: 合盖时限被外部改动，重启守护使其生效")
                restartLidDaemonForTimeoutChange()
            }
            if !cfg.autoNosleep && nosleepOn && nosleepAuto { stopNosleep(L("切换运行方案")) }
            if blacked { scheduleTimeout(); scheduleBatteryGuard() }
            blog("bar: 配置已自动重载 \(hotkeyText(cfg))")
            // 设置面板若正开着，它的编辑副本必须跟着换新：留着旧值的话，
            // 用户下一次在面板里改动任何一项，提交时会把刚重载进来的外部改动整片盖回去。
            onConfigReloaded?()
            // 本轮里自己可能写过盘（投影落盘、守护开关都会写 config）。
            // writeConfig 已在每次落盘后打了戳，这里再取一次是兜底：
            // 万一有哪条路径绕过了封装直接调 saveConfig，这里还能兜住一轮。
            markConfigOurs()
        } else {
            configMtime = m
        }
    }

    /// `runtime.json` 被改动时刷新内存里那份状态。
    ///
    /// 为什么必须单独盯：`reloadConfigIfChanged` 只看 `config.json` 的 mtime，而
    /// 「合盖模式标志被改」现在**只**写 runtime.json（`nosleep off --no-touch-plan`
    /// 按设计不碰用户的方案）。漏掉这条，用户在终端里关掉合盖模式后菜单会一直写着
    /// 「开」—— 而 CLI 的 `status` 已经改口说「关」，两端各说一套。
    ///
    /// 与 config 那条不同，这里**不需要**「自己刚写的」判据：状态改动没有级联副作用
    /// （不会重装热键、不会重启守护），重读一次只是把同样的值再读一遍。
    /// 日志只在值真的变了时记一行，App 自己写的那些轮次因此完全静默。
    private func reloadRuntimeIfChanged() {
        guard let a = try? fm.attributesOfItem(atPath: runtimeFile),
              let m = a[.modificationDate] as? Date else { return }
        if let old = runtimeMtime, m <= old { return }
        let firstLook = (runtimeMtime == nil)   // 启动后第一次观察：只记基准，不当成外部改动
        runtimeMtime = m
        let before = rt.lidAwake
        rt = loadRuntime()
        guard !firstLook, before != rt.lidAwake else { return }
        blog("bar: 合盖模式标志被外部改为\(rt.lidAwake ? "开" : "关")")
        onStateChange?()
    }

    private func pumpCommand() {
        if gotTerminate { shutdown(); return }
        reloadConfigIfChanged()
        reloadRuntimeIfChanged()
        guard let s = try? String(contentsOfFile: commandFile, encoding: .utf8) else { return }
        try? fm.removeItem(atPath: commandFile)
        switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "black":   blog("bar: 收到指令 off"); blackout()
        case "on", "restore":  blog("bar: 收到指令 on"); restore()
        case "toggle":         blog("bar: 收到指令 toggle"); toggle()
        default: break
        }
    }

    func shutdown() {
        // 亮度必须**在进程还活着的时候**恢复完。restore() 失败时会建一个 2s 间隔的重试定时器，
        // 但 exit(0) 之后定时器再也不会跑 —— 屏幕就永久黑着，而用户刚收到的那条通知
        // 明写着「正在持续重试」。这是全项目唯一一条确定的永久黑屏路径。
        //
        // 所以这里不走 restore()：先取回待恢复的目标值，同步重试若干次，
        // 仍不成功就把目标值写回 stateFile —— 下次 start() 的自愈路径会接着恢复。
        let target = cfg.restoreFixed ?? saved
        if blacked {
            blacked = false
            restoreRetry?.invalidate(); restoreRetry = nil
            if !restoreBrightness(target) {
                // 同步再试一轮，给 DisplayServices 一点时间（退出瞬间最容易失败）。
                var recovered = false
                for i in 0..<3 {
                    usleep(200_000)
                    if restoreBrightness(target) { recovered = true; break }
                    _ = i
                }
                if recovered {
                    blog("bar: 退出前亮度恢复成功 \(target)")
                    try? fm.removeItem(atPath: stateFile)
                } else {
                    // 写回 stateFile：它本来的语义就是「当前黑屏中，原亮度是多少」，
                    // start() 里的自愈分支读它。留着它 = 下次启动自动恢复，
                    // 而删掉它 = 用户面对一块永远不亮的屏。
                    //
                    // 这一写也必须校验，不能 `try?` 了事 notify「下次会自动恢复」：
                    // 写不进去的时候磁盘上什么都没有，下次启动什么也不会发生，
                    // 而用户手里只有一条「下次会自动恢复」的通知 —— 那是在骗他，
                    // 而且是在唯一一条会永久黑屏的路径上骗他。
                    // 磁盘满时日志也写不进去，所以**通知**是最后也是唯一能送达的说明。
                    do {
                        try String(target).write(toFile: stateFile, atomically: true, encoding: .utf8)
                        blog("bar: 错误：退出前亮度恢复仍失败，已写入 stateFile 供下次启动自愈")
                        notifyUser(L("退出前亮度恢复失败，下次启动会自动恢复"))
                    } catch {
                        blog("bar: 错误：退出前亮度恢复失败，且自愈记录也写不进去（磁盘可能已满）")
                        notifyUser(L("退出前亮度恢复失败，记录也没写进去，请手动把亮度调回 "
                                     + String(format: "%.0f%%", target * 100)
                                     + L("（否则屏幕会一直黑着）")))
                    }
                }
            } else {
                blog("bar: 退出前亮度恢复成功 \(target)")
                try? fm.removeItem(atPath: stateFile)
            }
        }
        // 系统级开关是持久的：退出前必须复位，否则退出后系统再也不会睡眠
        stopNosleep(L("程序退出"))
        stopKeepAwakeAssertion()
        // 上面停了 -is，这里同样要停 -d。两条断言都带 `-w <pid>`，进程一走 caffeinate
        // 自己也会退，所以这不是泄不泄漏的问题 —— 是**收尾要对称**：只停其中一条，
        // 下次有人照着这里加第三种断言时就会漏掉第三种，而漏掉的那条不会有任何报错。
        stopKeepDisplayOn()
        try? fm.removeItem(atPath: serviceFile)
        blog("bar: 退出")
        exit(0)
    }
}

// MARK: - 设置面板

// MARK: - 布局辅助

/// 滚动容器默认把内容贴在底部（坐标系未翻转），内容比可视区矮时会留一大片空白。
/// 用翻转坐标系的容器把内容钉在顶部。
final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// 半透明圆角卡片。**不用 NSBox**：
///
/// NSBox 的高度靠它的 contentView 反推，而 contentView 用的是 autoresizing 那一套。
/// 卡片里只要有一个「构建时是空字符串、事后才填文字」的换行标签（状态条的主句、
/// 热键状态、电量动作说明都是），首轮布局就算成 0 高，之后 `invalidateIntrinsicContentSize`
/// 也推不动盒子 —— 表现是文字只露出上半截，被卡片边缘切掉。实测截图里就是这样。
///
/// 换成一个普通 NSView + 普通约束之后，高度就是「内容 + 内边距」，与任何子视图的
/// 固有高度同步，不再有第二条计算路径。
/// 风格 B 陶瓷/曜石自适应毛玻璃卡片：浅色为温润陶瓷雾白，深色为细腻曜石半透，配 0.5pt 微光内描边。
final class CardView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        applyColors()
    }
    required init?(coder: NSCoder) { fatalError("未使用 nib") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
    private func applyColors() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.backgroundColor = (dark
            ? NSColor.white.withAlphaComponent(0.075)
            : NSColor(calibratedRed: 0.99, green: 0.985, blue: 0.975, alpha: 0.78)).cgColor
        layer?.borderColor = (dark
            ? NSColor.white.withAlphaComponent(0.13)
            : NSColor.black.withAlphaComponent(0.075)).cgColor
    }
}

// MARK: - 电池保护：触底时做什么


/// 电量是否低到「不该再启动」新的耗电动作（防睡眠 / 关屏 / 合盖运行）。
/// 「只提醒」模式下不拦截——那正是用户选择自己负责的含义。
func batteryBlocksStart(_ c: Config) -> Bool {
    guard c.batteryFloor > 0 else { return false }
    // 只有「恢复屏幕并撤销防睡眠」才该拦。另两档都明确表示不要放手：`restoreOnly`
    // 是「恢复屏幕，防睡眠继续」，`notifyOnly` 是「只提醒，不自动干预」——
    // 原先只豁免后者，于是 `restoreOnly` 下启动门拦、守护的心跳却不停，
    // 「同一个设置结果取决于守护是不是已经在跑」。判据统一在 `batteryReleasesAntiSleep`。
    guard batteryReleasesAntiSleep(c) else { return false }
    let b = batteryStatus()
    return b.onBattery && b.discharging && b.percent <= c.batteryFloor
}

// MARK: - 过热保护

/// 热状态仿真钩子（仅测试用）。内容同 `LK_SIMULATE_THERMAL`：`nominal|fair|serious|critical`。
///
/// 为什么必须是**文件**而不是只认环境变量：热守卫是 30s 心跳，测试要在 App 已经跑起来
/// 之后把状态从 nominal 改成 critical，而环境变量在进程启动那一刻就定死了，改不了。
/// （与 `_sim-battery` 需要文件形式是同一个理由。）
///
/// 为什么非要有这个口子：热状态没法像电量那样真的构造出来，而本项目对守卫的硬纪律是
/// 「任何判据都要能被构造出失败」—— 没有仿真钩子，热守卫的测试就只能是永远为绿的空断言，
/// 那比没有测试更糟（详见 2026-09-16 的假绿灯自查记录）。
let simThermalFile = base + "/_sim-thermal"

func thermalStateNow() -> ProcessInfo.ThermalState {
    let raw = (try? String(contentsOfFile: simThermalFile, encoding: .utf8))
        ?? ProcessInfo.processInfo.environment["LK_SIMULATE_THERMAL"]
    switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "critical": return .critical
    case "serious":  return .serious
    case "fair":     return .fair
    case "nominal":  return .nominal
    default:         return ProcessInfo.processInfo.thermalState
    }
}

/// 过热时是否该拒绝开启新的耗电动作（防睡眠 / 关屏 / 合盖运行 / 屏幕常亮）。
///
/// 与 `batteryBlocksStart` 同形，但读的是**实时**状态而不是配置 —— 这一点决定了
/// 热保护的恢复方式：降温后这个函数自己就变回 false，被挡住的形态由周期巡检自动装回来，
/// 不需要（也不应该）去改任何配置。
///
/// 阈值取 critical 而不是 serious：serious 在高负载下很常见，一热就拦会频繁打断
/// 用户本想跑完的长任务；critical 才意味着系统已重度降频、再撑是硬损伤。
func thermalBlocksStart() -> Bool {
    thermalStateNow() == .critical
}

// MARK: - 热键录入控件
/// 点一下进入录制，直接按组合键即可写入。
/// 相比「修饰键勾选框 + 按键下拉框」，它能录入键盘上的任意键，而不只是预设表里的一小部分。
final class HotkeyRecorder: NSButton {
    var onCapture: ((UInt64, Int64) -> Void)?
    var onClear: (() -> Void)?
    /// 外部写入的展示文本
    var displayText: String = "" { didSet { if !recording { refreshTitle() } } }
    private(set) var recording = false { didSet { refreshTitle() } }
    /// 录制期间临时摘下的菜单快捷键，结束时要装回去
    private var savedEquivalents: [(NSMenuItem, String)] = []

    /// 纯修饰键的虚拟键码，只按这些键时不算录入完成
    private static let pureModifiers: Set<Int64> = [54, 55, 56, 58, 59, 60, 61, 62, 63]

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        startRecording()
    }

    func startRecording() {
        guard !recording else { return }
        suspendMenuEquivalents()
        recording = true
        window?.makeFirstResponder(self)
    }

    /// 结束录制并恢复菜单快捷键。窗口关闭、焦点丢失都要走到这里，
    /// 否则菜单的 ⌘, / ⌘Q 会永久失效。
    func stopRecording() {
        guard recording else { return }
        recording = false
        restoreMenuEquivalents()
    }

    override func resignFirstResponder() -> Bool {
        stopRecording()
        return true
    }
    override func cancelOperation(_ sender: Any?) { stopRecording() }

    override func keyDown(with event: NSEvent) {
        guard recording else { super.keyDown(with: event); return }
        let code = Int64(event.keyCode)
        if code == 53 { stopRecording(); return }                  // Esc 取消
        if code == 51 { stopRecording(); onClear?(); return }      // ⌫ 清除
        if HotkeyRecorder.pureModifiers.contains(code) { return }  // 只按了修饰键，继续等

        var f: UInt64 = 0
        let m = event.modifierFlags.intersection([.control, .option, .command, .shift])
        if m.contains(.control) { f |= MOD_CTRL }
        if m.contains(.option)  { f |= MOD_ALT }
        if m.contains(.command) { f |= MOD_CMD }
        if m.contains(.shift)   { f |= MOD_SHIFT }
        // 系统级全局热键必须带至少一个修饰键，否则 RegisterEventHotKey 直接失败
        guard f != 0 else { NSSound.beep(); return }
        stopRecording()
        onCapture?(f, code)
    }

    private func refreshTitle() {
        title = recording ? L("按下组合键…（Esc 取消）") : displayText
    }

    /// 菜单快捷键（⌘, 打开设置、⌘Q 退出）由 NSApp 在 keyDown 之前截走，
    /// 录制 ⌘, 这类组合时会永远收不到。录制期间先把它们摘掉。
    private func suspendMenuEquivalents() {
        savedEquivalents.removeAll()
        func walk(_ menu: NSMenu) {
            for it in menu.items {
                if !it.keyEquivalent.isEmpty {
                    savedEquivalents.append((it, it.keyEquivalent))
                    it.keyEquivalent = ""
                }
                if let sm = it.submenu { walk(sm) }
            }
        }
        if let mm = NSApp.mainMenu { walk(mm) }
    }
    private func restoreMenuEquivalents() {
        for (it, eq) in savedEquivalents { it.keyEquivalent = eq }
        savedEquivalents.removeAll()
    }
}

// MARK: - 设置面板
final class SettingsPanel: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    private var window: NSWindow!
    private let ctl = ScreenController.shared
    private var cfg = loadConfig()          // 面板内的编辑副本，保存时才写回生效

    // 热键
    private var hkEnableBtn: NSSwitch!
    private var hkRecorder: HotkeyRecorder!
    private var hkStatusLabel: NSTextField!
    private var timeoutPop: NSPopUpButton!
    // 电池
    private var battSlider: NSSlider!
    private var battValueLabel: NSTextField!
    private var battActionBtns: [NSButton] = []
    // 方案：接通电源 / 使用电池
    private var acKeepBtn: NSSwitch!
    private var acDispBtn: NSSwitch!
    private var acLidPop: NSPopUpButton!
    private var battKeepBtn: NSSwitch!
    private var battDispBtn: NSSwitch!
    private var battLidPop: NSPopUpButton!
    private var lidBlackoutBtn: NSSwitch!
    private var lidOnCommandField: NSTextField!
    private var lidOffCommandField: NSTextField!
    private var lidTimeoutPop: NSPopUpButton!
    private var helperLabel: NSTextField!
    private var helperBtn: NSButton!
    private var restorePop: NSPopUpButton!
    private var restoreSlider: NSSlider!
    private var restoreValueLabel: NSTextField!
    // 其他
    private var loginBtn: NSSwitch!
    private var autoUpdateBtn: NSSwitch!
    // 顶部电源胶囊
    private var powerPillIcon: NSImageView!
    private var powerPillLabel: NSTextField!

    private let timeoutChoices: [(String, Double)] = [
        (L("不启用（一直保持黑屏）"), 0),
        (L("30 分钟"), 1800), (L("1 小时"), 3600), (L("2 小时"), 7200),
        (L("4 小时"), 14400), (L("8 小时"), 28800), (L("12 小时"), 43200)
    ]

    /// 合盖保持唤醒的时限。与 timeoutChoices 分开而不是复用：那个是「黑屏兜底不启用」，
    /// 这个是「合盖后不限时长」，第一项文案差一个词、含义差很多，混用会让用户误读。
    private let lidTimeoutChoices: [(String, Double)] = [
        (L("不限"), 0),
        (L("30 分钟"), 1800), (L("1 小时"), 3600), (L("2 小时"), 7200),
        (L("4 小时"), 14400), (L("8 小时"), 28800), (L("12 小时"), 43200)
    ]

    func show() {
        if window == nil { window = build() }
        syncFromConfig()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 窗口关闭时若还在录制，菜单快捷键必须装回去
    func windowWillClose(_ notification: Notification) {
        hkRecorder?.stopRecording()
    }

    /// 多行输入框里的回车默认是**换行**。命令是一行 shell，换行会把命令从中间截断，
    /// 而界面上看起来一切正常 —— 所以这里把回车接管成「提交并结束编辑」。
    /// 真正要换行（往命令里写多行脚本）时用 ⌥↵。
    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            control.window?.makeFirstResponder(nil)   // 结束编辑 → sendsActionOnEndEditing 提交
            return true
        }
        return false
    }

    /// 供外部（配置被 CLI 改动）调用。窗口还没建或已关掉时直接返回：
    /// `syncFromConfig` 里有若干隐式解包控件（helperLabel / helperBtn 等），
    /// 界面尚未构建时调用会直接崩。
    func refreshIfVisible() {
        guard window != nil, window.isVisible else { return }
        syncFromConfig()
    }

    // MARK: 窗口骨架：分段控件 + 可滚动页
    //
    // 原来是 NSTabView(.topTabsBezelBorder)：那是 10.9 时代的页签边框，与窗口里
    // 圆角卡片的视觉语言不一致，且 4 个页签里「其他」只是杂物间（两个开关 +
    // 一段说教 + 关于）。改成顶部分段控件 + 3 页之后，窗口里只剩三层：
    // 分段 → 分组标题 → 卡片，扫视路径是一条竖线。
    //
    // 收敛的另一半是文字：每个选项后面原来都跟一段 11pt 灰字解释，一屏里七八段
    // 同重量的小字，读者最后一段也读不进去。现在「为什么」进 toolTip（悬停仍可读），
    // 卡片里每组最多留一行提示，且只留「不读就会做错」的那一句。
    private var segmented: NSSegmentedControl!
    private var pageContainer: NSView!
    private var pages: [NSView] = []
    // 状态条：圆点 + 主句 + 异常句
    private var statusDot: NSView!
    private var statusTitleLabel: NSTextField!
    private var statusDetailLabel: NSTextField!
    private var battActionDetailLabel: NSTextField!
    /// 卡片内可用宽度：窗口 600 − 页边距 18×2 − 卡片内边距 16×2 = 532。
    /// 取满而不是留余量：留了 30 余量，输入框与说明文字就在卡片里右缘缺一截，
    /// 看起来像没排完版。长英文靠换行（wrappingLabel）消化，不靠缩窄。
    private let contentWidth: CGFloat = 532
    /// formRow 左侧标签宽度。统一成一个数，控件才成一条竖线。
    private let labelWidth: CGFloat = 78

    private func build() -> NSWindow {
        // 高度按**实测**内容定，不靠估：`--uitest` 的布局转储里，方案页文档视图
        // 666pt，可视区 = 高度 − 34（分段控件）− 24（控件本身）− 12（间距）。
        // 744 给出 674 的可视区，刚好装下，滚动条连滑块都不出现。
        // 上一版 840 是因为间距按 22/12/14 排的，内容 758；那一版的窗口底部
        // 空出 100pt，正是「浪费空间」的来源。
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 744),
                         styleMask: [.titled, .closable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = L("LidKeep 设置")
        w.delegate = self
        w.isReleasedWhenClosed = false
        w.center()
        // 不开放缩放：卡片、输入框、说明文字的宽度都是按 600 算死的常量
        // （contentWidth = 532），拉宽窗口只会让它们停在原处、右边空出一片。
        // 要「看得更多」就加高，内容本来就在滚动视图里。
        // 没有标题栏可拖，就只能靠空白处拖窗口；控件仍然优先拿到点击事件。
        w.isMovableByWindowBackground = true
        // 内容一直铺到标题栏：玻璃是一整块，红绿灯浮在上面。
        // 不这么做的话，标题栏会是一条不透明的灰带，把窗口切成「上半截」和「下半截」，
        // 那正是上一版看起来像旧式工具窗口的原因。
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden

        // 毛玻璃：窗口自己不画底，交给 NSVisualEffectView 在**窗口后面**取景。
        // isOpaque=false + backgroundColor=.clear 是前提——留着实色底，模糊会被整块盖住，
        // 看起来只是「一块更灰的板子」，而不是玻璃。
        w.isOpaque = false
        w.backgroundColor = .clear
        let fx = NSVisualEffectView()
        fx.material = .underWindowBackground
        fx.blendingMode = .behindWindow
        fx.state = .active

        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        fx.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: fx.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
            root.topAnchor.constraint(equalTo: fx.topAnchor),
            root.bottomAnchor.constraint(equalTo: fx.bottomAnchor)
        ])

        // 顶部品牌栏：风格 B 应用图标 + LidKeep 标题 + 版本胶囊 + 右侧分段导航
        let iconView = NSImageView()
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 30),
            iconView.heightAnchor.constraint(equalToConstant: 30)
        ])
        let brandTitle = NSTextField(labelWithString: "LidKeep")
        brandTitle.font = .systemFont(ofSize: 16, weight: .semibold)
        brandTitle.textColor = .labelColor
        let verPill = NSTextField(labelWithString: "v\(LK_VERSION)")
        verPill.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        verPill.textColor = .secondaryLabelColor
        let brandRow = row([iconView, brandTitle, verPill], spacing: 8)

        segmented = NSSegmentedControl(labels: [L("方案"), L("电池"), L("通用")],
                                       trackingMode: .selectOne,
                                       target: self, action: #selector(onSegmentChanged(_:)))
        segmented.segmentStyle = .automatic
        segmented.selectedSegment = 0
        segmented.translatesAutoresizingMaskIntoConstraints = false

        pageContainer = NSView()
        pageContainer.translatesAutoresizingMaskIntoConstraints = false

        pages = [buildPlanPage(), buildBatteryPage(), buildGeneralPage()]
        for p in pages {
            p.translatesAutoresizingMaskIntoConstraints = false
            pageContainer.addSubview(p)
            NSLayoutConstraint.activate([
                p.leadingAnchor.constraint(equalTo: pageContainer.leadingAnchor),
                p.trailingAnchor.constraint(equalTo: pageContainer.trailingAnchor),
                p.topAnchor.constraint(equalTo: pageContainer.topAnchor),
                p.bottomAnchor.constraint(equalTo: pageContainer.bottomAnchor)
            ])
        }

        root.addSubview(brandRow)
        root.addSubview(segmented)
        root.addSubview(pageContainer)
        NSLayoutConstraint.activate([
            brandRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            brandRow.topAnchor.constraint(equalTo: root.topAnchor, constant: 32),
            segmented.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            segmented.centerYAnchor.constraint(equalTo: brandRow.centerYAnchor),
            pageContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            pageContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            pageContainer.topAnchor.constraint(equalTo: brandRow.bottomAnchor, constant: 14),
            pageContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        w.contentView = fx
        // 宽度钉死 600：滚动条改成覆盖式之后，可视宽度会跟着滚动条样式浮动
        // （传统滚动条占 17pt、覆盖式不占），而卡片与输入框的宽度是按 600 算的常量。
        // 不钉的话，同一份代码在不同「显示滚动条」系统设置下会差 17pt，
        // 表现成「右边空一小条」或「文字溢出卡片」。
        w.setContentSize(NSSize(width: 600, height: 744))
        // 先把文案灌进去再让窗口显示：首轮布局若发生在「标签还是空字符串」时，
        // 换行标签算不出高度，卡片会按 0 高排一次版（截图里那条被切掉一半的状态条
        // 就是这么来的）。同步一次的代价是几毫秒，换来的是首帧就是对的。
        syncFromConfig()
        showPage(0)
        return w
    }

    @objc private func onSegmentChanged(_ sender: NSSegmentedControl) {
        showPage(sender.selectedSegment)
    }

    private func showPage(_ i: Int) {
        guard i >= 0, i < pages.count else { return }
        for (j, p) in pages.enumerated() { p.isHidden = (j != i) }
        segmented.selectedSegment = i
    }

    // MARK: 方案
    private func buildPlanPage() -> NSView {
        let stack = column()
        stack.addArrangedSubview(statusCard())

        stack.addArrangedSubview(group(L("接通电源时"), symbol: "bolt.fill", planRows(
            keep: &acKeepBtn, disp: &acDispBtn, lid: &acLidPop, ac: true)))
        stack.addArrangedSubview(group(L("使用电池时"), symbol: "battery.75", planRows(
            keep: &battKeepBtn, disp: &battDispBtn, lid: &battLidPop, ac: false)))

        let (lidBlackoutRow, lidSw) = toggleRow(L("合盖后关掉内屏"), #selector(onLidBlackoutToggled(_:)),
            tip: L("合盖后把内屏亮度降到 0，开盖自动恢复；由合盖守护执行"))
        lidBlackoutBtn = lidSw
        lidTimeoutPop = popup(lidTimeoutChoices, #selector(onLidTimeoutChanged(_:)))
        lidTimeoutPop.toolTip = L("到点后不再保持唤醒，Mac 按自己的设置睡眠")
        lidOnCommandField = commandField(#selector(onLidOnCommandChanged(_:)))
        lidOnCommandField.toolTip = L("合盖时以你的用户权限经 /bin/sh -c 执行，30 秒上限；留空则不执行")
        lidOffCommandField = commandField(#selector(onLidOffCommandChanged(_:)))
        lidOffCommandField.toolTip = L("开盖时执行；合盖周期结束时只触发一次，不会重复")
        helperBtn = NSButton(title: L("安装提权助手…"), target: self, action: #selector(onInstallHelper(_:)))
        helperBtn.controlSize = .small
        helperLabel = wrapLabel("")

        stack.addArrangedSubview(group(L("合盖运行"), symbol: "laptopcomputer.slash", stackOf([
            lidBlackoutRow,
            hairline(),
            formRow(L("合盖时长上限"), lidTimeoutPop),
            labeledField(L("合盖执行"), lidOnCommandField),
            labeledField(L("开盖执行"), lidOffCommandField),
            hint(L("合盖后屏幕会黑掉，但画面仍在渲染——远程桌面照样能用，开盖自动恢复。需先在某套方案里把「合盖时」设为「保持唤醒」；建议接电源使用。")),
            row([helperBtn]),
            helperLabel
        ])))

        return scrollable(stack)
    }

    private func statusCard() -> NSView {
        statusDot = NSView()
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4.5
        statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 9),
            statusDot.heightAnchor.constraint(equalToConstant: 9)
        ])

        statusTitleLabel = NSTextField(wrappingLabelWithString: "")
        statusTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        statusTitleLabel.textColor = .labelColor
        statusTitleLabel.preferredMaxLayoutWidth = contentWidth - 135
        statusTitleLabel.widthAnchor.constraint(equalToConstant: contentWidth - 135).isActive = true

        powerPillIcon = NSImageView()
        powerPillIcon.contentTintColor = .secondaryLabelColor
        powerPillIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            powerPillIcon.widthAnchor.constraint(equalToConstant: 13),
            powerPillIcon.heightAnchor.constraint(equalToConstant: 13)
        ])
        powerPillLabel = NSTextField(labelWithString: "")
        powerPillLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        powerPillLabel.textColor = .secondaryLabelColor
        let pill = row([powerPillIcon, powerPillLabel], spacing: 4)

        statusDetailLabel = hint("", width: contentWidth - 19)
        statusDetailLabel.textColor = .systemOrange
        statusDetailLabel.isHidden = true

        let head = NSStackView(views: [statusDot, statusTitleLabel, pill])
        head.orientation = .horizontal
        head.alignment = .centerY
        head.spacing = 10
        head.translatesAutoresizingMaskIntoConstraints = false
        let detailRow = indentBy(statusDetailLabel, 19)

        let content = NSStackView(views: [head, detailRow])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 4
        content.translatesAutoresizingMaskIntoConstraints = false
        return card(content)
    }

    // MARK: 电池
    private func buildBatteryPage() -> NSView {
        let stack = column()

        battSlider = NSSlider(value: 20, minValue: 0, maxValue: 100, target: self,
                              action: #selector(onBatterySliderChanged(_:)))
        battSlider.widthAnchor.constraint(equalToConstant: 320).isActive = true
        battSlider.toolTip = L("接电源时不干预；拖到 0 不限制")
        battValueLabel = NSTextField(labelWithString: "20%")
        battValueLabel.widthAnchor.constraint(equalToConstant: 52).isActive = true
        battValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        battValueLabel.alignment = .right

        stack.addArrangedSubview(group(L("电量保护"), symbol: "battery.25", stackOf([
            formRow(L("阈值"), row([battSlider, battValueLabel])),
            hint(L("用电池放电时，降到这个数值就触发下面的动作；拖到 0 不限制。接电源时不干预。"))
        ])))

        // 三个动作只显示**当前选中**那一个的说明：三条说明并排时，读者要自己
        // 挑出「我选的那条」再读，等于把选择成本又加了一遍。
        // 缩进 20（indent 的宽度），文字宽度相应少 20
        battActionDetailLabel = hint("", width: contentWidth - 20)
        var views: [NSView] = []
        for a in BatteryAction.allCases {
            let b = NSButton(radioButtonWithTitle: a.title, target: self,
                             action: #selector(onBatteryActionSelected(_:)))
            b.tag = a.rawValue
            b.font = .systemFont(ofSize: 13)
            b.toolTip = a.detail
            battActionBtns.append(b)
            views.append(b)
        }
        views.append(indent(battActionDetailLabel))
        stack.addArrangedSubview(group(L("达到阈值后"), symbol: "bolt.shield", stackOf(views)))

        return scrollable(stack)
    }

    // MARK: 通用
    private func buildGeneralPage() -> NSView {
        let stack = column()

        let (hkEnableRow, hkSw) = toggleRow(L("启用全局热键"), #selector(onHotkeyEnabledToggled(_:)))
        hkEnableBtn = hkSw
        hkRecorder = HotkeyRecorder(frame: NSRect(x: 0, y: 0, width: 320, height: 28))
        hkRecorder.bezelStyle = .rounded
        hkRecorder.setButtonType(.momentaryPushIn)
        hkRecorder.font = .systemFont(ofSize: 13)
        hkRecorder.toolTip = L("按下新组合键即可；⌫ 清除，Esc 取消。必须含 ⌘ / ⌃ / ⌥ / ⇧ 至少一个。")
        hkRecorder.onCapture = { [weak self] mods, code in
            guard let self else { return }
            self.cfg.modFlags = mods
            self.cfg.keyCode = code
            self.commit()
        }
        hkRecorder.onClear = { [weak self] in
            guard let self else { return }
            self.cfg.modFlags = MOD_CTRL | MOD_ALT | MOD_CMD
            self.cfg.keyCode = 11
            self.commit()
        }
        hkStatusLabel = wrapLabel("")

        let dfltBtn = NSButton(title: L("恢复默认"), target: self, action: #selector(onHotkeyReset(_:)))
        let checkBtn = NSButton(title: L("运行自检"), target: self, action: #selector(onCheck(_:)))
        for b in [dfltBtn, checkBtn] { b.controlSize = .small }

        stack.addArrangedSubview(group(L("快捷键"), symbol: "command", stackOf([
            hkEnableRow,
            hairline(),
            formRow(L("快捷键"), hkRecorder),
            hkStatusLabel,
            row([dfltBtn, checkBtn])
        ])))

        // 黑屏兜底与恢复亮度是同一件事的两半（什么时候恢复、恢复到多亮），
        // 原来分在「热键」「通用」两页，用户要在两处之间来回确认。
        timeoutPop = popup(timeoutChoices, #selector(onTimeoutChanged(_:)))
        timeoutPop.toolTip = L("设为「不启用」则一直保持黑屏，直到手动恢复或退出。")
        restorePop = NSPopUpButton(frame: .zero, pullsDown: false)
        restorePop.addItems(withTitles: [L("恢复到关屏前的亮度"), L("固定为")])
        restorePop.target = self; restorePop.action = #selector(onRestoreModeChanged(_:))
        restoreSlider = NSSlider(value: 50, minValue: 5, maxValue: 100, target: self,
                                 action: #selector(onSliderChanged(_:)))
        restoreSlider.widthAnchor.constraint(equalToConstant: 280).isActive = true
        restoreValueLabel = NSTextField(labelWithString: "50%")
        restoreValueLabel.widthAnchor.constraint(equalToConstant: 48).isActive = true
        restoreValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)

        stack.addArrangedSubview(group(L("自动恢复兜底"), symbol: "clock.arrow.circlepath", stackOf([
            formRow(L("黑屏后"), timeoutPop),
            formRow(L("恢复亮度"), restorePop),
            indentBy(row([restoreSlider, restoreValueLabel]), labelWidth + 12),
            hint(L("设为「不启用」则一直保持黑屏，直到手动恢复或退出。"))
        ])))

        let (loginRow, loginSw) = toggleRow(L("登录时自动启动（菜单栏常驻）"), #selector(onLoginToggled(_:)))
        loginBtn = loginSw
        let (updateRow, updSw) = toggleRow(L("自动检查更新"), #selector(onAutoUpdateToggled(_:)))
        autoUpdateBtn = updSw
        stack.addArrangedSubview(group(L("启动"), symbol: "power", stackOf([
            loginRow,
            hairline(),
            updateRow,
            hint(L("每 24 小时查一次版本号；发现新版只在菜单栏打标，不弹窗、不上传任何本机信息。"))
        ])))

        let ver = NSTextField(labelWithString: "LidKeep v\(LK_VERSION)  (\(LK_COMMIT))")
        ver.font = .systemFont(ofSize: 11)
        ver.textColor = .tertiaryLabelColor
        let ghBtn = NSButton(title: L("在 GitHub 上查看"), target: self, action: #selector(onOpenGitHub(_:)))
        ghBtn.controlSize = .small
        stack.addArrangedSubview(group(L("关于"), symbol: "info.circle", stackOf([
            row([ver, ghBtn]),
            hint(L("关屏只是把背光调到 0，画面仍在渲染：远程桌面因此可用，也让能碰到键鼠的人能盲操作。")
                 + L("离开前请锁屏（⌃⌘Q）。"))
        ])))

        return scrollable(stack)
    }

    // MARK: 构建辅助
    private func column() -> NSStackView {
        let s = NSStackView()
        s.orientation = .vertical
        s.alignment = .leading
        // 分组之间 16：卡片靠距离分组而不是靠线。22 在 840 高的窗口里松得浪费，
        // 16 仍然明显大于卡片内部的 9，层级不会被拉平。
        s.spacing = 16
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }
    private func stackOf(_ views: [NSView]) -> NSStackView {
        let s = NSStackView()
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 9
        s.translatesAutoresizingMaskIntoConstraints = false
        for v in views { s.addArrangedSubview(v) }
        return s
    }
    private func row(_ views: [NSView], spacing: CGFloat = 10) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.alignment = .centerY
        s.spacing = spacing
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }
    private func sfIcon(_ name: String, size: CGFloat = 13, color: NSColor = .secondaryLabelColor) -> NSImageView {
        let iv = NSImageView()
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
        iv.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        iv.contentTintColor = color
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }
    private func toggleRow(_ title: String, _ action: Selector, tag: Int = 0, tip: String? = nil) -> (NSView, NSSwitch) {
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 13)
        lbl.textColor = .labelColor
        let sw = NSSwitch()
        sw.controlSize = .small
        sw.target = self
        sw.action = action
        sw.tag = tag
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let r = NSStackView(views: [lbl, spacer, sw])
        r.orientation = .horizontal
        r.alignment = .centerY
        r.spacing = 8
        r.translatesAutoresizingMaskIntoConstraints = false
        r.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        if let tip { lbl.toolTip = tip; sw.toolTip = tip; r.toolTip = tip }
        return (r, sw)
    }
    private func hairline() -> NSView {
        let v = NSBox()
        v.boxType = .separator
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        return v
    }
    private func popup(_ items: [(String, Double)], _ action: Selector) -> NSPopUpButton {
        let p = NSPopUpButton(frame: .zero, pullsDown: false)
        p.addItems(withTitles: items.map { $0.0 })
        p.target = self
        p.action = action
        return p
    }
    private func group(_ title: String, symbol: String? = nil, _ content: NSStackView) -> NSView {
        let header = NSTextField(labelWithString: title)
        header.font = .systemFont(ofSize: 13, weight: .semibold)
        header.textColor = .labelColor
        let headView: NSView
        if let symbol {
            let tint = symbol == "bolt.fill"
                ? NSColor(calibratedRed: 0.91, green: 0.29, blue: 0.15, alpha: 1.0)
                : NSColor.secondaryLabelColor
            headView = row([sfIcon(symbol, size: 12.5, color: tint), header], spacing: 6)
        } else {
            headView = header
        }
        let box = card(content)
        let s = NSStackView(views: [headView, box])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 6
        s.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
        return s
    }
    /// 圆角卡片。内容与卡片之间只有一层约束（内边距 14 / 13），没有 NSBox 的
    /// contentView 间接层——那一层正是「空标签把卡片高度算成 0」的来源，见 CardView。
    private func card(_ content: NSStackView) -> NSView {
        let box = CardView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: 11),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -11)
        ])
        return box
    }
    /// 可滚动容器。内容比可视区高时出现滚动条，比可视区矮时钉在顶部（靠 FlippedView）。
    private func scrollable(_ stack: NSStackView) -> NSScrollView {
        let sv = NSScrollView()
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = false
        // 覆盖式滚动条 + 自动隐藏。这台机器没有触控板，`NSScroller.preferredScrollerStyle`
        // 因此是 .legacy：传统滚动条会在右缘占 17pt 并画一条贯穿上下的深色槽。
        // 内容一旦比可视区高一点点，槽里的滑块就有整屏那么长 —— 用户看到的就是
        // 「右边有一个黑色的竖条」。覆盖式只在滚动时浮出一小段，不画槽。
        sv.scrollerStyle = .overlay
        sv.autohidesScrollers = true
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.autoresizingMask = [.width, .height]
        let holder = FlippedView()
        holder.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(stack)
        sv.documentView = holder
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            stack.topAnchor.constraint(equalTo: holder.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -12),
            // 文档视图宽度跟随可视区：分组盒才能撑满整列
            holder.widthAnchor.constraint(equalTo: sv.contentView.widthAnchor)
        ])
        // 所有分组等宽——扫视时左缘成一条线，而不是各自缩成一团
        for v in stack.arrangedSubviews {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return sv
    }
    /// 说明文字：11pt 三级灰。比正文轻一档，读得到但不会跟控件抢注意力。
    ///
    /// `width` 默认是整行宽，**被缩进的说明必须传 `contentWidth - 缩进量`**：
    /// 缩进是靠左边塞一个定宽占位实现的，标签本身若仍按整行算，两者相加就比
    /// 父栈宽 15/20pt，文字会溢出卡片右缘 —— 而 Auto Layout 不会报错
    /// （父栈是 .leading 对齐，只钉左缘，不钉右缘）。
    private func wrapLabel(_ text: String, width: CGFloat? = nil) -> NSTextField {
        let w = width ?? contentWidth
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        // 宽度必须显式钉死：只给 preferredMaxLayoutWidth 时，卡片里的高度
        // 按这个宽度算、实际宽度却由容器决定，两者不一致就会把最后一行裁掉。
        l.preferredMaxLayoutWidth = w
        l.widthAnchor.constraint(equalToConstant: w).isActive = true
        return l
    }
    private func hint(_ text: String, width: CGFloat? = nil) -> NSTextField {
        let l = wrapLabel(text, width: width)
        l.textColor = .tertiaryLabelColor
        return l
    }
    /// 把说明文字缩进到与选项标题对齐（选项文字本身是从圆圈之后开始的）
    private func indent(_ view: NSView) -> NSStackView { indentBy(view, 20) }
    private func indentBy(_ view: NSView, _ width: CGFloat) -> NSStackView {
        let s = NSStackView(); s.orientation = .horizontal; s.spacing = 0
        s.translatesAutoresizingMaskIntoConstraints = false
        let pad = NSView()
        pad.widthAnchor.constraint(equalToConstant: width).isActive = true
        s.addArrangedSubview(pad); s.addArrangedSubview(view)
        return s
    }
    /// 左标签 + 右控件。标签定宽右对齐，控件左对齐——扫视时控件成一条线。
    private func formRow(_ label: String, _ view: NSView) -> NSStackView {
        let s = NSStackView(); s.orientation = .horizontal; s.spacing = 12
        s.alignment = .firstBaseline
        s.translatesAutoresizingMaskIntoConstraints = false
        let l = NSTextField(labelWithString: label)
        l.font = .systemFont(ofSize: 12)
        l.textColor = .secondaryLabelColor
        l.widthAnchor.constraint(equalToConstant: labelWidth).isActive = true
        l.alignment = .right
        s.addArrangedSubview(l)
        s.addArrangedSubview(view)
        return s
    }
    /// 一套电源方案的三行 UI。三项互不排斥，可任意组合：
    /// 前两项一个管系统睡眠、一个管显示器睡眠，合盖行为独立于两者。
    /// 三项的解释进 toolTip：三行控件配三行小字时，读者会先读小字再看控件。
    private func planRows(keep: inout NSSwitch!, disp: inout NSSwitch!,
                          lid: inout NSPopUpButton!, ac: Bool) -> NSStackView {
        let tag = ac ? 0 : 1
        let (keepRow, keepSw) = toggleRow(L("息屏后保持唤醒"), #selector(onPlanToggled(_:)), tag: tag,
            tip: L("屏幕照常熄灭，但系统不睡 —— 息屏期间远程桌面仍能连上"))
        keep = keepSw
        let (dispRow, dispSw) = toggleRow(L("保持屏幕常亮"), #selector(onPlanToggled(_:)), tag: tag,
            tip: L("显示器不熄、系统也不睡；屏幕一直亮着，较耗电"))
        disp = dispSw
        lid = NSPopUpButton(frame: .zero, pullsDown: false)
        lid.addItems(withTitles: LidAction.allCases.map { $0.title })
        lid.target = self; lid.action = #selector(onPlanLidChanged(_:))
        lid.tag = tag
        lid.toolTip = ac
            ? L("接着电源时合盖常开，选「保持唤醒」即可。")
            : L("用电池时建议保持「睡眠」，免得合上就在包里一直耗电。")
        return stackOf([keepRow, hairline(), dispRow, hairline(), formRow(L("合盖时"), lid)])
    }

    /// 命令输入框。用等宽字体：命令里常见路径与参数，比例字体下容易看错字符。
    ///
    /// **两行、撑满整行**：一条真实的合盖命令 300 字符上下，单行框里只看得见四十来个，
    /// 用户改完想核对一遍得左右挪着找 —— 那不是「显示不全」，是没法用。
    /// 关掉单行模式让它自动换行，高度固定两行，再长就在框内滚动。
    ///
    /// 落盘时机是回车 / 失焦：每次击键都 commit() 会写盘并重建面板，输入框会在
    /// 打字过程中反复失去焦点。多行框里回车默认是换行，所以由 delegate 接管成提交
    /// （见 control(_:textView:doCommandBy:)）。
    private func commandField(_ action: Selector) -> NSTextField {
        let f = NSTextField(string: "")
        f.placeholderString = L("留空 = 不执行")
        f.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        f.target = self
        f.action = action
        f.delegate = self
        // 点走（失焦）也算改完。不显式打开时，只有回车会提交，点走等于白改 —— 静默丢改动。
        // 这个开关在 cell 上（NSTextFieldCell），不在 NSTextField 本身。
        (f.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = true
        f.usesSingleLineMode = false
        f.cell?.wraps = true
        f.cell?.isScrollable = false
        f.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        f.heightAnchor.constraint(equalToConstant: 38).isActive = true
        return f
    }

    /// 长文本输入：标签在上、输入框在下并撑满整行。
    /// 横向排标签会再削掉 90pt 可用宽度，而这里正是宽度最紧张的一处。
    private func labeledField(_ label: String, _ field: NSTextField) -> NSStackView {
        let cap = NSTextField(labelWithString: label)
        cap.font = .systemFont(ofSize: 11)
        cap.textColor = .secondaryLabelColor
        let s = NSStackView(views: [cap, field])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 4
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }

    // MARK: 同步
    func syncFromConfig() {
        cfg = ctl.cfg
        hkEnableBtn?.state = cfg.hotkeyEnabled ? .on : .off
        hkRecorder?.displayText = hotkeyText(cfg)
        hkRecorder?.isEnabled = cfg.hotkeyEnabled
        timeoutPop?.selectItem(at: timeoutChoices.firstIndex { $0.1 == cfg.timeout }
                              ?? timeoutChoices.firstIndex { $0.1 == 43200 }!)
        // 正在编辑的输入框不回写：syncFromConfig 会在 commit() 之后、以及外部改了
        // config.json 时被调用，而此时光标可能还在框里。直接赋 stringValue 会把用户
        // 打了一半的命令换成盘上的旧值，且**毫无提示** —— 与 slider 拖动期间不回写
        // 是同一个道理（见 isDraggingSlider）。落盘时机本就是回车 / 失焦，所以跳过
        // 这一格不会漏掉任何改动：失焦那次 action 会把它写进去，然后才走到这里。
        if lidOnCommandField?.currentEditor() == nil { lidOnCommandField?.stringValue = cfg.lidOnCommand }
        if lidOffCommandField?.currentEditor() == nil { lidOffCommandField?.stringValue = cfg.lidOffCommand }
        lidTimeoutPop?.selectItem(at: lidTimeoutChoices.firstIndex { $0.1 == cfg.lidTimeout }
                                  ?? lidTimeoutChoices.firstIndex { $0.1 == 0 }!)

        let floor = cfg.batteryFloor
        battSlider?.intValue = Int32(floor)
        battValueLabel?.stringValue = floor == 0 ? L("不限制") : "\(floor)%"
        let action = BatteryAction(rawValue: cfg.batteryAction) ?? .restoreOnly
        for b in battActionBtns { b.state = (b.tag == action.rawValue) ? .on : .off }
        // 只显示选中项的说明：三条并排时读者要先挑出自己那条再读，等于把选择成本加了一遍
        battActionDetailLabel?.stringValue = action.detail
        battActionDetailLabel?.invalidateIntrinsicContentSize()

        let fixed = cfg.restoreFixed
        restorePop?.selectItem(at: fixed == nil ? 0 : 1)
        restoreSlider?.isEnabled = fixed != nil
        restoreSlider?.doubleValue = Double((fixed ?? 0.5) * 100)
        restoreValueLabel?.stringValue = "\(Int(restoreSlider?.doubleValue ?? 50))%"
        loginBtn?.state = isLoginItemEnabled() ? .on : .off
        autoUpdateBtn?.state = cfg.autoCheckUpdate ? .on : .off
        syncNosleep()
        // 电源方案：两套各自回显。「当前生效」标出此刻按哪一套在跑，
        // 避免用户改了「使用电池」却在接电状态下看不到任何变化、以为没生效。
        acKeepBtn?.state = cfg.planAC.keepAwake ? .on : .off
        acDispBtn?.state = cfg.planAC.displayOn ? .on : .off
        acLidPop?.selectItem(at: LidAction.allCases.firstIndex(of: cfg.planAC.lid) ?? 0)
        battKeepBtn?.state = cfg.planBattery.keepAwake ? .on : .off
        battDispBtn?.state = cfg.planBattery.displayOn ? .on : .off
        battLidPop?.selectItem(at: LidAction.allCases.firstIndex(of: cfg.planBattery.lid) ?? 0)
        let onBat = onBatteryNow()
        let curPlan = onBat ? cfg.planBattery : cfg.planAC
        statusTitleLabel?.stringValue = L("当前：") + powerSourceTitle(battery: onBat)
            + L(" —— ") + curPlan.summary
        // 与菜单同一口径：只列**未生效**的那几项，每项后面跟上原因。
        // 旧写法是三个「未生效」并列，一个原因都不给：用户看完仍然不知道是自己没装
        // 提权助手、还是电量被拦下、还是正在重试 —— 标注了却仍然要猜，等于没标。
        // 只列异常项；正常时这一行整个隐藏，状态条只剩一行主句。
        var inactive: [String] = []
        if curPlan.lid == .nothing && !ctl.lidOn {
            inactive.append(L("合盖不睡")
                            + inactiveMarker(ctl.lidRetryBlocker?.shortReason ?? L("正在重试")))
        }
        if curPlan.keepAwake && !ctl.systemSleepBlocked {
            inactive.append(L("息屏后保持唤醒") + inactiveMarker(ctl.assertionBlockReason()))
        }
        if curPlan.displayOn && !ctl.keepDisplayOnActive {
            inactive.append(L("屏幕常亮") + inactiveMarker(ctl.assertionBlockReason()))
        }
        statusDetailLabel?.stringValue = inactive.joined(separator: L("；"))
        statusDetailLabel?.isHidden = inactive.isEmpty
        // 文案在 1 行与 2 行之间变化（英文长句会折行），必须让 label 重算固有高度，
        // 否则折行后仍按一行的高度排版，最后一行被裁掉
        statusTitleLabel?.invalidateIntrinsicContentSize()
        statusDetailLabel?.invalidateIntrinsicContentSize()
        // 圆点颜色是这一屏唯一的「整体判断」：绿=全部生效，橙=有项目没生效。
        // 用颜色而不是再加一行「全部生效」——后者在 99% 的时间里都是噪声。
        let braun = NSColor(calibratedRed: 0.91, green: 0.29, blue: 0.15, alpha: 1.0)
        statusDot?.layer?.backgroundColor = (!inactive.isEmpty ? NSColor.systemOrange
                                             : (ctl.blacked ? braun : NSColor.systemGreen)).cgColor
        let bs = batteryStatus()
        let sym = onBat ? "battery.75" : "bolt.fill"
        powerPillIcon?.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
        powerPillIcon?.contentTintColor = onBat ? .secondaryLabelColor : braun
        powerPillLabel?.stringValue = bs.percent >= 0 ? "\(bs.percent)%" : (onBat ? L("电池") : L("电源"))
        lidBlackoutBtn?.state = cfg.lidBlackout ? .on : .off
        // 熄屏由合盖守护执行，守护没开时这一项无从生效——禁用，避免「勾了却没反应」
        lidBlackoutBtn?.isEnabled = ctl.lidOn
        refreshPerm()
    }

    /// 提权助手状态。助手是「系统级防睡眠 / 合盖运行」的前提，必须让用户看得见当前能力边界。
    private func syncNosleep() {
        if helperInstalled() {
            helperBtn.title = L("卸载提权助手")
            // 过旧的助手缺少「多持有者记账」：关屏联动与手动防睡眠会互相踩掉对方的设置
            helperLabel.stringValue = helperOutdated()
                ? L("提权助手：版本过旧，请卸载后重装（关屏联动与手动防睡眠会互相干扰）。")
                : L("提权助手：已安装（可覆盖电池与合盖；仅授权一个脚本的四个固定参数）")
        } else {
            helperBtn.title = L("安装提权助手…")
            helperLabel.stringValue = L("提权助手：未安装（防睡眠仅接电源时有效，电池与合盖仍会睡眠；安装需输入登录密码）")
        }
        helperLabel.needsLayout = true
    }

    /// 复选项改动：tag 0 = 接通电源，1 = 使用电池
    @objc private func onPlanToggled(_ sender: NSSwitch) {
        let on = sender.state == .on
        if sender.tag == 0 {
            if sender === acKeepBtn { cfg.planAC.keepAwake = on } else { cfg.planAC.displayOn = on }
        } else {
            if sender === battKeepBtn { cfg.planBattery.keepAwake = on } else { cfg.planBattery.displayOn = on }
        }
        commitPlansFromUI()
    }

    /// 「合盖时」弹窗：睡眠 / 保持唤醒
    @objc private func onPlanLidChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        let a: LidAction = (idx >= 0 && idx < LidAction.allCases.count) ? LidAction.allCases[idx] : .sleep
        if sender.tag == 0 { cfg.planAC.lid = a } else { cfg.planBattery.lid = a }
        commitPlansFromUI()
    }

    /// 面板改动统一走这里：与菜单共用 commitPlans，避免两边逻辑漂移
    private func commitPlansFromUI() {
        _ = commitPlans((ac: cfg.planAC, battery: cfg.planBattery))
        cfg = ctl.cfg
        syncFromConfig()
    }

    /// 「合盖时熄灭内屏」。守护在启动时读一次该开关决定要不要熄屏，
    /// 所以改动后必须重启守护；关掉时重启也会顺带把亮度复位，
    /// 否则刚刚熄灭的屏幕会一直黑着。
    @objc private func onLidBlackoutToggled(_ sender: Any?) {
        cfg.lidBlackout = (lidBlackoutBtn.state == .on)
        ctl.cfg = cfg
        commit()
        guard ctl.lidOn else { return }
        _ = ctl.setLidAwake(false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            if self.ctl.setLidAwake(true) == nil {
                self.cfg = self.ctl.cfg
                self.syncFromConfig()
            } else {
                self.lidBlackoutBtn.state = self.cfg.lidBlackout ? .on : .off
            }
            self.lidBlackoutBtn.isEnabled = self.ctl.lidOn
        }
    }

    /// 调用 CLI 完成提权安装：密码框由系统弹出，App 不接触凭据
    @objc private func onInstallHelper(_ sender: Any?) {
        guard let cli = findCLIBinary() else {
            let a = NSAlert(); a.messageText = L("未找到命令行工具")
            a.informativeText = L("请先在终端安装 lidkeep，或手动执行：\nlidkeep nosleep install-helper")
            a.runModal(); return
        }
        let uninstall = helperInstalled()
        helperBtn.isEnabled = false
        runCLIAsync(cli: cli, args: ["nosleep", uninstall ? "uninstall-helper" : "install-helper"]) { [weak self] out in
            self?.helperBtn.isEnabled = true
            self?.syncNosleep()
            let a = NSAlert()
            a.messageText = uninstall ? L("卸载提权助手") : L("安装提权助手")
            a.informativeText = out.isEmpty ? L("已完成（无输出）") : out
            a.runModal()
        }
    }
    private func refreshPerm() {
        let c = ctl.cfg
        guard hkEnableBtn.state == .on else {
            hkStatusLabel.stringValue = L("已按设置停用全局热键，仅能从菜单栏点击操作。")
            return
        }
        hkStatusLabel.stringValue = ctl.hotkeyReady
            ? ("\(hotkeyText(c))" + L("：✅ 已注册为系统全局热键"))
            : ("\(hotkeyText(c))" + L("：⚠️ ") + "\(carbonStatusText(ctl.lastHotkeyStatus))" + L("。请换一个组合（建议 ⇧⌘B 或 ⌃⌥⌘B）。"))
    }

    // MARK: 事件
    @objc private func onHotkeyEnabledToggled(_ sender: Any?) {
        cfg.hotkeyEnabled = (hkEnableBtn.state == .on)
        commit()
    }
    @objc private func onHotkeyReset(_ sender: Any?) {
        cfg.modFlags = MOD_CTRL | MOD_ALT | MOD_CMD
        cfg.keyCode = 11
        commit()
    }
    @objc private func onTimeoutChanged(_ sender: Any?) {
        cfg.timeout = timeoutChoices[timeoutPop.indexOfSelectedItem].1
        commit()
    }

    /// 合盖 / 开盖命令。守护在每次合盖、开盖时重新读配置，所以改完即时生效，无需重启。
    @objc private func onLidOnCommandChanged(_ sender: Any?) {
        cfg.lidOnCommand = lidOnCommandField.stringValue
        commit()
    }
    @objc private func onLidOffCommandChanged(_ sender: Any?) {
        cfg.lidOffCommand = lidOffCommandField.stringValue
        commit()
    }

    /// 合盖时限由守护在**启动时**经命令行参数接收，所以改完必须重启守护才生效。
    /// 不重启的话用户改了时限却看不到任何变化，而界面又显示新值 —— 最坏的那种不一致。
    /// 重启逻辑与「外部改配置」那条路径共用（见 restartLidDaemonForTimeoutChange）。
    @objc private func onLidTimeoutChanged(_ sender: Any?) {
        cfg.lidTimeout = lidTimeoutChoices[lidTimeoutPop.indexOfSelectedItem].1
        ctl.cfg = cfg
        commit()
        guard ctl.lidOn else { return }
        ctl.restartLidDaemonForTimeoutChange { [weak self] ok in
            guard let self, !ok else { return }
            self.lidTimeoutPop.selectItem(at: self.lidTimeoutChoices.firstIndex {
                $0.1 == self.ctl.cfg.lidTimeout } ?? 0)
        }
    }
    /// 滑块此刻是否正被拖动。
    ///
    /// NSSlider 默认 `isContinuous = true`：拖一次会触发几十次 action，而 `commit()` 要
    /// 写盘 + 注销并重新注册全局热键 + 重建整个面板 —— 全量执行会让拖动明显卡顿，
    /// 且热键在拖动期间被反复注销/注册，中间存在短暂的失效窗口。
    /// 所以拖动中只更新数值回显，松手那一次才落盘。
    ///
    /// 不用 `isContinuous = false` 代替：那样拖动过程中数值回显就不再更新了，
    /// 用户拖到哪一格完全看不见。
    private var isDraggingSlider: Bool {
        guard let e = NSApp.currentEvent else { return false }   // 非鼠标触发（如键盘）→ 直接提交
        return e.type == .leftMouseDown || e.type == .leftMouseDragged
    }

    @objc private func onBatterySliderChanged(_ sender: Any?) {
        cfg.batteryFloor = Int(battSlider.intValue)
        battValueLabel.stringValue = cfg.batteryFloor == 0 ? L("不限制") : "\(cfg.batteryFloor)%"
        guard !isDraggingSlider else { return }
        commit()
    }
    @objc private func onBatteryActionSelected(_ sender: NSButton) {
        cfg.batteryAction = sender.tag
        commit()
    }
    @objc private func onRestoreModeChanged(_ sender: Any?) {
        if restorePop.indexOfSelectedItem == 0 { cfg.restoreFixed = nil }
        else { cfg.restoreFixed = Float(restoreSlider.doubleValue / 100) }
        restoreSlider.isEnabled = cfg.restoreFixed != nil
        commit()
    }
    @objc private func onSliderChanged(_ sender: Any?) {
        restoreValueLabel.stringValue = "\(Int(restoreSlider.doubleValue))%"
        if restorePop.indexOfSelectedItem == 1 { cfg.restoreFixed = Float(restoreSlider.doubleValue / 100) }
        guard !isDraggingSlider else { return }
        commit()
    }
    @objc private func onAutoUpdateToggled(_ sender: Any?) {
        cfg.autoCheckUpdate = (autoUpdateBtn.state == .on)
        commit()
        // 立刻检查一次：让「打开开关」这个动作有即时反馈，而不是等下一个 24h 周期
        AppDelegate.shared?.checkUpdateSilently()
    }
    @objc private func onOpenGitHub(_ sender: Any?) {
        if let u = URL(string: "https://github.com/Hoodas101/lidkeep") {
            NSWorkspace.shared.open(u)
        }
    }
    /// 面板落盘。
    ///
    /// 面板可能开着几十分钟，而 config.json 是与 CLI 共享的：这期间 CLI 完全可能改过方案
    /// 或电量设置。若把面板内存里那份整份回写，那些改动会被静默抹掉。所以先重读磁盘，
    /// 再把**面板自己负责的字段**覆盖上去——面板没管的字段一律以磁盘为准。
    ///
    /// 「面板负责的字段」= 下面逐行列出的这些。刻意**不含** planAC / planBattery / lang：
    /// - 电源方案由 `commitPlansFromUI()`（走 commitPlans）单独负责，从不到这里；
    ///   在这里覆盖的话，反而会把面板内存里的旧方案写回去、盖掉 CLI 刚改的值；
    /// - lang 只由 CLI 与 `LIDKEEP_LANG` 决定，面板没有语言选择器。
    private func commit() {
        var c = loadConfig()
        c.keyCode = cfg.keyCode
        c.modFlags = cfg.modFlags
        c.hotkeyEnabled = cfg.hotkeyEnabled
        c.timeout = cfg.timeout
        c.restoreFixed = cfg.restoreFixed
        c.batteryFloor = cfg.batteryFloor
        c.batteryAction = cfg.batteryAction
        c.lidBlackout = cfg.lidBlackout
        c.lidOnCommand = cfg.lidOnCommand
        c.lidOffCommand = cfg.lidOffCommand
        c.lidTimeout = cfg.lidTimeout
        c.autoCheckUpdate = cfg.autoCheckUpdate
        ScreenController.shared.writeConfig(c)
        cfg = c
        ctl.cfg = c
        ctl.reloadHotkey()
        if ctl.blacked { ctl.scheduleTimeout() }
        ctl.scheduleBatteryGuard()
        syncFromConfig()
        AppDelegate.shared?.refreshUI()
    }

    @objc private func onCheck(_ sender: Any?) {
        AppDelegate.shared?.checkHotkey(sender)
        refreshPerm()
    }
    @objc private func onLoginToggled(_ sender: Any?) {
        setLoginItem(loginBtn.state == .on)
        loginBtn.state = isLoginItemEnabled() ? .on : .off
    }

    // MARK: 开机自启
    private var appPath: String {
        Bundle.main.bundlePath.hasSuffix(".app") ? Bundle.main.bundlePath
            : "/Applications/LidKeep.app"
    }

    private func setLoginItem(_ on: Bool) {
        guard !on || fm.fileExists(atPath: appPath + "/Contents/MacOS/LidKeep") else { return }
        let r = applyLoginAgent(enabled: on, kickstart: on)
        if on && r != 0 {
            let a = NSAlert(); a.alertStyle = .warning
            a.messageText = L("已写入配置，但未能注册到 launchd")
            a.informativeText = L("请在「终端」中执行：\n\nlaunchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/") + barLabel + L(".plist\n\n或在系统设置的「登录项」里手动添加 ") + appPath
            a.addButton(withTitle: L("好")); a.runModal()
        }
        blog("bar: 登录自启 -> \(on)")
    }
}

// sh() / runCapture() 见 Sources/Shared/SystemState.swift

// MARK: - 菜单栏
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static weak var shared: AppDelegate?
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var toggleItem: NSMenuItem!
    private var modeItem: NSMenuItem!
    private var keepAwakeItem: NSMenuItem!       // 息屏后保持唤醒
    private var displayOnItem: NSMenuItem!       // 保持屏幕常亮
    private var lidItem: NSMenuItem!             // 合盖时（子菜单二选一）
    private var lidItems: [LidAction: NSMenuItem] = [:]
    private var lidRetryItem: NSMenuItem!        // 合盖不睡未生效时的「重试」入口
    private var setupItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var permItem: NSMenuItem!
    private var hotkeyUnavailable = false
    private let ctl = ScreenController.shared
    private var settings: SettingsPanel?
    // 开源项目地址（检查更新 / 关于 / 跳转共用同一来源）
    private let repoURL = "https://github.com/Hoodas101/lidkeep"
    private let releasesURL = "https://github.com/Hoodas101/lidkeep/releases"
    private let latestAPI = "https://api.github.com/repos/Hoodas101/lidkeep/releases/latest"
    // 自动检查更新：后台静默轮询，发现新版只在菜单栏提示，不弹窗打断
    private var updateItem: NSMenuItem!
    private var updateSep: NSMenuItem!
    private var newVersion: String?          // 已知有新版、用户尚未处理
    private var newVersionURL: String?
    private var updateTimer: Timer?
    /// 自动检查的最小间隔。手动点「检查更新…」不受此限。
    private let autoCheckInterval: TimeInterval = 24 * 3600

    func applicationDidFinishLaunching(_ a: Notification) {
        AppDelegate.shared = self
        ctl.start()
        ctl.onStateChange = { [weak self] in self?.refreshUI() }
        // 外部改了 config.json：菜单要重画，已打开的设置面板也要换掉它的编辑副本
        ctl.onConfigReloaded = { [weak self] in
            self?.refreshUI()
            self?.settings?.refreshIfVisible()
        }

        // 用 variableLength 以便无授权时在图标旁显示警示标记
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            b.image = icon(blacked: false)
            b.toolTip = L("LidKeep —— 点击打开菜单")
        }
        menu = buildMenu()
        menu.delegate = self
        // 交给 AppKit 原生弹出菜单（左键/右键都弹），点击不再直接开关显示器
        statusItem.menu = menu
        // 热键走 Carbon 链路，不依赖辅助功能授权；这里只反映注册结果
        hotkeyUnavailable = ctl.cfg.hotkeyEnabled && !ctl.hotkeyReady
        refreshUI()

        // 自动检查更新：启动 20 秒后先来一次（避开启动瞬间的磁盘/网络争用），此后每 6 小时
        // 复核一次。真正决定是否发请求的是 maybeAutoCheckUpdate() 里的 24h 节流闸门。
        Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            self?.maybeAutoCheckUpdate()
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            self?.maybeAutoCheckUpdate()
        }

        // 调试用：构建设置面板并打印布局树，验证无零尺寸 / 越界后自动退出
        // 顺带把菜单每一项的**实际文案**写进日志：菜单栏那一行是用户唯一常驻的界面，
        // 措辞/勾选/隐藏状态只靠读代码是验证不了的（曾经出现过「菜单上写着某个开关、
        // 实际点开根本不是那回事」）。这里给出一个可被脚本核对的落点。
        if CommandLine.arguments.contains("--uitest") {
            // 本程序是 LSUIElement（只有菜单栏图标、没有 Dock 图标），这类进程
            // 调 NSApp.activate 也常被系统按「后台进程」处理，窗口照样压在别人后面 ——
            // 于是 --uitest 的截图里根本看不见窗口。临时切成普通前台进程即可，
            // 只在这个调试分支里生效，正常启动不受影响。
            NSApp.setActivationPolicy(.regular)
            blog("bar: uitest 菜单文案 —— \(menuDump())")
            openSettings(nil)
            Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { _ in
                if let w = NSApp.windows.first(where: { $0.title == L("LidKeep 设置") }) {
                    blog("bar: uitest 窗口 frame=\(w.frame)")
                    Self.dumpView(w.contentView!, depth: 0)
                } else { blog("bar: uitest 未找到设置窗口") }
                blog("bar: uitest 完成")
                exit(0)
            }
        }
        // 调试用：自动跑一次热键自检，结果写入日志后退出（不影响屏幕状态）
        if CommandLine.arguments.contains("--selftest") {
            Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
                self?.ctl.selfTest { ok in
                    blog("bar: selftest 结果=\(ok ? "通过" : "未通过")")
                    exit(0)
                }
            }
        }
    }

    /// 已在后台运行（例如图标被刘海遮挡）时，用户再次双击 .app 直接唤起设置窗口，避免误以为「打不开」
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings(nil)
        return true
    }

    /// 风格 B 配套菜单栏双态矢量图标（18×18pt）：
    /// 常态（亮屏）为镂空外壳 + 镂空屏幕 + 单色微点（isTemplate=true 原生适配）；
    /// 熄屏激活态为实心屏幕 + 博朗橘红运行微点（#E84A27），主体随 NSColor.labelColor 自动适配深浅菜单栏。
    private func icon(blacked: Bool) -> NSImage? {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            let outer = NSBezierPath(
                roundedRect: NSRect(x: 1.4, y: 1.4, width: 15.2, height: 15.2),
                xRadius: 3.8, yRadius: 3.8
            )
            outer.lineWidth = 1.45

            let screen = NSBezierPath(
                roundedRect: NSRect(x: 4.4, y: 6.2, width: 9.2, height: 6.6),
                xRadius: 1.4, yRadius: 1.4
            )
            screen.lineWidth = 1.1

            let dotR: CGFloat = blacked ? 1.15 : 0.98
            let dot = NSBezierPath(ovalIn: NSRect(
                x: 13.6 - dotR, y: 4.2 - dotR,
                width: dotR * 2, height: dotR * 2
            ))

            let fg = blacked ? NSColor.labelColor : NSColor.black
            fg.setStroke()
            outer.stroke()

            if blacked {
                fg.setFill()
                screen.fill()
                NSColor(srgbRed: 232 / 255.0, green: 74 / 255.0, blue: 39 / 255.0, alpha: 1).setFill()
                dot.fill()
            } else {
                screen.stroke()
                fg.setFill()
                dot.fill()
            }
            return true
        }
        img.isTemplate = !blacked
        return img
    }

    // MARK: 菜单
    private func buildMenu() -> NSMenu {
        let m = NSMenu()
        // 发现新版本时的置顶提醒（默认隐藏）。不弹窗：菜单栏工具打断用户代价太高，
        // 徽标 + 置顶条目足以被看见，且不会在用户忙时抢焦点。
        updateItem = NSMenuItem(title: "", action: #selector(openPendingUpdate(_:)), keyEquivalent: "")
        updateItem.target = self
        updateItem.isHidden = true
        m.addItem(updateItem)
        updateSep = .separator()
        updateSep.isHidden = true
        m.addItem(updateSep)
        // 快捷键坏了才出现的排查入口（平时隐藏）。放在最上面：它是「现在不能用」
        // 的告警，压在下面就跟一堆开关混在一起，等于没提示。
        permItem = NSMenuItem(title: "", action: #selector(openAuthorizeFromMenu(_:)), keyEquivalent: "")
        permItem.target = self
        permItem.isHidden = true
        m.addItem(permItem)
        // MARK: 三个核心功能，表述一一对应：
        //   ① 关闭显示器 —— 立即黑屏（机器保持运行）
        //   ② 息屏时不睡眠 —— 每次息屏/关屏期间自动阻止系统睡眠
        //   ③ 合盖后不睡眠 —— 合盖也持续运行（长期模式，重启自动恢复）
        toggleItem = NSMenuItem(title: L("关闭显示器"), action: #selector(toggle(_:)), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.image = NSImage(systemSymbolName: "display", accessibilityDescription: nil)
        toggleItem.toolTip = L("立即熄灭屏幕，机器保持运行；再点一次（或按热键）恢复")
        m.addItem(toggleItem)
        // 电源方案：三个互不排斥的开关 + 合盖行为二选一。
        // 改的是「当前电源来源」对应的那套——接电时改的就是接电方案。
        // 标题由 planStatusTitle 生成（与 refreshUI 同一来源），刷新时再补上「未生效」标记。
        modeItem = NSMenuItem(title: planStatusTitle(activePlan(ctl.cfg), battery: onBatteryNow()),
                              action: nil, keyEquivalent: "")
        let sub = NSMenu()
        // 只在「方案要求合盖不睡、守护却没起来」时出现的补救入口。
        // 巡检有 5 分钟退避，用户刚装好助手不该干等——给一个立即重试的手动通道。
        lidRetryItem = NSMenuItem(title: L("重试启用「合盖不睡」"), action: #selector(retryLidDaemon(_:)), keyEquivalent: "")
        lidRetryItem.target = self
        lidRetryItem.isHidden = true
        sub.addItem(lidRetryItem)
        sub.addItem(.separator())
        keepAwakeItem = NSMenuItem(title: L("息屏后保持唤醒"), action: #selector(toggleKeepAwake(_:)), keyEquivalent: "")
        keepAwakeItem.target = self
        keepAwakeItem.toolTip = L("屏幕照常熄灭，但系统不睡 —— 息屏期间远程桌面仍能连上")
        sub.addItem(keepAwakeItem)
        displayOnItem = NSMenuItem(title: L("保持屏幕常亮"), action: #selector(toggleDisplayOn(_:)), keyEquivalent: "")
        displayOnItem.target = self
        displayOnItem.toolTip = L("显示器不熄、系统也不睡；屏幕一直亮着，较耗电")
        sub.addItem(displayOnItem)
        lidItem = NSMenuItem(title: L("合盖时"), action: nil, keyEquivalent: "")
        let lidSub = NSMenu()
        for a in LidAction.allCases {
            let it = NSMenuItem(title: a.title, action: #selector(selectLidAction(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = a.rawValue
            it.toolTip = a.cost
            lidSub.addItem(it)
            lidItems[a] = it
        }
        lidItem.submenu = lidSub
        sub.addItem(lidItem)
        modeItem.submenu = sub
        modeItem.toolTip = L("按「接通电源 / 使用电池」分别设置，三项可同时开启")
        m.addItem(modeItem)
        // 首次使用装一次提权助手（弹系统密码框）；装好后此入口隐藏（设置面板仍可卸载）。
        setupItem = NSMenuItem(title: L("安装提权助手（首次使用）…"), action: #selector(runSetup(_:)), keyEquivalent: "")
        setupItem.target = self
        setupItem.toolTip = L("让「息屏时不睡眠」「合盖后不睡眠」覆盖电池与合盖（需 root，弹一次密码框）")
        m.addItem(setupItem)
        m.addItem(.separator())
        let set = NSMenuItem(title: L("设置…"), action: #selector(openSettings(_:)), keyEquivalent: ",")
        set.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        set.target = self; m.addItem(set)
        loginItem = NSMenuItem(title: L("登录时启动"), action: #selector(toggleLogin(_:)), keyEquivalent: "")
        loginItem.target = self; m.addItem(loginItem)
        m.addItem(.separator())
        let upd = NSMenuItem(title: L("检查更新…"), action: #selector(checkUpdate(_:)), keyEquivalent: "")
        upd.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
        upd.target = self; m.addItem(upd)
        let about = NSMenuItem(title: L("关于 LidKeep"), action: #selector(showAbout(_:)), keyEquivalent: "")
        about.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        about.target = self; m.addItem(about)
        m.addItem(.separator())
        let q = NSMenuItem(title: L("退出"), action: #selector(quit(_:)), keyEquivalent: "q")
        q.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        q.target = self; m.addItem(q)
        return m
    }

    func refreshUI() {
        let blacked = ctl.blacked
        statusItem.button?.image = icon(blacked: blacked)
        // 菜单栏徽标：快捷键异常优先于「有新版本」——前者会直接影响使用
        statusItem.button?.title = hotkeyUnavailable ? "⚠" : (newVersion != nil ? "⬆" : "")
        statusItem.button?.toolTip = hotkeyUnavailable
            ? (L("LidKeep —— 快捷键未生效：") + "\(carbonStatusText(ctl.lastHotkeyStatus))")
            : (L("LidKeep —— 快捷键 ") + "\(hotkeyText(ctl.cfg))" + L("，点击打开菜单"))
        toggleItem.title = blacked ? (L("恢复显示器  ") + "\(hotkeyText(ctl.cfg))") : (L("关闭显示器  ") + "\(hotkeyText(ctl.cfg))")
        // 电源方案：父项只写一行短状态（例：「状态：电源保持唤醒」），子项按当前那套方案打勾。
        // 旧写法把「电源来源 + 三项摘要 + 生效范围」全串进标题，三项全开时长达 40 余字，
        // 在菜单里被截成读不完的残句 —— 等于什么都没说。逐项明细就在子菜单里（带勾选），
        // 不必也不该挤在标题上。
        //
        // 「未生效」标在**对应的那一行**上，并写明原因。用户要判断的是「我勾的那项到底起没起」，
        // 标记全堆在父项上，他得自己把「合盖不睡未生效」对应回是哪一行；只说「未生效」不说
        // 为什么，等于把排查工作退还给用户。父项只在真有项不对劲时挂一个 ⚠ 提示下一层有情况。
        let onBat = onBatteryNow()
        let plan = activePlan(ctl.cfg)
        let lidInactive  = plan.lid == .nothing && !ctl.lidOn
        let keepInactive = plan.keepAwake && !ctl.systemSleepBlocked
        let dispInactive = plan.displayOn && !ctl.keepDisplayOnActive
        modeItem.title = (lidInactive || keepInactive || dispInactive ? "⚠ " : "")
            + planStatusTitle(plan, battery: onBat)
        if blacked && ctl.nosleepOn {
            // 这条不是异常，是范围说明：黑屏联动持有的断言可能护着整个系统，也可能只护接电态。
            modeItem.title += ctl.nosleepSystemOn ? L("（已生效 · 系统级）") : L("（已生效 · 仅接电源）")
        }
        keepAwakeItem.state = plan.keepAwake ? .on : .off
        displayOnItem.state = plan.displayOn ? .on : .off
        // 合盖不睡还没起来：原因取最后一次拉起失败的真实原因（可能是「需先装提权助手」，
        // 也可能只是「正在重试」）—— 写具体原因，用户才知道要不要自己动手。
        lidItem.title = lidInactive
            ? L("合盖时：") + plan.lid.title
                + inactiveMarker(ctl.lidRetryBlocker?.shortReason ?? L("正在重试"))
            : L("合盖时：") + plan.lid.title
        keepAwakeItem.title = keepInactive
            ? L("息屏后保持唤醒") + inactiveMarker(ctl.assertionBlockReason())
            : L("息屏后保持唤醒")
        displayOnItem.title = dispInactive
            ? L("保持屏幕常亮") + inactiveMarker(ctl.assertionBlockReason())
            : L("保持屏幕常亮")
        for (a, it) in lidItems { it.state = (a == plan.lid) ? .on : .off }
        lidRetryItem?.isHidden = !lidInactive
        setupItem.isHidden = helperInstalled()
        loginItem?.state = isLoginItemEnabled() ? .on : .off
        if hotkeyUnavailable {
            permItem.title = L("⚠️ 快捷键未生效 —— 点击排查")
            permItem.isHidden = false
        } else {
            permItem.isHidden = true
        }
        if let v = newVersion {
            updateItem.title = L("⬆ 有新版本 ") + "v\(v)" + L(" —— 打开发布页")
            updateItem.isHidden = false
            updateSep.isHidden = false
        } else {
            updateItem.isHidden = true
            updateSep.isHidden = true
        }
    }

    /// 热键注册失败时（多为组合被系统占用），每次打开菜单重试一次
    func ensureHotkey() {
        guard !ctl.hotkeyReady else { return }
        ctl.installHotkey()
        hotkeyUnavailable = ctl.cfg.hotkeyEnabled && !ctl.hotkeyReady
        refreshUI()
    }
    func menuWillOpen(_ menu: NSMenu) { ensureHotkey() }

    /// 一键防睡眠：调 CLI `nosleep setup`（装助手弹系统密码框 + 开联动 + 立即防睡眠）
    @objc private func runSetup(_ sender: Any?) {
        guard let cli = findCLIBinary() else {
            let a = NSAlert(); a.messageText = L("未找到命令行工具")
            a.informativeText = L("请先安装 lidkeep 命令行工具（.pkg 安装包已包含）。")
            a.runModal(); return
        }
        setupItem.isEnabled = false
        runCLIAsync(cli: cli, args: ["nosleep", "setup"]) { [weak self] out in
            self?.setupItem.isEnabled = true
            self?.refreshUI()
            let a = NSAlert()
            a.messageText = L("一键防睡眠")
            a.informativeText = out.isEmpty ? L("已完成") : out
            a.runModal()
        }
    }

    /// 菜单实际文案（调试用，见 --uitest）。把标题、勾选、隐藏状态一次摊平，
    /// 便于用脚本核对「菜单上写的就是实际生效的」。
    private func menuDump() -> String {
        var parts: [String] = []
        func walk(_ m: NSMenu, _ prefix: String) {
            for it in m.items where !it.isSeparatorItem && !it.isHidden {
                let mark = it.state == .on ? "[✓] " : (it.state == .off ? "[ ] " : "")
                parts.append("\(prefix)\(mark)\(it.title)")
                if let sub = it.submenu { walk(sub, prefix + "→") }
            }
        }
        walk(menu, "")
        return parts.joined(separator: " | ")
    }

    static func dumpView(_ v: NSView, depth: Int) {
        let pad = String(repeating: "  ", count: depth)
        blog("\(pad)\(type(of: v)) frame=\(v.frame)")
        for sub in v.subviews { dumpView(sub, depth: depth + 1) }
    }

    /// 菜单弹出前刷新状态（menuWillOpen 已负责重试热键监听）
    @objc func menuNeedsUpdate(_ menu: NSMenu) { refreshUI() }
    @objc private func toggle(_ sender: Any?) { ctl.toggle() }

    // MARK: 电源方案（三项可叠加）
    //
    // 改的始终是「当前电源来源」对应的那套方案。三项互不排斥：
    // 息屏保持唤醒管系统睡眠、屏幕常亮管显示器睡眠、合盖行为管合盖动作——
    // 三件不同的事，本来就该能同时设置（Windows 的电源选项也是这么分的）。
    private func currentPlans() -> (ac: PowerPlan, battery: PowerPlan) {
        let c = loadConfig()
        return (c.planAC, c.planBattery)
    }
    @objc private func toggleKeepAwake(_ sender: Any?) {
        var plans = currentPlans()
        let isBat = onBatteryNow()
        if isBat { plans.battery.keepAwake.toggle() } else { plans.ac.keepAwake.toggle() }
        let turningOn = isBat ? plans.battery.keepAwake : plans.ac.keepAwake
        _ = commitPlans(plans)
        // commitPlans 已经通过 syncKeepAwake 装好断言，这里只负责在**装不上**时说明原因：
        // 点了开关却毫无变化（多半是电量低于下限），不说清楚观感就是「开关坏了」。
        if turningOn && !ctl.systemSleepBlocked { ctl.startKeepAwakeAssertion(notifyOnBlock: true) }
        refreshUI()
    }
    @objc private func toggleDisplayOn(_ sender: Any?) {
        var plans = currentPlans()
        if onBatteryNow() { plans.battery.displayOn.toggle() } else { plans.ac.displayOn.toggle() }
        _ = commitPlans(plans)
        refreshUI()
    }
    @objc private func selectLidAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let a = LidAction(rawValue: raw) else { return }
        var plans = currentPlans()
        if onBatteryNow() { plans.battery.lid = a } else { plans.ac.lid = a }
        let ok = commitPlans(plans)
        // 明确选了「保持唤醒」却没起来，最常见的成因就是缺提权助手。
        // 只在菜单栏留一句「未生效」等于把人丢在半路——这里补一个安装出口。
        // 电量不足不弹窗：那是用户自己清楚的状态，插上电巡检会自动补起。
        if a == .nothing, !ok, !helperInstalled() { promptInstallHelper() }
        refreshUI()
    }

    /// 缺提权助手时的图形化引导。
    ///
    /// 安装是异步的（`nosleep setup` 会弹系统密码框，在后台线程跑），所以这里
    /// **不**抢着在安装返回后立刻复查 `helperInstalled()` —— 那一刻安装往往还没结束，
    /// 复查必然拿到 false，于是要么白提示一次要么误判失败（旧实现在这里踩过）。
    /// 方案早已随 commitPlans 落盘，装好后周期巡检会在 15 秒内自动把守护补起来。
    private func promptInstallHelper() {
        let alert = NSAlert()
        alert.messageText = L("「合盖后不睡眠」需要提权助手")
        alert.informativeText = L("合盖会触发系统级睡眠，只有 root 权限的 pmset 能阻止它。")
            + L("安装会弹一次系统密码框，装好后自动生效，无需再点。")
        alert.addButton(withTitle: L("一键安装并开启"))
        alert.addButton(withTitle: L("取消"))
        if alert.runModal() == .alertFirstButtonReturn { runSetup(nil) }
    }

    /// 手动重试启用合盖不睡（绕过巡检的失败退避）。
    /// 场景：用户刚装好提权助手，不想等下一次巡检。
    /// 失败要说清卡在哪一步——「点了没反应」比报错更让人困惑。
    @objc private func retryLidDaemon(_ sender: Any?) {
        let ok = ctl.reconcileLidDaemon(want: true, why: "菜单手动重试", force: true)
        if ok {
            notifyUser(L("「合盖不睡」已生效。"))
        } else if ctl.lidRetryBlocker == .noHelper {
            // 缺助手是唯一一个用户必须动手才能解决的原因，直接给安装入口
            promptInstallHelper()
        } else {
            // 原因取自这次失败本身，不再写「可能原因：A / B」的猜测清单 ——
            // 猜错会把人引到错误的方向，而真实原因就在手边。
            let why = ctl.lidRetryBlocker?.shortReason ?? L("未知原因")
            notifyUser(L("「合盖不睡」未能生效：") + why)
        }
        refreshUI()
    }

    @objc private func openSettings(_ sender: Any?) {
        if settings == nil { settings = SettingsPanel() }
        settings?.show()
    }
    @objc func checkHotkey(_ sender: Any?) {
        ensureHotkey()
        guard ctl.hotkeyReady else {
            let a = NSAlert(); a.alertStyle = .warning
            a.messageText = L("快捷键未生效")
            a.informativeText = ("\(hotkeyText(ctl.cfg))" + L("：") + "\(carbonStatusText(ctl.lastHotkeyStatus))" + L("。\n\n本程序使用系统级全局热键，不需要「辅助功能 / 输入监控」授权。若组合被其他 App 占用，请在设置里换一个。"))
            a.addButton(withTitle: L("好")); a.runModal(); return
        }
        statusItem.button?.title = "⏳"
        ctl.selfTest { [weak self] ok in
            DispatchQueue.main.async {
                self?.hotkeyUnavailable = (self?.ctl.cfg.hotkeyEnabled ?? true) && !(self?.ctl.hotkeyReady ?? false)
                self?.refreshUI()
                let a = NSAlert()
                a.alertStyle = ok ? .informational : .warning
                a.messageText = ok ? L("热键可用") : L("热键未响应")
                a.informativeText = ok
                    ? (L("已确认系统把 ") + "\(hotkeyText(self?.ctl.cfg ?? Config()))" + L(" 投递给了本程序，可直接开关显示。"))
                    : (L("自检未收到 ") + "\(hotkeyText(self?.ctl.cfg ?? Config()))" + L("。\n\n可能原因：① 该组合被其他 App 抢先接管，换一个组合再试；② 本程序刚重装，系统热键表尚未刷新，退出重开一次。"))
                a.addButton(withTitle: L("好")); a.runModal()
            }
        }
    }
    @objc private func toggleLogin(_ sender: Any?) {
        let on = !(loginItem.state == .on)
        guard !on || fm.fileExists(atPath: Bundle.main.bundlePath + "/Contents/MacOS/LidKeep") else { return }
        if applyLoginAgent(enabled: on) != 0 && on {
            let a = NSAlert(); a.alertStyle = .warning
            a.messageText = L("已写入配置，但未能注册 launchd")
            a.informativeText = L("请在终端执行：\nlaunchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/") + barLabel + ".plist"
            a.addButton(withTitle: L("好")); a.runModal()
        }
        refreshUI()
    }
    @objc private func openLog(_ sender: Any?) {
        NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
    }
    @objc private func quit(_ sender: Any?) { ctl.shutdown() }

    // MARK: 关于 / 检查更新 / 跳转开源仓库

    /// 打开开源仓库主页
    @objc private func openGitHub(_ sender: Any?) {
        guard let u = URL(string: repoURL) else { return }
        NSWorkspace.shared.open(u)
    }

    /// 软件详情：版本 / commit / 描述 / 许可证 / 仓库，并内置跳转按钮
    @objc private func showAbout(_ sender: Any?) {
        let a = NSAlert()
        a.messageText = "LidKeep"
        let lines = [
            L("关屏但不睡眠，合盖继续运行。"),
            "",
            L("版本") + ": \(LK_VERSION) (\(LK_COMMIT))",
            L("许可证") + ": MIT",
            L("开源仓库") + ": github.com/Hoodas101/lidkeep",
        ]
        a.informativeText = lines.joined(separator: "\n")
        // 菜单里那两项（打开日志 / 在 GitHub 上查看）挪到这里：它们一个月用不上一次，
        // 占着菜单是纯噪音，但排查问题时又必须有 —— 关于对话框正是这种低频入口的位置。
        a.addButton(withTitle: L("在 GitHub 上查看"))
        a.addButton(withTitle: L("打开日志"))
        a.addButton(withTitle: L("好"))
        switch a.runModal() {
        case .alertFirstButtonReturn: openGitHub(nil)
        case .alertSecondButtonReturn: openLog(nil)
        default: break
        }
    }

    /// 检查更新：拉取 GitHub Releases 的最新 tag，与本机版本比较
    @objc private func checkUpdate(_ sender: Any?) {
        fetchLatestVersion { [weak self] latest, html, error in
            guard let self = self else { return }
            guard let latest = latest else {
                self.reportUpdateFailure(message: error ?? L("无法解析更新信息"))
                return
            }
            if self.isVersion(latest, newerThan: LK_VERSION) {
                self.reportUpdateAvailable(latest: latest, html: html)
            } else {
                self.reportUpdateUpToDate()
            }
        }
    }

    /// 拉取最新版本：成功回 (版本号, 发布页 URL, nil)，失败回 (nil, nil, 原因)。
    /// 手动检查与后台自动检查共用这一处，避免两份请求逻辑各自演化。
    private func fetchLatestVersion(completion: @escaping (String?, String?, String?) -> Void) {
        guard let url = URL(string: latestAPI) else {
            completion(nil, nil, L("发布页地址无效")); return
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        // GitHub API 对未带 User-Agent 的请求会返回 403，必须设置
        req.setValue("LidKeep", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, _, err in
            DispatchQueue.main.async {
                if let err = err { completion(nil, nil, err.localizedDescription); return }
                guard let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = json["tag_name"] as? String else {
                    completion(nil, nil, L("无法解析更新信息")); return
                }
                completion(tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
                           json["html_url"] as? String, nil)
            }
        }.resume()
    }

    /// 自动检查的节流闸门：开关关闭、或距上次**成功**检查不足 24h 时直接返回。
    private func maybeAutoCheckUpdate() {
        let c = ctl.cfg
        guard c.autoCheckUpdate else { return }
        guard Date().timeIntervalSince1970 - loadRuntime().lastUpdateCheckAt >= autoCheckInterval else { return }
        checkUpdateSilently()
    }

    /// 静默检查一次（只记状态、不弹窗）。开关刚打开时也调它，让动作有即时反馈。
    /// 时间戳只在**成功**后落盘：失败留给下一个 6h 心跳重试，否则离线一次就整天不再检查。
    func checkUpdateSilently() {
        fetchLatestVersion { [weak self] latest, html, error in
            guard let self = self else { return }
            // 后台功能最怕静默失败：三个分支各留一条日志，事后能查
            guard let latest = latest else {
                blog("bar: 自动检查更新 失败：\(error ?? L("无法解析更新信息"))")
                return
            }
            // 网络请求回来时可能已过好几秒，这期间 CLI 可能改过配置。
            // 时间戳住在 runtime.json，改它不再需要整份重写用户的设置 ——
            // 这正是 2026-10-13 那次「只想记个时间戳，把配置整份归零」的根因被拆掉的地方。
            updateRuntime { $0.lastUpdateCheckAt = Date().timeIntervalSince1970 }
            self.ctl.reloadState()
            guard self.isVersion(latest, newerThan: LK_VERSION) else {
                blog("bar: 自动检查更新 已是最新（本机 v\(LK_VERSION)）")
                return
            }
            // 只记住、不改动屏幕状态：等用户自己点置顶条目前往发布页
            self.newVersion = latest
            self.newVersionURL = html
            self.refreshUI()
            blog("bar: 自动检查更新 发现新版本 v\(latest)")
        }
    }

    /// 点击置顶的「有新版本」：打开发布页。不清除标记 —— 提醒会一直留在菜单栏
    /// 直到真的装上新版（LK_VERSION 追平），避免「看了一眼就再也想不起来」。
    @objc private func openPendingUpdate(_ sender: Any?) {
        if let u = URL(string: newVersionURL ?? releasesURL) { NSWorkspace.shared.open(u) }
    }

    /// 语义化版本比较：a 是否比 b 新（仅比 major.minor.patch 数字）
    /// 先截掉预发布/构建元数据（`-beta.1`、`+build`）：若不截，`Int("0-beta")` 解析失败会被
    /// compactMap 丢弃，导致后续数字**下标错位**，把 `2.2.0-beta.1` 误判成比 `2.2.0` 更新。
    private func isVersion(_ a: String, newerThan b: String) -> Bool {
        let pa = releaseParts(a)
        let pb = releaseParts(b)
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// 把 `2.2.0-beta.1` / `2.2.0+build3` 这类版本串归一化成 `[2, 2, 0]`。
    /// 只在第一个 `-` 或 `+` 处截断，非数字段一律丢弃。
    private func releaseParts(_ s: String) -> [Int] {
        let core = s.prefix { $0 != "-" && $0 != "+" }
        return core.split(separator: ".").compactMap { Int($0) }
    }

    private func reportUpdateUpToDate() {
        let a = NSAlert()
        a.messageText = L("已是最新版本")
        a.informativeText = L("你正在使用最新版本 ") + "v\(LK_VERSION)。"
        a.addButton(withTitle: L("好"))
        a.runModal()
    }

    private func reportUpdateAvailable(latest: String, html: String?) {
        let a = NSAlert()
        a.messageText = L("发现新版本")
        a.informativeText = L("当前版本 ") + "v\(LK_VERSION)，" + L("最新版本 ") + "v\(latest)。\n" + L("点击「打开发布页」前往下载。")
        a.addButton(withTitle: L("打开发布页"))
        a.addButton(withTitle: L("好"))
        if a.runModal() == .alertFirstButtonReturn {
            if let u = URL(string: html ?? releasesURL) { NSWorkspace.shared.open(u) }
        }
    }

    private func reportUpdateFailure(message: String) {
        let a = NSAlert()
        a.messageText = L("检查更新失败")
        a.alertStyle = .warning
        a.informativeText = message + "\n" + L("你可以手动前往发布页查看。")
        a.addButton(withTitle: L("打开发布页"))
        a.addButton(withTitle: L("好"))
        if a.runModal() == .alertFirstButtonReturn {
            if let u = URL(string: releasesURL) { NSWorkspace.shared.open(u) }
        }
    }

    /// 热键未生效时的排查入口。刻意不弹模态对话框挡住主线程，只给提示 + 重试
    @objc private func openAuthorizeFromMenu(_ sender: Any?) {
        ensureHotkey()
        if ctl.hotkeyReady {
            blog("bar: 排查后热键已恢复 \(hotkeyText(ctl.cfg))")
            return
        }
        let a = NSAlert(); a.alertStyle = .warning
        a.messageText = L("快捷键未生效")
        let hotkeyHelp: String
        if !L10n.isChinese {
            hotkeyHelp = """
            \(hotkeyText(ctl.cfg)): \(carbonStatusText(ctl.lastHotkeyStatus))

            This app uses the system-level global hotkey (Carbon), so it needs no Accessibility or Input Monitoring grant.
            When it doesn't work, it is usually one of these three:
            1. Another app owns the combo — pick a different one in Settings, e.g. ⇧⌘B or ⌃⌥⌘B;
            2. The combo has no modifier — macOS requires at least one of ⌘ / ⌃ / ⌥ / ⇧;
            3. The app was just reinstalled and macOS has not refreshed its hotkey table — quit and relaunch once.
            """
        } else {
            hotkeyHelp = """
            \(hotkeyText(ctl.cfg))：\(carbonStatusText(ctl.lastHotkeyStatus))

            本程序使用系统级全局热键（Carbon），不需要「辅助功能 / 输入监控」授权。
            未生效通常是这三种情况：
            1. 组合被其他 App 占用 —— 在设置里换一个，例如 ⇧⌘B、⌃⌥⌘B；
            2. 组合没带修饰键 —— 系统要求 ⌘ / ⌃ / ⌥ / ⇧ 至少一个；
            3. App 刚重装，系统热键表未刷新 —— 退出本程序重开一次。
            """
        }
        a.informativeText = hotkeyHelp
        a.addButton(withTitle: L("打开设置"))
        a.addButton(withTitle: L("好"))
        if a.runModal() == .alertFirstButtonReturn { openSettings(nil) }
    }
}

// MARK: - 入口
if CommandLine.arguments.contains("--version") {
    print("LidKeep \(LK_VERSION) (\(LK_COMMIT))")
    exit(0)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)          // 不显示 Dock 图标
let delegate = AppDelegate()
app.delegate = delegate
app.run()
