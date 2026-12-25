import Foundation
import Darwin

// MARK: - 机器的当前状态（与用户设置分开存）
//
// `config.json` 曾经同时装两类东西：
//   * 用户的设置 —— planAC / planBattery / batteryFloor / lidTimeout / lidOnCommand …
//   * 机器的状态 —— lidAwake（合盖模式是否开着）、lastUpdateCheckAt（上次检查更新）
//
// 两者混在一起，加上 `Config` 是**整份覆盖写**，于是「程序想改一个状态字段」必然
// 重写全部设置。2026-10-13 的事故就是这么发生的：更新检查只想改 lastUpdateCheckAt，
// 一次瞬时读失败让整份设置归零（301 字符的合盖命令、1800 秒合盖超时、两套方案全没）。
// `configOnDiskUnreadable` 挡住了那一次，但**结构没变** —— 换个入口仍会重演。
//
// 拆开之后：
//   * `config.json` 只在用户改设置时写
//   * `runtime.json` 只装状态，损坏也只影响状态，用户设置不受牵连
//   * 两者的损坏处理可以不同：设置宁可拒绝写，状态可以重建（重建的代价只是
//     「这次开机要重新点一次合盖开关」，而不是「用户的配置蒸发」）

struct RuntimeState: Codable {
    /// 合盖不睡眠长期模式（菜单一键开关，重启后自动恢复）。
    var lidAwake: Bool = false
    /// 上次自动检查更新的 Unix 时间戳，仅用于 24 小时节流。
    var lastUpdateCheckAt: Double = 0

    enum CodingKeys: String, CodingKey { case lidAwake, lastUpdateCheckAt }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 逐字段 try? 容错：单字段类型损坏（如 lastUpdateCheckAt 写成字符串）只回退该字段，
        // 绝不抛错导致整份 RuntimeState 丢失（特别是 lidAwake）。
        lidAwake = (try? c.decodeIfPresent(Bool.self, forKey: .lidAwake)) ?? false
        let rawTs = (try? c.decodeIfPresent(Double.self, forKey: .lastUpdateCheckAt)) ?? 0
        lastUpdateCheckAt = (rawTs.isFinite && rawTs >= 0) ? rawTs : 0
    }
}

let runtimeFile = base + "/runtime.json"

/// 进程内最后一次成功读到的状态。读失败时返回它，理由与 `lastGoodConfig` 相同：
/// 返回默认值（lidAwake=false）会让「按状态对齐机器」的调用方以为合盖模式已关闭，
/// 而守护其实正在跑 —— 那正是这个功能存在的理由被抹掉。
private var lastGoodRuntime: RuntimeState? = nil

/// 读取状态。文件不存在时从 `config.json` 的旧字段迁移一次（只读不写）。
func loadRuntime() -> RuntimeState {
    if let d = try? Data(contentsOf: URL(fileURLWithPath: runtimeFile)),
       let r = try? JSONDecoder().decode(RuntimeState.self, from: d) {
        lastGoodRuntime = r
        return r
    }
    if let good = lastGoodRuntime { return good }
    return legacyRuntimeFromConfig()
}

/// 首次运行、或 `runtime.json` 被删时，从 `config.json` 里的旧字段取一次初值。
///
/// 只读不写：调用方会在下一次 `updateRuntime` 时落盘。这样「只看一眼」的路径
/// （doctor / status）不会因为读一次就凭空产生一个文件。
private func legacyRuntimeFromConfig() -> RuntimeState {
    var r = RuntimeState()
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: configFile)),
          let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return r }
    if let b = o["lidAwake"] as? Bool { r.lidAwake = b }
    if let n = o["lastUpdateCheckAt"] as? NSNumber, n.doubleValue.isFinite { r.lastUpdateCheckAt = n.doubleValue }
    return r
}

/// 写入状态。与 `saveConfig` 同一套原子写与锁，但**不检查** `configOnDiskUnreadable`：
/// 状态与设置是两份文件，设置读不出来不影响状态的可写性。
@discardableResult
func saveRuntime(_ r: RuntimeState) -> Bool {
    withConfigLock { saveRuntimeUnlocked(r) }
}

private func saveRuntimeUnlocked(_ r: RuntimeState) -> Bool {
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let d = try? enc.encode(r) else { return false }
    let tmp = runtimeFile + ".tmp." + UUID().uuidString
    let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
    guard fd >= 0 else { return false }
    let wrote = writeAll(fd, d) && fsync(fd) == 0
    close(fd)
    guard wrote else { try? fm.removeItem(atPath: tmp); return false }
    if rename(tmp, runtimeFile) != 0 { try? fm.removeItem(atPath: tmp); return false }
    lastGoodRuntime = r
    return true
}

/// 立刻重读 → 改 → 写。状态更新的唯一入口。
///
/// 与 `updateConfig` 共用同一把锁：两者经常在同一个动作里一起改（例如合盖开关
/// 既要清 lidAwake 又要归位方案），共用锁让它们不会互相插队。
func updateRuntime(_ mutate: (inout RuntimeState) -> Void) {
    withConfigLock {
        var r = loadRuntime()
        mutate(&r)
        _ = saveRuntimeUnlocked(r)
    }
}
