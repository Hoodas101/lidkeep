// lidkeep —— 关屏但不睡眠（显示器熄灭，系统保持唤醒，远程可正常操控）
//
// 设计要点:
//  1. 采用「亮度归零」而非「显示器硬件睡眠」，确保屏幕共享/远程桌面仍能正常抓帧，
//     且任何按键鼠标都不会意外恢复显示（恢复完全由本程序控制）。
//  2. 黑屏期间由 caffeinate -di 持有断言（开了「关屏联动防睡眠」时升级为 -dis）：
//     这里的 -d 是**要的** —— 屏幕已被我们压黑，不该再让显示器睡眠把帧缓冲拆掉。
//     真正不能带 -d 的是合盖守护，它必须让显示器能灭（见 runNosleepDaemon）。
//  3. 以 0.5s 周期重设亮度为 0，压制环境光自动亮度。
//  4. 两种运行形态:
//     - 常驻服务(launchd): 热键 / CLI 信号 均可切换开关，开机自启
//     - 一次性 daemon:     `lidkeep off` 进入，恢复后进程退出
import Foundation
import CoreGraphics
import AppKit
import Carbon.HIToolbox
import Darwin

// MARK: - 路径
let pidFile = base + "/daemon.pid"             // 一次性 daemon
let plistFile = home + "/Library/LaunchAgents/com.lidkeep.agent.plist"
// 关屏被拒绝（电量过低 / 亮度接口不可用）时，常驻进程把原因写这里，
// 让发起命令的 CLI 能读到并明确提示用户，而不是只说「指令已发送」。
let serviceLog = base + "/service.log"
let label = "com.lidkeep.agent"

// MARK: - 防睡眠（nosleep）
// caffeinate -s 的断言按 man page 明写「仅 AC 电源有效」，所以「电池供电」和
// 「合盖」两个场景进程级断言根本无效，只能走 pmset disablesleep（需 root）。
// 于是防睡眠分为两层：
//   Level 1  零权限：caffeinate（仅 AC 时有效，覆盖空闲/显示器睡眠）
//   Level 2  需 helper（默认不安装）：pmset disablesleep（覆盖电池 + 合盖）
let nosleepStateFile = base + "/nosleep.state"      // 记录当前层级与开启时间
// 电量模拟钩子（仅测试用，与 Bar 侧同名常量保持一致的格式）。
// 守护进程由 App 拉起，拿不到 App 的环境变量，只有文件钩子才能把「合盖 + 电池 + 不睡」
// 这条最容易耗尽电量的路径真正跑通端到端测试；缺了它，守护自身的电量下限分支
// 永远只能在接电的机器上「靠读代码相信」。
let helperDir = "/Library/PrivilegedHelperTools"
let resetDaemon = "/Library/LaunchDaemons/com.lidkeep.nosleep.reset.plist"


try? fm.createDirectory(atPath: base, withIntermediateDirectories: true)

/// 转发到 Shared 的唯一实现（`appendLogLine`）。
/// 轮转（256 KiB → `.old`）与 `FileHandle` 写法原来在这里也有一份，与 Bar 的 `blog`
/// 逐字重复；两处一旦分叉，日志就会出现「谁写的那行会不会被轮转」这种查不清的差异。
func log(_ s: String) { appendLogLine(s) }

// 真实可执行文件路径（CommandLine.arguments[0] 在经 PATH 调用时不含目录）
var execBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
var execSize = UInt32(execBuf.count)
_ = _NSGetExecutablePath(&execBuf, &execSize)
let exePath = String(cString: execBuf)

// MARK: - 进程归属校验
// 仅用 kill(pid,0) 判断进程存活是不够的：进程退出后 pid 会被系统复用，
// 此时向该 pid 发 SIGUSR1 会打到无关进程上（SIGUSR1 默认动作是终止！）。
// 因此必须核对 pid 对应的**可执行文件**确实属于 lidkeep。
//
// 判定实现统一放在 Sources/Shared/Ownership.swift，Bar 与 CLI 共用同一份 ——
// 这处逻辑曾经各写一遍，结果两边都用了「在整条命令行里找子串」的写法，
// 于是「命令行里提到过这个路径」的无关进程会被误判为自家人并被 kill。
func isOurs(_ pid: Int32) -> Bool { pidIsProbablyOurs(pid) }

// MARK: - 轮询等待（比固定 usleep 可靠：慢机器上不会误判超时）
func waitUntil(timeout: TimeInterval, _ predicate: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    var delayUs: useconds_t = 5_000
    while Date() < end {
        if predicate() { return true }
        usleep(delayUs)
        if delayUs < 50_000 { delayUs = min(50_000, delayUs * 2) }
    }
    return predicate()
}

// MARK: - 配置（结构与版本号见 Sources/Shared/Config.swift，两端同一份）

/// "on"/"off"/"true"/"false" → Bool，非法值返回 nil（调用方负责报错退出）
func onOff(_ s: String) -> Bool? {
    switch s.lowercased() {
    case "on", "true", "1", "yes": return true
    case "off", "false", "0", "no": return false
    default: return nil
    }
}

/// 打印两套电源方案，并标明此刻生效的是哪一套
func printPlans(_ c: Config) {
    let onBat = batteryStatus().onBattery
    print((L("  接通电源: ") + "\(c.planAC.summary)"))
    print((L("  使用电池: ") + "\(c.planBattery.summary)"))
    print((L("  当前生效: ") + (onBat ? L("使用电池") : L("接通电源")) + L(" —— ")
           + (onBat ? c.planBattery : c.planAC).summary))
    print(L("  修改: lidkeep plan --ac --keep-awake on --lid nothing"))
}

// loadConfig() / saveConfig() / updateConfig() 见 Sources/Shared/Config.swift

// MARK: - 内屏亮度
//
// builtinDisplays / setBuiltinBrightness / builtinBrightness 已移到
// Sources/Shared/SystemState.swift —— Bar 侧消费「待恢复亮度」时用的是同一份实现，
// 分开写会出现「守护按内屏恢复、App 按全屏恢复」这类只有外接屏用户才撞得上的差异。

// MARK: - 用户通知（osascript，免授权）
//
/// 后台被拉起时（`LIDKEEP_QUIET=1`）一律不弹：这类通知由拉起方负责呈现，
/// 子进程再弹一条只会与拉起方重复。闸门拦不住这种重复 ——
/// App 每次 spawn 都是新进程，进程内的去重记忆带不过来。
//
// key 的选法与 Bar 侧 notifyUser 一致：
//   用户主动操作的结果（点了关屏、被拒、防睡眠已开启）→ key 传 nil，每次都该有反馈；
//   持续状态（缺助手降级、亮度恢复失败）→ 传稳定的语义 key，
//   否则 30 秒一轮的守卫会把同一条通知反复灌进通知中心。
func notify(_ msg: String, key: String? = nil, window: TimeInterval = notifyWindow) {
    if let k = key, !notifyGateOpen(k, window: window) {
        log("notify 已抑制（同一问题 \(Int(window / 3600)) 小时内提醒过）：\(msg)")
        return
    }
    guard !quietMode else {
        log("notify 已静默（后台拉起）：\(msg)")
        return
    }
    let safe = msg.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    _ = runCapture("/usr/bin/osascript", ["-e", "display notification \"\(safe)\" with title \"LidKeep\""])
}

// MARK: - 合盖检测
//
// SMCLid / SMCKeyData_t 已移到 Sources/Shared/SMC.swift：Bar 侧判断
// 「待恢复亮度标记能不能消费」时同样要读 MSLD，两端各留一份迟早分叉。

// MARK: - 提权助手（防睡眠 Level 2：覆盖电池与合盖）
//
// 为什么必须有它：caffeinate -s 的断言「仅 AC 电源有效」（man caffeinate 明写），
// 所以电池供电与合盖这两种防睡眠场景，进程级断言根本无效。
//
// 安全模型（吸取 Sleepless / Amphetamine 的教训，我们的约束比二者都更窄）：
//   * helper 放 /Library/PrivilegedHelperTools（root:wheel，普通用户不可写）→ 无法被替换提权
//   * sudoers 精确到「单用户 + (root) + 四个字面量参数各一条」，不接受通配
//     （Sleepless 是 <user> ALL=(root)，Amphetamine 是 %admin ALL=(ALL)，我们更窄）
//   * 默认不安装：用户显式执行 install-helper 才会装（会弹系统密码框）
//   * 开机强制复位：disablesleep 是持久全局设置，崩溃/卸载后若不复位会把系统
//     永久留在「永不睡眠」状态（本机 Amphetamine 就是活证据：SleepDisabled=1、7 天未睡眠）

/// 把脚本交给 root 执行（触发系统密码框）。脚本先落盘再执行，避免 shell 多层转义出错。
func runAsAdmin(_ scriptBody: String) -> (ok: Bool, out: String) {
    // 落在自己的状态目录（仅当前用户可写），而不是 /tmp。
    // /tmp 是全局可写目录：提权脚本放那里存在被其他进程抢先创建同名文件替换的窗口，
    // 而 osascript 随后会以 root 执行它。用私有目录消除这条提权旁路。
    let f = base + "/.install." + String(ProcessInfo.processInfo.processIdentifier) + ".sh"
    do {
        try scriptBody.write(toFile: f, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f)
    } catch { return (false, (L("无法写入临时脚本: ") + "\(error)")) }
    defer { try? fm.removeItem(atPath: f) }
    // 路径含空格（~/Library/Application Support/...），必须整体加引号再交给
    // do shell script：不加引号会被 sh 拆成「不存在的命令 + 参数」，
    // osascript 以非 0 退出、stdout 为空——旧实现只看 stdout 是否为 nil，
    // 于是静默漏装还报「安装完成」（v1.5.2 前 helper 一直没被真正升级的根因）。
    //
    // 用 AppleScript 的 `quoted form of` 而不是手工转义：手工转义只处理了 `\` 与 `"`，
    // 而这个参数最终会被 sh 再解析一层，家目录里带单引号（O'Brien 这类名字）时整条命令被截断，
    // 症状同样是「静默漏装还报成功」。quoted form of 生成的是 sh 层的正确单引号转义。
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "do shell script quoted form of \"\(appleScriptStringLiteral(f))\" with administrator privileges"]
    p.standardInput = FileHandle.nullDevice
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (false, (L("无法启动 osascript: ") + "\(error)")) }
    // 必须先读再等：管道缓冲写满会让子进程卡死在 write 上
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    // 以退出码判定成败；输出只用于展示（osascript 的报错文本在 stderr，已合并进来）
    return (p.terminationStatus == 0, out.isEmpty ? (p.terminationStatus == 0 ? L("完成") : L("授权失败或被取消")) : out)
}

/// 把一个字符串安全地嵌进 AppleScript 的双引号字面量里。
/// AppleScript 字符串里 `\` 与 `"` 都要转义；换行也必须处理，否则字面量提前结束。
private func appleScriptStringLiteral(_ s: String) -> String {
    var out = ""
    for ch in s {
        switch ch {
        case "\\": out += "\\\\"
        case "\"":  out += "\\\""
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:   out.append(ch)
        }
    }
    return out
}

// MARK: - 防睡眠状态

struct NosleepInfo { var level = "caffeinate"; var since = Date(); var systemOn = false }

func nosleepPid() -> Int32? {
    // 归属校验不能省：pid 被系统复用后发信号会打到无关进程上
    guard let s = try? String(contentsOfFile: nosleepPidFile, encoding: .utf8),
          let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)),
          kill(pid, 0) == 0, isOurs(pid) else { return nil }
    return pid
}

/// 当前还活着的、属于本程序的 nosleep 守护。**不只**看 pid 文件——
/// 正因为「pid 文件只有一个、进程可以有很多」才出过事，见 takeOverStaleDaemons。
///
/// 枚举走进程内的 `allPids()`，**不要换成 spawn `pgrep`**：exec 被策略拒掉时会静默返回空，
/// 于是「一个守护都没有」和「根本没看成」变成同一个结果，所有守卫一起空转。
func ourDaemonPids() -> [Int32] {
    let me = ProcessInfo.processInfo.processIdentifier
    var res: [Int32] = []
    for pid in allPids() where pid != me {
        // 顺序有讲究：先按可执行文件筛（最严，也最便宜），只有自家二进制才去读命令行。
        // 反过来会对系统里每个进程都读一遍 argv —— 既慢（每个都要分配 KERN_PROCARGS2 全量缓冲）
        // 又没必要，而这一步的唯一目的是「准备 kill」，本来就该以归属为准入。
        guard pidIsOurExecutable(pid) else { continue }                            // 归属
        guard procCommandLine(pid).contains("nosleep-daemon") else { continue }    // 角色
        res.append(pid)
    }
    return res
}

/// 收掉遗留守护，返回收掉的数量。`keeping` 指定的那个（通常是 pid 文件认可的在跑守护）会保留。
///
/// 为什么必须有这道守卫：守护启动时会把自身 pid 写进 `nosleep.pid`。只要允许两个实例
/// 并存，后启动的那个就会把先启动的 pid 覆盖掉 —— 先启动的从此既不在 pid 文件里、
/// 也没人认领，`nosleep off` 永远找不到它，它会一直持有 `caffeinate -is`，
/// 于是这台机器再也睡不着，而用户在界面上看到的是「防睡眠已关闭」。
/// 本机实测残留过 5 个（最早一个是四天前已删除的 blankscreen 留下的）。
///
/// 先 SIGTERM 再等：守护收到信号会走正常收尾（恢复内屏亮度、复位 disablesleep），
/// SIGKILL 只留给赖着不走的，那条路径上的收尾由下次启动的 recoverStaleNosleep 兜底。
@discardableResult
func takeOverStaleDaemons(graceful: TimeInterval = 5.0, keeping keepPid: Int32? = nil) -> Int {
    let stale = ourDaemonPids().filter { $0 != keepPid }
    guard !stale.isEmpty else { return 0 }
    for pid in stale {
        log(L("nosleep: 收掉遗留的守护进程 pid=") + "\(pid)")
        kill(pid, SIGTERM)
    }
    _ = waitUntil(timeout: graceful) { stale.allSatisfy { kill($0, 0) != 0 } }
    for pid in stale where kill(pid, 0) == 0 {
        log(L("nosleep: 守护 pid=") + "\(pid)" + L(" 未响应停止指令，强制结束"))
        kill(pid, SIGKILL)
    }
    return stale.count
}

func nosleepInfo() -> NosleepInfo? {
    guard nosleepPid() != nil,
          let s = try? String(contentsOfFile: nosleepStateFile, encoding: .utf8) else { return nil }
    let p = s.split(separator: "|").map(String.init)
    var i = NosleepInfo()
    if p.count >= 1 { i.level = p[0] }
    if p.count >= 2, let t = Double(p[1]) { i.since = Date(timeIntervalSince1970: t) }
    if p.count >= 3 { i.systemOn = p[2] == "1" }
    return i
}

/// 第三方防睡眠持有者：远控类软件（UURemote / ToDesk / 向日葵等）以 root 周期性
/// 写入 pmset disablesleep=1 保持远程会话可用——它们与本程序共享这一个全局开关。
/// 本机实测（UURemoteHelper，root XPC）：无 sudo 记录、约 1-2 分钟节奏重写。
/// 检测到它们在跑时，「无守护 + 开关开着」不算本程序的残留：复位只会互相打架
/// （我们关→它再开→doctor 永远报红），应共存并如实告知用户。
func thirdPartySleepHolder() -> String? {
    let names = ["UURemote", "ToDesk", "SunloginClient", "SunloginAword", "OrayRemote",
                 "TeamViewer", "AnyDesk", "RustDesk", "rustdesk", "Parsec", "Splashtop"]
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return nil }
    var pids = [pid_t](repeating: 0, count: Int(count) + 64)
    let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
    let total = Int(bytes) / MemoryLayout<pid_t>.stride
    var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    for i in 0..<total {
        let pid = pids[i]
        guard pid > 1 else { continue }
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { continue }
        let path = String(cString: buf)
        for n in names where path.contains(n) { return n }
    }
    return nil
}

/// 清理残留：守护进程已死但 disablesleep 仍开着时，必须复位。
/// 这是“卸载/崩溃后系统永不睡眠”的唯一补救通道（开机 LaunchDaemon 之外的第二道防线）。
/// 不要求先有状态文件：残留也可能来自外部（其他工具写入、状态文件被清理等），
/// 只要「没有我们的守护在跑 + 系统级开关仍开着」就该复位——doctor 对同一状态的
/// 判定口径也是如此，不能出现「doctor 报错、推荐的修复命令却不生效」的自相矛盾。
/// 例外：远控软件在持有该开关时（见 thirdPartySleepHolder）绝不复位。
func recoverStaleNosleep() {
    // 「有没有守护在跑」不能只看 pid 文件：pid 文件可能被后来者覆盖、也可能被手删，
    // 而守护还活着。只看文件就会把活着的守护所依赖的 disablesleep 复位掉——
    // 用户看到的是一切正常，实际「合盖不睡」已经静默失效。
    guard nosleepPid() == nil, ourDaemonPids().isEmpty else { return }
    try? fm.removeItem(atPath: nosleepPidFile)
    try? fm.removeItem(atPath: nosleepStateFile)
    guard helperInstalled(), systemSleepDisabled() == true else { return }
    if let app = thirdPartySleepHolder() {
        log((L("nosleep: disablesleep 开启但无本程序守护；检测到远控软件 ") + "\(app)" + L(" 在运行，判定为其持有（保持远程可用），不复位")))
        return
    }
    _ = helperExec("off")
    // 回读校验，别信「命令发出去了」。
    // helperExec 装了但 sudo 授权失效时返回 nil，而「返回 nil」不等于「开关还是开的」——
    // 也可能本来就已被别的路径关掉。判据统一取**真实状态**（普通权限就能读），
    // 只有确认关掉了才说复位成功。这里报成功而实际还开着，用户会以为机器能睡了，
    // 而它挂着 disablesleep 一路不睡 —— 恰是「界面说没事、实际有事」那一类。
    switch systemSleepDisabled() {
    case true?:
        log(L("nosleep: disablesleep 复位失败，系统仍不会睡眠（提权助手授权可能已失效，重装可修复）"))
    case false?:
        log(L("nosleep: 检测到 disablesleep 仍开启但无守护进程，已自动复位"))
    case nil:
        // 读不到状态 ≠ 复位成功。既不能宣称成功（用户会以为机器能睡了），
        // 也不能宣称失败（会误报一个不存在的故障）。说清楚「不知道」。
        log(L("nosleep: 无法读取 disablesleep 状态，复位结果未知（请用 `lidkeep doctor` 复核）"))
    }
}

// MARK: - 提权助手资产（内嵌为唯一真相源）
//
// 资产内嵌在二进制里，而不是随包附带散文件：CLI 可能被拷到任何位置，
// 依赖同目录文件会让它换个地方就失效。packaging/helper/ 下的同名文件由
// `lidkeep nosleep write-assets` 生成，便于人工审计与 CI 校验一致性。

let helperScript = #"""
#!/bin/sh
# com.lidkeep.pmset —— 以 root 执行的极窄权限助手
#
# 存在的唯一理由：caffeinate -s 的断言仅在 AC 电源下有效（见 man caffeinate），
# 因此「电池供电」与「合盖」两种防睡眠场景无法用进程级断言实现，
# 只能求助于 pmset disablesleep 这个全局开关，而它需要 root。
#
# 安全约束（任意一条被破坏都必须视为漏洞）：
#   1. 本文件必须是 root:wheel 且权限 0755；目录 /Library/PrivilegedHelperTools
#      同样为 root:wheel —— 普通用户无法改写脚本内容。
#   2. sudoers 中精确列出「单用户 + (root) + 每个参数各一条」，不接受通配。
#   3. 只接受 on / off / status / detect 四个字面量，其他一律 exit 2。
#   4. 绝不接受路径或数值参数，杜绝 pmset 被借去改其他设置。
#   5. 引入持有者记账（见下方 OWNDIR）：关屏联动与手动防睡眠可能同时依赖这个
#      唯一的全局开关，任一方停止时只注销自己，绝不关掉别人正依赖的防睡眠。

set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

PMS=/usr/bin/pmset
LOG_TAG=com.lidkeep.pmset

# 持有者目录（root:wheel，普通用户不可写）。
#
# 为什么需要它：disablesleep 是**一个**全局开关，但可能有多个持有者同时依赖它
# —— 例如「关屏联动防睡眠」和「手动 nosleep 守护」各自独立启停。没有持有者记账时，
# 任何一方关闭都会顺手把另一方的防睡眠也关掉（互相踩踏）。
#
# 记账放在 root 拥有的目录里，普通用户无法伪造持有者来阻止复位。
OWNDIR=/var/db/lidkeep-nosleep

# 找到真正的调用者 pid：本脚本的祖先链是 helper -> sudo -> 调用者。
# 逐级上溯并跳过 sudo 自身，取第一个非 sudo 的进程。
#
# ps 被限时 ppid 取不到、循环中断，返回空 —— 这是调用方唯一能观测到的信号。
# 所以三个分支（on / off / detect）都必须区分「没取到 pid」与「取到了 pid 0」，
# 不能一律当成「没有调用者」：那会让 on 少记一次账、off 少销一次账。
caller_pid() {
    p=$$
    i=0
    while [ $i -lt 6 ]; do
        p=$(/bin/ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ') || return 0
        [ -n "$p" ] || return 0
        case "$(/bin/ps -o comm= -p "$p" 2>/dev/null)" in
            *sudo*) i=$((i+1)); continue ;;
            *) echo "$p"; return 0 ;;
        esac
    done
}

# 清理已失效的持有者：进程已退出，或 pid 已被系统复用给别的程序。
# 不清会让崩溃残留的持有者把系统永久留在「永不睡眠」状态——这是同类工具最常见的翻车方式。
#
# 判据必须是「这个 pid 还活着吗」，而不是「ps 说它叫什么」。
# 原实现是 `case "$(ps -o comm= -p $opid)" in *lidkeep*|*)`，而 ps 在受限环境下
# 会返回空字符串（setuid 程序可能被拒），于是 case "" 落进 *) 分支把**每一个**
# 持有者都删掉 —— 计数归零 → 下一个 off 直接 disablesleep 0，
# 把仍在运行的守护所依赖的防睡眠一并关掉。这与 SystemState.swift 里
# 「受限环境 ps 会被拒，读状态必须走无权限通道」那段注释自相矛盾。
#
# 现在改成两步：先用 kill -0 判断存活（无权限需求），只有确认还活着才去看进程名；
# 而进程名读不出来时一律**保留** —— 误留一个持有者只是多保持一会儿防睡眠，
# 误删会让别人正在跑的任务失去防睡眠，后者不可逆。
prune_owners() {
    [ -d "$OWNDIR" ] || return 0
    for f in "$OWNDIR"/*; do
        [ -e "$f" ] || continue
        opid=${f##*/}
        case "$opid" in ''|*[!0-9]*) rm -f "$f"; continue ;; esac
        # 进程不在了才删。这是唯一在「ps 被拒」时依然成立的判据。
        /bin/kill -0 "$opid" 2>/dev/null || { rm -f "$f"; continue; }
        # 还活着：查它是不是我们家的进程。查不出来就当是自己人，保守保留。
        comm=$(/bin/ps -o comm= -p "$opid" 2>/dev/null | tr -d ' ')
        [ -n "$comm" ] || continue
        case "$comm" in
            *lidkeep*|*LidKeep*) ;;
            *) rm -f "$f" ;;
        esac
    done
    return 0
}

owner_count() {
    n=$(/bin/ls -A "$OWNDIR" 2>/dev/null | /usr/bin/wc -l | /usr/bin/tr -d ' ')
    echo "${n:-0}"
}

usage() {
    echo "usage: com.lidkeep.pmset on|off|status|detect" >&2
    exit 2
}

[ $# -eq 1 ] || usage

case "$1" in
    on)
        # disablesleep 未文档化：在部分系统上可能已被移除。
        # 失败必须让调用方看得见（非 0 退出码），不能静默降级。
        if ! "$PMS" disablesleep 1 2>/dev/null; then
            echo "$LOG_TAG: 'pmset disablesleep 1' 失败（该选项可能已被移除）" >&2
            exit 1
        fi
        prune_owners
        /bin/mkdir -p "$OWNDIR" 2>/dev/null && /bin/chmod 700 "$OWNDIR"
        c=$(caller_pid)
        if [ -n "$c" ]; then
            : > "$OWNDIR/$c" 2>/dev/null
        else
            # 记账失败但开关已经开了：这条持有者下次 off 时销不掉，
            # owner_count 会一直把它算进去 —— 结果是「别人关了防睡眠也不复位」，
            # 比误关更隐蔽。明确告警，让调用方能提示用户手动 reset。
            echo "$LOG_TAG: 警告：无法确定调用者 pid，本次开启未记账；如需复位请手动执行 pmset disablesleep 0" >&2
        fi
        echo "on"
        ;;
    off)
        # 只注销自己。还有其他持有者在用时绝不能复位——那会把别人正依赖的防睡眠关掉。
        prune_owners
        c=$(caller_pid)
        if [ -n "$c" ]; then rm -f "$OWNDIR/$c" 2>/dev/null; fi
        if [ "$(owner_count)" = "0" ]; then
            "$PMS" disablesleep 0 >/dev/null 2>&1
        fi
        echo "off"
        ;;
    status)
        v=$("$PMS" -g 2>/dev/null | awk '/SleepDisabled/{print $2}')
        echo "${v:-0}"
        ;;
    detect)
        # 只读探测：报告当前值 + 本进程是否有写入权限。
        #
        # 不能用「写一次看退出码」来判定支持性 —— 实测在非 root 下
        # `pmset disablesleep 0` 退出码为 0 却并未生效（读回值不变），
        # 照退出码判定会得出「支持」的错误结论。
        # 同理，这里绝不能真的写入：本机若被其他工具设了 disablesleep=1，
        # 探测顺手改成 0 会破坏别人的状态（写入应由显式开启去做）。
        v=$("$PMS" -g 2>/dev/null | awk '/SleepDisabled/{print $2}')
        prune_owners
        n=$(owner_count)
        if [ "$(/usr/bin/id -u)" = "0" ]; then
            echo "root:current=${v:-0} owners=$n"
        else
            echo "user:current=${v:-0} owners=$n"
        fi
        ;;
    *)
        usage
        ;;
esac
"""#

let resetPlist = #"""
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!--
  com.lidkeep.nosleep.reset —— 开机时把 disablesleep 复位为 0。

  为什么必须有它：
  pmset disablesleep 是**持久**的全局设置，写入后即使进程被 SIGKILL 也仍然生效。
  这意味着崩溃、强退、卸载都可能把系统留在「永不睡眠」状态，且用户无从察觉。

  本 LaunchDaemon 只在开机瞬间执行一次（KeepAlive=false，跑完即退），
  保证每次启动都从干净状态开始；随后由用户显式开启防睡眠。
  它不是常驻 root 进程，攻击面极小。
-->
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.lidkeep.nosleep.reset</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/pmset</string>
        <string>disablesleep</string>
        <string>0</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
</dict>
</plist>
"""#

/// sudoers：精确到「单用户 + 仅 root + 四个字面量参数各一条」。
/// 比 Sleepless 的 `<user> ALL=(root)` 与 Amphetamine 的 `%admin ALL=(ALL)` 都更窄。
func sudoersBody(_ user: String) -> String {
    let lines = ["on", "off", "status", "detect"]
        .map { "\(user) ALL=(root) NOPASSWD: \(helperPath) \($0)" }
    return lines.joined(separator: "\n") + "\n"
}

/// 分段拼接而非一个整段多行字符串：heredoc 的终止符必须顶格才能被 shell 识别，
/// 而 Swift 多行字符串会整体剥离缩进，直接写在一起会让终止符带上前导空格而失效。
func installHelperScript(_ user: String) -> String {
    let part1 = """
    #!/bin/sh
    set -e
    H="\(helperPath)"
    S="\(sudoersPath)"
    D="\(resetDaemon)"

    /bin/mkdir -p \(helperDir)
    /bin/cat > "$H" <<'LIDKEEP_HELPER_EOF'
    """
    let part2 = """
    LIDKEEP_HELPER_EOF
    /usr/sbin/chown root:wheel "$H"; /bin/chmod 755 "$H"

    /bin/cat > "$S" <<'LIDKEEP_SUDOERS_EOF'
    """
    let part3 = """
    LIDKEEP_SUDOERS_EOF
    /usr/sbin/chown root:wheel "$S"; /bin/chmod 440 "$S"

    # 写坏 sudoers 会让整台机器无法提权，所以必须先校验；失败立即回滚。
    if ! /usr/sbin/visudo -c -f "$S" >/dev/null 2>&1; then
        /bin/rm -f "$S"
        echo "错误：sudoers 语法校验失败，已回滚" >&2
        exit 1
    fi

    /bin/cat > "$D" <<'LIDKEEP_PLIST_EOF'
    """
    let part4 = """
    LIDKEEP_PLIST_EOF
    /usr/sbin/chown root:wheel "$D"; /bin/chmod 644 "$D"

    echo "installed"
    """
    // 每段之间必须显式插入换行：Swift 多行字符串会吃掉结尾换行，
    // 而内嵌资产的 raw string 同样不以换行结尾。少了换行，heredoc 的终止符会与
    // 内容首行挤在同一行，导致 heredoc 整体失效（内容被当成命令参数）。
    return part1 + "\n" + helperScript + "\n" + part2 + "\n"
         + sudoersBody(user) + part3 + "\n" + resetPlist + "\n" + part4
}

/// 卸载顺序很关键：先复位 disablesleep，再删 helper。
/// 反过来的话，一旦 helper 被删就再也无法复位，系统会被永久留在「永不睡眠」状态
/// ——这正是同类工具最常见的翻车方式。
func uninstallHelperScript() -> String {
    """
    #!/bin/sh
    /usr/bin/pmset disablesleep 0 2>/dev/null || true
    /bin/launchctl bootout system/com.lidkeep.nosleep.reset 2>/dev/null || true
    /bin/rm -rf /var/db/lidkeep-nosleep
    /bin/rm -f \(resetDaemon)
    /bin/rm -f \(sudoersPath)
    /bin/rm -f \(helperPath)
    echo "uninstalled"
    """
}

// MARK: - 防睡眠守护进程

var nosleepStopFlag = false   // 信号处理只置位，收尾在主循环做（AppKit 下 GCD 交付不可靠）

func runNosleepDaemon(timeout: TimeInterval?, wantSystem: Bool, lidTimeout: TimeInterval?) -> Never {
    // 单实例守卫，必须放在最前面、且在写 pid 之前：
    // 两个守护并存 = 后者覆盖前者的 pid = 前者永远关不掉、永久持有防睡眠断言。
    // 放在这里而不是只放在 spawnNosleepDaemon，是因为守护也可能被直接拉起。
    // 宽限期取 3s：父进程在等我们写 pid，收尾拖太久会让它误判「启动失败」。
    _ = takeOverStaleDaemons(graceful: 3.0)
    // 新守护 = 新的合盖周期：清掉上一轮「超时已放开」的交接标记。
    // 不清的话，用户重新开启「合盖不睡」后，巡检仍会被那个残留标记挡住。
    clearLidTimeoutFired()
    let cfg = loadConfig()
    let myPid = ProcessInfo.processInfo.processIdentifier
    var systemOn = false
    var caff: Process?
    var stopped = false

    // MARK: 合盖 → 熄灭内屏（v1.5.2）
    //
    // disablesleep 只阻止睡眠：合盖后 macOS 不会替我们关掉内屏背光，屏幕在包里
    // 一直亮着。守护进程持有 disablesleep 的同时，也由它负责合盖熄屏——
    // 守护退出（电量下限 / 超时 / 手动 off）时一并恢复亮度，不留黑屏残局。
    let lidSMC = SMCLid()
    var lidMonitorOn = false        // SMC 可读才启用（台式机 / 虚拟机自动禁用）
    var lidDimmed = false           // 当前处于「已合盖 · 内屏已熄灭」状态
    var lidSaved: Float = 0.5       // 合盖前的内屏亮度
    var lidCloseStreak = 0          // 连续读数滤波：连续两次合盖才动作，防抖动误判
    var lidFailStreak = 0           // SMC 连续读取失败次数（用于避免刷屏）
    var lidPinTimer: Timer?
    var lidWakeObserver: NSObjectProtocol?
    var lidClosedSince: Date?       // 本次合盖的起始时刻：合盖超时**从这里**起算
    var lidOnCommandFired = false   // 本次合盖周期是否已执行过 lidOnCommand（保证与 off 成对）

    /// 以当前用户权限执行用户在配置里写的合盖命令。
    ///
    /// 四处刻意为之：
    ///   * 经 `/bin/sh -c` 执行，命令作为**单个** argv 传入，不会被外层再解析一遍；
    ///   * 显式补 PATH —— 守护由 App 拉起，继承来的 PATH 未必含 /opt/homebrew/bin，
    ///     用户写的 `ollama stop` 这类命令会「明明装了却找不到」；
    ///   * 丢掉 LIDKEEP_QUIET，那是本程序自己的开关，不该泄漏进用户的命令环境；
    ///   * 丢掉 LK_SIMULATE_* 测试钩子（见 stripSimulationEnv）。用户的合盖命令里
    ///     若恰好调用了 lidkeep 自身，带着钩子会让那条命令跑在伪造的合盖状态下。
    ///     这也是「与用户在终端敲一条等价」唯一的刻意偏差 —— 偏差方向是**更安全**。
    ///
    /// 30 秒上限：命令卡住不能把守护的主循环一起拖住 —— 那个循环还管着电量守卫与熄屏。
    /// 命令以用户权限运行，与用户自己在终端敲一条等价；绝不流经提权助手。
    func runLidCommand(_ cmd: String, phase: String) {
        let c = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return }
        var env = stripSimulationEnv(ProcessInfo.processInfo.environment)
        env["PATH"] = "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env.removeValue(forKey: "LIDKEEP_QUIET")
        let st = sh("/bin/sh", ["-c", c], timeout: 30, env: env)
        if st == -1 {
            log("lid: \(phase)命令超过 30 秒未结束，已终止：\(c)")
        } else {
            log("lid: \(phase)命令已执行 exit=\(st)：\(c)")
        }
    }

    /// 读合盖状态，并在连接失效时自愈重连一次。
    ///
    /// 为什么需要它：系统睡眠/唤醒后，SMC 的 IOService 连接常常失效，此后
    /// lidClosed() 一直返回 nil。早先的实现直接 return，既不熄屏也不留任何
    /// 日志 —— 用户看到的就是「合盖后屏幕一直亮着」，而排查时日志干干净净。
    func lidClosedHealing() -> Bool? {
        if let v = lidSMC.lidClosed() { lidFailStreak = 0; return v }
        lidSMC.close()
        if lidSMC.open(), let v = lidSMC.lidClosed() {
            lidFailStreak = 0
            log(L("lid: SMC 连接已重建（系统睡眠唤醒后连接会失效，已自动恢复）"))
            return v
        }
        lidFailStreak += 1
        // 每次失败都写日志会在长夜里刷爆日志，只记首次与之后每分钟一次
        if lidFailStreak == 1 || lidFailStreak % 120 == 0 {
            log(L("lid: SMC 读取失败且重连未成功，合盖熄屏暂时不可用"))
        }
        return nil
    }

    func lidRestoreBrightness(_ retryLog: String) {
        let target = lidSaved
        lidPinTimer?.invalidate(); lidPinTimer = nil
        if setBuiltinBrightness(target) { return }
        for i in 0..<5 {
            usleep(UInt32(120_000 * (i + 1)))
            if setBuiltinBrightness(target) { return }
        }
        log(retryLog)
    }

    /// immediate=true 时跳过防抖（系统唤醒后调用：此时盖子已合上一段时间，
    /// 再等两轮轮询就等于把「屏幕亮着」又延长了两秒）。
    func checkLid(immediate: Bool = false) {
        guard lidMonitorOn, !stopped else { return }
        guard let closed = lidClosedHealing() else { return }
        if closed {
            // 合盖时刻与「要不要熄屏」无关：合盖超时从它起算，所以它记在熄屏判断之前。
            // 用户关掉熄屏只是不要动屏幕，不是不要合盖超时与合盖命令这两件事。
            if lidClosedSince == nil { lidClosedSince = Date() }
            lidCloseStreak += 1

            // 先熄屏，再跑用户的命令 —— 顺序不能反。sh() 是阻塞调用，命令最多占满
            // 30 秒上限，它跑的时候这个主循环（连同 2 秒一次的压制环境光定时器）
            // 全都停着。若把命令放在前面，「盖子已经合上」到「屏幕真的黑」之间就会
            // 多出整段命令执行时间，用户看到的是盖着盖子还亮着屏 —— 正是这个功能
            // 要消灭的那一幕。
            var screenSettled = !blackoutOn || lidDimmed
            if blackoutOn, !lidDimmed, (lidCloseStreak >= 2 || immediate) {
                let cur = builtinBrightness()
                lidSaved = cur > 0.001 ? cur : 0.5
                if setBuiltinBrightness(0.0) {
                    lidDimmed = true
                    log((L("lid: 检测到合盖，内屏已熄灭（原亮度 ") + "\(lidSaved)" + L("，机器保持运行；外接屏不受影响）")))
                    let p = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
                        if lidDimmed { setBuiltinBrightness(0.0) }   // 压制环境光自动亮度
                    }
                    RunLoop.main.add(p, forMode: .common)
                    lidPinTimer = p
                } else {
                    log(L("lid: 已合盖但内屏亮度设置失败（DisplayServices 不可用？），本机屏幕将继续点亮"))
                }
                // 试过就算数：熄屏失败也不该把用户的命令永远压着不发，那会变成
                // 「命令时灵时不灵」——比晚几秒执行难查得多。
                screenSettled = true
            }
            if screenSettled, !lidOnCommandFired {
                lidOnCommandFired = true
                runLidCommand(loadConfig().lidOnCommand, phase: L("合盖"))
            }
        } else {
            lidCloseStreak = 0
            // 用局部变量记住「上一轮确实处于合盖」，而不是看 lidDimmed：
            // 关掉熄屏时 lidDimmed 恒为 false，靠它会漏掉 off 命令的执行。
            let wasClosed = lidClosedSince != nil
            lidClosedSince = nil
            if lidDimmed {
                lidDimmed = false
                log((L("lid: 检测到开盖，恢复内屏亮度 ") + "\(lidSaved)"))
                lidRestoreBrightness(L("lid: 错误：内屏亮度恢复失败，请手动调整亮度"))
            }
            if wasClosed, lidOnCommandFired {
                lidOnCommandFired = false
                runLidCommand(loadConfig().lidOffCommand, phase: L("开盖"))
            }
        }
    }

    /// 合盖超时：**从合盖那一刻**起算（见 lidClosedSince 的赋值处）。
    /// 到点主动放开，让 Mac 回到默认睡眠行为 —— 这是「合盖保持唤醒忘了关，
    /// 机器在包里跑一整夜」的唯一兜底。
    func checkLidTimeout() {
        guard !stopped, let t = lidTimeout, t > 0, let since = lidClosedSince else { return }
        guard Date().timeIntervalSince(since) >= t else { return }
        let m = (L("合盖已满 ") + timeoutText(t) + L(" 秒，自动放开让 Mac 睡眠"))
        log(m)
        // 落交接标记：巡检发现「方案要求合盖不睡、守护却没跑」会在 15 秒内重拉，
        // 不挡的话这次放开会被当场撤销，用户看到的是「设了时限却从不生效」。
        markLidTimeoutFired()
        stop(m, notifyUser: true)
        exit(0)
    }

    func stop(_ reason: String, notifyUser: Bool) {
        guard !stopped else { return }
        stopped = true
        // 系统级开关是持久的，退出前必须显式复位，否则系统再也不会睡眠
        if systemOn {
            _ = helperExec("off")
            // 与 recoverStaleNosleep 同一口径：回读真实状态再说话。
            // 守卫已经确认「之前确实是开的」，所以这里读到的仍是「开」只能是复位没成功。
            switch systemSleepDisabled() {
            case true?:
                log(L("nosleep: disablesleep 复位失败，系统仍不会睡眠（提权助手授权可能已失效，重装可修复）"))
            case false?:
                log(L("nosleep: 已复位 disablesleep=0"))
            case nil:
                log(L("nosleep: 无法读取 disablesleep 状态，复位结果未知（请用 `lidkeep doctor` 复核）"))
            }
        }
        // 守护退出时内屏若还处于合盖熄灭状态，**不能**照旧把亮度调回去：
        // 盖子还合着，恢复亮度等于点亮一块合着的内屏。若系统又因第三方防睡眠断言
        // （远控软件、互联服务很常见）无法入睡，这一亮就是整夜 —— 本机实测踩到过。
        // 于是把目标亮度落盘，交给下一个 LidKeep 进程在确认开盖后恢复。
        if lidDimmed {
            lidDimmed = false
            lidClosedSince = nil
            if lidClosedHealing() == true {
                lidPinTimer?.invalidate(); lidPinTimer = nil
                writePendingBrightness(lidSaved)
                log((L("lid: 守护退出时仍处合盖，内屏保持熄灭（待恢复亮度 ") + "\(lidSaved)" + L(" 已留给 App 在开盖后恢复）")))
            } else {
                log((L("lid: 守护退出，恢复内屏亮度 ") + "\(lidSaved)"))
                lidRestoreBrightness(L("lid: 错误：退出时内屏亮度恢复失败，请手动调整亮度"))
            }
        }
        // 成对收尾：本次合盖周期若执行过 lidOnCommand，退出时必须把 off 那条跑掉，
        // 否则用户用来「合盖暂停、开盖恢复」的成对命令会缺一半（实测就是机器一直不睡）。
        //
        // 先记一行「开始执行」。这条路径最长可占 30 秒，而本进程被别人 SIGTERM 掉时，
        // 对方通常只等几秒就升级成 SIGKILL（takeOverStaleDaemons 的宽限期只有 3-5 秒），
        // 命令会被拦腰截断。此时若日志里只有「已执行」没有「开始执行」，事后分不清
        // 「根本没跑」和「跑一半被打断」—— 少了这一行，截断就是静默失败。
        if lidOnCommandFired {
            lidOnCommandFired = false
            let offCmd = loadConfig().lidOffCommand
            if !offCmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                log(L("lid: 开始执行退出命令（最长 30 秒；若本行之后没有完成行，说明进程被强制结束了）"))
            }
            runLidCommand(offCmd, phase: L("停止"))
        }
        if let ob = lidWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(ob)
            lidWakeObserver = nil
        }
        lidSMC.close()
        caff?.terminate(); caff = nil
        try? fm.removeItem(atPath: nosleepPidFile)
        try? fm.removeItem(atPath: nosleepStateFile)
        log((L("nosleep 停止：") + "\(reason)"))
        if notifyUser { notify((L("已停止防睡眠：") + "\(reason)")) }
    }

    // Level 1：进程级断言（零权限）。-w 保证本进程一旦退出 caffeinate 自动回收，杜绝孤儿。
    //
    // 注意这里是 -is 而不是 -dis：-d 的语义是「阻止显示器睡眠」，与合盖熄屏
    // 直接冲突 —— 合盖时 macOS 正要关掉显示器，却被这条断言挡住，屏幕就一直
    // 亮着。我们要阻止的是**系统**睡眠（由 -i/-s 与 disablesleep 负责），
    // 显示器该不该灭由本程序用亮度主动控制。
    let c = Process()
    c.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
    c.arguments = ["-is", "-w", String(myPid)]
    try? c.run()
    caff = c

    // Level 2：系统级开关（需 helper），覆盖电池 + 合盖。失败则降级但必须让用户知道。
    var level = "caffeinate"
    if wantSystem {
        if let r = helperExec("on"), r == "on", systemSleepDisabled() == true {
            systemOn = true
            level = "system"
            log(L("nosleep: 系统级防睡眠已开启（disablesleep=1），覆盖电池与合盖"))
        } else {
            log(L("nosleep: 系统级防睡眠不可用，降级为 caffeinate（仅 AC 有效）"))
            // 持续状态，走闸门。App 拉起本守护时带 LIDKEEP_QUIET（不弹），
            // 所以这条只会弹在用户手动 `nosleep on --system` 的路径上 ——
            // 而那正是用户反复重试的场景：降级了、没达到预期、再敲一次。
            // 缺助手不会自己变好，不去重就是每敲一次灌一条。
            notify(L("防睡眠降级为「仅电源适配器」：提权助手不可用，电池与合盖仍会睡眠"),
                   key: "helper-missing")
        }
    }

    // 状态文件在本进程内的**唯一写入口**。降级时必须重写：`status`、菜单栏与 App 巡检
    // 判断「现在是什么层级」都只读这个文件，守护自己知道失效而外面不知道，
    // 就是三方一致地说「合盖不睡已开启」、实际挡不住合盖。
    let startedAt = Date().timeIntervalSince1970
    func writeState(level: String, systemOn: Bool) {
        try? "\(level)|\(startedAt)|\(systemOn ? 1 : 0)"
            .write(toFile: nosleepStateFile, atomically: true, encoding: .utf8)
    }

    try? String(myPid).write(toFile: nosleepPidFile, atomically: true, encoding: .utf8)
    writeState(level: level, systemOn: systemOn)
    log((L("nosleep 启动 pid=") + "\(myPid)" + L(" 层级=") + "\(level)"))

    // 系统级开关的持续复核：`pmset` 可以 exit 0 却毫无效果。
    //
    // 形态（Insomnia 作者在另一台机器上实测记录）：另一个 keep-awake 工具的 root
    // LaunchDaemon 每 2 秒跑一次 `disablesleep 0`，于是开启时回读是 1、两秒后是 0，
    // 合盖在会话中途睡眠 —— 而日志里已经写着「系统级防睡眠已开启」。
    //
    // 开启那一刻的读数不能证明它一直有效，所以这里周期复核：
    // 发现被改回就重新开启；重开也失败才认定失效。日志只记第一次，避免每 10 秒刷一行。
    //
    // 为什么不用「开启后同步等 N 秒再读」：本函数是守护进程的启动路径，父进程
    // 只有 3 秒宽限期等 pid 文件，同步等待会让它误判启动失败。黑屏路径同理 ——
    // 等几秒等于让一块合着的屏幕亮着几秒。周期复核不占任何人的关键路径。
    if systemOn {
        var revertLogged = false
        let watch = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
            guard systemOn else { return }
            // 只有**确认读到 0** 才当作被改回；nil（读不出）不误判，也不做动作。
            guard systemSleepDisabled() == false else { return }
            if let r = helperExec("on"), r == "on", systemSleepDisabled() == true {
                if !revertLogged {
                    revertLogged = true
                    log(L("nosleep: 系统级开关曾被外部改回，已重新开启"))
                }
            } else {
                if !revertLogged {
                    revertLogged = true
                    log(L("nosleep: 系统级开关被外部改回且无法恢复，电池与合盖防睡眠已失效"))
                }
                systemOn = false
                // 必须同时改写状态文件。它是 `status`、菜单栏、App 巡检判断层级的
                // **唯一**依据：只翻内存里的标志，外面读到的仍是启动那一刻的
                // 「system|…|1」，于是三方一起说「合盖不睡已开启」，而实际挡不住合盖。
                // 改完之后 App 的巡检会在下一轮把它重建成系统级（或按退避重试）。
                writeState(level: "caffeinate", systemOn: false)
            }
        }
        RunLoop.main.add(watch, forMode: .common)
    }

    // 合盖检测启用：SMC 读得到 MSLD 才开（笔记本）。台式机 / 虚拟机读不到，静默禁用。
    // LK_SIMULATE_LID_CLOSED 存在时无条件启用（冒烟测试驱动熄屏/恢复路径）。
    let simLid = ProcessInfo.processInfo.environment["LK_SIMULATE_LID_CLOSED"] != nil
    // 「合盖后黑屏」是独立开关：关掉时机器照样不睡，只是不再主动熄屏
    // （个别机型熄屏后亮度回不来，这条就是退路）。
    let blackoutOn = loadConfig().lidBlackout
    if lidSMC.open(), lidSMC.lidClosed() != nil {
        lidMonitorOn = true
        // 熄屏关掉不等于合盖检测关掉：合盖时刻还要喂给合盖命令与合盖超时。
        // 早先这里在 !blackoutOn 时直接 close() 掉 SMC，等于用户一关熄屏，
        // 就顺带把「合盖执行命令」和「合盖超时兜底」一起废掉了。
        if !blackoutOn {
            log(L("lid: 已关闭「合盖后关掉内屏」，只记录合盖时刻（合盖命令与超时照常生效），不干预屏幕亮度"))
        }
        let nowClosed = lidSMC.lidClosed() == true
        log((L("lid: SMC 合盖检测已启用（当前：") + "\(nowClosed ? L("已合盖") : L("开盖"))" + L("）")))
        if nowClosed {
            // 以合盖状态启动（如重启自动恢复时盖子已合上）：直接按合盖处理，
            // 不等轮询，避免「启动即合盖」的窗口期屏幕继续亮着
            lidCloseStreak = 2
            checkLid()
        }
    } else if simLid {
        lidMonitorOn = true
        log((L("lid: 测试模式（LK_SIMULATE_LID_CLOSED=") + "\(ProcessInfo.processInfo.environment["LK_SIMULATE_LID_CLOSED"] ?? "")" + L("）")))
    } else {
        log(L("lid: 无法读取 SMC 合盖状态（台式机/虚拟机属正常），合盖熄屏已禁用"))
        lidSMC.close()
    }

    // 合盖时 macOS 会走一遍「尝试睡眠 → 被 disablesleep 拦下 → 唤醒」的流程。
    // 这期间用户空间定时器被冻结，系统会重新点亮内屏，而等它醒过来时我们的
    // Timer 早已错过合盖那一刻。所以必须监听唤醒通知，醒来的第一时间重新判断
    // 并补上熄屏 —— 这正是「合盖后屏幕又亮了」的根因。
    lidWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { _ in
        guard lidMonitorOn, !stopped else { return }
        log(L("lid: 系统已唤醒，重新检查合盖状态"))
        checkLid(immediate: true)
    }

    for sig in [SIGTERM, SIGINT, SIGHUP] { signal(sig) { _ in nosleepStopFlag = true } }

    let poll = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
        if nosleepStopFlag { stop(L("收到退出信号"), notifyUser: false); exit(0) }
        checkLid()
        checkLidTimeout()
    }
    RunLoop.main.add(poll, forMode: .common)

    // 电量守卫：合盖 + 电池 + 不睡眠是最容易耗尽电量的组合，机器在包里发热直到没电。
    // App 不在跑时（单独 `nosleep on --system`）这条心跳是唯一的保护，所以它必须留着。
    //
    // 但**放不放手的决定权在 `batteryAction`**，判据见 `batteryReleasesAntiSleep`：
    // 原先这条心跳完全不看它、一律停，与 App 侧的守卫（`scheduleBatteryGuard` 的 switch）
    // 对同一个设置给出相反行为 —— `notifyOnly` 下 App 拉起守护、守护 30 秒后自己停掉、
    // App 再拉起，形成 30 秒周期的抖动并刷日志；`restoreOnly` 下用户选了「防睡眠继续」，
    // 守护却在 30 秒内把它停掉。
    //
    // `touchPlan: false`：电量与过热一样是**瞬时**状态，插上电源就恢复，所以只停守护、
    // 绝不改用户的方案（理由与完整清单见 `clearLidAwake` 的注释）。
    if cfg.batteryFloor > 0 {
        let g = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            let b = batteryStatus()
            guard b.onBattery, b.discharging, b.percent <= cfg.batteryFloor else { return }
            guard batteryReleasesAntiSleep(cfg) else { return }
            let m = (L("电量 ") + "\(b.percent)" + L("% 已达下限 ") + "\(cfg.batteryFloor)" + L("%，自动停止防睡眠"))
            log(m); clearLidAwake(touchPlan: false); stop(m, notifyUser: true); exit(0)
        }
        RunLoop.main.add(g, forMode: .common)
    }

    if let t = timeout, t > 0 {
        Timer.scheduledTimer(withTimeInterval: t, repeats: false) { _ in
            log((L("nosleep: 超时 ") + "\(Int(t))" + "s"))
            // `touchPlan: false`：`--timeout` 约束的是**本次守护的寿命**，不是用户的方案。
            // 归位方案的话，跑一次 `nosleep on --timeout 2` 就把「合盖不睡」永久改成 sleep ——
            // 实测踩过：诊断冒烟测试时把用户的 planAC.lid 从 nothing 改成 sleep，
            // 且 App 会在 15 秒内重载并吸收，11 小时后一次写盘把它固化。
            // 时限结束后按方案该不该继续，由方案说话；要限住合盖时长请用 `lidTimeout`。
            clearLidAwake(touchPlan: false)
            stop((L("已到设定时长 ") + "\(Int(t))" + L(" 秒")), notifyUser: true); exit(0)
        }
    }
    runAppLoop()
}

/// 合盖模式的持久标志。凡防睡眠结束都必须清除，否则菜单栏 App 会在下次启动时
/// 把它当作仍然想要的模式重新拉起。
///
/// **归位方案（`touchPlan: true`）只给一条路径用：用户显式敲的 `nosleep off`。**
/// 只清 lidAwake 是不够的：方案里还写着 lid=nothing，菜单栏 App 一重投影
/// 就把标志改回 true，并把守护重新拉起来——用户刚敲的 `nosleep off` 被静默撤销，
/// 而当 App 没在跑时又确实关掉了，于是「同一命令，结果取决于 App 是否常驻」。
///
/// 反过来，**所有自动结束的路径都不得归位方案**，它们一律传 `touchPlan: false`：
/// 电量触底、`--timeout` 到点、App 的按方案收尾、过热保护。理由是同一个 ——
/// 这些都是瞬时状态或超时，会自行过去，而归位方案是把用户的**持久设置**永久改掉。
/// 实测踩过两次：一次是电量守卫（掉一次到下限就丢掉「合盖不睡」），一次是 `--timeout`
/// （跑一次冒烟测试就把 planAC.lid 从 nothing 改成 sleep）。App 的按方案收尾路径更直白：
/// 那条路径里方案本来就写着 sleep，让它连带改方案等于 App 越过用户把设置面板里的选择
/// 擦了 —— 且不留任何日志。
///
/// 那么「停了会不会被巡检当场撤销」？各自动路径靠自己的前置判据兜住，不需要归位方案：
/// 电量守卫靠 `batteryBlocksStart`（同一组判据），合盖时限靠 `lidTimeoutFired` 标记，
/// `--timeout` 则本来就只约束**本次守护的寿命** —— 它结束后按方案该不该继续，由方案说话
/// （要限住合盖时长请用 `lidTimeout`）。
func clearLidAwake(touchPlan: Bool = true) {
    // 状态与设置分开写。旧写法把两者读进同一个 `Config`、再整份写回 —— 那正是
    // 「只想清一个状态标志，却顺带重写全部用户设置」的通道（见 runtime.json 的说明）。
    if loadRuntime().lidAwake { updateRuntime { $0.lidAwake = false } }
    guard touchPlan else { return }
    var c = loadConfig()
    var dirty = false
    if batteryStatus().onBattery {
        if c.planBattery.lid != .sleep { c.planBattery.lid = .sleep; dirty = true }
    } else if c.planAC.lid != .sleep {
        c.planAC.lid = .sleep; dirty = true
    }
    if dirty { saveConfig(c) }
}

/// fork 自身启动 nosleep-daemon 并等待确认（stdio 必须全部丢弃，
/// 否则继承父进程管道会让父进程退出后子进程写失败）。
func spawnNosleepDaemon(wantSystem: Bool, timeout: TimeInterval?, lidTimeout: TimeInterval?) -> (pid: Int32, info: NosleepInfo)? {
    var a = ["nosleep-daemon"]
    if wantSystem { a.append("--system") }
    if let t = timeout { a += ["--timeout", String(t)] }
    // 合盖超时走独立参数：它与 --timeout（守护总时长）语义不同，混用会让
    // 「接电源先起守护、几小时后才合盖」的场景把时限提前耗尽。
    if let t = lidTimeout, t > 0 { a += ["--lid-timeout", String(t)] }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exePath)
    p.arguments = a
    p.standardOutput = nil; p.standardError = nil; p.standardInput = nil
    let before = nosleepPid()
    do { try p.run() } catch {
        FileHandle.standardError.write((L("启动防睡眠守护进程失败: ") + "\(error)" + "\n").data(using: .utf8)!)
        return nil
    }
    // 必须等「新的」pid 出现：遗留守护的 pid 可能还躺在 pid 文件里，
    // 只等「非空」会拿到旧进程当成自己刚启动的那个（后面的清理与状态显示全跑偏）。
    // 超时给 10s：新守护启动前要先收掉遗留实例（最多 3s），5s 会误判为启动失败。
    _ = waitUntil(timeout: 10.0) { let now = nosleepPid(); return now != nil && now != before }
    if let pid = nosleepPid(), let info = nosleepInfo() { return (pid, info) }
    return nil
}

// 常用键位名（仅用于展示）

// MARK: - 全局热键（Carbon Event Manager，无需任何系统授权）
// 说明：曾用 CGEventTap 监听全局按键，那条链路强制要求「输入监控」授权，
// 且 ad-hoc 签名的二进制每次重新编译 TCC 授权都会失效。Carbon
// RegisterEventHotKey 由 WindowServer 直接派发，零授权、重装不失效。
// 注意：Carbon 热键事件只在 NSApplication 事件循环中派发，daemon/service
// 必须经 runAppLoop() 启动（裸 RunLoop 收不到）。
// 注册动作本身见 Sources/Shared/SystemState.swift —— 两端共用一份，
// 这里只负责把结果写进日志（CLI 是 stdout，Bar 是日志文件，措辞不必一致）。

/// 注册全局热键。
///
/// `enabled == false` 时注销并记一条日志，与菜单栏 App 的语义完全一致：
/// **用户主动关掉热键不是「注册失败」**，不该在日志里留下警示。
/// 早先这里无条件注册，于是 `lidkeep config --hotkey off` 对 CLI 常驻服务与一次性
/// daemon 完全无效 —— 配置写着停用，热键照旧生效（连重启都救不回来）。
func installHotkey(keyCode: Int64, modFlags: UInt64 = MOD_CTRL | MOD_ALT | MOD_CMD,
                   enabled: Bool = true, fire: @escaping () -> Void) {
    carbonFire = fire
    guard enabled else {
        unregisterCarbonHotKey()
        log(L("全局热键已按设置停用"))
        return
    }
    let st = registerCarbonHotKey(keyCode: keyCode, modFlags: modFlags)
    if st == noErr {
        log((L("全局热键已注册 ") + "\(modsText(modFlags))" + "\(keyName(keyCode))" + L("（Carbon 链路，无需授权）")))
    } else if st == OSStatus(eventHotKeyExistsErr) {
        log((L("热键注册失败 ") + "\(modsText(modFlags))" + "\(keyName(keyCode))" + L("：组合已被其他 App 占用（lidkeep config --mods ... --key ... 换一个）")))
    } else {
        log((L("热键注册失败 ") + "\(modsText(modFlags))" + "\(keyName(keyCode))" + " status=" + "\(st)"))
    }
}

/// daemon / service 的事件循环。Carbon 全局热键只经 NSApplication 派发，
/// 裸 RunLoop 收不到；accessory 策略保证 CLI 进程不出现 Dock 图标。
func runAppLoop() -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.run()
    exit(0)
}

// 信号统一走「传统 handler 置位全局标志 + NSTimer 主循环轮询」：
// AppKit 事件循环下 GCD timer / signal source 交付不可靠（实测延迟数秒且乱序）
var cliSignalOff = false
var cliSignalOn = false
var cliSignalTerm = false

// MARK: - 形态一：一次性 daemon
func runDaemon(keyCode: Int64, timeout: TimeInterval?) -> Never {
    let cfg = loadConfig()
    recoverStaleNosleep()   // 上次异常退出遗留的 disablesleep 必须先复位
    // DisplayServices 不可用时，黑屏根本不会发生——必须明确报错，不能让命令「成功」但屏幕还亮着
    guard dsAvailable else {
        let m = L("无法访问 DisplayServices 私有框架，亮度控制不可用（本 macOS 可能已移除它）")
        try? m.write(toFile: rejectFile, atomically: true, encoding: .utf8)
        let errBody: String
        if !L10n.isChinese {
            errBody = """
            Error: \(m)
            This tool needs that framework to set brightness to 0. Please report your macOS version at
            https://github.com/Hoodas101/lidkeep/issues
            """
        } else {
            errBody = """
            错误：\(m)
            本工具依赖该框架把亮度置 0 实现关屏。请在
            https://github.com/Hoodas101/lidkeep/issues 反馈你的系统版本。
            """
        }
        FileHandle.standardError.write(errBody.data(using: .utf8)!)
        exit(1)
    }
    // 电量下限：电池供电时拒绝进入黑屏。黑屏 + 阻止睡眠的组合最容易让人忘记，
    // 一旦耗尽电池，未保存的工作会随之丢失。
    if cfg.batteryFloor > 0 {
        let b = batteryStatus()
        if b.onBattery && b.discharging && b.percent <= cfg.batteryFloor {
            let m = (L("电量 ") + "\(b.percent)" + L("% 低于下限 ") + "\(cfg.batteryFloor)" + L("%，已取消关屏（避免耗尽电池）"))
            try? m.write(toFile: rejectFile, atomically: true, encoding: .utf8)
            FileHandle.standardError.write((m + "\n").data(using: .utf8)!)
            log(m); notify(m)
            exit(1)
        }
    }
    try? fm.removeItem(atPath: rejectFile)
    // 只读一次亮度：重复调用既浪费，又可能因并发自动亮度调整得到不一致的值
    //
    // 读不到时（-1）**不能**默默兜成 0.5：那意味着恢复时会把用户原本的亮度
    // 拉到一半，而他从未要求过。读不到就把restoreFixed 的机会让给用户 ——
    // 没给就用一个保守的低值（0.35，能看清字），并在日志与通知里说明读不到，
    // 让他知道恢复后可以自己调回去，而不是被工具悄悄改掉。
    let raw = readBrightness()
    let current = raw > 0.001 ? raw : 0
    let brightnessUnknown = raw <= 0.001
    let saved = brightnessUnknown ? 0.35 : current
    let restoreTarget = cfg.restoreFixed ?? saved
    // 状态文件是「处于黑屏中 + 该恢复到多少亮度」的唯一记录，写不进去就**不能**继续关屏。
    // 原先这里是 `try?`：磁盘满时静默失败，进程照样把亮度设成 0 且不留记录，
    // 于是下一次启动的自愈路径读不到该恢复到哪 —— 屏幕黑着而没人负责点亮。
    do {
        try String(saved).write(toFile: stateFile, atomically: true, encoding: .utf8)
    } catch {
        let m = L("无法写入状态文件（磁盘可能已满），已取消关屏以免亮度无法恢复")
        try? m.write(toFile: rejectFile, atomically: true, encoding: .utf8)
        FileHandle.standardError.write((m + "\n").data(using: .utf8)!)
        log(m)
        exit(1)
    }
    try? String(ProcessInfo.processInfo.processIdentifier).write(toFile: pidFile, atomically: true, encoding: .utf8)
    log((L("daemon 启动 pid=") + "\(ProcessInfo.processInfo.processIdentifier)" + L(" 原亮度=") + "\(saved)"))
    if brightnessUnknown {
        let m = L("读不到当前亮度（DisplayServices 无返回），恢复时将用 0.35；结束后可自行调回原亮度")
        log(m); notify(m)
    }

    // auto-nosleep：黑屏期间同时阻止系统睡眠。系统级开关（disablesleep）是持久的，
    // 必须在恢复显示时显式复位，否则合盖永远不睡、放在包里一直耗电。
    var nosleepSystemOn = false
    if cfg.autoNosleep, helperInstalled(),
       let r = helperExec("on"), r == "on", systemSleepDisabled() == true {
        nosleepSystemOn = true
        // 写状态标记：进程被 SIGKILL 时，下次启动 recoverStaleNosleep 能据此复位 disablesleep
        try? "system|\(Date().timeIntervalSince1970)|1"
            .write(toFile: nosleepStateFile, atomically: true, encoding: .utf8)
        log(L("nosleep: 关屏联动已开启系统级防睡眠（覆盖电池与合盖）"))
    }
    let caff = Process()
    caff.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
    // -w 自身 pid：本进程一旦退出（哪怕被 SIGKILL），caffeinate 也会自动退出，
    // 杜绝残留的孤儿 caffeinate 继续持有「禁止显示器睡眠」断言。
    // auto-nosleep 时升级为 -dis：-s 阻止系统睡眠（仅 AC 有效，电池由 helper 覆盖）。
    caff.arguments = [cfg.autoNosleep ? "-dis" : "-di",
                      "-w", String(ProcessInfo.processInfo.processIdentifier)]
    try? caff.run()

    var restored = false
    var pinTimer: Timer?                  // 用 NSTimer：AppKit 循环下 GCD timer 交付不可靠
    let pin = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
        if !restored { setBrightness(0.0) }   // 0.5s 周期重设，压制环境光自动亮度
    }
    RunLoop.main.add(pin, forMode: .common)
    pinTimer = pin

    func cleanup() {
        guard !restored else { return }
        restored = true
        pinTimer?.invalidate()
        if nosleepSystemOn {
            _ = helperExec("off"); nosleepSystemOn = false
            try? fm.removeItem(atPath: nosleepStateFile)
            log(L("nosleep: 已复位 disablesleep=0"))
        }
        log((L("恢复亮度 ") + "\(restoreTarget)" + L("，结束 caffeinate")))
        caff.terminate()
        // 恢复失败绝不能就此退出：那样屏幕会永久黑着，而用户没有任何自救手段
        // （热键已随进程消亡）。失败就留在原地持续重试，直到亮度真的回来。
        if !restoreBrightness(restoreTarget) {
            log(L("错误：亮度恢复失败，转入持续重试（屏幕必须亮回来）"))
            notify(L("亮度恢复失败，正在持续重试"), key: "restore-failed")
            let rt = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
                if restoreBrightness(restoreTarget) {
                    log((L("重试成功，亮度已恢复 ") + "\(restoreTarget)"))
                    exit(0)
                }
            }
            RunLoop.main.add(rt, forMode: .common)
            return
        }
        try? fm.removeItem(atPath: pidFile)
        try? fm.removeItem(atPath: stateFile)
        exit(0)
    }

    // SIGTERM/SIGINT 只置标志，由下方 Timer 在主线程安全收尾
    cliSignalTerm = false
    for sig in [SIGTERM, SIGINT, SIGHUP] { signal(sig) { _ in cliSignalTerm = true } }
    let sigTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
        if cliSignalTerm { log(L("收到终止信号")); cleanup() }
    }
    RunLoop.main.add(sigTimer, forMode: .common)

    installHotkey(keyCode: keyCode, modFlags: cfg.modFlags,
                  enabled: cfg.hotkeyEnabled) { log(L("热键触发")); cleanup() }

    if let t = timeout {
        Timer.scheduledTimer(withTimeInterval: t, repeats: false) { _ in log(L("超时自动恢复")); cleanup() }
    }
    // 黑屏期间持续监控电量：跌破下限就自动恢复，别等电池耗尽才被发现
    if cfg.batteryFloor > 0 {
        let bt = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            guard !restored else { return }
            let b = batteryStatus()
            guard b.onBattery && b.discharging, b.percent <= cfg.batteryFloor else { return }
            let m = (L("电量 ") + "\(b.percent)" + L("% 已达下限 ") + "\(cfg.batteryFloor)" + L("%，自动恢复显示"))
            log(m); notify(m)
            cleanup()
        }
        RunLoop.main.add(bt, forMode: .common)
    }
    runAppLoop()
}

// MARK: - 形态二：常驻服务（热键 / 信号 切换开关）
func runService(keyCode: Int64) -> Never {
    var cfg = loadConfig()
    let myPid = ProcessInfo.processInfo.processIdentifier
    // 互斥：已有存活常驻服务（CLI daemon 或菜单栏 App）时拒绝启动，避免双服务抢状态
    if let other = servicePid(), other != myPid {
        log((L("service 拒绝启动 pid=") + "\(myPid)" + L("：已有常驻服务 pid=") + "\(other)" + L(" 在运行")))
        FileHandle.standardError.write((L("已有常驻服务在运行 (pid ") + "\(other)" + L(")，本实例退出\n")).data(using: .utf8)!)
        exit(1)
    }
    try? String(myPid).write(toFile: serviceFile, atomically: true, encoding: .utf8)
    log((L("service 启动 pid=") + "\(myPid)"))

    // 自愈：上次异常退出遗留的黑屏状态
    if let s = try? String(contentsOfFile: stateFile, encoding: .utf8),
       let v = Float(s.trimmingCharacters(in: .whitespacesAndNewlines)), v > 0.001 {
        log((L("发现遗留黑屏状态，自愈恢复到 ") + "\(v)"))
        restoreBrightness(v)
    }
    try? fm.removeItem(atPath: stateFile)
    try? fm.removeItem(atPath: commandFile)   // 上次异常退出遗留的指令不该在本进程生效
    recoverStaleNosleep()   // 上次异常退出遗留的 disablesleep 必须先复位

    var blacked = false
    var saved: Float = 0.5
    var caff: Process?
    var nosleepSystemOn = false   // 关屏联动开启的系统级防睡眠（恢复时必须复位）
    var pinTimer: Timer?
    var timeoutTimer: Timer?     // 兜底：热键失效/被占用时也能自动恢复
    var battTimer: Timer?        // 黑屏期间的电量守卫
    var restoreRetry: Timer?     // 亮度恢复失败后的持续重试（屏幕不能就此黑着）
    var configMtime: Date?       // config.json 被改动时热重载（CLI 与 App 行为一致）

    func restore() {
        guard blacked else { return }
        blacked = false
        pinTimer?.invalidate(); pinTimer = nil
        timeoutTimer?.invalidate(); timeoutTimer = nil
        battTimer?.invalidate(); battTimer = nil
        restoreRetry?.invalidate(); restoreRetry = nil
        let target = cfg.restoreFixed ?? saved
        log((L("service 恢复显示 ") + "\(target)"))
        // 恢复失败不能就此罢休：屏幕会一直黑着，而常驻服务本身还在运行，
        // 用户很难想到要杀进程。必须持续重试直到真的亮回来。
        if !restoreBrightness(target) {
            log(L("错误：亮度恢复失败，转入持续重试"))
            notify(L("亮度恢复失败，正在持续重试"), key: "restore-failed")
            let rt = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { t in
                if restoreBrightness(target) {
                    log((L("重试成功，亮度已恢复 ") + "\(target)"))
                    t.invalidate(); restoreRetry = nil
                }
            }
            RunLoop.main.add(rt, forMode: .common)
            restoreRetry = rt
        }
        if nosleepSystemOn {
            _ = helperExec("off"); nosleepSystemOn = false
            try? fm.removeItem(atPath: nosleepStateFile)
            log(L("nosleep: 已复位 disablesleep=0"))
        }
        caff?.terminate(); caff = nil
        try? fm.removeItem(atPath: stateFile)
    }

    /// 记录拒绝原因并告知用户；CLI 通过 rejectFile 读回，避免「已发送指令」的误导性成功
    func reject(_ m: String) -> Bool {
        log(m); notify(m)
        try? m.write(toFile: rejectFile, atomically: true, encoding: .utf8)
        return false
    }
    /// 返回 false = 没能进入黑屏（亮度接口不可用或电量过低）。调用方必须据此提示用户，
    /// 否则会出现「命令看起来成功、屏幕其实还亮着」的静默失败。
    /// 热键动作单独抽出来：配置热重载后重新注册时复用同一份行为，避免两处逻辑分叉
    func hotkeyAction() {
        log(L("热键触发"))
        if blacked { restore() } else { _ = blackout() }
    }

    /// 兜底超时 + 电量守卫。抽成函数以便配置热重载后按新值重排。
    func scheduleGuards() {
        timeoutTimer?.invalidate(); timeoutTimer = nil
        if cfg.timeout > 0 {
            let tt = Timer.scheduledTimer(withTimeInterval: cfg.timeout, repeats: false) { _ in
                log((L("兜底超时 ") + timeoutText(cfg.timeout) + L("s，自动恢复")))
                restore()
            }
            RunLoop.main.add(tt, forMode: .common)
            timeoutTimer = tt
        }
        battTimer?.invalidate(); battTimer = nil
        if cfg.batteryFloor > 0 {
            let bt = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
                guard blacked else { return }
                let b = batteryStatus()
                guard b.onBattery && b.discharging, b.percent <= cfg.batteryFloor else { return }
                let m = (L("电量 ") + "\(b.percent)" + L("% 已达下限 ") + "\(cfg.batteryFloor)" + L("%，自动恢复显示"))
                log(m); notify(m)
                restore()
            }
            RunLoop.main.add(bt, forMode: .common)
            battTimer = bt
        }
    }

    /// config.json 被改动（含菜单栏 App 或 CLI 修改）时自动重载，无需重启服务。
    /// 与菜单栏 App 行为保持一致，否则用户改完配置会困惑「为什么没生效」。
    func reloadConfigIfChanged() {
        guard let a = try? fm.attributesOfItem(atPath: configFile),
              let m = a[.modificationDate] as? Date else { return }
        if let old = configMtime, m > old {
            let n = loadConfig()
            // hotkeyEnabled 同样要触发重装：关掉它必须真的把已注册的热键注销掉，
            // 只比 keyCode/modFlags 的话「停用」这个动作对运行中的服务完全无效。
            let keyChanged = n.keyCode != cfg.keyCode || n.modFlags != cfg.modFlags
                || n.hotkeyEnabled != cfg.hotkeyEnabled
            cfg = n
            if keyChanged {
                installHotkey(keyCode: cfg.keyCode, modFlags: cfg.modFlags,
                              enabled: cfg.hotkeyEnabled, fire: hotkeyAction)
            }
            if blacked { scheduleGuards() }
            log((L("配置已自动重载 热键=") + "\(modsText(cfg.modFlags))" + "\(keyName(cfg.keyCode))"))
        }
        configMtime = m
    }

    /// 返回 false = 没能进入黑屏（亮度接口不可用或电量过低）。调用方必须据此提示用户，
    /// 否则会出现「命令看起来成功、屏幕其实还亮着」的静默失败。
    @discardableResult
    func blackout() -> Bool {
        guard !blacked else { return true }
        restoreRetry?.invalidate(); restoreRetry = nil
        guard dsAvailable else {
            return reject(L("亮度接口不可用（DisplayServices 缺失），无法关屏"))
        }
        // 电量下限：关屏 + 阻止睡眠的组合让人最容易忘记，耗尽电池会带走未保存的工作
        if cfg.batteryFloor > 0 {
            let b = batteryStatus()
            if b.onBattery && b.discharging && b.percent <= cfg.batteryFloor {
                return reject((L("电量 ") + "\(b.percent)" + L("% 低于下限 ") + "\(cfg.batteryFloor)" + L("%，已取消关屏（避免耗尽电池）")))
            }
        }
        try? fm.removeItem(atPath: rejectFile)
        let cur = max(readBrightness(), 0)
        saved = cur > 0.001 ? cur : saved
        // 与菜单栏 App 侧同一口径：状态文件写不进去就不许关屏。
        // 它是「黑屏中 + 该恢复到多少亮度」的唯一记录，静默失败等于关掉了却没人负责点亮。
        do {
            try String(saved).write(toFile: stateFile, atomically: true, encoding: .utf8)
        } catch {
            return reject(L("无法写入状态文件（磁盘可能已满），已取消关屏以免亮度无法恢复"))
        }
        blacked = true
        if !setBrightness(0.0) {
            log(L("警告：首次设置亮度 0 失败"))
        } else if !lastFailedDisplays.isEmpty {
            // 部分成功也算成功，但那块没关掉的屏必须让用户看见 ——
            // 他看到的提示是「已进入黑屏」，而实际有一块屏还亮着。
            let m = (L("部分屏幕未能熄屏：") + failedDisplayNames().joined(separator: L("、"))
                     + L("（外接显示器通常不支持软件调亮度）"))
            log(m); notify(m)
        }
        let c = Process()
        c.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        // -w 自身 pid：本进程退出后 caffeinate 自动退出，杜绝孤儿断言残留。
        // auto-nosleep 时升级为 -dis（-s 仅 AC 有效，电池与合盖由 helper 系统级开关覆盖）。
        c.arguments = [cfg.autoNosleep ? "-dis" : "-di", "-w", String(myPid)]
        try? c.run()
        caff = c
        if cfg.autoNosleep, helperInstalled(),
           let r = helperExec("on"), r == "on", systemSleepDisabled() == true {
            nosleepSystemOn = true
            // 状态标记：本进程被 SIGKILL 时，recoverStaleNosleep 据此复位 disablesleep
            try? "system|\(Date().timeIntervalSince1970)|1"
                .write(toFile: nosleepStateFile, atomically: true, encoding: .utf8)
            log(L("nosleep: 关屏联动已开启系统级防睡眠（覆盖电池与合盖）"))
        }
        let t = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            if blacked { setBrightness(0.0) }
        }
        RunLoop.main.add(t, forMode: .common)
        pinTimer = t
        scheduleGuards()
        log((L("service 进入黑屏，原亮度 ") + "\(saved)" + L("，兜底 ") + timeoutText(cfg.timeout) + L("s，电量下限 ") + "\(cfg.batteryFloor)" + "%"))
        return true
    }

    func shutdown() {
        restore()
        try? fm.removeItem(atPath: serviceFile)
        exit(0)
    }

    // 指令文件通道：与菜单栏 App 同一套语义。
    // 以前 CLI 只写不读，`lidkeep toggle` 对 CLI 常驻服务等于「发 SIGUSR1 去做 blackout」，
    // 而 blackout 开头就有 guard !blacked —— 已黑屏时静默返回，restore 永远不会被调用，
    // 命令却打印成功、退出码 0。现在 off / on / toggle 三种都走这条通道。
    func pumpCommand() {
        guard let s = try? String(contentsOfFile: commandFile, encoding: .utf8) else { return }
        try? fm.removeItem(atPath: commandFile)
        switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "black":   log("service: 收到指令 off"); _ = blackout()
        case "on", "restore":  log("service: 收到指令 on"); restore()
        case "toggle":
            log("service: 收到指令 toggle")
            if blacked { restore() } else { _ = blackout() }
        default: break
        }
    }

    installHotkey(keyCode: keyCode, modFlags: cfg.modFlags,
                  enabled: cfg.hotkeyEnabled, fire: hotkeyAction)

    // 信号：CLI 用 SIGUSR1(关)/SIGUSR2(开)/SIGTERM(退出)，经命令文件 + 标志双通道。
    // 传统 handler 置位全局标志，主循环 Timer 轮询执行（AppKit 下 GCD signal source 不可靠）。
    // 菜单栏 App 会忽略信号、只认命令文件；本 CLI 服务两者都认。
    cliSignalOff = false; cliSignalOn = false; cliSignalTerm = false
    signal(SIGUSR1) { _ in cliSignalOff = true }
    signal(SIGUSR2) { _ in cliSignalOn = true }
    signal(SIGTERM) { _ in cliSignalTerm = true }
    signal(SIGINT)  { _ in cliSignalTerm = true }
    let sigTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
        reloadConfigIfChanged()
        if cliSignalOff { cliSignalOff = false; log(L("收到 SIGUSR1")); _ = blackout() }
        if cliSignalOn  { cliSignalOn = false;  log(L("收到 SIGUSR2")); restore() }
        // 信号通道处理完再读指令文件：off / on 会同时写文件并发信号，两条通道动作幂等，
        // 重复执行的结果与执行一次相同（blackout 与 restore 各自都有 guard）。
        pumpCommand()
        if cliSignalTerm { log(L("收到终止信号")); shutdown() }
    }
    RunLoop.main.add(sigTimer, forMode: .common)

    runAppLoop()
}

// MARK: - 状态查询
func servicePid() -> Int32? {
    guard let s = try? String(contentsOfFile: serviceFile, encoding: .utf8),
          let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)),
          kill(pid, 0) == 0 else { return nil }
    // pid 可能已被系统复用于无关进程：此时绝不能发信号（SIGUSR1 默认动作是终止）
    guard isOurs(pid) else {
        log((L("service.pid 中的 pid=") + "\(pid)" + L(" 已不属于 lidkeep（pid 被复用），清理陈旧记录")))
        try? fm.removeItem(atPath: serviceFile)
        return nil
    }
    return pid
}
func daemonRunning() -> (pid: Int32, brightness: String)? {
    guard let s = try? String(contentsOfFile: pidFile, encoding: .utf8),
          let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)),
          kill(pid, 0) == 0,
          let b = try? String(contentsOfFile: stateFile, encoding: .utf8) else { return nil }
    guard isOurs(pid) else {
        log((L("daemon.pid 中的 pid=") + "\(pid)" + L(" 已不属于 lidkeep（pid 被复用），清理陈旧记录")))
        try? fm.removeItem(atPath: pidFile)
        return nil
    }
    return (pid, b.trimmingCharacters(in: .whitespacesAndNewlines))
}

// MARK: - 命令分发
let args = CommandLine.arguments
let cmd = args.count > 1 ? args[1] : "help"

// 清掉历次异常退出（SIGKILL / 崩溃 / 掉电）留下的 config.json.tmp.<pid> 孤儿。
// 只在会读写的命令上跑，help / 纯展示类命令不必付这个目录扫描的成本。
if ["config", "plan", "off", "on", "toggle", "daemon", "service", "nosleep"].contains(cmd) {
    cleanConfigTempFiles()
}

// 合盖守护退出时若盖子还合着，会把待恢复亮度落盘（见 SystemState.swift）。
// 这里在每次命令启动时顺手消费一次：只要此刻已开盖就恢复，不必等 App 恰好巡检到。
// 放在最外层而不是塞进某个子命令里 —— 需要消费它的时机与用户敲的是哪条命令无关。
if consumePendingBrightness() { log(L("lid: 已恢复上次合盖退出时保留的内屏亮度")) }

/// 用 launchctl print 探测指定 label 是否已注册（退出码 0 = 已注册）
func runProbe(_ label: String) -> Bool {
    let r = Process()
    r.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    r.arguments = ["print", "gui/\(getuid())/\(label)"]
    r.standardOutput = FileHandle.nullDevice
    r.standardError = FileHandle.nullDevice
    r.standardInput = FileHandle.nullDevice
    do { try r.run() } catch { return false }
    r.waitUntilExit()
    return r.terminationStatus == 0
}

/// 常驻进程/daemon 拒绝关屏时留下的原因（读完即清，避免陈旧原因误导下一次调用）
func rejectReason() -> String? {
    guard let s = try? String(contentsOfFile: rejectFile, encoding: .utf8) else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    try? fm.removeItem(atPath: rejectFile)
    return t.isEmpty ? nil : t
}

/// 无常驻服务时启动一次性 daemon（关屏）。off 与 toggle 共用，避免两条路径行为分叉。
func startOneShotDaemon(extra: [String]) -> Int32 {
    var dargs = ["daemon"]
    dargs.append(contentsOf: extra)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exePath)
    p.arguments = dargs
    p.standardOutput = nil; p.standardError = nil; p.standardInput = nil
    do { try p.run() } catch {
        FileHandle.standardError.write((L("启动失败: ") + "\(error)" + "\n").data(using: .utf8)!)
        return 1
    }
    _ = waitUntil(timeout: 3.0) { daemonRunning() != nil }
    if let r = daemonRunning() {
        print((L("已进入黑屏模式 pid=") + "\(r.pid)" + L(" 原亮度=") + "\(r.brightness)"))
        print((L("恢复方式: 热键 ") + "\(modsText(loadConfig().modFlags))" + "\(keyName(loadConfig().keyCode))" + L("  /  lidkeep on  /  远程执行同一命令")))
        return 0
    }
    if let reason = rejectReason() {
        FileHandle.standardError.write((L("未能关屏：") + "\(reason)" + "\n").data(using: .utf8)!)
        return 1
    }
    print((L("启动失败，请查看 ") + "\(logPath)"))
    return 1
}

/// 综合自检：把「能不能关屏、谁在跑、有没有残留」一次性摆出来。
/// 退出码 0 = 无致命问题，1 = 存在必须修复的问题（供脚本与 CI 使用）。
struct PowerAssertion {
    var kind: String      // 断言类型，如 NoIdleSleepAssertion
    var pid: Int32
    var name: String      // 持有者自报的断言名
    var elapsed: String   // 已持有时长
    var ours: Bool
}

/// 取正则捕获组。pmset 输出没有稳定字段数，只能按模式抓。
func capture(_ s: String, _ pattern: String, group: Int = 1) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
    let ns = s as NSString
    guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
          m.numberOfRanges > group, m.range(at: group).location != NSNotFound else { return nil }
    return ns.substring(with: m.range(at: group))
}

/// 断言持有者是不是我们拉起来的。
///
/// caffeinate 的断言名恒为 "caffeinate command-line tool"，与任何第三方 caffeinate
/// 完全无法区分（正如 WorkBuddy 与小米互联服务的断言都叫 "Electron"）。因此改从
/// 亲缘关系判定：父进程是 lidkeep 家族即视为本程序持有。
///
/// 父进程的身份同样只能看**可执行文件**（proc_pidpath），不能看命令行 ——
/// 否则「命令行里提到过 lidkeep 路径」的无关父进程会被误标成我们持有的断言，
/// doctor 会把第三方占用报成自家。判定实现见 Sources/Shared/Ownership.swift。
///
/// 读父进程也必须走进程内（`procPpid`），不能 spawn `ps -o ppid=`：受限环境（含本机
/// `make test`）会拒绝 setuid 程序，`ps` 被拒时这里返回 false —— 结果是**本程序自己
/// 持有的 caffeinate 全被列成「其他持有者」**，同时 doctor 还给出一句
/// 「配置要求防睡眠，但当前没有任何断言在生效中」的自相矛盾提示。
func assertionOwnerIsOurs(_ pid: Int32) -> Bool {
    guard let ppid = procPpid(pid) else { return false }
    return pidIsOurExecutable(ppid)
}

/// 当前系统里所有「阻止睡眠」的断言持有者 —— 用户问「谁不让我的 Mac 睡」时的唯一权威答案。
func powerAssertions() -> [PowerAssertion] {
    guard let out = runCapture("/usr/bin/pmset", ["-g", "assertions"]) else { return [] }
    var res: [PowerAssertion] = []
    for rawLine in out.split(separator: "\n") {
        let s = String(rawLine)
        // 行形如: pid 32344(caffeinate): [0x0000...] 08:04:53 PreventUserIdleSystemSleep named: "..."
        //        时长字段可选，因此不能按下标取，只能扫 token。
        guard let pidStr = capture(s, #"pid (\d+)\("#), let pid = Int32(pidStr),
              let mark = s.range(of: "]") else { continue }
        let tail = String(s[mark.upperBound...])
        let toks = tail.split(whereSeparator: { $0 == " " || $0 == "\t" }).filter { !$0.isEmpty }
        var elapsed = ""
        var kind = ""
        for t in toks {
            if t.contains(":") && t.allSatisfy({ $0.isNumber || $0 == ":" }) && elapsed.isEmpty {
                elapsed = String(t); continue
            }
            if kind.isEmpty, t.allSatisfy({ $0.isLetter || $0.isNumber }) { kind = String(t) }
        }
        guard !kind.isEmpty else { continue }
        let name = capture(s, ##"named: "(.*)""##) ?? ""
        res.append(PowerAssertion(kind: kind, pid: pid, name: name, elapsed: elapsed,
                                  ours: assertionOwnerIsOurs(pid)))
    }
    return res
}
func runDoctor() -> Int32 {
    var errors: [String] = []
    var warns: [String] = []

    print((L("LidKeep 诊断 —— v") + "\(LK_VERSION)" + " (" + "\(LK_COMMIT)" + ")"))
    print((L("系统: ") + "\(ProcessInfo.processInfo.operatingSystemVersionString)"))

    print(L("\n【关屏能力】"))
    if dsAvailable {
        print((L("  ✅ 亮度接口 DisplayServices 可用，当前亮度 ") + "\(readBrightness())"))
    } else {
        errors.append(L("DisplayServices 不可用"))
        print(L("  ❌ 亮度接口不可用：本 macOS 可能已移除该私有框架，关屏功能整体失效"))
    }
    for id in onlineDisplays() {
        var v: Float = -1
        var ok = false
        if let h = dsHandle, let p = dlsym(h, "DisplayServicesGetBrightness") {
            ok = unsafeBitCast(p, to: DSGet.self)(id, &v) == 0
        }
        let tag = id == CGMainDisplayID() ? L("主显示器") : L("外接显示器")
        if ok {
            print(("  ✅ " + "\(tag)" + " id=" + "\(id)" + L(" 亮度 ") + "\(String(format: "%.3f", v))" + L("（可用亮度归零关闭）")))
        } else {
            warns.append((L("显示器 ") + "\(id)" + L(" 不支持软件亮度")))
            print(("  ⚠️  " + "\(tag)" + " id=" + "\(id)" + L(" 不支持软件亮度控制（HDMI/DVI/DP 外接屏常见），关屏时这块屏不会熄灭")))
        }
    }

    print((L("\n【配置】") + "\(configFile)"))
    let c = loadConfig()
    print((L("  热键 ") + "\(modsText(c.modFlags))" + "\(keyName(c.keyCode))" + L("　兜底 ") + timeoutText(c.timeout) + L("s　"))
          + (L("电量下限 ") + "\(c.batteryFloor)" + L("%　关屏联动防睡眠 ") + "\(c.autoNosleep ? L("开") : L("关"))"))
    // 上面那三个布尔只是**投影**，电源方案才是真值（见 Sources/Shared/Config.swift）。
    // 只报投影的话，用户排查「合盖为什么不睡」时看到的只有 autoNosleep=关，
    // 看不到 planAC.lid 究竟设成了什么 —— 而后者才是他真正保存下来的那个值。
    printPlans(c)
    if c.modFlags == 0 {
        errors.append(L("热键无修饰键"))
        print(L("  ❌ 热键未带修饰键：系统不会注册，等于没有热键（lidkeep config --mods cmd,shift --key 0）"))
    }

    print(L("\n【常驻进程】"))
    if let pid = servicePid() {
        print((L("  ✅ 常驻服务运行中 pid=") + "\(pid)" + L("，") + "\(fm.fileExists(atPath: stateFile) ? L("当前黑屏中") : L("当前正常显示"))"))
    } else if let r = daemonRunning() {
        print((L("  ✅ 一次性黑屏 daemon pid=") + "\(r.pid)" + L("，待恢复亮度 ") + "\(r.brightness)"))
    } else {
        warns.append(L("无常驻进程"))
        print(L("  ⚠️  没有常驻进程：热键不可用，只能用 CLI 命令开关屏幕"))
        print(L("     → 启动菜单栏 App，或安装 CLI 常驻服务（lidkeep service install）"))
    }
    if fm.fileExists(atPath: serviceFile) && servicePid() == nil {
        warns.append(L("service.pid 陈旧"))
        print(L("  ⚠️  service.pid 指向已不存在的进程（上次异常退出），下次启动会自动清理"))
    }
    if fm.fileExists(atPath: stateFile), servicePid() == nil, daemonRunning() == nil {
        errors.append(L("残留黑屏状态"))
        print(L("  ❌ brightness.state 存在但没有任何进程维持黑屏 —— 上次崩溃的残留，屏幕可能仍黑着"))
        print(L("     → 执行 `lidkeep on` 恢复，或重启菜单栏 App 自动自愈"))
    }

    print(L("\n【开机自启】"))
    let bar = runProbe("com.lidkeep.bar")
    let agent = runProbe(label)
    print((L("  菜单栏 App: ") + "\(bar ? L("✅ 已注册") : L("未注册（设置里勾选「登录时启动」）"))"))
    print((L("  CLI 常驻服务: ") + "\(agent ? L("已注册") : L("未注册"))"))
    if bar && agent {
        warns.append(L("双常驻"))
        print(L("  ⚠️  两者同时注册会互相抢占状态，建议只保留菜单栏 App"))
    }

    print(L("\n【防睡眠】"))
    let b = batteryStatus()
    let pwrText = b.onBattery ? (L("电池 ") + "\(b.percent)" + "%" + (b.discharging ? L("（放电中）") : "")) : L("电源适配器")
    print(L("  电源: ") + pwrText)
    if helperInstalled() {
        print(L("  ✅ 提权助手已安装"))
        if let d = helperExec("detect") { print("     \(d)") }
        if helperOutdated() {
            warns.append(L("提权助手过旧"))
            print(L("  ⚠️  提权助手版本过旧：缺少「多持有者记账」，关屏联动与手动防睡眠会互相关掉对方"))
            print(L("     → 重新安装：lidkeep nosleep install-helper --force（需输入一次密码）"))
        }
        print((L("  系统级开关: ") + systemSleepDisabledText()))
        if let pid = nosleepPid() { print((L("  守护进程: 运行中 pid=") + "\(pid)")) }
        else if systemSleepDisabled() == true {
            if let app = thirdPartySleepHolder() {
                print((L("  ℹ️ 无本程序守护，但检测到远控软件 ") + "\(app)" + L(" 在运行——系统级开关由其持有以保持远程可用，属正常共存，无需处理")))
            } else {
                errors.append(L("disablesleep 残留"))
                print(L("  ❌ 没有守护进程在跑，系统级防睡眠却仍开着 —— 执行 `lidkeep nosleep off` 复位"))
            }
        }
        // 守护必须唯一。多个实例并存时 `nosleep off` 只能关掉 pid 文件里那个，
        // 其余成为收不掉的孤儿，各自持有 caffeinate 让系统一直不睡——
        // 用户看到的是「防睡眠已关闭」，机器却在发热放电（实测残留过 5 个）。
        let daemons = ourDaemonPids()
        if daemons.count > 1 || (daemons.count == 1 && nosleepPid() == nil) {
            errors.append(L("多个防睡眠守护并存"))
            print((L("  ❌ 防睡眠守护有 ") + "\(daemons.count)" + L(" 个实例在跑：")
                   + daemons.map { "\($0)" }.joined(separator: ", ")))
            print(L("     它们各自持有防睡眠断言，`nosleep off` 只能关掉其中一个 —— 系统会一直不睡"))
            print(L("     → 一键清理：lidkeep nosleep off"))
        }
    } else {
        print(L("  ⚠️  提权助手未安装：防睡眠仅在接电源时有效，电池供电与合盖仍会睡眠"))
        print(L("     → 一键安装：lidkeep nosleep setup"))
    }

    print(L("\n【电源断言】"))
    print(L("  下面列出此刻真正在阻止 Mac 睡眠的持有者（pmset -g assertions）。"))
    let asserts = powerAssertions()
    let mine = asserts.filter { $0.ours }
    let others = asserts.filter { !$0.ours }
    if mine.isEmpty {
        print(L("  · 本程序：未持有断言"))
    } else {
        for a in mine {
            print((L("  ✅ 本程序持有 pid=") + "\(a.pid)" + " " + a.kind
                   + (a.elapsed.isEmpty ? "" : (L("（已 ") + a.elapsed + L("）")))))
        }
    }
    if others.isEmpty {
        print(L("  ✅ 无第三方持有者"))
    } else {
        for a in others {
            let who = a.name.isEmpty ? L("（未署名）") : ("\"" + a.name + "\"")
            print((L("  ℹ️ 其他持有者 pid=") + "\(a.pid)" + " " + who + " — " + a.kind
                   + (a.elapsed.isEmpty ? "" : (L("（已 ") + a.elapsed + L("）")))))
        }
        print(L("     → 这些与本程序无关；若要让 Mac 恢复自动睡眠，需到对应应用里关闭。"))
    }
    // 断言是「真实状态」，配置只是「意图」：两者不符才是最该报出来的问题。
    // lidAwake 住在 runtime.json（它是机器状态，不是用户设置），所以另读一次。
    let rtLidAwake = loadRuntime().lidAwake
    if (c.autoNosleep || rtLidAwake) && mine.isEmpty && systemSleepDisabled() == false {
        warns.append(L("防睡眠未生效"))
        print(L("  ⚠️  配置要求防睡眠，但当前没有任何断言在生效中（黑屏时才会起断言）"))
    }

    print(L("\n【合盖检测】"))
    let lid = SMCLid()
    if lid.open(), let closed = lid.lidClosed() {
        print((L("  ✅ SMC 合盖检测可用（MSLD），当前：") + "\(closed ? L("已合盖") : L("开盖"))"))
        print(L("     防睡眠运行期间合盖会自动熄灭内屏，开盖自动恢复"))
        lid.close()
    } else {
        print(L("  ⚠️  SMC 合盖检测不可用（台式机 / 虚拟机属正常；合盖熄屏功能将自动禁用）"))
    }

    print("")
    if !errors.isEmpty {
        print((L("结论：❌ ") + "\(errors.count)" + L(" 个问题需要修复 —— ") + "\(errors.joined(separator: L("；")))"))
    } else if !warns.isEmpty {
        print((L("结论：⚠️  ") + "\(warns.count)" + L(" 项提示（不影响基本使用）")))
    } else {
        print(L("结论：✅ 一切正常"))
    }
    print((L("日志：") + "\(logPath)"))
    return errors.isEmpty ? 0 : 1
}

// MARK: - 参数校验（下面几个 switch 共用）
//
// 为什么必须放在 `switch cmd` 之前：main.swift 的顶层全局量按声明顺序初始化，
// 放到文件后面的话，上面这些分支执行时它还是未初始化的。
//
// ⚠️ **取值选项必须按子命令各给一份，不能共用一个全集。**
// `--battery` 在 `config` 后面跟一个数字（设电量下限），在 `plan` 后面什么都不跟
// （选「使用电池」这套方案）。用一份全局集合判漏值，`lidkeep plan --ac --battery`
// 会被报成「--battery 需要一个值」而拒绝 —— 而那是 help 里写着的合法用法。
// 这是本条规则唯一一次被实测逮到的现场：先写全集，跑回归才发现 plan 走不通。
let valueOptionsConfig: Set<String> = [
    "--key", "--timeout", "--mods", "--restore", "--battery",
    "--battery-action", "--hotkey", "--lang",
    "--lid-timeout", "--lid-on", "--lid-off",
]
let valueOptionsPlan: Set<String> = ["--keep-awake", "--display-on", "--lid"]
let valueOptionsDaemon: Set<String> = ["--key", "--timeout"]
let valueOptionsNosleep: Set<String> = ["--timeout", "--lid-timeout"]

/// 未知参数的统一拒绝。
///
/// 静默忽略比报错危险得多。`lidkeep config --battary 50`（少一个 e）在旧写法下
/// 整条被跳过，命令照常走完、退出码 0、配置一个字节没改 —— 用户看到的是
/// 「我明明把电量下限设成 50」。报错只浪费一次敲键；忽略会让人**据此做决定**。
///
/// 只拒**以 `-` 开头**的：裸词由顶层 `switch cmd` 分发成子命令，也可能被原样
/// 透传给一次性 daemon，这一层无权断定它非法。
///
/// 刻意不拼括号：`（未生效：`那条已经证明写死全角括号会在英文里混搭成
/// ` (not active: …）`。这里改成「子命令 + 可用选项」分行，少一处标点就少一类坑。
func rejectUnknownOption(_ a: String, cmd: String, _ known: [String]) -> Never {
    let msg = (L("错误：未知参数 ") + a + "\n"
             + cmd + L(" 可用选项：") + known.joined(separator: " ") + "\n"
             + L("完整说明：lidkeep help") + "\n")
    FileHandle.standardError.write(msg.data(using: .utf8)!)
    exit(1)
}

/// `lidkeep config --battery` 这种漏了值的写法，原来会掉进「未知参数」分支
/// （值不存在 → `i + 1 < args.count` 不成立 → 整条被跳过），报错也会指错地方。
/// 这里先扫一遍，把「漏值」单独挑出来说。
///
/// 判据用 `hasPrefix("--")` 而不是「以 `-` 开头」：`--timeout -1` 是合法写法，
/// 且必须交给值校验去拒（报「取值非法」），而不是被当成漏值。已知取值选项的值
/// 都不是长选项，负值只带一个减号，两者不会混。
func rejectMissingValue(_ args: [String], from start: Int, options: Set<String>) {
    var i = start
    while i < args.count {
        let a = args[i]
        if options.contains(a), (i + 1 >= args.count || args[i + 1].hasPrefix("--")) {
            FileHandle.standardError.write((L("错误：") + a + L(" 需要一个值") + "\n").data(using: .utf8)!)
            exit(1)
        }
        // 只预检、不改任何状态：真正的解析仍在下面各自的循环里进行
        i += options.contains(a) ? 2 : 1
    }
}

switch cmd {
case "daemon":
    let cfg = loadConfig()
    var keyCode: Int64 = cfg.keyCode
    var timeout: TimeInterval? = cfg.timeout > 0 ? cfg.timeout : nil
    var serviceMode = false
    rejectMissingValue(args, from: 2, options: valueOptionsDaemon)
    var i = 2
    while i < args.count {
        if args[i] == "--key", i + 1 < args.count { keyCode = Int64(args[i + 1]) ?? 11; i += 2 }
        else if args[i] == "--timeout", i + 1 < args.count {
            guard let t = parseTimeoutArg(args[i + 1]) else {
                FileHandle.standardError.write((L("daemon: --timeout 取值非法: ") + "\(args[i + 1])" + "\n").data(using: .utf8)!)
                exit(1)
            }
            timeout = t > 0 ? t : nil; i += 2
        }
        else if args[i] == "--no-timeout" { timeout = nil; i += 1 }
        else if args[i] == "--service" { serviceMode = true; i += 1 }
        else if args[i].hasPrefix("-") { rejectUnknownOption(args[i], cmd: "daemon", ["--key", "--timeout", "--no-timeout", "--service"]) }
        else { i += 1 }
    }
    serviceMode ? runService(keyCode: keyCode) : runDaemon(keyCode: keyCode, timeout: timeout)

// MARK: 常驻服务管理
case "service":
    let sub = args.count > 2 ? args[2] : ""
    switch sub {
    case "install":
        // 菜单栏 App 已注册为常驻服务时，CLI 服务不再安装（功能完全重叠，会互相抢状态）
        if runProbe("com.lidkeep.bar") {
            print(L("检测到菜单栏 App（LidKeep）已注册为常驻服务。"))
            print(L("两者功能完全重叠，同时运行会互相抢占状态。"))
            print(L("→ 建议：直接使用菜单栏 App，无需安装本 CLI 服务。"))
            print(L("→ 如确实要改用 CLI 服务，请先在菜单栏设置中关闭「登录时启动」。"))
            exit(1)
        }
        let exe = exePath
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key>
            <array><string>\(exe)</string><string>daemon</string><string>--service</string></array>
            <key>RunAtLoad</key><true/>
            <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
            <key>StandardOutPath</key><string>\(serviceLog)</string>
            <key>StandardErrorPath</key><string>\(serviceLog)</string>
        </dict>
        </plist>
        """
        try? plist.write(toFile: plistFile, atomically: true, encoding: .utf8)
        let gui = "gui/\(getuid())"
        sh("/bin/launchctl", ["bootout", "\(gui)/\(label)"])
        let r = sh("/bin/launchctl", ["bootstrap", gui, plistFile])
        if r != 0 { sh("/bin/launchctl", ["load", "-w", plistFile]) }
        sh("/bin/launchctl", ["kickstart", "-k", "\(gui)/\(label)"])
        usleep(900_000)
        if let pid = servicePid() {
            print((L("常驻服务已启动 pid=") + "\(pid)"))
            print(L("  热键 ⌃⌥⌘B 直接开关；也可用 lidkeep off / on"))
            print((L("  开机自启，日志: ") + "\(serviceLog)"))
        } else {
            let plistBody: String
            if !L10n.isChinese {
                plistBody = """
                plist written: \(plistFile)
                but this environment cannot talk to launchd (common when invoked from a sandbox or automation).

                Run this manually in Terminal:
                  lidkeep service install

                Temporary resident mode (no launchd, lost after reboot):
                  nohup lidkeep daemon --service >/dev/null 2>&1 &
                """
            } else {
                plistBody = """
                plist 已写入: \(plistFile)
                但当前环境无法与 launchd 通信（被沙箱或自动化环境调用时常见）。

                请在「终端」里手动执行:
                  lidkeep service install

                临时常驻（不依赖 launchd，重启后失效）:
                  nohup lidkeep daemon --service >/dev/null 2>&1 &
                """
            }
            print(plistBody)
        }
    case "uninstall":
        sh("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
        sh("/bin/launchctl", ["unload", plistFile])
        try? fm.removeItem(atPath: plistFile)
        try? fm.removeItem(atPath: serviceFile)
        print(L("常驻服务已卸载"))
    case "status":
        if let pid = servicePid() {
            print((L("常驻服务: 运行中 pid=") + "\(pid)" + L("，") + "\(fm.fileExists(atPath: stateFile) ? L("当前黑屏中") : L("当前正常显示"))"))
        } else {
            print(L("常驻服务: 未运行（用 `lidkeep service install` 启用）"))
        }
    default:
        print(L("用法: lidkeep service install | uninstall | status"))
    }

// MARK: - 防睡眠

case "nosleep-daemon":
    var wantSystem = false
    var nsTimeout: TimeInterval? = nil
    var nsLidTimeout: TimeInterval? = nil
    rejectMissingValue(args, from: 2, options: valueOptionsNosleep)
    var i = 2
    while i < args.count {
        if args[i] == "--system" { wantSystem = true; i += 1 }
        else if args[i] == "--timeout", i + 1 < args.count {
            guard let t = parseTimeoutArg(args[i + 1]) else {
                FileHandle.standardError.write((L("nosleep-daemon: --timeout 取值非法: ") + "\(args[i + 1])" + "\n").data(using: .utf8)!)
                exit(1)
            }
            nsTimeout = t > 0 ? t : nil; i += 2
        }
        else if args[i] == "--lid-timeout", i + 1 < args.count {
            guard let t = parseTimeoutArg(args[i + 1]) else {
                FileHandle.standardError.write((L("nosleep-daemon: --lid-timeout 取值非法: ") + "\(args[i + 1])" + "\n").data(using: .utf8)!)
                exit(1)
            }
            nsLidTimeout = t > 0 ? t : nil; i += 2
        }
        else if args[i].hasPrefix("-") { rejectUnknownOption(args[i], cmd: "nosleep-daemon", ["--system", "--timeout", "--lid-timeout"]) }
        else { i += 1 }
    }
    runNosleepDaemon(timeout: nsTimeout, wantSystem: wantSystem, lidTimeout: nsLidTimeout)

case "nosleep":
    let sub = args.count > 2 ? args[2] : "status"
    switch sub {
    case "on":
        // 参数先解析、后动作。**顺序是有意义的**：把校验排在下面那个「已在运行就
        // 短路退出」的分支之后，`lidkeep nosleep on --syste` 在守护已经在跑的时候
        // 会被静默接受并 exit 0（实测：守护在跑时通过、守护不在跑时才报未知参数）——
        // 同一句命令两种结果，而用户在敲之前无法知道会是哪一种。
        // `--timeout abc` 的校验当年也被同一个短路吃掉过（守护在跑就完全不校验）。
        var wantSystem = false
        var nsTimeout: TimeInterval? = nil
        var nsLidTimeout: TimeInterval? = nil
        rejectMissingValue(args, from: 3, options: valueOptionsNosleep)
        var i = 3
        while i < args.count {
            if args[i] == "--system" { wantSystem = true; i += 1 }
            else if args[i] == "--timeout", i + 1 < args.count {
                // 这条是用户直接敲的，必须像 config --timeout 一样报错退出：
                // 以前是裸 Double()，`--timeout abc` 得到 nil 被当成「永久运行」且不吭声。
                guard let t = parseTimeoutArg(args[i + 1]) else {
                    print((L("错误：--timeout 需要 0 到 31536000 之间的秒数（0 = 永久运行），收到: ") + "\(args[i + 1])")); exit(1)
                }
                nsTimeout = t > 0 ? t : nil; i += 2
            }
            else if args[i] == "--lid-timeout", i + 1 < args.count {
                guard let t = parseTimeoutArg(args[i + 1]) else {
                    print((L("错误：--lid-timeout 需要 0 到 31536000 之间的秒数（0 = 不限），收到: ") + "\(args[i + 1])")); exit(1)
                }
                nsLidTimeout = t > 0 ? t : nil; i += 2
            }
            else if args[i].hasPrefix("-") { rejectUnknownOption(args[i], cmd: "nosleep on", ["--system", "--timeout", "--lid-timeout"]) }
            else { i += 1 }
        }
        recoverStaleNosleep()
        if let pid = nosleepPid() {
            // 已在跑也要顺手清掉**别的**遗留实例：只报一句「已在运行」就退出去的话，
            // pid 文件之外的孤儿永远不会被发现，它们各自持有的 caffeinate
            // 会让系统一直不睡，而界面上看起来一切正常。
            let extra = takeOverStaleDaemons(keeping: pid)
            if extra > 0 { print((L("另清理了 ") + "\(extra)" + L(" 个遗留守护进程"))) }
            print((L("防睡眠已在运行 pid=") + "\(pid)" + L("（用 `lidkeep nosleep off` 关闭）")))
            exit(0)
        }
        // pid 文件缺失 **不等于** 没有守护在跑。pid 文件被后来者覆盖、或被误删时，
        // 旧守护依然活着并持有 caffeinate / disablesleep；此时若直接往下 spawn，
        // 两个实例会并存，旧的那个从此既不在 pid 文件里、也没人认领 ——
        // `nosleep off` 永远找不到它，这台机器再也睡不着，而界面显示的是「防睡眠已关闭」。
        //
        // 所以「准备新起一个」这条路径也必须先收掉遗留实例。**这条分支原来漏了这一步**
        // （只在上面「已在运行」的分支里收），本机可稳定复现：删掉 nosleep.pid →
        // `nosleep on --system` → 出现 2 个守护，且 `off` 只收走新的那个。
        // 这里传 keeping: nil —— 此刻还没有任何实例值得保留。
        let staleBeforeSpawn = takeOverStaleDaemons()
        if staleBeforeSpawn > 0 { print((L("另清理了 ") + "\(staleBeforeSpawn)" + L(" 个遗留守护进程"))) }
        // 电量下限对防睡眠同样强制生效：合盖 + 电池 + 不睡是最容易耗尽电量的组合
        let cfg = loadConfig()
        if cfg.batteryFloor > 0 {
            let b = batteryStatus()
            if b.onBattery && b.discharging && b.percent <= cfg.batteryFloor {
                let m = (L("电量 ") + "\(b.percent)" + L("% 低于下限 ") + "\(cfg.batteryFloor)" + L("%，已取消开启防睡眠（避免耗尽电池）"))
                FileHandle.standardError.write((m + "\n").data(using: .utf8)!)
                log(m); notify(m)
                exit(1)
            }
        }
        if wantSystem && !helperInstalled() {
            print(L("提示：未安装提权助手，系统级防睡眠（电池 / 合盖）不可用。"))
            print(L("      本次按 Level 1 开启——仅在接电源时有效。"))
            print(L("      一键安装：`lidkeep nosleep setup`（会弹系统密码框）"))
            wantSystem = false
        }
        // 未显式指定 --lid-timeout 时取配置里的值：菜单栏 App 正是用
        // `nosleep on --system` 拉起守护的，从配置读能让「合盖超时」对 App 与 CLI
        // 同时生效，不必依赖每个调用方都记得带上这个参数。
        let effectiveLidTimeout = nsLidTimeout ?? (cfg.lidTimeout > 0 ? cfg.lidTimeout : nil)
        if let (pid, info) = spawnNosleepDaemon(wantSystem: wantSystem, timeout: nsTimeout, lidTimeout: effectiveLidTimeout) {
            print((L("防睡眠已开启 pid=") + "\(pid)"))
            print((L("  层级: ") + "\(info.level == "system" ? L("系统级（含电池与合盖）") : L("进程级（仅电源适配器）"))"))
            let b = batteryStatus()
            print((L("  电源: ") + "\(b.onBattery ? (L("电池 ") + "\(b.percent)" + "%") : L("电源适配器"))"))
            if let t = nsTimeout { print((L("  时长: ") + "\(Int(t))" + L(" 秒后自动停止"))) }
            if let t = effectiveLidTimeout { print((L("  合盖超时: ") + "\(Int(t))" + L(" 秒后自动放开"))) }
            print(L("  关闭: lidkeep nosleep off"))
        } else {
            print((L("已启动但未确认，请查看 ") + "\(logPath)"))
            exit(1)
        }

    case "setup":
        // 一键到位：装助手 → 开关屏联动 → 立即开启系统级防睡眠。每一步幂等，可重复执行。
        print(L("LidKeep 一键防睡眠"))
        if helperInstalled(), !helperOutdated() {
            print(L("① 提权助手已安装，跳过"))
        } else {
            print(helperOutdated()
                  ? L("① 提权助手版本过旧，重新安装（macOS 将弹出密码框）…")
                  : L("① 安装提权助手（macOS 将弹出密码框）…"))
            let (ok, out) = runAsAdmin(installHelperScript(NSUserName()))
            guard ok else {
                print((L("   安装失败: ") + "\(out)"))
                print(L("   提示：取消密码框会中止安装，可重新运行本命令。"))
                exit(1)
            }
            if helperOutdated() {
                print(L("   ⚠️ 助手安装后校验未通过（缺少持有者记账字段），安装可能未真正生效，请重新执行"))
                exit(1)
            }
            print(L("   完成（电池与合盖现已可防睡眠）"))
        }
        var sc = loadConfig()
        // 读不出来时 sc 是兜底值：下面 ③④ 会拿**默认**的电量下限（20，而不是用户设的值）
        // 去判断「电量够不够、要不要跳过启动」。用一个错的阈值做保护，恰恰是本程序最初
        // 要解决的问题（用户报的就是「该省电时没省」）。而且 saveConfig 已被同一条判据
        // 拦下，继续往下走只会打印一句假的「已开启」。所以在这里停。
        if configOnDiskUnreadable {
            print(L("错误：配置文件存在但无法解析，已拒绝写入以免覆盖你的设置。请修复或删除该文件后重试。"))
            exit(1)
        }
        if sc.autoNosleep {
            print(L("② 关屏联动防睡眠：已开启"))
        } else {
            sc.autoNosleep = true
            saveConfig(sc)
            print(L("② 已开启「关屏时联动防睡眠」，恢复显示时自动复位"))
        }
        if servicePid() != nil {
            print(L("③ 常驻服务运行中：防睡眠将随黑屏自动联动，也可在菜单栏单独开关"))
        } else if nosleepPid() != nil {
            print(L("③ 防睡眠守护已在运行"))
        } else {
            var skipForBattery = false
            if sc.batteryFloor > 0 {
                let b = batteryStatus()
                skipForBattery = b.onBattery && b.discharging && b.percent <= sc.batteryFloor
                if skipForBattery {
                    print((L("③ 电量 ") + "\(b.percent)" + L("% 低于下限 ") + "\(sc.batteryFloor)" + L("%，跳过立即开启（黑屏联动在接电后仍会生效）")))
                }
            }
            if !skipForBattery {
                print(L("③ 立即开启系统级防睡眠…"))
                if let (pid, info) = spawnNosleepDaemon(wantSystem: true, timeout: nil,
                                                        lidTimeout: sc.lidTimeout > 0 ? sc.lidTimeout : nil) {
                    print((L("   已开启 pid=") + "\(pid)" + L("，层级: ") + "\(info.level == "system" ? L("系统级（含电池与合盖）") : L("进程级（仅电源适配器）"))"))
                } else {
                    print((L("   启动未确认，请查看 ") + "\(logPath)"))
                }
            }
        }
        print(L("✅ 一键配置完成。查看状态: lidkeep nosleep status"))

    case "off":
        // 无论守护是否在跑，「off」都表达「不再需要防睡眠」——持久标志必须一起清。
        //
        // 唯一例外是 `--no-persist`：菜单栏 App 的过热保护走这条，它只要停掉守护，
        // 方案必须一个字都不动 —— 热量是瞬时状态，降温后要能按原方案把守护装回来。
        // 这里若照常清标志，用户一次编译过热就会永久丢掉「合盖保持唤醒」的设置，
        // 恰好是过热保护承诺绝不会发生的事。
        // 这个开关必须开在**子进程**上：Bar 那侧的 `persist: false` 只管住自己不写盘，
        // 管不住它 spawn 出来的这条命令（实测：不带这个参数时配置照样被改写）。
        // `--no-touch-plan` 同理：管住的是「不动用户的电源方案」这一层。
        let noTouchPlan = args.contains("--no-touch-plan")
        if !args.contains("--no-persist") || !noTouchPlan {
            clearLidAwake(touchPlan: !noTouchPlan)
        }
        guard let pid = nosleepPid() else {
            // 守护进程没了但全局开关可能还开着——这是必须补救的残留态
            recoverStaleNosleep()
            let stale = takeOverStaleDaemons()
            if stale > 0 { print((L("另清理了 ") + "\(stale)" + L(" 个遗留守护进程"))) }
            print(L("防睡眠未在运行"))
            exit(0)
        }
        try? fm.removeItem(atPath: nosleepStateFile)
        kill(pid, SIGTERM)
        _ = waitUntil(timeout: 5.0) { nosleepPid() == nil }
        // pid 文件之外还可能有遗留守护（pid 被后来者覆盖过的那些）。
        // 「关闭」必须真的关干净：只清 pid 文件里的那个，用户会看到「已关闭」
        // 而系统仍被剩下的 caffeinate -is 挡着不睡，那是最难查的一类故障。
        let stale = takeOverStaleDaemons()
        if stale > 0 { print((L("另清理了 ") + "\(stale)" + L(" 个遗留守护进程"))) }
        let gone = ourDaemonPids().isEmpty
        print(gone ? L("防睡眠已关闭") : (L("已发送停止指令（5s 内未确认，请查看 ") + "\(logPath)" + L("）")))
        if !gone { exit(1) }

    case "status":
        let b = batteryStatus()
        let helper = helperInstalled()
        let cfgNow = loadConfig()
        let rtNow = loadRuntime()
        let lidRunning = nosleepPid() != nil
        print((L("防睡眠: ") + "\(lidRunning ? L("已开启") : L("未开启"))"))
        // 以「守护是否真的在跑」为准，而不是配置里的意图值。
        // 配置写着合盖不睡、守护却没起来（App 没运行 / 助手被卸载）时，
        // 报一句「开」会让用户带着「合盖也不会睡」的预期把机器塞进包里。
        let lidText: String
        if lidRunning {
            lidText = rtNow.lidAwake ? L("开（守护运行中，重启后自动恢复）") : L("开（由手动防睡眠持有）")
        } else if rtNow.lidAwake {
            lidText = L("未生效（配置要求合盖运行，但守护未启动 —— 打开菜单栏 App 即可恢复）")
        } else {
            lidText = L("关")
        }
        print((L("  合盖模式: ") + lidText))
        if rtNow.lidAwake || lidRunning { printPlans(cfgNow) }
        if lidRunning {
            let lid = SMCLid()
            if lid.open(), let closed = lid.lidClosed() {
                print((L("  内屏: ") + "\(closed ? L("已合盖（已自动熄灭）") : L("开盖"))" + L("，SMC 合盖检测正常")))
                lid.close()
            } else {
                print(L("  ⚠️ SMC 合盖检测不可用，合盖自动熄屏已禁用（台式机/虚拟机属正常）"))
            }
        }
        if let info = nosleepInfo() {
            let mins = Int(Date().timeIntervalSince(info.since) / 60)
            print((L("  层级: ") + "\(info.level == "system" ? L("系统级（含电池与合盖）") : L("进程级（仅电源适配器）"))"))
            print((L("  已持续: ") + "\(mins / 60)" + L(" 小时 ") + "\(mins % 60)" + L(" 分钟")))
        }
        let pwrText2 = b.onBattery ? (L("电池 ") + "\(b.percent)" + "%" + (b.discharging ? L("（放电中）") : "")) : L("电源适配器")
        print(L("  电源: ") + pwrText2)
        print((L("  提权助手: ") + "\(helper ? L("已安装") : L("未安装（电池 / 合盖防睡眠不可用）"))"))
        if helper {
            print((L("  系统级开关: ") + systemSleepDisabledText()))
        }
        if nosleepPid() == nil && helper && systemSleepDisabled() == true {
            if let app = thirdPartySleepHolder() {
                print((L("  ℹ️ 系统级开关由远控软件 ") + "\(app)" + L(" 持有（保持远程可用），与本程序共存，无需处理")))
            } else {
                print(L("  ⚠️ 检测到残留：守护进程不在，但系统级开关仍开启 —— 执行 `lidkeep nosleep off` 复位"))
            }
        }

    case "detect":
        // 只读探测，不改任何状态
        guard helperInstalled() else { print(L("提权助手未安装")); exit(1) }
        print(helperExec("detect") ?? L("探测失败（sudo 免密授权可能失效，重新安装助手可修复）"))

    case "install-helper":
        // --dry-run：把将要交给 root 执行的脚本完整打印出来供审计。
        // 提权操作必须可被用户检视，这是此类工具可信度的基础。
        if args.contains("--dry-run") {
            print(installHelperScript(NSUserName()))
            exit(0)
        }
        // 旧版助手缺少持有者记账，必须允许覆盖安装，否则用户永远升不了级
        if helperInstalled(), !args.contains("--force") {
            print(L("提权助手已安装，无需重复操作（加 --force 可覆盖安装 / 升级）"))
            exit(0)
        }
        print((L("将安装一个仅允许「") + "\(NSUserName())" + L("」以 root 执行 ") + "\(helperPath)"))
        print(L("（四个固定参数：on / off / status / detect）的授权条目。"))
        print(L("macOS 会弹出密码框，请输入你的登录密码。"))
        let (ok, out) = runAsAdmin(installHelperScript(NSUserName()))
        print(ok ? L("安装完成") : (L("安装失败: ") + "\(out)"))
        if ok {
            if let d = helperExec("detect") { print((L("disablesleep 支持情况: ") + "\(d)")) }
            // 装后校验：提权链路（密码框 + root 脚本）环节多，必须回读真实结果，
            // 不能让「命令成功但助手没装上」的静默失败溜过去
            if helperOutdated() {
                print(L("⚠️ 助手安装后校验未通过（缺少持有者记账字段），安装可能未真正生效，请重新执行"))
                exit(1)
            }
            if systemSleepDisabled() == false { print(L("当前系统级防睡眠: 关闭（用 `lidkeep nosleep on --system` 开启）")) }
        }
        exit(ok ? 0 : 1)

    case "uninstall-helper":
        if !helperInstalled() { print(L("提权助手未安装")); exit(0) }
        // 先关掉正在运行的防睡眠，再卸载（顺序反了就再也无法复位）
        if let pid = nosleepPid() { kill(pid, SIGTERM); _ = waitUntil(timeout: 5.0) { nosleepPid() == nil } }
        // 卸载后本程序再也不会被调用，遗留守护在这里收不掉就永远收不掉了 ——
        // 它会一直持有 caffeinate，用户卸干净了却依然睡不了
        _ = takeOverStaleDaemons()
        let (ok, out) = runAsAdmin(uninstallHelperScript())
        try? fm.removeItem(atPath: nosleepPidFile)
        try? fm.removeItem(atPath: nosleepStateFile)
        print(ok ? L("已卸载提权助手，并已复位系统睡眠设置") : (L("卸载失败: ") + "\(out)"))
        exit(ok ? 0 : 1)

    case "write-assets":
        // 把内嵌资产导出到目录，供人工审计与 CI 一致性校验
        let dir = args.count > 3 ? args[3] : "."
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        do {
            try helperScript.write(toFile: dir + "/com.lidkeep.pmset", atomically: true, encoding: .utf8)
            try resetPlist.write(toFile: dir + "/com.lidkeep.nosleep.reset.plist", atomically: true, encoding: .utf8)
            print((L("已写出资产到 ") + "\(dir)"))
        } catch { print((L("写出失败: ") + "\(error)")); exit(1) }

    default:
        let nosleepHelp: String
        if !L10n.isChinese {
            nosleepHelp = """
            Usage: lidkeep nosleep <subcommand>
              setup                         All-in-one: install helper + link to blanking + start anti-sleep
              on [--system] [--timeout S]   Enable anti-sleep (--system covers battery and closed lid; needs the helper)
              off                           Disable anti-sleep and reset the system-level setting
              status                        Show level, battery and helper state
              install-helper                Install the privileged helper (one system password prompt, single script)
              uninstall-helper              Remove the helper and reset system sleep settings
            """
        } else {
            nosleepHelp = """
            用法: lidkeep nosleep <子命令>
              setup                         一键到位：装助手 + 开关屏联动 + 立即防睡眠
              on [--system] [--timeout 秒]   开启防睡眠（--system 覆盖电池与合盖，需先装助手）
              off                           关闭防睡眠，并复位系统级设置
              status                        查看层级、电量、助手安装状态
              install-helper                安装提权助手（弹系统密码框，仅授权单个脚本）
              uninstall-helper              卸载助手并复位系统睡眠设置
            """
        }
        print(nosleepHelp)
    }

// 电源方案：接通电源 / 使用电池两套，各自设置三项（可同时开启）
//
//   lidkeep plan                                   查看两套方案与当前生效的是哪套
//   lidkeep plan --ac --lid nothing                接通电源时合盖不睡眠
//   lidkeep plan --battery --keep-awake off        用电池时关掉息屏保持唤醒
//   lidkeep plan --keep-awake on --display-on on   不指定来源 = 两套一起改
case "plan":
    var c = loadConfig()
    var wantAC = false, wantBatt = false
    for a in args.dropFirst(2) {
        if a == "--ac" { wantAC = true }
        if a == "--battery" || a == "--batt" { wantBatt = true }
    }
    // 未指定来源时两套都改：与旧版「一份全局设置」的直觉保持一致
    if !wantAC && !wantBatt { wantAC = true; wantBatt = true }
    var changed = false
    rejectMissingValue(args, from: 2, options: valueOptionsPlan)
    var i = 2
    while i < args.count {
        let a = args[i]
        if a == "--keep-awake", i + 1 < args.count {
            guard let v = onOff(args[i + 1]) else {
                print((L("错误：--keep-awake 需要 on / off，收到: ") + "\(args[i + 1])")); exit(1)
            }
            if wantAC { c.planAC.keepAwake = v }
            if wantBatt { c.planBattery.keepAwake = v }
            changed = true; i += 2
        }
        else if a == "--display-on", i + 1 < args.count {
            guard let v = onOff(args[i + 1]) else {
                print((L("错误：--display-on 需要 on / off，收到: ") + "\(args[i + 1])")); exit(1)
            }
            if wantAC { c.planAC.displayOn = v }
            if wantBatt { c.planBattery.displayOn = v }
            changed = true; i += 2
        }
        else if a == "--lid", i + 1 < args.count {
            guard let la = LidAction(rawValue: args[i + 1].lowercased()) else {
                print((L("错误：--lid 需要 sleep（合盖睡眠）/ nothing（合盖不睡），收到: ") + "\(args[i + 1])")); exit(1)
            }
            if wantAC { c.planAC.lid = la }
            if wantBatt { c.planBattery.lid = la }
            changed = true; i += 2
        }
        else if a == "--ac" || a == "--battery" || a == "--batt" {
            // 来源标记，上面那个 for 已经消费过了。这里必须显式吃掉，
            // 否则会掉进下面的未知参数分支，把 `plan --ac --lid nothing` 这种
            // 文档里写着的用法判成非法。
            i += 1
        }
        else if a.hasPrefix("-") {
            rejectUnknownOption(a, cmd: "plan",
                                ["--ac", "--battery", "--keep-awake", "--display-on", "--lid"])
        }
        else { i += 1 }
    }
    if changed {
        // 三个生效布尔必须同步到当前电源来源那套，否则守护 / 一次性模式仍按旧值跑。
        // 只有前两个是设置；lidAwake 是状态，写进 runtime.json（见下面的 updateRuntime）。
        let p = batteryStatus().onBattery ? c.planBattery : c.planAC
        c.autoNosleep   = p.keepAwake
        c.keepDisplayOn = p.displayOn
        // 落盘被拒（盘上那份 config.json 存在却读不出来）时必须报错退出：
        // 继续往下走会 printPlans 出一份「内存里的方案」，用户看到的是从未生效的假结果。
        guard saveConfig(c) else {
            print(L("错误：配置文件存在但无法解析，已拒绝写入以免覆盖你的设置。请修复或删除该文件后重试。"))
            exit(1)
        }
        // 设置写成功之后才动状态：反过来会在设置落盘失败时留下「状态说合盖不睡、
        // 方案却写着 sleep」的分歧，而用户看到的报错是「什么都没改」。
        updateRuntime { $0.lidAwake = (p.lid == .nothing) }
        print((L("电源方案已保存: ") + "\(configFile)"))
    }
    printPlans(c)

case "config":
    var c = loadConfig()
    rejectMissingValue(args, from: 2, options: valueOptionsConfig)
    var i = 2
    while i < args.count {
        if args[i] == "--key", i + 1 < args.count {
            guard let k = Int64(args[i + 1]), (0...127).contains(k) else {
                print((L("错误：--key 需要 0-127 的虚拟键码，收到: ") + "\(args[i + 1])")); exit(1)
            }
            c.keyCode = k; i += 2
        }
        else if args[i] == "--timeout", i + 1 < args.count {
            guard let t = Double(args[i + 1]), t.isFinite, t >= 0, t <= timeoutUpperBound else {
                print((L("错误：--timeout 需要 0 到 31536000 之间的秒数（0 = 不启用兜底），收到: ") + "\(args[i + 1])")); exit(1)
            }
            c.timeout = t; i += 2
        }
        else if args[i] == "--mods", i + 1 < args.count {
            var f: UInt64 = 0
            for t in args[i + 1].lowercased().split(separator: ",") {
                switch t {
                case "ctrl", "control": f |= MOD_CTRL
                case "alt", "option":  f |= MOD_ALT
                case "cmd", "command": f |= MOD_CMD
                case "shift":          f |= MOD_SHIFT
                default: break
                }
            }
            c.modFlags = f; i += 2
        }
        else if args[i] == "--restore", i + 1 < args.count {
            let v = args[i + 1].lowercased()
            if v == "original" || v == "auto" {
                c.restoreFixed = nil
            } else if let f = Float(v), (0...1).contains(f) {
                c.restoreFixed = f
            } else {
                print((L("错误：--restore 需要 original（关屏前亮度）或 0.0-1.0 的数值，收到: ") + "\(args[i + 1])"))
                exit(1)
            }
            i += 2
        }
        else if args[i] == "--battery", i + 1 < args.count {
            if let v = Int(args[i + 1]), (0...100).contains(v) {
                c.batteryFloor = v
            } else {
                print((L("错误：--battery 需要 0-100 的整数（0 = 不限制），收到: ") + "\(args[i + 1])")); exit(1)
            }
            i += 2
        }
        else if args[i] == "--battery-action", i + 1 < args.count {
            // 取值合法性直接问枚举，而不是在这里再写一遍 0/1/2
            if let v = Int(args[i + 1]), BatteryAction(rawValue: v) != nil {
                c.batteryAction = v
            } else {
                print((L("错误：--battery-action 需要 0 / 1 / 2（0=恢复屏幕，1=恢复并撤销防睡眠，2=只提醒），收到: ") + "\(args[i + 1])")); exit(1)
            }
            i += 2
        }
        else if args[i] == "--lid-timeout", i + 1 < args.count {
            // 与上面的 --timeout 用**同一种**判据：显式区间，负数一律报错。
            // 早先这里走 parseTimeoutArg，而那个函数会夹紧（-1 → 0），于是
            // `--lid-timeout -1` 被静默变成「不限」—— 用户以为设了时限，实际什么都没设。
            // 更糟的是同一个命令里 `--timeout -1` 是报错的，两个同类选项行为相反。
            guard let t = Double(args[i + 1]), t.isFinite, t >= 0, t <= timeoutUpperBound else {
                print((L("错误：--lid-timeout 需要 0 到 31536000 之间的秒数（0 = 不限），收到: ") + "\(args[i + 1])")); exit(1)
            }
            c.lidTimeout = t; i += 2
        }
        else if args[i] == "--lid-on", i + 1 < args.count {
            c.lidOnCommand = args[i + 1]; i += 2
        }
        else if args[i] == "--lid-off", i + 1 < args.count {
            c.lidOffCommand = args[i + 1]; i += 2
        }
        else if args[i] == "--hotkey", i + 1 < args.count {
            let v = args[i + 1].lowercased()
            guard ["on", "off", "true", "false"].contains(v) else {
                print((L("错误：--hotkey 需要 on / off，收到: ") + "\(args[i + 1])")); exit(1)
            }
            c.hotkeyEnabled = (v == "on" || v == "true")
            i += 2
        }
        // 旧开关保留可用：等价于把「息屏后保持唤醒」写进两套方案（与旧版全局语义一致）
        else if args[i] == "--auto-nosleep" {
            c.planAC.keepAwake = true; c.planBattery.keepAwake = true; c.autoNosleep = true; i += 1
        }
        else if args[i] == "--lang", i + 1 < args.count {
            let v = args[i + 1].lowercased()
            // auto 之外一律用 L10n.normalize 判定，而不是在这里再抄一份语言清单 ——
            // 抄一份就多一个「加了语言却忘了改这里」的机会。
            guard v == "auto" || L10n.normalize(v) != nil else {
                print((L("错误：--lang 需要 auto（跟随系统）或语言代码，收到: ") + "\(args[i + 1])"))
                print(L("  可选: ") + L10n.langList)
                exit(1)
            }
            c.lang = v; i += 2
        }
        else if args[i] == "--no-auto-nosleep" {
            c.planAC.keepAwake = false; c.planBattery.keepAwake = false; c.autoNosleep = false; i += 1
        }
        else if args[i] == "--reset" { c = Config(); i += 1 }
        else if args[i].hasPrefix("-") {
            rejectUnknownOption(args[i], cmd: "config",
                                ["--key", "--mods", "--timeout", "--restore", "--battery",
                                 "--battery-action", "--hotkey", "--auto-nosleep",
                                 "--no-auto-nosleep", "--lang", "--reset",
                                 "--lid-timeout", "--lid-on", "--lid-off"])
        }
        else { i += 1 }
    }
    // 热键必须带至少一个修饰键：Carbon RegisterEventHotKey 对无修饰键组合必定注册失败，
    // 存下来只会让热键静默失效（与菜单栏 App 的约束保持一致）。
    if args.count > 2 && c.modFlags == 0 {
        print(L("错误：全局热键必须包含至少一个修饰键，否则系统无法注册（会静默失效）。"))
        print(L("示例: lidkeep config --mods cmd,shift --key 0"))
        exit(1)
    }
    if args.count > 2 {
        // 同上：保存没成功就绝不能打印「已保存」——那是最典型的假成功，
        // 用户会以为改好了，而盘上仍是旧值（甚至是被拒的默认值）。
        guard saveConfig(c) else {
            print(L("错误：配置文件存在但无法解析，已拒绝写入以免覆盖你的设置。请修复或删除该文件后重试。"))
            exit(1)
        }
        print((L("配置已保存: ") + "\(configFile)"))
    }
    var m = ""
    if c.modFlags & MOD_CTRL  != 0 { m += "⌃" }
    if c.modFlags & MOD_ALT   != 0 { m += "⌥" }
    if c.modFlags & MOD_SHIFT != 0 { m += "⇧" }
    if c.modFlags & MOD_CMD   != 0 { m += "⌘" }
    print(L("  热键: ") + "\(m)\(keyName(c.keyCode))   (keyCode \(c.keyCode), mods \(c.modFlags))")
    print((L("  一次性模式超时: ") + timeoutText(c.timeout) + L(" 秒（") + "\(String(format: "%.1f", min(c.timeout, timeoutUpperBound) / 3600))" + L(" 小时，0 = 不限）")))
    print((L("  恢复亮度: ") + "\(c.restoreFixed.map { String(format: L("固定 %.0f%%"), $0 * 100) } ?? L("进入黑屏前的亮度"))"))
    print((L("  电量下限: ") + "\(c.batteryFloor > 0 ? ("\(c.batteryFloor)" + L("%（电池供电且放电时，低于此值拒绝关屏并自动恢复）")) : L("不限制"))"))
    // 文案直接取枚举的 title：与设置面板永远一致，不在 CLI 里再抄一遍
    let actName = (BatteryAction(rawValue: c.batteryAction) ?? .restoreOnly).title
    print((L("  电量触底动作: ") + "\(actName)"))
    print((L("  全局热键: ") + "\(c.hotkeyEnabled ? L("启用") : L("停用（只能从菜单栏点击）"))"))
    print((L("  关屏联动防睡眠: ") + "\(c.autoNosleep ? L("开（黑屏期间阻止系统睡眠，恢复显示时自动复位）") : L("关"))"))
    printPlans(c)
    print((L("  合盖超时: ") + (c.lidTimeout > 0 ? timeoutText(c.lidTimeout) + L(" 秒") : L("不限"))))
    if !c.lidOnCommand.isEmpty { print((L("  合盖执行: ") + c.lidOnCommand)) }
    if !c.lidOffCommand.isEmpty { print((L("  开盖执行: ") + c.lidOffCommand)) }
    print((L("  界面语言: ") + L10n.displayName(c.lang) + L("（--lang ") + L10n.langList + L("）")))
    print(L("  修改: lidkeep config --key 11 --mods ctrl,alt,cmd --timeout 43200 --battery 20 --restore original --auto-nosleep"))

case "off":
    if let pid = servicePid() {                      // 常驻模式：命令文件 + 信号双通道
        try? fm.removeItem(atPath: rejectFile)        // 先清掉上一次的拒绝记录
        try? "off".write(toFile: commandFile, atomically: true, encoding: .utf8)
        kill(pid, SIGUSR1)                            // 菜单栏 App 会忽略信号、只认命令文件
        // 轮询等待：要么进入黑屏（stateFile），要么被拒绝（rejectFile）
        let ok = waitUntil(timeout: 3.0) { fm.fileExists(atPath: stateFile) || fm.fileExists(atPath: rejectFile) }
        if let reason = rejectReason() {
            FileHandle.standardError.write((L("未能关屏：") + "\(reason)" + "\n").data(using: .utf8)!)
            exit(1)
        }
        // 未确认时必须走非 0：文案已经说了「3s 内未确认」，退出码再说「成功」的话，
        // 脚本里的 `lidkeep off && echo 已关屏` 会打印「已关屏」而屏幕还亮着。
        // 与 P1-2 给 toggle 定的口径一致：未被确认的命令不算成功。
        if ok {
            print((L("已进入黑屏（常驻服务 pid=") + "\(pid)" + L("）恢复: 热键或 lidkeep on")))
            exit(0)
        }
        print((L("已发送进入黑屏指令（3s 内未确认，请查看 ") + "\(logPath)" + L("）")))
        exit(1)
    }
    if let r = daemonRunning() { print((L("已在黑屏模式 (pid ") + "\(r.pid)" + L(")，原亮度 ") + "\(r.brightness)")); exit(0) }
    var extra: [String] = []                          // 一次性模式
    var i = 2
    while i < args.count { extra.append(args[i]); i += 1 }
    exit(startOneShotDaemon(extra: extra))

case "on":
    if let pid = servicePid() {
        try? "on".write(toFile: commandFile, atomically: true, encoding: .utf8)
        kill(pid, SIGUSR2)
        let ok = waitUntil(timeout: 3.0) { !fm.fileExists(atPath: stateFile) }
        // 同上：未被确认不算成功，退出码要与文案一致
        if ok { print(L("已恢复显示")); exit(0) }
        print((L("恢复指令已发送（3s 内仍在黑屏，请查看 ") + "\(logPath)" + L("）")))
        exit(1)
    }
    guard let r = daemonRunning() else { print(L("当前不在黑屏模式")); exit(0) }
    kill(r.pid, SIGTERM)
    // 这一条以前连等都没等就直接打印「已恢复显示」，守护没死也照报成功 ——
    // 与 P1-2 的 toggle 是同一类：命令自称成功，实际状态没变。
    let gone = waitUntil(timeout: 3.0) { daemonRunning() == nil }
    if !gone {
        print((L("已发送恢复指令（3s 内仍在黑屏，请查看 ") + "\(logPath)" + L("）")))
        exit(1)
    }
    print((L("已恢复显示，亮度 ") + "\(r.brightness)" + L("，当前实际亮度 ") + "\(readBrightness())"))

case "status":
    let cfg = loadConfig()
    let b = batteryStatus()
    let battText = b.onBattery
        ? (L("电池 ") + "\(b.percent)" + "%" + "\(b.discharging ? L("（放电中）") : "")")
        : L("已接电源")
    if !dsAvailable { print(L("⚠️  亮度接口不可用（DisplayServices 缺失），关屏功能将无法工作")) }
    if let pid = servicePid() {
        print((L("常驻服务运行中 pid=") + "\(pid)" + L("，") + "\(fm.fileExists(atPath: stateFile) ? L("黑屏中") : L("正常显示"))" + L("，当前亮度 ") + "\(readBrightness())"))
    } else if let r = daemonRunning() {
        print((L("一次性模式黑屏中 pid=") + "\(r.pid)" + L(" 待恢复亮度=") + "\(r.brightness)" + L(" 当前亮度 ") + "\(readBrightness())"))
    } else {
        print((L("正常模式（无常驻服务），当前亮度 ") + "\(readBrightness())"))
    }
    print((L("电源: ") + "\(battText)" + L("，电量下限 ") + "\(cfg.batteryFloor > 0 ? "\(cfg.batteryFloor)%" : L("不限"))"))

case "version":
    print("lidkeep \(LK_VERSION) (\(LK_COMMIT))")
    print("  macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print((L("  二进制: ") + "\(exePath)"))
    print((L("  状态目录: ") + "\(base)"))

case "doctor":
    exit(runDoctor())

case "toggle":
    // 一条命令切换，便于绑定到快捷键工具 / 远程脚本，不必先判断当前状态
    if let pid = servicePid() {
        let before = fm.fileExists(atPath: stateFile)
        try? fm.removeItem(atPath: rejectFile)
        // 只走指令文件，不发 SIGUSR1：切换是相对动作，而信号只有「关」一个含义。
        // 常驻服务两条通道都认指令文件（菜单栏 App 忽略信号，CLI 服务两者都读），
        // 发信号只会让 CLI 服务多做一次 blackout，把状态又推回去。
        try? "toggle".write(toFile: commandFile, atomically: true, encoding: .utf8)
        let changed = waitUntil(timeout: 3.0) {
            fm.fileExists(atPath: stateFile) != before || fm.fileExists(atPath: rejectFile)
        }
        if let reason = rejectReason() {
            FileHandle.standardError.write((L("未能切换：") + "\(reason)" + "\n").data(using: .utf8)!)
            exit(1)
        }
        if !changed {
            FileHandle.standardError.write((L("切换指令未被常驻服务响应（3s 内状态未变化，请查看 ") + "\(logPath)" + L("）") + "\n").data(using: .utf8)!)
            exit(1)
        }
        print(fm.fileExists(atPath: stateFile)
              ? (L("已进入黑屏（常驻服务 pid=") + "\(pid)" + L("）"))
              : L("已恢复显示"))
        exit(0)
    }
    if let r = daemonRunning() {
        kill(r.pid, SIGTERM)
        _ = waitUntil(timeout: 3.0) { daemonRunning() == nil }
        print((L("已恢复显示，亮度 ") + "\(r.brightness)"))
        exit(0)
    }
    exit(startOneShotDaemon(extra: []))

case "bright":
    if args.count > 2 {
        // 显式校验而不是默默 clamp：越界值说明用户搞错了单位（例如当成了百分比），
        // 静默改写成极值会让「设成 1.0 结果全黑」这类困惑无法追溯。
        guard let v = Float(args[2]) else {
            FileHandle.standardError.write((L("错误：亮度需要 0.0-1.0 的数值，收到: ") + "\(args[2])" + "\n").data(using: .utf8)!)
            exit(1)
        }
        guard (0...1).contains(v) else {
            FileHandle.standardError.write((L("错误：亮度必须在 0.0-1.0 之间，收到: ") + "\(args[2])" + "\n").data(using: .utf8)!)
            exit(1)
        }
        if setBrightness(v) { print((L("亮度 -> ") + "\(v)")) }
        else {
            FileHandle.standardError.write(L("设置亮度失败：亮度接口不可用或被系统拒绝（当前 macOS 可能已移除 DisplayServices）\n").data(using: .utf8)!)
            exit(1)
        }
    } else {
        let v = readBrightness()
        if v < 0 { print(L("读取亮度失败：亮度接口不可用")); exit(1) }
        print((L("当前亮度 ") + "\(v)"))
    }

default:
    let helpBody: String
    // 这段长帮助是多行字面量、不走文案表，因此只有中/英两套。
    // 判据必须写成「不是中文」而不是「是英文」：否则日/韩/德/法/西用户会掉进
    // else 分支拿到中文帮助，比拿到英文更难用。
    if !L10n.isChinese {
        helpBody = """
        lidkeep — turn the display off without putting the Mac to sleep.

          Recommended: the menu bar app (LidKeep.app), with a zero-permission hotkey. See the README.

        CLI usage:
          lidkeep service install             Install the resident service (launches at login, hotkey works)
          lidkeep service uninstall           Remove the resident service
          lidkeep off / on / toggle           Blank / restore / toggle
          lidkeep status                      Show state (including power source and battery)
          lidkeep doctor                      Full self-check: blanking, display control, processes, leftovers
          lidkeep version                     Print the version
          lidkeep config --key 11             View or change the hotkey, timeout, battery floor and interface language
          lidkeep plan --ac --lid nothing     View or change the power plans (on AC / on battery)
          lidkeep bright [0.0-1.0]            Read or write brightness directly

          Without the resident service: lidkeep off [--timeout SECONDS] [--no-timeout]

        Anti-sleep (prevents system sleep; independent of blanking):
          lidkeep nosleep on                  Enable (process level: AC power only)
          lidkeep nosleep on --system         Enable (system level: covers battery and closed lid; needs the helper)
          lidkeep nosleep on --timeout 3600   Stop automatically after a duration
          lidkeep nosleep off / status        Disable / show level, battery and helper state
          lidkeep nosleep install-helper      Install the privileged helper (one system password prompt)
          lidkeep nosleep uninstall-helper    Remove the helper and reset system sleep settings

        Why the system level needs a helper: per its man page, caffeinate -s only works on AC power,
        so battery and closed-lid cases need pmset disablesleep, which requires root.
        The helper grants a single root:wheel script with four fixed arguments, and is never installed by default.

        Lid blackout: while anti-sleep runs, the daemon watches the SMC lid switch and turns the built-in
        display off automatically (external displays are untouched); brightness is restored when the lid
        opens, and also when the daemon stops — never leaving a black screen behind.

        Default hotkey: ⌃⌥⌘B (B = keyCode 11). Change it: lidkeep config --key 11 --mods ctrl,alt,cmd
        Hotkeys use the system-level Carbon path and need no permissions; if another app owns the combo it is logged.
        Without a hotkey you can still use: lidkeep on (including over SSH) / one-shot mode with a 12 h fallback
        Battery guard: blanking is refused below 20% on battery, and restored if it drops below while blanked (disable: config --battery 0)
        """
    } else {
        helpBody = """
        lidkeep —— 关屏但不睡眠（显示器熄灭，系统保持唤醒，远程可正常操控）

          推荐方式：菜单栏 App（LidKeep.app），热键零授权。见项目 README。

        CLI 用法:
          lidkeep service install            安装常驻服务（开机自启，热键直接开关）
          lidkeep service uninstall          卸载常驻服务
          lidkeep off / on / toggle          进入 / 退出 / 切换黑屏
          lidkeep status                     查看状态（含电源与电量）
          lidkeep doctor                     综合自检：关屏能力、显示器可控性、进程、残留
          lidkeep version                    查看版本
          lidkeep config --key 11            查看/修改热键、超时、电量下限、界面语言
          lidkeep plan --ac --lid nothing    查看/修改电源方案（接通电源 / 使用电池，三项可同时开）
          lidkeep bright [0.0-1.0]           直接读写亮度

          不用常驻服务时: lidkeep off [--timeout 秒] [--no-timeout]

        防睡眠（阻止系统睡眠，与关屏相互独立）:
          lidkeep nosleep on                 开启（进程级：仅在接电源时有效）
          lidkeep nosleep on --system        开启（系统级：覆盖电池供电与合盖，需助手）
          lidkeep nosleep on --timeout 3600  指定时长后自动停止
          lidkeep nosleep off / status       关闭 / 查看层级、电量、助手状态
          lidkeep nosleep install-helper     安装提权助手（弹系统密码框）
          lidkeep nosleep uninstall-helper   卸载助手并复位系统睡眠设置

        为什么系统级需要助手: caffeinate -s 的断言按 man page 明写「仅 AC 电源有效」，
        所以电池供电与合盖这两种场景，进程级断言无解，只能用 pmset disablesleep（需 root）。
        助手只授权单个 root:wheel 脚本的四个固定参数，且默认不安装。

        合盖熄屏: 防睡眠运行期间，守护进程经 SMC 检测合盖并自动熄灭内屏（外接屏不受
        影响），开盖自动恢复亮度；守护停止时也会恢复，不留黑屏残局。

        默认热键: ⌃⌥⌘B (B=keyCode 11)，修改: lidkeep config --key 11 --mods ctrl,alt,cmd
        热键走系统级全局热键（Carbon），不需要任何授权；若组合被其他 App 占用会写入日志。
        未注册热键时仍可用: lidkeep on（含远程 SSH）/ 一次性模式 12 小时超时兜底
        电量保护: 默认低于 20% 且使用电池时拒绝关屏，黑屏中跌破则自动恢复（config --battery 0 关闭）
        """
    }
    print(helpBody)
}
