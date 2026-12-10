# LidKeep 配置参考（config.json）

> 本文档目前仅提供中文版，字段名与命令行参数在全语言下一致（功能详述见 [DETAILS.md](DETAILS.md)）。

配置文件路径：`~/Library/Application Support/LidKeep/config.json`（可通过环境变量 `LIDKEEP_DATA_DIR` 重定向，用于测试隔离）。

**核心读写原则**：
1. **损坏不覆盖**：单个字段缺失会回退默认值；若整份 JSON 语法损坏或读取失败，LidKeep 会拒绝写入并在 `LidKeep.log` 报错，绝不用默认值覆盖你的已有配置。
2. **电源方案为真值**：`planAC` 与 `planBattery` 是唯一持久化真值；顶层的 `autoNosleep` 与 `keepDisplayOn` 只是当前生效方案的派生投影，请勿单独修改它们（会被周期巡检覆盖）。
3. **运行态隔离**：`lidAwake` 与 `lastUpdateCheckAt` 存储在同目录的 `runtime.json` 中，避免写时间戳时误伤用户配置（`runtime.json` 损坏可安全删除重置）。

---

## 顶层字段

| 字段 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| `keyCode` | Int | `11` (`B`) | 全局热键虚拟键码 |
| `modFlags` | UInt64 | `1835008` (`⌃⌥⌘`) | 修饰键掩码（`MOD_CTRL \| MOD_ALT \| MOD_CMD`） |
| `hotkeyEnabled` | Bool | `true` | 是否启用全局热键（必须至少包含一个修饰键） |
| `timeout` | Double | `43200` | 黑屏兜底超时（秒，12 小时；`0` 关闭） |
| `restoreFixed` | Float? | `nil` | 恢复亮度的固定值；`nil` 表示恢复黑屏前亮度 |
| `batteryFloor` | Int | `20` | 电量下限 %（`0` 为不限制） |
| `batteryAction` | Int | `0` | 触底动作：`0` 仅恢复屏幕 · `1` 恢复屏幕并撤销防睡眠 · `2` 仅通知 |
| `lidBlackout` | Bool | `true` | 合盖后熄灭内屏 |
| `lidTimeout` | Double | `0` | 合盖保持唤醒时限（秒，从合盖起算；`0` 不限） |
| `lidOnCommand` | String | `""` | 合盖熄屏后执行的 shell 命令 |
| `lidOffCommand` | String | `""` | 开盖 / 超时 / 守护退出时执行的 shell 命令 |
| `lang` | String | `"auto"` | 界面语言：`auto` / `zh` / `en` / `ja` / `ko` / `de` / `fr` / `es` |
| `autoCheckUpdate` | Bool | `true` | 每 24 小时后台静默检查更新 |
| `planAC` / `planBattery` | PowerPlan | 见下 | 插电 / 电池各自独立的电源方案 |
| `autoNosleep` / `keepDisplayOn` | Bool | `false` | 当前方案的只读投影（勿手改） |

### `PowerPlan` 结构
- `keepAwake`（Bool，默认 `false`）：息屏后阻止系统睡眠。
- `displayOn`（Bool，默认 `false`）：阻止显示器自动睡眠。
- `lid`（String，默认 `"sleep"`）：合盖行为，`"sleep"`（交回系统）或 `"nothing"`（保持唤醒）。

### 修饰键掩码参考
`MOD_SHIFT = 1 << 17`（⇧） · `MOD_CTRL = 1 << 18`（⌃） · `MOD_ALT = 1 << 19`（⌥） · `MOD_CMD = 1 << 20`（⌘），按位或组合。

---

## 行为边界与合盖命令说明

### 哪些操作会改写电源方案？
**只有手动执行 `lidkeep nosleep off`（不带 `--no-touch-plan`）会归位方案。**  
`--timeout` 到点、合盖时限 `lidTimeout` 到点、电量触底、过热保护释放断言等自动路径均**不会**抹掉你的 `planAC` / `planBattery`。其中 `lidTimeout` 到点后在开盖前不会被自动巡检重新拉起，开盖或手动调整方案后重新计时。

### 合盖命令（`lidOnCommand` / `lidOffCommand`）
- 两条命令成对运行：只有 `lidOnCommand` 执行过，结束周期（开盖、超时或停止守护）时才会执行 `lidOffCommand`。
- 以当前用户身份经 `/bin/sh -c` 执行，30 秒超时，已补齐 `/opt/homebrew/bin` 与 `/usr/local/bin` 至 `PATH`。
- **注意**：`lidOffCommand` 跑在退出收尾路径上（接管进程仅等待 3–5 秒），请保持命令简短且可重复执行。

---

## 修改配置与示例

**推荐通过 CLI 修改（自动保持方案与投影同步）**：

```bash
lidkeep config --key 11 --mods ctrl,alt,cmd --timeout 43200
lidkeep config --battery 20 --battery-action 0
lidkeep config --lid-timeout 7200
lidkeep config --lid-on "pkill llama-server" --lid-off "open -a Ollama"
lidkeep plan --ac --lid nothing
lidkeep plan --battery --keep-awake off --display-on on
```

**典型 `config.json` 示例**（插电合盖不睡、电池合盖正常休眠、20% 电量保护）：

```json
{
  "planAC":      { "keepAwake": false, "displayOn": false, "lid": "nothing" },
  "planBattery": { "keepAwake": false, "displayOn": false, "lid": "sleep" },
  "batteryFloor": 20,
  "batteryAction": 0,
  "hotkeyEnabled": true,
  "keyCode": 11,
  "modFlags": 1835008
}
```

运行 `lidkeep doctor` 可查看当前生效的完整配置与两套方案真值。
