// LidKeep 核心不变式的属性测试。
//
// 与 regress.sh / smoke.sh 的分工：
//   regress / smoke 是**点**断言 —— 每个已知 bug 的复现步骤，输入是人工挑的。
//   这里是**空间**断言 —— 在输入全域上随机取样，检查不变式是否恒成立。
// 两者不能互相替代：点断言证明「这个具体输入没问题」，属性测试证明「这类输入都没问题」。
//
// 种子固定，失败可复现；失败时先收缩到最小反例再打印。
//
// 为什么不用 SwiftCheck：项目铁律是零第三方依赖。框架只有生成器 + 收缩 + 汇总三件事，
// 自写约 100 行，比引入依赖并维护版本更划算。
//
// 数据目录由 Makefile 指向临时目录（LIDKEEP_DATA_DIR），不碰用户配置。

import Foundation

// MARK: - 框架

struct RNG {
    private var s: UInt64
    init(seed: UInt64) { s = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func next() -> UInt64 {
        s ^= s << 13
        s ^= s >> 7
        s ^= s << 17
        return s
    }
    mutating func int(_ lo: Int, _ hi: Int) -> Int {
        precondition(hi >= lo, "空区间")
        let span = UInt64(hi - lo + 1)
        return lo + Int(next() % span)
    }
    mutating func bool() -> Bool { next() & 1 == 1 }
    mutating func unit() -> Double { Double(next() >> 11) / Double(UInt64(1) << 53) }
}

var passCount = 0
var failCount = 0
let propSeed: UInt64 = 0x4C69_644B_6565_7001   // 固定种子：失败必须可复现

func check<T>(_ name: String,
              iters: Int = 500,
              gen: (inout RNG) -> T,
              shrink: (T) -> [T],
              prop: (T) -> Bool) {
    var r = RNG(seed: propSeed)
    var first: T? = nil
    for _ in 0..<iters {
        let v = gen(&r)
        if !prop(v) { first = v; break }
    }
    guard var bad = first else {
        passCount += 1
        print("  ✓ \(name)（\(iters) 例）")
        return
    }
    // 收缩：只要还有更小的反例就继续，直到不动点。
    // 不收缩的话报告的是「第 37 次随机撞到的那个巨大输入」，人没法从中读出原因。
    var improved = true
    while improved {
        improved = false
        for c in shrink(bad) where !prop(c) {
            bad = c
            improved = true
            break
        }
    }
    failCount += 1
    print("  ✗ \(name)")
    print("     最小反例: \(bad)")
}

// MARK: - 生成器

/// 覆盖四类输入：正常范围 / 边界 / 负数 / 非有限值。
///
/// 非有限值不是「理论上的怪值」：config.json 是纯文本，`1e999` 手写进去就是 inf，
/// 而 `Int(inf)` 在 Swift 里是 **trap**（不是返回 0），会把进程直接打崩。
/// 历史缺陷正是这一条 —— `--timeout 1e300` 通过校验、落盘、然后在每次 `Int(timeout)`
/// 转换时 fatal error，且用户改不回来（改的那条命令自己先崩）。
func genDouble(_ r: inout RNG) -> Double {
    switch r.int(0, 11) {
    case 0:  return 0
    case 1:  return Double(r.int(0, 60))
    case 2:  return Double(r.int(0, 86_400))
    case 3:  return Double(r.int(0, 10_000_000))
    case 4:  return timeoutUpperBound
    case 5:  return timeoutUpperBound - 1
    case 6:  return -Double(r.int(1, 10_000))
    case 7:  return Double.nan
    case 8:  return .infinity
    case 9:  return -.infinity
    case 10: return r.unit() * 1e9
    default: return r.unit() * 2 - 1
    }
}

func shrinkDouble(_ v: Double) -> [Double] {
    var out: [Double] = [0, 1, -1]
    if v.isFinite {
        out.append(v / 2)
        out.append(v - 1)
        out.append(v + 1)
    }
    return out
}

func genConfig(_ r: inout RNG) -> Config {
    var c = Config()
    c.timeout = sanitizeTimeout(genDouble(&r))
    c.lidTimeout = sanitizeLidTimeout(genDouble(&r))
    c.batteryFloor = r.int(-10, 120)
    c.batteryAction = r.int(-3, 5)
    c.keyCode = Int64(r.int(0, 200))
    c.modFlags = UInt64(r.int(0, 1 << 21))
    c.lang = ["auto", "zh", "en", "ja", "ko", "de", "fr", "es", "xx"][r.int(0, 8)]
    c.hotkeyEnabled = r.bool()
    c.autoNosleep = r.bool()
    c.lidBlackout = r.bool()
    c.keepDisplayOn = r.bool()
    c.autoCheckUpdate = r.bool()
    c.schemaVersion = r.int(0, 2)
    c.planAC = PowerPlan(keepAwake: r.bool(), displayOn: r.bool(),
                         lid: r.bool() ? .sleep : .nothing)
    c.planBattery = PowerPlan(keepAwake: r.bool(), displayOn: r.bool(),
                              lid: r.bool() ? .sleep : .nothing)
    c.lidOnCommand = r.bool() ? "" : "echo on"
    c.lidOffCommand = r.bool() ? "" : "echo off"
    return c
}

/// 故意造脏的 config JSON：字段缺失、类型错、非有限数值。
/// 这是 config.json 的真实威胁模型 —— 它是纯文本，手改、旧版回写、同步工具都能写坏。
func genConfigJSON(_ r: inout RNG) -> String {
    var parts: [String] = []
    let numeric: [String] = ["1e999", "-1e999", "1e300", "\"abc\"", "null", "true",
                             "\(r.int(-1000, 1000))", "\(r.int(0, 100_000))"]
    if r.bool() { parts.append("\"timeout\":\(numeric[r.int(0, numeric.count - 1)])") }
    if r.bool() { parts.append("\"lidTimeout\":\(numeric[r.int(0, numeric.count - 1)])") }
    if r.bool() { parts.append("\"batteryFloor\":\(numeric[r.int(0, numeric.count - 1)])") }
    if r.bool() { parts.append("\"planAC\":\(r.bool() ? "\"str\"" : "[1,2]")") }
    if r.bool() { parts.append("\"planBattery\":{\"lid\":\"bogus\"}") }
    if r.bool() { parts.append("\"lidOnCommand\":[1]") }
    return "{" + parts.joined(separator: ",") + "}"
}

/// 一个方案 JSON，连同「按逐字段容错规则，解出来**应该**是什么」。
/// 只有把期望值一起带出来，才能区分「字段被保留」与「整组被重置」——
/// 只查「不抛错」的话，两者都是绿的，而这正是本条不变式要抓的差别。
struct PlanCase {
    let json: String
    let keepAwake: Bool
    let displayOn: Bool
    let lid: LidAction
}

func genPlanCase(_ r: inout RNG) -> PlanCase {
    var parts: [String] = []
    var keep = false
    var disp = false
    var lid: LidAction = .sleep
    switch r.int(0, 3) {
    case 0: break                                                   // 缺失 → 默认
    case 1: keep = true;  parts.append("\"keepAwake\":true")
    case 2: keep = false; parts.append("\"keepAwake\":false")
    default: parts.append("\"keepAwake\":\"oops\"")                 // 类型错 → 默认
    }
    switch r.int(0, 3) {
    case 0: break
    case 1: disp = true;  parts.append("\"displayOn\":true")
    case 2: disp = false; parts.append("\"displayOn\":false")
    default: parts.append("\"displayOn\":1")
    }
    switch r.int(0, 3) {
    case 0: break
    case 1: lid = .nothing; parts.append("\"lid\":\"nothing\"")
    case 2: lid = .sleep;   parts.append("\"lid\":\"sleep\"")
    default: parts.append("\"lid\":\"bogus\"")                      // 非法枚举 → .sleep
    }
    return PlanCase(json: "{" + parts.joined(separator: ",") + "}",
                    keepAwake: keep, displayOn: disp, lid: lid)
}

// MARK: - 不变式

print("【1】timeout 的夹紧与渲染")

// I1 幂等：夹紧两次等于夹紧一次。否则「读时夹一次、写时再夹一次」会得到不同结果，
// 文件在两次写之间来回跳，diff 永远不收敛。
check("sanitizeTimeout 幂等", gen: genDouble, shrink: shrinkDouble) { v in
    sanitizeTimeout(sanitizeTimeout(v)) == sanitizeTimeout(v)
}

// I2 值域：结果必须能安全转 Int。这条直接对应「1e300 打崩进程」那个历史缺陷。
check("sanitizeTimeout 结果可安全 Int() 转换", gen: genDouble, shrink: shrinkDouble) { v in
    let s = sanitizeTimeout(v)
    guard s.isFinite, s >= 0, s <= timeoutUpperBound else { return false }
    _ = Int(s)          // 若会 trap，这个测试进程就没了 —— 这正是要防的
    return true
}

// I3 timeoutText 的输出必须是「能被 Int() 解析的字符串」或「∞」。
// 任何把 timeout 插进字符串的地方都走它，它一旦返回 "nan" 就会在别处炸开。
check("timeoutText 输出恒为可解析的非负整数或 ∞", gen: genDouble, shrink: shrinkDouble) { v in
    let t = timeoutText(v)
    if t == "∞" { return !v.isFinite }
    guard let n = Int(t) else { return false }
    return n >= 0 && Double(n) <= timeoutUpperBound
}

// I4 解析与夹紧同构：命令行解析成功的结果，必须与直接夹紧同一个 Double 完全一致。
// 不一致就意味着「命令行设的值」和「文件里读回的值」会不同，用户看到配置自己变了。
check("parseTimeoutArg 与 sanitizeTimeout 同构", gen: { r in
    let forms = ["0", "-1", "1e999", "abc", "", " ", "12", "43200", "1e300", "nan", "inf",
                 "\(r.int(-9999, 9999))", "\(r.int(0, 100_000))", "1.5", "-0.0"]
    return forms[r.int(0, forms.count - 1)]
}, shrink: { _ in ["", "abc", "0", "-1"] }) { s in
    guard let d = Double(s) else { return parseTimeoutArg(s) == nil }
    if !d.isFinite { return parseTimeoutArg(s) == nil }
    return parseTimeoutArg(s) == sanitizeTimeout(d)
}

// I5 lidTimeout 的 0 是「不限」而不是「默认 12 小时」，所以非有限值必须回 0。
// 兜成 12 小时的话，用户会得到一个他从没设过的合盖时限，而且是「到点自己放开」。
check("sanitizeLidTimeout 把非有限与负值一律归 0", gen: genDouble, shrink: shrinkDouble) { v in
    let s = sanitizeLidTimeout(v)
    if !v.isFinite || v <= 0 { return s == 0 }
    return s == min(v, timeoutUpperBound)
}

print("")
print("【2】配置的编解码")

// I6 编码不动点：encode → decode → encode 必须逐字节相同。
// 这条锁住「读进来的配置再写回去会变形」这一类缺陷 —— 包括旧版 App 丢掉新键、
// 以及格式化方式不一致导致文件在两种排版之间反复跳。
check("Config 编码往返是不动点", gen: genConfig, shrink: { _ in [] }) { c in
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let d1 = try? e.encode(c) else { return false }
    guard let back = try? JSONDecoder().decode(Config.self, from: d1) else { return false }
    guard let d2 = try? e.encode(back) else { return false }
    return d1 == d2
}

// I7 脏输入不崩、且解出的 timeout 恒在合法域。
// config.json 是纯文本：`{"timeout": 1e999}` 会被解成 inf，若不夹紧，
// 下游任何一次 Int(timeout) 都是 trap。
check("任意脏 JSON 解出的 timeout 恒在合法域", gen: genConfigJSON, shrink: { _ in [] }) { json in
    guard let c = try? JSONDecoder().decode(Config.self, from: Data(json.utf8)) else { return true }
    return c.timeout.isFinite && c.timeout >= 0 && c.timeout <= timeoutUpperBound
        && c.lidTimeout.isFinite && c.lidTimeout >= 0 && c.lidTimeout <= timeoutUpperBound
}

// I8 单个字段损坏只丢那一个字段，其余字段必须保留。
//
// 历史代价：一个坏字段让整个 PowerPlan 解码失败，上层 `try?` 于是把整组方案换成默认值 ——
// 用户设的「保持唤醒」会因为旁边的 `displayOn` 被写成数字而一起消失，没有任何提示。
// 反例 `{"keepAwake":true,"displayOn":1}` 曾经解出 keepAwake=false。
check("PowerPlan 单字段损坏只丢该字段，其余保留", gen: genPlanCase, shrink: { _ in [] }) { c in
    guard let p = try? JSONDecoder().decode(PowerPlan.self, from: Data(c.json.utf8)) else {
        return false          // 任意对象输入都不许抛错
    }
    return p.keepAwake == c.keepAwake && p.displayOn == c.displayOn && p.lid == c.lid
}

print("")
print("【3】跨端一致的判据")

// I9 只有 restoreAndRelease(1) 撤销防睡眠。
// 这条判据管着三处、分布在两端，历史上两端各写一份且都写错，导致同一个设置在
// 两端给出相反行为（notifyOnly 下 30 秒周期抖动，restoreOnly 下与用户选择相反）。
// 属性测试锁的是「唯一性」：任意 Int（含非法值）都只有 1 返回 true。
check("batteryReleasesAntiSleep 仅对 restoreAndRelease 为真", gen: { r in r.int(-10, 10) },
      shrink: { v in v == 0 ? [] : [0, 1, v / 2] }) { n in
    var c = Config()
    c.batteryAction = n
    return batteryReleasesAntiSleep(c) == (n == 1)
}

print("")
print("【4】模型检验：nosleep 层级一致性")

// 这是对**协议**的穷举检验，不是对实现的证明。它证明「按这套规则运行时不变式成立」；
// 代码是否照着这套规则写，由 regress 49/50 的静态断言负责。两者缺一不可 ——
// 模型对了但代码没照做，正是这类缺陷最常见的复发形态。
//
// 为什么不用 TLA+/TLC：状态空间只有 3×3×2，显式穷举几行就够，且零依赖、能进 make test。
// 引入 2 MB 的 jar 换同样的结论不划算。

enum NSLevel: String { case none, caffeinate, system }

struct NSModel {
    var daemon: NSLevel = .none
    var stateFile: NSLevel = .none
    var pmsetOn: Bool = false
    var wantSystem: Bool = false
    /// 读者（status / 菜单栏 / 巡检）唯一能看到的东西
    var believed: NSLevel { stateFile }
}

enum NSOp: String, CaseIterable {
    case startSystem, startCaffeinate, externalPmsetOff, daemonRecheck, patrol
}

/// repair=false 模拟修复前的守护：复检发现开关被改回时**只翻内存**、不写状态文件。
func applyNS(_ op: NSOp, to m: inout NSModel, repair: Bool) {
    switch op {
    case .startSystem:
        m.daemon = .system; m.pmsetOn = true; m.stateFile = .system; m.wantSystem = true
    case .startCaffeinate:
        m.daemon = .caffeinate; m.stateFile = .caffeinate; m.wantSystem = false
    case .externalPmsetOff:
        if m.daemon == .system { m.pmsetOn = false }
    case .daemonRecheck:
        if m.daemon == .system && !m.pmsetOn {
            m.daemon = .caffeinate
            if repair { m.stateFile = .caffeinate }   // B1 的修复点
        }
    case .patrol:
        // 巡检依据「用户意图 wantSystem + 状态文件 believed」决定是否拉回 system：
        // 若状态文件停留在假的 system（repair=false），巡检永远不会触发；
        // 若状态文件如实降为 caffeinate（repair=true），巡检即可拉回 system。
        if m.wantSystem && m.believed != .system {
            m.daemon = .system; m.pmsetOn = true; m.stateFile = .system
        }
    }
}

/// 核心不变式：状态文件记录的层级，必须等于守护的实际层级。
///
/// 刻意**不**比较 `pmsetOn`：那是外部工具随时可改的，守护只能异步发现（10 秒复检），
/// 要求它瞬时一致等于要求代码预知外部改动 —— 那样建模出来的「反例」全是物理窗口，
/// 会把真正的缺陷淹掉。B1 是另一回事：状态文件与守护**持续**不一致，且巡检因此永远不触发。
let nsInvariant: (NSModel) -> Bool = { m in
    m.stateFile == m.daemon
}

/// 穷举长度 ≤ depth 的全部操作序列，返回第一条反例路径。
func exhaustNS(repair: Bool, depth: Int) -> (path: String, paths: Int) {
    var ops: [NSOp] = []
    var visited = 0
    func rec(_ left: Int, _ m: NSModel) -> String? {
        visited += 1
        if !nsInvariant(m) { return ops.map(\.rawValue).joined(separator: " → ") }
        if left == 0 { return nil }
        for op in NSOp.allCases {
            var next = m
            ops.append(op)
            applyNS(op, to: &next, repair: repair)
            if let bad = rec(left - 1, next) { return bad }
            ops.removeLast()
        }
        return nil
    }
    let bad = rec(depth, NSModel())
    return (bad ?? "", visited)
}

let oldModel = exhaustNS(repair: false, depth: 4)
if oldModel.path.isEmpty {
    failCount += 1
    print("  ✗ 修复前的模型找不到反例 —— 模型没把 B1 建出来，这条检验是空转的")
} else {
    passCount += 1
    print("  ✓ 修复前的模型能复现 B1：\(oldModel.path)")
}

let newModel = exhaustNS(repair: true, depth: 6)
if newModel.path.isEmpty {
    passCount += 1
    print("  ✓ 修复后不变式在 \(newModel.paths) 条操作路径下成立（长度 ≤6）")
} else {
    failCount += 1
    print("  ✗ 修复后仍有反例：\(newModel.path)")
}

print("")
print("【5】RuntimeState、归属判定与环境变量隔离")

// I10 RuntimeState 逐字段容错：单个坏字段绝不抹掉另一个合法字段
check("RuntimeState 单字段损坏只丢该字段，其余保留", gen: { r in
    let wantAwake = r.bool()
    let badTs = ["\"bad\"", "null", "[1]", "true", "-5", "1e999"][r.int(0, 5)]
    return (wantAwake, "{\"lidAwake\":\(wantAwake),\"lastUpdateCheckAt\":\(badTs)}")
}, shrink: { _ in [] }) { (wantAwake, json) in
    guard let st = try? JSONDecoder().decode(RuntimeState.self, from: Data(json.utf8)) else {
        return false
    }
    return st.lidAwake == wantAwake && st.lastUpdateCheckAt == 0
}

// I11 saveRuntime 成功写盘后同步 lastGoodRuntime，后续读失败不退回旧值
check("saveRuntime 同步更新 lastGoodRuntime", gen: { r in (r.bool(), Double(r.int(0, 1_000_000))) }, shrink: { _ in [] }) { (awake, ts) in
    var r = RuntimeState(); r.lidAwake = awake; r.lastUpdateCheckAt = ts
    guard saveRuntime(r) else { return false }
    // 故意写坏 runtime.json，验证 loadRuntime 返回刚提交的 r 而非旧缓存
    try? "{corrupt".write(toFile: runtimeFile, atomically: true, encoding: .utf8)
    let got = loadRuntime()
    _ = saveRuntime(r)
    return got.lidAwake == awake && got.lastUpdateCheckAt == ts
}

// I12 stripSimulationEnv 清除全部 LK_SIMULATE_* 且保留 LIDKEEP_LANG 与无关变量
check("stripSimulationEnv 只剔除仿真变量并保留 LIDKEEP_LANG", gen: { (r: inout RNG) -> [String: String] in
    var env: [String: String] = [:]
    env["LIDKEEP_LANG"] = ["zh", "en", "ja", "de"][r.int(0, 3)]
    env["PATH"] = "/usr/bin:/bin"
    env["LK_SIMULATE_BATTERY"] = "15,batt,discharging"
    env["LK_SIMULATE_LID"] = "1"
    env["LK_SIMULATE_EXTRA_\(r.int(0, 99))"] = "x"
    return env
}, shrink: { _ in [] }) { env in
    let out = stripSimulationEnv(env)
    let noSim = out.keys.allSatisfy { !$0.hasPrefix("LK_SIMULATE_") }
    return noSim && out["LIDKEEP_LANG"] == env["LIDKEEP_LANG"] && out["PATH"] == env["PATH"]
}

// I13 executablePathIsOurs 仅取决于 basename，不受父目录或无关命令名干扰
check("executablePathIsOurs 仅匹配 basename", gen: { (r: inout RNG) -> String in
    let dirs = ["/usr/bin/", "/Applications/LidKeep.app/Contents/MacOS/", "/tmp/lidkeep/", "/opt/homebrew/bin/"]
    let names = ["lidkeep", "LidKeep", "grep", "bash", "lidkeep-helper", "my_lidkeep"]
    return dirs[r.int(0, dirs.count - 1)] + names[r.int(0, names.count - 1)]
}, shrink: { _ in [] }) { path in
    let base = (path as NSString).lastPathComponent
    return executablePathIsOurs(path) == (base == "lidkeep" || base == "LidKeep")
}

print("")
if failCount == 0 {
    print("✓ \(passCount) 条不变式全部通过")
    exit(0)
} else {
    print("✗ 失败 \(failCount) 条，通过 \(passCount) 条")
    exit(1)
}
