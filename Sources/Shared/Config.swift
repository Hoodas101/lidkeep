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
    var lidAwake: Bool = false               // 合盖不睡眠长期模式（菜单一键开关，重启自动恢复）
    var lidBlackout: Bool = true             // 合盖时熄灭内屏。
                                             // 与 lidAwake 分离：熄屏由合盖守护执行，
                                             // 关掉它则合盖只保持机器运转、内屏维持原亮度（熄屏异常时的退路）。
    var lang: String = "auto"                // 界面语言：auto=跟随系统 / zh / en / ja / ko / de / fr / es
    var keepDisplayOn: Bool = false          // 保持屏幕常亮：阻止显示器自动睡眠（caffeinate -d）
    /// 配置结构版本。旧配置没有这个字段 → 读出 0 → 由 migrate() 补齐语义。
    /// 字段语义一旦变过，老配置必须能被纠正，而不是沿用写盘时的旧含义。
    var schemaVersion: Int = 0
    var autoCheckUpdate: Bool = true         // 后台自动检查更新（节流 24h，发现新版在菜单栏提示）
    var lastUpdateCheckAt: Double = 0        // 上次自动检查的 Unix 时间戳，仅用于节流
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

    enum CodingKeys: String, CodingKey { case keyCode, modFlags, timeout, restoreFixed, batteryFloor, batteryAction, autoNosleep, lidAwake, lidBlackout, lang, keepDisplayOn, schemaVersion, autoCheckUpdate, lastUpdateCheckAt, hotkeyEnabled, planAC, planBattery, lidOnCommand, lidOffCommand, lidTimeout }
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
        lidAwake = try c.decodeIfPresent(Bool.self, forKey: .lidAwake) ?? false
        lidBlackout = try c.decodeIfPresent(Bool.self, forKey: .lidBlackout) ?? true
        lang = try c.decodeIfPresent(String.self, forKey: .lang) ?? "auto"
        keepDisplayOn = try c.decodeIfPresent(Bool.self, forKey: .keepDisplayOn) ?? false
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        autoCheckUpdate = try c.decodeIfPresent(Bool.self, forKey: .autoCheckUpdate) ?? true
        lastUpdateCheckAt = try c.decodeIfPresent(Double.self, forKey: .lastUpdateCheckAt) ?? 0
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
    @discardableResult
    mutating func migrate(missingAC: Bool = true, missingBattery: Bool = true) -> Bool {
        var changed = false
        if schemaVersion < 1 {
            // v0 → v1：合盖熄屏从「隐含在 lidAwake 里」拆成独立开关。
            // 之前开着合盖模式的用户，行为必须维持不变（合盖即熄屏）。
            if lidAwake { lidBlackout = true }
            schemaVersion = 1
            changed = true
        }
        if schemaVersion < 2 { schemaVersion = 2; changed = true }   // v1 → v2：引入两套电源方案
        // 补齐缺失的方案字段。两套都缺（全新配置 / 被旧版整段抹掉）：用旧的三布尔推导，
        // 升级前后行为完全一致；只缺一套（手改 / 同步工具删了一个）：复制另一套，
        // 比塞默认值更贴近「我只有一套设置」的真实意图。
        if missingAC || missingBattery {
            let legacy = PowerPlan(keepAwake: autoNosleep, displayOn: keepDisplayOn,
                                   lid: lidAwake ? .nothing : .sleep)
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
        let miss = planFieldsMissing(d)
        if c.migrate(missingAC: miss.ac, missingBattery: miss.battery) { saveConfig(c) }   // 迁移结果落盘
        else if planFieldsNeedRepair(d) { saveConfig(c) }                                   // 脏值落盘修复
        else if timeoutNeedRepair(d) || lidTimeoutNeedRepair(d) { saveConfig(c) }            // 非法超时落盘修复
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
    // 兜底值不许落盘，见 configOnDiskUnreadable。放在最前面：写 tmp 再 rename 同样是覆盖，
    // 连临时文件都不该生成。日志已经在 loadConfig 的兜底分支记过，这里不再重复。
    if configOnDiskUnreadable { return false }
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let d = try? enc.encode(c) else { return false }
    let tmp = configFile + ".tmp.\(getpid())"
    do {
        try d.write(to: URL(fileURLWithPath: tmp))
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tmp)
        if rename(tmp, configFile) != 0 { try? fm.removeItem(atPath: tmp); return false }
    } catch {
        try? fm.removeItem(atPath: tmp)
        return false
    }
    return true
}

/// 清理遗留的 `config.json.tmp.<pid>`。
///
/// 临时文件按 pid 命名是为了避免两个进程写同一个 tmp 互相踩，但代价是**每次异常退出
/// （SIGKILL、崩溃、掉电）都会留下一个孤儿**。实测本机积累 31 个，最早的来自 2026-09-21。
/// 它们不影响读取，但会一直堆积，且用户会在「配置目录里一堆看不懂的文件」时怀疑数据有问题。
///
/// 只删 tmp 前缀的，不碰 config.json 本身；调用方在启动时跑一次即可（扫目录成本可忽略）。
func cleanConfigTempFiles() {
    let dir = (configFile as NSString).deletingLastPathComponent
    guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
    let prefix = (configFile as NSString).lastPathComponent + ".tmp."
    for name in names where name.hasPrefix(prefix) {
        try? fm.removeItem(atPath: dir + "/" + name)
    }
}

/// 立刻重读 → 改 → 写。用于「必须先做耗时动作（spawn 进程、发网络请求）再落盘」的场合：
/// 把读取压到写之前的一瞬间，另一端在此期间做的改动就不会被旧快照抹掉。
/// 需要旧值做判断的，先取出来放在闭包外的局部变量里。
func updateConfig(_ mutate: (inout Config) -> Void) {
    var c = loadConfig()
    mutate(&c)
    saveConfig(c)
}
