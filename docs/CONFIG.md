# LidKeep 配置参考（config.json）

> 本文档目前**只有中文版**（English version pending）。字段名、命令行参数与 JSON 结构在两种语言下完全一致，必要时可对照 [DETAILS.md](DETAILS.md)。

配置文件位于：

```
~/Library/Application Support/LidKeep/config.json
```

菜单栏 App 与 CLI **共写同一份**文件。它使用逐字段容错解析：单个字段缺失或损坏只会退回默认值，不会让整份配置解析失败（那样会连热键、电量下限一起被重置）。

**但整份文件读不出来时（文件在，只是 JSON 语法坏了、或读不到），LidKeep 不会用默认值把它覆盖掉。**
这是刻意的：这份文件是你全部设置的唯一副本，而写入是整份覆盖写 —— 一旦用兜底值回写，
你的合盖命令、两套电源方案、电量下限会一起消失，而且不会有任何提示。
（2026-10-13 真实发生过一次：菜单栏 App 只是想去更新「上次检查更新的时间戳」，
起因是读文件的那一瞬间失败，结果 301 字符的合盖降耗命令、1800 秒合盖超时、
两套方案和电量下限 80 全部归零。）

现在的行为是：**拒绝这一次落盘**，在 `LidKeep.log` 里记一条说明，CLI 也会直接报错退出。
文件本身一字未动，你修好它、或者删掉它，就能恢复正常 —— 删掉之后 LidKeep 会按
首次运行生成一份默认配置。只有「文件确实不存在」才走默认值。

> 这个目录可以用环境变量 `LIDKEEP_DATA_DIR` 整体改到别处（配置、日志、pid、状态文件都跟着走）。
> 它是给开发脚本用的隔离开关：设上它，测试就在临时目录里跑，碰不到你正在用的这份配置。
> 留空或不设即标准位置，行为与从前完全一致。

> **重要心智模型：电源方案是真值，两个布尔是「投影」。**
> `planAC` / `planBattery`（每个都是一个 `PowerPlan`）是你真正保存下来的东西。
> `autoNosleep` / `keepDisplayOn` 只是「当前电源来源那套方案」的派生值，
> **不单独持久化**。改耗电行为请走 `lidkeep plan`（或直接编辑方案），不要只改投影布尔：
> 周期性的方案重算会把投影重新算回去，你的改动会被无声抹掉。

> **机器状态不在这个文件里。** 「合盖模式是否开着」(`lidAwake`) 与「上次检查更新的时间」
> (`lastUpdateCheckAt`) 存在同一目录的 `runtime.json`。它们是「这台机器此刻在做什么」，
> 不是你的偏好 —— 放在一起时，记一次时间戳就要把整份设置重写一遍，而那正是
> 「一次读失败把全部设置归零」的通道。`runtime.json` 损坏或删除只影响状态本身
> （最坏是重新点一次合盖开关），不会碰到你的方案、命令与电量设置。
> 旧版本的 `config.json` 里若还有这两个键，会在第一次读取时被搬进 `runtime.json`，
> 之后就不再出现在设置里。

## 顶层字段

| 字段 | 类型 | 默认 | 含义 |
|---|---|---|---|
| `keyCode` | Int | `11` (B) | 全局热键的虚拟键码 |
| `modFlags` | UInt64 | `MOD_CTRL\|MOD_ALT\|MOD_CMD` (⌃⌥⌘) | 修饰键位掩码，见下表 |
| `timeout` | Double | `43200` | 黑屏后自动恢复的兜底超时（秒）；`0` 关闭 |
| `restoreFixed` | Float? | `nil` | 恢复时的固定亮度；`nil` = 恢复黑屏前的亮度 |
| `batteryFloor` | Int | `20` | 电量下限 %；`0` = 不限制 |
| `batteryAction` | Int | `0` | 触底时做什么，见下表 |
| `hotkeyEnabled` | Bool | `true` | 是否注册全局热键；关掉后只能从菜单栏点击 |
| `autoNosleep` | Bool | `false` | 关屏时联动防睡眠（投影，真值在方案 `keepAwake`） |
| `lidBlackout` | Bool | `true` | 合盖后关掉内屏（独立开关） |
| `lidTimeout` | Double | `0` | 合盖保持唤醒的时限（秒），从**合盖那一刻**起算；`0` = 不限 |
| `lidOnCommand` | String | `""` | 合盖熄屏后执行的命令；`""` = 不执行 |
| `lidOffCommand` | String | `""` | 开盖 / 超时 / 守护退出时执行的命令；`""` = 不执行 |
| `lang` | String | `"auto"` | 界面语言：`auto`(跟随系统) / `zh` / `en` / `ja` / `ko` / `de` / `fr` / `es` |
| `keepDisplayOn` | Bool | `false` | 保持屏幕常亮（投影，真值在方案 `displayOn`） |
| `autoCheckUpdate` | Bool | `true` | 后台自动检查更新（节流 24h） |
| `schemaVersion` | Int | — | 配置 schema 版本（自动迁移用） |
| `planAC` | PowerPlan | 见下 | 接通电源时的方案 |
| `planBattery` | PowerPlan | 见下 | 使用电池时的方案 |

### 合盖时限到点之后

`lidTimeout` 到点后守护会自行退出，并在**开盖之前**不会被任何**自动**路径重新拉起 ——
周期巡检、插拔电源、App 启动恢复、外部改动配置都不会重置这个时限。这是刻意的：
插一次电源就重新计时的话，用户设的「合盖超过 30 分钟就允许睡眠」会变成「一直不睡」，
而日志里只有一次「自动放开」，事后完全看不出是谁撤销的。

属于**用户主动意图**的两条路径不受此限制，会重新计时：改电源方案、在菜单里手动重试。
用户开盖后，下一个合盖周期照常重新开始计时。

时限本身可以在运行中改动。它由守护在**启动时**经命令行参数（`--lid-timeout`）接收，
运行时不重读，所以改完 App 会**先停后起**把新值交给守护 —— 设置面板、
`lidkeep config --lid-timeout`、手改 `config.json` 三条路径都会这么做，改完即时生效。
（`nosleep on --lid-timeout N` 是另一次性的显式覆盖，只影响它自己拉起的那个守护。）

### 哪些路径会改动你的电源方案

**只有一条：你亲手敲的 `nosleep off`。** 其余全部路径都不动 `planAC` / `planBattery`：

| 路径 | 是否归位方案 | 为什么 |
|---|---|---|
| `nosleep off`（不带 `--no-touch-plan`） | **会** | 你说「不要了」。不清方案的话 App 15 秒内会按方案把守护拉回来，命令等于被静默撤销 |
| 守护 `--timeout` 到点 | 不会 | 它只约束**本次守护的寿命**；结束后按方案该不该继续，由方案说话 |
| 守护合盖时限到点 | 不会 | 只落一个「本轮已放开」标记，开盖即清除 |
| 守护电量触底 | 不会 | 电量是瞬时状态，插电即恢复 |
| App 按方案收尾 / 过热保护 | 不会 | 走 `off --no-persist --no-touch-plan` |

`--timeout` 那一条值得说清楚：`lidkeep nosleep on --timeout 3600` 是「先保持唤醒一小时」，
到点后守护退出。若你的方案本来就写着「接电源时合盖不睡」，守护会在 15 秒内被按方案
重新拉起 —— **方案才是你的长期设置，临时请求结束后由它接管**。要限住「合盖保持唤醒」
的时长，用 `lidTimeout`（见上一节），不要靠 `--timeout`。

### 修饰键掩码（`modFlags`）

| 常量 | 值 | 键 |
|---|---|---|
| `MOD_SHIFT` | `1 << 17` | ⇧ |
| `MOD_CTRL` | `1 << 18` | ⌃ |
| `MOD_ALT` | `1 << 19` | ⌥ |
| `MOD_CMD` | `1 << 20` | ⌘ |

组合时按位或，例如 `⌃⌥⌘` = `MOD_CTRL | MOD_ALT | MOD_CMD` = `(1<<18)|(1<<19)|(1<<20)` = 262144|524288|1048576 = 数值 `1835008`。

全局热键**必须至少包含一个修饰键**；macOS 拒绝无修饰键的全局热键。

### `batteryAction`（触底动作）

| 值 | 名称 | 行为 |
|---|---|---|
| `0` | `restoreOnly` | 只恢复屏幕；并放开「保持屏幕常亮」（保留防睡眠） |
| `1` | `restoreAndRelease` | 恢复屏幕 **并** 撤销防睡眠（全面放手） |
| `2` | `notifyOnly` | 只通知，状态原样保留 |

**触底时放不放手的决定权在 `batteryAction`** —— 三种取值里的两种都明确表示不要放手：
`restoreOnly` 是「恢复屏幕，**防睡眠继续**」，`notifyOnly` 是「只提醒，不自动干预」。
所以只有 `restoreAndRelease` 会撤销防睡眠，判据统一在 `batteryReleasesAntiSleep`，
守护自己的电量心跳与 App 的启动门（`batteryBlocksStart`）都按它行事。

> 这条判据原先在两端各写一份、且都写错了：启动门只豁免 `notifyOnly`，守护的心跳则
> 完全不看 `batteryAction`、一律放手。于是 `notifyOnly` 下 App 拉起守护、守护 30 秒后
> 自己停掉、App 再拉起，形成 30 秒周期的抖动并刷日志；`restoreOnly` 下用户明明选了
> 「防睡眠继续」，守护却在 30 秒内把它停掉。

守护放手时只清「合盖不睡」的生效标志，**不动你的电源方案**：电量与过热一样是瞬时状态，
插上电源就恢复，而归位方案意味着「一次电量掉到下限」就永久丢掉你设的合盖项 ——
与过热保护走 `off --no-persist` 是同一条规矩（完整清单见「哪些路径会改动你的电源方案」）。
「恢复屏幕」那一半由常驻 App 负责，它有自己的提醒锁，不会每 30 秒刷一次。

## PowerPlan（单一电源来源下的方案）

| 字段 | 类型 | 默认 | 含义 |
|---|---|---|---|
| `keepAwake` | Bool | `false` | 息屏后保持唤醒（关屏/息屏期间阻止**系统**睡眠，屏幕照常熄灭） |
| `displayOn` | Bool | `false` | 保持屏幕常亮（阻止**显示器**自动睡眠） |
| `lid` | String | `"sleep"` | 合盖时：`"sleep"`(交回系统) / `"nothing"`(保持唤醒) |

三个开关互不排斥：`keepAwake` 作用于系统、`displayOn` 作用于显示器、`lid` 独立于前两者。

## 合盖命令（`lidOnCommand` / `lidOffCommand`）

「合盖保持唤醒」通常是为了让机器替你做点事（远程接入、跑编译、挂着本地模型）。
这两条命令让你在合盖/开盖时自动把周边环境一起切换，例如合盖时关掉本地大模型服务、
开盖时再拉起来。

| 字段 | 何时执行 | 执行几次 |
|---|---|---|
| `lidOnCommand` | 合盖、内屏熄灭之后 | 每个合盖周期**至多一次** |
| `lidOffCommand` | 开盖 / `lidTimeout` 到点 / 守护被停止 | 对应周期**恰好一次** |

两条命令是**成对**的：只有 `lidOnCommand` 真的执行过，退出时才会去跑
`lidOffCommand`；因此「超时自动放开」这条路径不会留下「起了服务却没人关」的状态。

执行细节：

- 经 `/bin/sh -c` 执行，**30 秒**超时，超时或失败只记日志，不阻塞守护。
- 环境里会补上 `/opt/homebrew/bin` 与 `/usr/local/bin`——从访达启动的 App
  继承到的 `PATH` 几乎为空，不补的话 `node`、`ffmpeg` 这类命令会找不到。
- 会清掉内部的 `LIDKEEP_QUIET` 开关，所以你指定的命令仍能弹通知。
- **不以 root 运行**，与提权助手无关；助手仍然只认四个字面量参数。
- 退出时跑的 `lidOffCommand` 属于**收尾路径**：若此刻有另一个 LidKeep 进程接管
  （改方案、重启守护、`nosleep off`），它只等 3–5 秒就会强制结束守护，命令可能被**截断**。
  请把它写成**短小、可重复执行**的；日志里会先出现「开始执行退出命令」一行，
  若其后没有完成行，即说明进程是被强制结束的。

> 合盖命令在**内屏熄灭之后**才执行（若熄屏开关已关掉，则合盖判定一成立就执行）。
> 顺序是刻意的：命令可能耗满 30 秒，先熄屏才能让屏幕立刻黑下去，
> 而不是「盖子已经合上、屏幕还亮着等命令跑完」。
> 反过来，命令里如果自己去动显示器亮度，会和 LidKeep 的熄屏逻辑打架。

## 修改配置的两种方式

**1. 用 CLI（推荐，自动保持方案/投影一致）：**

```bash
lidkeep config --key 11 --mods ctrl,alt,cmd --timeout 43200
lidkeep config --battery 20                 # 电量下限 %
lidkeep config --battery-action 0           # 0/1/2
lidkeep config --hotkey off                 # 关闭全局热键
lidkeep config --lid-timeout 7200           # 合盖保持唤醒最多 2 小时（0 = 不限）
lidkeep config --lid-on  "pkill llama-server"        # 合盖时执行
lidkeep config --lid-off "open -a Ollama"            # 开盖/超时/退出时执行
lidkeep plan --ac --lid nothing             # 接电时合盖保持唤醒
lidkeep plan --battery --keep-awake off --display-on on
lidkeep plan --keep-awake on               # 不加 --ac/--battery = 同时改两套
```

**2. 手写 JSON（仅当你知道自己在做什么）：** 直接编辑 `planAC` / `planBattery`，
不要只改 `autoNosleep` / `keepDisplayOn` 这两个投影，它们会被周期重算覆盖。
改完保存即可，App/CLI 会重载。

## runtime.json（机器状态，不是设置）

同目录下的 `runtime.json` 只装两样东西：

| 字段 | 类型 | 含义 |
|---|---|---|
| `lidAwake` | Bool | 合盖不睡眠长期模式是否开着（真值在方案 `lid`） |
| `lastUpdateCheckAt` | Double | 上次自动检查更新的 Unix 时间戳（仅用于 24h 节流） |

两份文件都是 0600 权限，都按「写临时文件 → `fsync` → `rename`」落盘，并共用同一把
跨进程写锁（`config.lock`，永不删除）。**不要手工编辑 `runtime.json`**：它每次都由程序
整份重写，改它不如用菜单或 `lidkeep plan`。删掉它是安全的 —— 最坏结果是合盖模式回到关闭，
重新点一次开关即可。

> 一份文件损坏时另一份不受牵连：`config.json` 读不出来会拒绝落盘并保留你原有的设置，
> 而 `runtime.json` 读不出来只会退回「上一次成功读到的状态」，不会影响任何偏好。

## 示例：始终接电、合盖保持唤醒、电池时老实睡觉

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

> 想看当前生效的完整配置：`lidkeep doctor`（会同时打印两套方案的真值，不只是投影）。
