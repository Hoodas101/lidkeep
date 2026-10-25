import Foundation
import Darwin

// MARK: - 配置模型（两端共用的唯一一份定义）
//
// Bar 与 CLI 共写同一个 config.json，所以这个结构**只能有一份定义**。
//
// 历史上两端各写了一遍，于是每加一个字段都要同时改两处（属性 + CodingKeys + decode）。
// 漏掉任何一处，另一端落盘时就会把那个字段整段抹掉 —— 用户看到的现象是
// 「刚设置好，过一会儿自己变回去了」，且毫无提示。实测踩过两次
// （lidBlackout、自动检查更新那两个字段）。合并到这里之后，加字段只需要改这一处。
//
// 兼容纪律（改字段时务必遵守）：
//   * 新字段一律 `decodeIfPresent` + 默认值 —— 旧配置读出来不能是空的
//   * 语义变过就升 `schemaVersion` 并在 `migrate()` 里纠正，不要沿用旧含义
//   * 单个字段类型被写坏（字符串/数组）时只该丢这一个字段，不能整份配置重置

// MARK: - Carbon 修饰键位
// 取值与 Carbon 的 cmdKey/shiftKey/optionKey/controlKey 一致，但这里不引 Carbon 框架
// （CLI 侧不需要为了这几个常量加载 HIToolbox）。
let MOD_CTRL: UInt64  = 1 << 18
let MOD_ALT: UInt64   = 1 << 19
let MOD_CMD: UInt64   = 1 << 20
let MOD_SHIFT: UInt64 = 1 << 17

/// 配置结构的当前版本，「全新配置」用它初始化。
/// 新增字段若带安全默认值（decodeIfPresent ?? x）就不必 bump；只有「同一字段换了语义」
/// 或「需要按旧值推导新值」时才 bump，并在 `Config.migrate()` 里补一步。
/// 必须与 migrate() 最后一步设的值一致 —— 放在这里就是为了两端不会各写一个数。
let configSchemaVersion = 2

// MARK: - 兜底超时的取值范围
//
// timeout 是「黑屏后多久自动把屏幕叫回来」，语义上是个几小时量级的秒数。
// 上界取 365 天不是技术限制，是「比这更长就没有意义」的判断 —— 但**必须有**：
// 少了它，`--timeout 1e300` 会通过校验、落盘、然后在每一次 `Int(timeout)` 转换时
// 触发 fatal error（Double 转 Int 溢出是 trap，不是返回 0）。
// 更糟的是它改不回来：用户想 `config --timeout 43200` 救回来，改的过程自己先崩。
let timeoutUpperBound: Double = 365 * 24 * 3600
let timeoutDefault: Double = 43200

/// 把任意 timeout 夹回合法区间。**读**与*写*两侧都必须走它：
/// 只在 CLI 入口拦是拦不住的，config.json 是纯文本，谁都能手写进去。
func sanitizeTimeout(_ v: Double) -> Double {
    guard v.isFinite else { return timeoutDefault }      // NaN / ±inf 一律回到默认
    if v <= 0 { return 0 }                              // 0 = 不启用兜底，是合法取值
    return min(v, timeoutUpperBound)
}

/// timeout 显示成整秒。**任何**把 timeout 插进字符串的地方都要用它，
/// 不要再写 `Int(timeout)` —— 那是把一个用户可写的字段直接交给会 trap 的转换。
func timeoutText(_ v: Double) -> String {
    guard v.isFinite else { return "∞" }
    return "\(Int(min(max(v, 0), timeoutUpperBound)))"
}

/// 解析命令行上的 timeout 值。合法返回夹紧后的秒数，非法返回 nil。
///
/// 守护类子命令（daemon / nosleep-daemon / nosleep on）以前是裸 `Double(args[i+1])`，
/// 于是 `--timeout abc` 得到 nil 被当成「永久运行」、`--timeout -5` 直接进
/// Timer.scheduledTimer，两处都不报错。nil 在这些调用点与「不启用」同义，
/// 所以这里必须让调用方区分：**解析失败与显式的 0 不是一回事**。
func parseTimeoutArg(_ raw: String) -> Double? {
    guard let t = Double(raw), t.isFinite else { return nil }
    return sanitizeTimeout(t)
}

/// 合盖超时（lidTimeout）的夹紧。与 sanitizeTimeout 同源，但**默认值不同**：
/// 这个字段的 0 表示「不限」，所以 NaN / ±inf 必须回到 0，而不是回到 timeout 的 12 小时 ——
/// 把「解析不了」兜成一个具体时长，用户会得到一个他从没设过的合盖时限，
/// 而且是「合盖到点自己放开」，比设不上更难察觉。
func sanitizeLidTimeout(_ v: Double) -> Double {
    guard v.isFinite else { return 0 }
    if v <= 0 { return 0 }
    return min(v, timeoutUpperBound)
}

/// 电量触底时做什么（设置面板「电池」页可改，CLI `--battery-action` 对应）。
/// 0 是默认值，与老配置兼容，勿改。
enum BatteryAction: Int, CaseIterable {
    case restoreOnly = 0        // 只恢复屏幕，防睡眠继续
    case restoreAndRelease = 1  // 恢复屏幕 + 撤销防睡眠 + 退出合盖运行
    case notifyOnly = 2         // 只提醒，不自动干预

    var title: String {
        switch self {
        case .restoreOnly:       return L("恢复屏幕，继续防睡眠")
        case .restoreAndRelease: return L("恢复屏幕并撤销防睡眠（回到原本的电池行为）")
        case .notifyOnly:        return L("只提醒，不自动干预")
        }
    }
    var detail: String {
        switch self {
        case .restoreOnly:
            return L("屏幕亮起，机器继续保持不睡眠。适合还要把任务跑完的场景。")
        case .restoreAndRelease:
            return L("屏幕亮起，同时撤销防睡眠并退出合盖运行，Mac 回到系统原本的省电行为，可以正常睡眠。")
        case .notifyOnly:
            return L("只在通知中心提醒一次，不改变任何状态，由你自己决定。")
        }
    }
}

/// 电量触底时是否要**撤销防睡眠**。三种取值里只有 `restoreAndRelease` 要放手：
/// `restoreOnly` 的字面意思是「恢复屏幕，**防睡眠继续**」，`notifyOnly` 是「只提醒，不自动干预」。
///
/// 这条判据必须**唯一**。它管着三处、分布在两端：App 的启动门（`batteryBlocksStart`）、
/// 守护自己的电量心跳（`runNosleepDaemon`）、App 的触底守卫（`scheduleBatteryGuard` 的 switch）。
/// 前两处原先各写一份、且都写错了 —— 启动门只豁免 `notifyOnly`，心跳则完全不看
/// `batteryAction`、一律放手。于是同一个设置在两端给出相反行为：`notifyOnly` 下 App 拉起
/// 守护、守护 30 秒后自己停掉、App 再拉起，形成 30 秒周期的抖动并刷日志；
/// `restoreOnly` 下用户明明选了「防睡眠继续」，守护却在 30 秒内把它停掉。
func batteryReleasesAntiSleep(_ c: Config) -> Bool {
    (BatteryAction(rawValue: c.batteryAction) ?? .restoreOnly) == .restoreAndRelease
}

struct Config: Codable {
    var keyCode: Int64 = 11                  // B
    var modFlags: UInt64 = MOD_CTRL | MOD_ALT | MOD_CMD   // 默认 ⌃⌥⌘
    var timeout: Double = timeoutDefault         // 黑屏后自动恢复兜底，秒；0 = 不启用
                                              // 经sanitizeTimeout 夹紧，见文件上方说明
    var restoreFixed: Float? = nil           // nil = 恢复进入黑屏前的亮度
    var batteryFloor: Int = 20               // 电量下限 %，0 = 不限制
    var batteryAction: Int = 0               // 触底时做什么，见 BatteryAction；0 = 只恢复屏幕
    var hotkeyEnabled: Bool = true           // 是否注册全局热键；关掉后只能从菜单栏点击
    var autoNosleep: Bool = false            // 关屏时同时防睡眠（默认关：合盖不睡有耗电风险）
    var lidBlackout: Bool = true             // 合盖时熄灭内屏。
                                             // 与「合盖保持唤醒」分离（后者是机器状态，住在
                                             // runtime.json 的 lidAwake 里）：熄屏由合盖守护执行，
                                             // 关掉它则合盖只保持机器运转、内屏维持原亮度（熄屏异常时的退路）。
    var lang: String = "auto"                // 界面语言：auto=跟随系统 / zh / en / ja / ko / de / fr / es
    var keepDisplayOn: Bool = false          // 保持屏幕常亮：阻止显示器自动睡眠（caffeinate -d）
    /// 配置结构版本。旧配置没有这个字段 → 读出 0 → 由 migrate() 补齐语义。
    /// 字段语义一旦变过，老配置必须能被纠正，而不是沿用写盘时的旧含义。
    var schemaVersion: Int = 0
    var autoCheckUpdate: Bool = true         // 后台自动检查更新（节流 24h，发现新版在菜单栏提示）
    // 上次检查的时间戳不在这里：它是**机器状态**，住在 runtime.json 的
    // `lastUpdateCheckAt`。放进设置里意味着「检查一次更新」要重写全部设置 ——
    // 2026-10-13 那次配置归零正是这条路径触发的。
    /// 接通电源时的运行方案（定义见 Sources/Shared/PowerPlan.swift）
    var planAC: PowerPlan = PowerPlan()
    /// 使用电池时的运行方案。与 planAC 完全独立，互不覆盖。
    var planBattery: PowerPlan = PowerPlan()

    /// 合盖保持唤醒期间执行的两条命令（空字符串 = 不执行）。
    /// 合盖熄屏后执行 `lidOnCommand`；开盖、合盖超时、守护退出时执行 `lidOffCommand`。
    /// 以**当前用户权限**经 `/bin/sh -c` 执行，与用户自己在终端敲一条命令等价，
    /// 绝不流经提权助手（那条路只认 on/off/status/detect 四个字面量）。
    var lidOnCommand: String = ""
    var lidOffCommand: String = ""

    /// 合盖保持唤醒的时限（秒），从**合盖那一刻**起算；0 = 不限。
    /// 到点自动放开：恢复亮度、释放断言、复位 disablesleep，让 Mac 回到默认睡眠行为。
    /// 与 `timeout`（黑屏兜底）是两回事，两者可以同时生效。
    var lidTimeout: Double = 0

    enum CodingKeys: String, CodingKey { case keyCode, modFlags, timeout, restoreFixed, batteryFloor, batteryAction, autoNosleep, lidBlackout, lang, keepDisplayOn, schemaVersion, autoCheckUpdate, hotkeyEnabled, planAC, planBattery, lidOnCommand, lidOffCommand, lidTimeout }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keyCode = try c.decodeIfPresent(Int64.self, forKey: .keyCode) ?? 11
        modFlags = try c.decodeIfPresent(UInt64.self, forKey: .modFlags) ?? (MOD_CTRL | MOD_ALT | MOD_CMD)
        // 夹紧而不是直接取：config.json 是纯文本，手写进去的 1e300 会一路带到
        // 每处 Int(timeout) 上触发 fatal error，且用户改不回来（改的那条命令自己先崩）。
        let rawTimeout = try c.decodeIfPresent(Double.self, forKey: .timeout) ?? timeoutDefault
        timeout = sanitizeTimeout(rawTimeout)
        restoreFixed = try c.decodeIfPresent(Float.self, forKey: .restoreFixed)
        batteryFloor = try c.decodeIfPresent(Int.self, forKey: .batteryFloor) ?? 20
        batteryAction = try c.decodeIfPresent(Int.self, forKey: .batteryAction) ?? 0
        hotkeyEnabled = try c.decodeIfPresent(Bool.self, forKey: .hotkeyEnabled) ?? true
        autoNosleep = try c.decodeIfPresent(Bool.self, forKey: .autoNosleep) ?? false
        lidBlackout = try c.decodeIfPresent(Bool.self, forKey: .lidBlackout) ?? true
        lang = try c.decodeIfPresent(String.self, forKey: .lang) ?? "auto"
        keepDisplayOn = try c.decodeIfPresent(Bool.self, forKey: .keepDisplayOn) ?? false
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        autoCheckUpdate = try c.decodeIfPresent(Bool.self, forKey: .autoCheckUpdate) ?? true
        // try? 而非 try：单个字段被写成字符串/数组时 decodeIfPresent 会抛错。
        // 若让它抛出，整个 JSONDecoder().decode 就失败，loadConfig 会退回全新 Config ——
        // 用户会丢掉热键、语言、电量下限等**全部**设置。单个字段坏掉只该丢这一个字段。
        planAC = (try? c.decodeIfPresent(PowerPlan.self, forKey: .planAC)) ?? PowerPlan()
        planBattery = (try? c.decodeIfPresent(PowerPlan.self, forKey: .planBattery)) ?? PowerPlan()
        // try? 而非 try：命令字段被写成数组/对象时只该丢这一个字段，不能让整份配置重置。
        lidOnCommand = (try? c.decodeIfPresent(String.self, forKey: .lidOnCommand)) ?? ""
        lidOffCommand = (try? c.decodeIfPresent(String.self, forKey: .lidOffCommand)) ?? ""
        lidTimeout = sanitizeLidTimeout((try? c.decodeIfPresent(Double.self, forKey: .lidTimeout)) ?? 0)
    }

    /// 迁移配置。只由 loadConfig() 调用一次：init 里跑过的话，loadConfig 再跑会因版本已最新
    /// 而无从判断是否该回写。
    ///
    /// missingAC / missingBattery = 原始 JSON 里缺哪一套方案。
    /// 为 false 表示盘上**已经**有那套方案——此时绝不能用三布尔覆盖它：
    /// 那三布尔只是「当前生效值」的投影，覆盖会把用户分设的两套压成一套。
    ///
    /// lidAwakeLegacy = 原始 JSON 里旧的 `lidAwake` 字段。它现在住在 runtime.json，
    /// 但迁移必须能读到旧值：否则「开着合盖模式升级上来」的用户会在升级那一刻
    /// 得到 lidBlackout=false（v0→v1 的推导依赖它），行为凭空变了。
    @discardableResult
    mutating func migrate(missingAC: Bool = true, missingBattery: Bool = true,
                          lidAwakeLegacy: Bool = false) -> Bool {
        var changed = false
        if schemaVersion < 1 {
            // v0 → v1：合盖熄屏从「隐含在 lidAwake 里」拆成独立开关。
            // 之前开着合盖模式的用户，行为必须维持不变（合盖即熄屏）。
            if lidAwakeLegacy { lidBlackout = true }
            schemaVersion = 1
            changed = true
        }
        if schemaVersion < 2 { schemaVersion = 2; changed = true }   // v1 → v2：引入两套电源方案
        // 补齐缺失的方案字段。两套都缺（全新配置 / 被旧版整段抹掉）：用旧的三布尔推导，
        // 升级前后行为完全一致；只缺一套（手改 / 同步工具删了一个）：复制另一套，
        // 比塞默认值更贴近「我只有一套设置」的真实意图。
        if missingAC || missingBattery {
            let legacy = PowerPlan(keepAwake: autoNosleep, displayOn: keepDisplayOn,
                                   lid: lidAwakeLegacy ? .nothing : .sleep)
            if missingAC && missingBattery {
                planAC = legacy; planBattery = legacy
            } else if missingAC {
                planAC = planBattery
            } else {
                planBattery = planAC
            }
            changed = true
        }
        return changed
    }
}

// MARK: - 配置读写（两端共用的唯一一份实现）
//
// 同样必须是同一份：Bar 与 CLI 共写 config.json，两端格式化方式一旦不同，
// 文件就会在「一行压缩」与「缩进整齐」之间来回跳，diff 也失去意义。

/// 盘上**有** config.json、但上一次 `loadConfig()` 没能把它读出来（读取失败或解码失败）。
///
/// ## 为什么必须有这个标记
///
/// `Config` 是**整份覆盖写**，而 `updateConfig`（Bar 侧叫 `patchConfig`）是
/// 「重读 → 改一个字段 → 整份写回」。两件事合起来有个致命性质：
/// **只要那次重读走了兜底分支，落盘就会把用户配置整份换成默认值。**
///
/// 而「读失败」不需要任何破坏性操作 —— 原子替换窗口、文件被别的进程短暂移走、
/// 磁盘抖动、权限瞬时异常都够。也就是说：**任何一次瞬时读失败 = 用户配置清零**。
///
/// ## 实测代价（2026-10-13 00:18，本机）
///
/// Bar 的 `checkUpdateSilently()` 只想更新 `lastUpdateCheckAt` 一个字段，结果用户
/// 301 字符的合盖降耗命令（launchctl bootout 四个 AI 服务）、1800 秒合盖超时、
/// `planAC.lid=nothing` / `planBattery.lid=sleep`、电量下限 80 **全部归零，且无任何提示**。
/// 盘上留下的指纹是 `schemaVersion: 2` + 其余全默认 —— 2 正是下面兜底分支写进去的
/// （`Config()` 自己的默认值是 0），这是确认走没走兜底的最快判据。
///
/// ## 语义
///
/// 只有**盘上确实没有**配置文件（首次运行、或用户自己删了）才允许把默认值写下去。
/// 盘上有文件却没读出来，一律不写：宁可这次改动不生效，也不能让唯一那份配置蒸发。
///
/// 只由 `loadConfig()` 更新，所以它描述的是「本次操作所基于的那次读」——所有落盘点
/// 都是「先 load 再 save」，因此这个语义成立。用户修好文件后，下一次 load 成功即自动解除。
private(set) var configOnDiskUnreadable = false

/// 上面那条的日志是否已经记过。**必须去重**：Bar 每 15 秒巡检一次配置，不去重的话
/// 一分钟就能把 256 KiB 的日志刷满，把真正有用的行挤掉。
private var unreadableConfigLogged = false

/// 进程内**最后一次成功读到**的配置。读失败时用它兜底，而不是出厂默认 —— 见 `loadConfig`。
///
/// 为什么不能只靠 `saveConfig` 的写守卫：读失败的危害不止「被写回盘」。任何
/// 「loadConfig() → 按配置对齐状态」的路径都会拿兜底值当用户意图去执行动作。
/// 实测（2026-10-13 01:15）Bar 的 `reloadConfigIfChanged` 把内存里的真实配置换成默认值后，
/// `patrolLidDaemon` 因为 `planAC.lid` 变成 `sleep` 而早退，`reconcileLidDaemon` 直接
/// **停掉了合盖守护、复位了 `disablesleep`** —— 用户看到的就是「合盖之后不再降耗」，
/// 恰好是这个功能存在的理由被抹掉。要修的是「读失败该返回什么」，不是逐个调用点补判据：
/// 那样漏一处就是一个新缺陷，而这里是**一个点覆盖全部**。
private var lastGoodConfig: Config? = nil

/// 读取配置。顺带把「缺方案字段 / 方案值是脏的 / timeout 被写成非法值」自愈回盘一次 ——
/// 只在内存里兜底而不落盘，会让兜底值一直暗中生效，用户永远看不到真实配置。
func loadConfig() -> Config {
    if let d = try? Data(contentsOf: URL(fileURLWithPath: configFile)),
       var c = try? JSONDecoder().decode(Config.self, from: d) {
        configOnDiskUnreadable = false
        unreadableConfigLogged = false
        lastGoodConfig = c
        // 老版本按 0644 落盘，这里顺手收紧到 0600。放在读成功之后而不是写之前：
        // 只读不写的进程（Bar 的 15 秒巡检）也该把它收紧，而不是等下一次写。
        tightenConfigPermissions()
        let miss = planFieldsMissing(d)
        let legacyLid = legacyLidAwake(d)
        let migrated = c.migrate(missingAC: miss.ac, missingBattery: miss.battery,
                                 lidAwakeLegacy: legacyLid)
        let needWrite = migrated || planFieldsNeedRepair(d)
            || timeoutNeedRepair(d) || lidTimeoutNeedRepair(d)
            || legacyStateKeysPresent(d)
        // 先搬状态再写设置：新版 Config 不再编码 lidAwake / lastUpdateCheckAt，
        // 一旦先写盘，旧值就永久消失（用户的「合盖保持唤醒」会变成关）。
        //
        // **补种不能挂在 needWrite 下面。** 一份完全合法的 2.2.7 配置不需要重写设置，
        // 挂在 needWrite 下就意味着升级后 runtime.json 永远不出现，而新版读不到它就
        // 按默认 false 处理 —— 合盖模式静默变成关，App 还会据此把守护停掉。
        // 这正是本程序存在的理由被抹掉，日志里却只有一行「配置已自动重载」。
        // 函数内部有 fileExists 守卫，幂等，所以无条件调用是安全的。
        seedRuntimeFromConfig(lidAwake: legacyLid,
                              lastUpdateCheckAt: legacyLastUpdateCheck(d))
        if needWrite { saveConfig(c) }
        return c
    }
    // 兜底分支。**不能**把「读失败」与「首次运行」混为一谈：盘上有文件却读不出来时，
    // 这里返回的默认值一旦落盘（updateConfig / patchConfig 正是这么做的），用户配置
    // 就整份没了。所以只记状态，真正拦截放在 saveConfig。
    configOnDiskUnreadable = fm.fileExists(atPath: configFile)
    // 日志记在这里而不是 saveConfig：只读不写的路径（Bar 的 15 秒巡检就是）同样会
    // 撞上读失败，却一次 saveConfig 都不调 —— 那时用户看到的只是「设置悄悄不生效」。
    if configOnDiskUnreadable && !unreadableConfigLogged {
        unreadableConfigLogged = true
        appendLogLine("配置读取失败（\(configFile) 存在但无法解析）。为免覆盖你的设置，"
                      + "本次不写入任何配置；修好或删除该文件后即自动恢复。")
    }
    // 盘上有文件却读不出来：返回**上一次成功读到的那份**，而不是出厂默认。
    // 默认值是用户意图的反面，任何「按配置对齐状态」的调用方拿它去执行动作都会做错
    // （停守护、关防睡眠）。返回旧值则所有调用点天然安全 —— 配置没变，状态就不该变。
    if configOnDiskUnreadable, let good = lastGoodConfig { return good }
    var c = Config(); c.schemaVersion = configSchemaVersion
    return c
}

/// 盘上的 timeout 是否非法（NaN / inf / 负数 / 超过上界）。
/// 与 sanitizeTimeout 配对：解码层已经把它夹回合法值，但要真正清掉脏数据还得再读一遍原始 JSON。
func timeoutNeedRepair(_ d: Data) -> Bool {
    guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let raw = o["timeout"] else { return false }
    guard let n = raw as? NSNumber else { return true }      // 字符串/数组/NSNull 都算坏
    return sanitizeTimeout(n.doubleValue) != n.doubleValue
}

/// 盘上的 lidTimeout 是否非法。与 timeoutNeedRepair 同一口径，理由相同。
func lidTimeoutNeedRepair(_ d: Data) -> Bool {
    guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let raw = o["lidTimeout"] else { return false }
    guard let n = raw as? NSNumber else { return true }
    return sanitizeLidTimeout(n.doubleValue) != n.doubleValue
}

// MARK: - 旧字段（已迁往 runtime.json）
//
// `lidAwake` / `lastUpdateCheckAt` 现在住在 runtime.json，但**盘上可能还有旧值**：
// 从旧版本升级上来时 config.json 里那两个键仍在。迁移必须能读到它们，而新版
// `Config` 不再编码它们 —— 一旦先 `saveConfig` 写盘，旧值就永久消失。
// 所以「读旧值」一律直接看原始 JSON，不能依赖已解码的 Config。

func legacyLidAwake(_ d: Data) -> Bool {
    guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return false }
    return o["lidAwake"] as? Bool ?? false
}

/// 盘上是否还带着已迁往 runtime.json 的旧状态键。
///
/// 需要为 true 时重写一次设置，把它们清掉。留着不只是难看：一旦 runtime.json
/// 被删除或损坏，补种会把这份**陈旧副本**当成升级前的状态读回来，把用户早已
/// 关掉的合盖模式重新打开。清掉之后，config.json 里不再有状态的第二份拷贝，
/// 「谁是真值」就只有一个答案。
func legacyStateKeysPresent(_ d: Data) -> Bool {
    guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return false }
    return o["lidAwake"] != nil || o["lastUpdateCheckAt"] != nil
}

func legacyLastUpdateCheck(_ d: Data) -> Double {
    guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return 0 }
    guard let n = o["lastUpdateCheckAt"] as? NSNumber, n.doubleValue.isFinite else { return 0 }
    return n.doubleValue
}

/// 把旧字段搬进 runtime.json。**只在 runtime.json 还不存在时搬一次**：
/// 它一旦存在，里面的值就是权威的，config.json 里那两个键只是上次迁移的残留。
/// 再搬一次会把较新的状态覆盖成升级前的旧值 —— 例如用户早已关掉合盖模式，
/// 却因为一次「补齐方案字段」的重写被旧值重新打开。
func seedRuntimeFromConfig(lidAwake: Bool, lastUpdateCheckAt: Double) {
    guard !fm.fileExists(atPath: runtimeFile) else { return }
    var r = RuntimeState()
    r.lidAwake = lidAwake
    r.lastUpdateCheckAt = lastUpdateCheckAt
    withConfigLock { _ = saveRuntime(r) }
}

/// 把整块数据写完，处理 `EINTR` 与短写。
///
/// `write(2)` 允许只写一部分（磁盘将满、信号打断）。只调用一次就认为写完，
/// 是配置文件被截断的最常见来源 —— 而截断的 JSON 正是「读失败」的起点，
/// 也是 `configOnDiskUnreadable` 那套守卫要处理的局面。从源头避免它。
func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    guard !data.isEmpty else { return true }
    return data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        var p = base
        var left = raw.count
        while left > 0 {
            let n = Darwin.write(fd, p, left)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            left -= n
            p = p.advanced(by: n)
        }
        return true
    }
}

/// 把配置文件的权限收紧到 0600。**只清位、从不加位**：0644 → 0600，0444 → 0400
/// （owner 自己设的只读保持只读）。符号链接整个跳过 —— 它的目标可能与他人共享，
/// 不是本程序有权改的东西。
///
/// 为什么需要：配置里有 `lidOnCommand` / `lidOffCommand`（用户自己的命令，可能含
/// 服务名、路径、甚至凭据），同机其他账户没有理由读到它。老版本按 0644 落盘，
/// 所以这道收紧必须在**每次读取时**做，而不是只在写入时。
func tightenConfigPermissions() {
    var st = stat()
    guard lstat(configFile, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return }
    let cur = st.st_mode & 0o777
    let allowed = mode_t(0o600)
    if cur & ~allowed != 0 { _ = chmod(configFile, cur & allowed) }
}

// MARK: - 跨进程写锁
//
// `Config` 是整份覆盖写，而「读 → 改 → 整份写回」有**三个写入者**：菜单栏 App 的
// 15 秒巡检与用户操作、CLI 的每条 `config` / `plan` / `nosleep` 命令、以及 App 的
// 更新检查（它只想改 `lastUpdateCheckAt`，走的却是整份重写）。
//
// 没有互斥时，两个写入者的窗口一旦重叠，后写的覆盖先写的 —— **丢的是用户的一次设置**，
// 而日志里通常只有一行无害记录。`configOnDiskUnreadable` 守住了「读失败」那一支，
// 守不住「并发」这一支：两者是不同的缺陷，症状却一样（设置悄悄变回去）。

/// 本进程已持锁的深度。flock 按 open file description 生效，**同一进程用两个 fd
/// 去锁同一文件会互相阻塞**（不是重入），所以递归必须在这里短路，否则
/// `updateConfig` 内层调用 `saveConfig` 会当场自死锁。
private var configLockDepth = 0

/// 在配置写锁内执行 `body`。已经持锁时直接执行（见上面的深度说明）。
///
/// 拿不到锁时的处理与「绝不无锁继续」不同，这是有意的：
/// Insomnia 的事务改的是机器状态，做一半危险；这里改的是一个 JSON 字段，
/// 无锁写的最坏后果是丢一次改动，而**让用户的命令因为别人正在写就失败**更糟。
/// 所以等 500 ms，仍未取得就记一行日志并按尽力写入处理 —— 不静默，也不阻塞。
func withConfigLock<T>(_ body: () -> T) -> T {
    if configLockDepth > 0 {
        configLockDepth += 1
        defer { configLockDepth -= 1 }
        return body()
    }
    let fd = open(configLockFile, O_RDWR | O_CREAT | O_CLOEXEC, mode_t(0o600))
    if fd < 0 { return body() }          // 锁文件都建不了：照常写，别让配置整体不可用
    var locked = false
    var contended = false
    let deadline = Date().addingTimeInterval(0.5)
    while true {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { locked = true; break }
        if errno != EWOULDBLOCK { break } // 不是争用（如文件系统不支持）：不必重试
        contended = true
        if Date() >= deadline { break }
        usleep(20_000)
    }
    // 只用 close 释放，**不调 LOCK_UN**：LOCK_UN 会解掉同一 description 上所有
    // 描述符的锁，包括子进程持有的那份。close 才是「本进程退出即释放」的语义。
    defer { close(fd) }
    if !locked {
        if contended {
            appendLogLine("配置写锁 500ms 内未取得（另一个进程正在写），本次按尽力写入处理。")
        }
        return body()
    }
    configLockDepth = 1
    defer { configLockDepth = 0 }
    return body()
}

/// 原子写：先写同目录临时文件再 rename。
/// 菜单栏 App 与 CLI 守护写同一个 config.json，直接覆盖可能在崩溃瞬间留下半截 JSON，
/// 下次读出空配置（热键回默认、模式全关）—— 这类故障极难复现，必须一开始就排除。
///
/// **写入纪律（踩过坑，务必遵守）**：`Config` 是整份覆盖写，App 与 CLI 又在共写同一个文件，
/// 所以**「读」与「写」之间不得夹耗时动作**。曾经的写法是「先 loadConfig() → 拉起/停止守护
/// （要 spawn 进程，约 1 秒）→ 把开头那份快照 saveConfig 回去」，结果那一秒里 CLI 改过的方案
/// 被旧快照整份抹掉：用户刚用 `lidkeep plan` 改完，一秒后自己变回去，且毫无提示。
/// 需要先做耗时动作的，用 `updateConfig` 在**动作之后**重新读改写。
/// 返回是否**真的**落盘了。调用方需要「保存成功」的判据时必须用它：
/// 被 `configOnDiskUnreadable` 拦下时是 `false`，此时打印「配置已保存」就是假成功。
/// 不关心结果的调用点可以照旧忽略（`@discardableResult`）。
@discardableResult
func saveConfig(_ c: Config) -> Bool {
    withConfigLock { saveConfigUnlocked(c) }
}

/// `saveConfig` 的无锁实现。只由 `saveConfig` 与已持锁的 `updateConfig` 调用。
private func saveConfigUnlocked(_ c: Config) -> Bool {
    // 兜底值不许落盘，见 configOnDiskUnreadable。放在最前面：写 tmp 再 rename 同样是覆盖，
    // 连临时文件都不该生成。日志已经在 loadConfig 的兜底分支记过，这里不再重复。
    if configOnDiskUnreadable { return false }
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let d = try? enc.encode(c) else { return false }

    // 临时文件用 UUID 命名，不用 pid。pid 会回绕：回绕后同名文件若还在，
    // `write(to:)` 会**覆盖**它而不是失败，于是两次写可能共用同一个临时文件。
    let tmp = configFile + ".tmp." + UUID().uuidString

    // 三个 flag 各挡一类事故：
    //   O_EXCL    —— 「临时文件已存在」变成失败，而不是覆盖别人的半成品
    //   O_CLOEXEC —— 子进程不会意外继承这个描述符
    //   mode 0600 —— 权限在创建时一次性给定，不存在「先按 umask 建、再 chmod」的窗口
    let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
    guard fd >= 0 else { return false }
    // fsync 之后再 rename：否则掉电时可能留下一个「名字对、内容空」的文件。
    let wrote = writeAll(fd, d) && fsync(fd) == 0
    close(fd)
    guard wrote else { try? fm.removeItem(atPath: tmp); return false }
    if rename(tmp, configFile) != 0 { try? fm.removeItem(atPath: tmp); return false }
    return true
}

/// 清理遗留的 `config.json.tmp.*`。
///
/// 临时文件按 UUID 命名，两个进程并发写不会撞车；代价是**每次异常退出
/// （SIGKILL、崩溃、掉电）都会留下一个孤儿**。实测本机积累 31 个（那是 pid 命名时代），
/// 最早的来自 2026-09-21。它们不影响读取，但会一直堆积，且用户会在
/// 「配置目录里一堆看不懂的文件」时怀疑数据有问题。
///
/// 只删 tmp 前缀的，不碰 config.json 本身；调用方在启动时跑一次即可（扫目录成本可忽略）。
func cleanConfigTempFiles() {
    let dir = (configFile as NSString).deletingLastPathComponent
    guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
    // 两份文件（config.json / runtime.json）共用同一套「tmp → fsync → rename」，
    // 也就共用同一类孤儿：崩在 open 与 rename 之间就留下一个。只认 `.tmp.` 前缀 ——
    // **锁文件永不删除**（删掉等于下次锁在另一个 inode 上，互斥静默失效）。
    let prefixes = [(configFile as NSString).lastPathComponent + ".tmp.",
                    (runtimeFile as NSString).lastPathComponent + ".tmp."]
    for name in names where prefixes.contains(where: { name.hasPrefix($0) }) {
        try? fm.removeItem(atPath: dir + "/" + name)
    }
}

/// 立刻重读 → 改 → 写。用于「必须先做耗时动作（spawn 进程、发网络请求）再落盘」的场合：
/// 把读取压到写之前的一瞬间，另一端在此期间做的改动就不会被旧快照抹掉。
/// 需要旧值做判断的，先取出来放在闭包外的局部变量里。
///
/// 整段在配置写锁内：这正是「读-改-写」必须原子的地方。只给 `saveConfig` 加锁是不够的 ——
/// 那样两个写入者仍会各自读到旧值、各自改一个字段、后写的把先写的整份覆盖掉。
func updateConfig(_ mutate: (inout Config) -> Void) {
    withConfigLock {
        var c = loadConfig()
        mutate(&c)
        _ = saveConfigUnlocked(c)
    }
}
