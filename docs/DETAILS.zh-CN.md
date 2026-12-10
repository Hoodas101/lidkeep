# LidKeep — 完整说明

本文是 [README.zh-CN.md](../README.zh-CN.md) 的详细参考，涵盖全部 CLI 命令、防睡眠与提权助手设计、原理实测、过热保护、常见问题与开发指南。

- [使用与 CLI](#使用与-cli)
- [防睡眠与合盖运行](#防睡眠与合盖运行)
- [原理与实测](#原理与实测)
- [过热保护与安全机制](#过热保护与安全机制)
- [界面语言](#界面语言)
- [环境要求与已知限制](#环境要求与已知限制)
- [常见问题](#常见问题)
- [开发与构建](#开发与构建)

---

## 使用与 CLI

**菜单栏图标（☀ / 🌙）**：
- **关闭显示器（`⌃⌥⌘B`）**：立即切断背光，机器照常运行（快捷键必须包含至少一个修饰键）。
- **状态：… ▸**：标题即当前状态（如 `状态：电源保持唤醒`），点开可调整此刻生效的那套电源方案。
- **安装提权助手（首次使用）…**：让「合盖时保持唤醒」覆盖电池与合盖场景（需一次管理员密码）。
- **设置… / 登录时启动 / 检查更新… / 关于 LidKeep**。

**常用 CLI 命令**：

```bash
lidkeep off                    # 立即熄屏（默认 12 小时兜底自动恢复）
lidkeep off --timeout 3600     # 自定义兜底超时（秒）
lidkeep on                     # 恢复显示（SSH 同样有效）
lidkeep toggle                 # 一键切换
lidkeep status                 # 查看当前状态、电源来源与电量
lidkeep doctor                 # 综合自检（显示控制、进程、残留、远控占用）
lidkeep version                # 查看版本
lidkeep bright 0.5             # 直接读写系统亮度
lidkeep service install        # 作为 launchd 服务常驻（无需打开菜单栏 App）

# 配置与电源方案
lidkeep config --key 11 --mods ctrl,alt,cmd --timeout 43200
lidkeep config --battery 20                 # 电量下限 %（低于则拒绝/退出黑屏，0 = 关闭）
lidkeep config --auto-nosleep               # 关屏自动联动防睡，恢复时复位
lidkeep config --lid-timeout 7200           # 合盖保持唤醒时限（秒，0 = 不限）
lidkeep config --lid-on  "pkill llama-server"   # 合盖熄屏后执行
lidkeep config --lid-off "open -a Ollama"       # 开盖 / 超时 / 退出时执行

lidkeep plan                                # 查看两套方案及当前生效项
lidkeep plan --ac --lid nothing             # 插电时合盖保持唤醒
lidkeep plan --battery --keep-awake off --display-on on
lidkeep plan --keep-awake on                # 不加 --ac/--battery 表示同时修改两套
```

> **多显示器说明**：关屏作用于所有在线显示器，但多数 HDMI / DVI / DP 外接屏不支持软件调亮度；`lidkeep doctor` 会明确列出哪些屏幕不可控。

---

## 防睡眠与合盖运行

黑屏只关背光，系统仍会按电源设置睡眠。若需在黑屏或合盖期间持续工作，可开启防睡眠：

```bash
lidkeep nosleep setup                  # 一键装助手 + 联动关屏 + 立即防睡
lidkeep nosleep on                     # 进程级（caffeinate，仅插电有效）
lidkeep nosleep on --system            # 系统级（覆盖电池与合盖，需先装助手）
lidkeep nosleep on --timeout 3600      # 定时自动停止
lidkeep nosleep status                 # 查看层级、电源与持续时间
lidkeep nosleep off                    # 停止并复位
```

### 合盖保持唤醒
在菜单栏选择 **合盖时 ▸ 保持唤醒** 即可。守护进程通过 SMC 传感器（`MSLD` 键）检测合盖状态：合盖时将内屏亮度归零（不影响外接显示器），开盖自动恢复，App 或系统重启后也会自动恢复守护。若在盖子仍合着时停止守护，亮度会在确认开盖后才恢复，防止在包内意外点亮屏幕。

- **合盖时限（`lidTimeout`）**：从合盖一刻起算，超时后自动释放机器并退出；开盖前不会被周期巡检重新拉起，开盖后重置。
- **合盖/开盖命令（`lidOnCommand` / `lidOffCommand`）**：经 `/bin/sh -c` 以当前用户身份执行（30 秒超时，已补齐 `/opt/homebrew/bin` 与 `/usr/local/bin` 至 `PATH`）。`on` 每个合盖周期至多执行一次，`off` 在开盖、超时或守护停止时执行，成对保障后台服务有启有关。

### 为什么需要提权助手？
`caffeinate -s` 仅在插电时有效；要覆盖电池与合盖，必须以 root 调用 `pmset disablesleep`。执行一次安装：

```bash
sudo lidkeep nosleep install-helper
sudo lidkeep nosleep uninstall-helper  # 先复位 disablesleep 0 再卸载
```

- **最小权限**：助手仅接受 `on` / `off` / `status` / `detect` 四个白名单参数，sudoers 精确锁定单用户与这四个参数。
- **自愈与记账**：开机 LaunchDaemon 与启动自检会在异常退出后自动复位；通过 root 账本 `/var/db/lidkeep-nosleep` 记录占用方，避免误关正在运行的防睡。
- **与远控共存**：ToDesk / 向日葵 / UURemote / TeamViewer 同样会占用该开关，`lidkeep doctor` 会识别并提示「由远程软件持有」，不会误判为异常残留。

---

## 原理与实测

LidKeep 不触发 macOS「显示器睡眠」（会销毁帧缓冲导致远控黑屏），而是将系统亮度归零并用 `caffeinate -di` 维持显示管线满功率：

| 检测项 | 正常显示 | LidKeep 黑屏 |
|---|---|---|
| 截帧画面 | 正常渲染 | 完整渲染（远程端可见真实画面） |
| 内屏亮度 | 例如 0.41 | **0.0**（背光全关） |
| `CGDisplayIsAsleep()` | 0 | **0**（显示器未睡眠） |
| 显示控制器电源状态 | 4（满功率） | **4**（满功率） |

相比真显示器睡眠，LidKeep 多耗约 0.5–1.5 W，换取了远程桌面始终可用。

---

## 过热保护与安全机制

- **过热保护**：每 30 秒读取 `ProcessInfo.thermalState`（无需权限）。达到 `serious` 时发一次降频提醒；达到 `critical` 时**立即释放全部断言**（熄屏、防睡眠、屏幕常亮）让机器降温。保护不修改配置文件，温度恢复正常后电源方案自动重新生效。
- **电量保护**：仅电池放电时生效，低于下限（默认 20%）拒绝或退出黑屏并按设置处理（见 [CONFIG.md](CONFIG.md)）。
- **无障碍免授权**：全局热键走 Carbon `RegisterEventHotKey`，无需「辅助功能」或「输入监控」权限，重装或重编译后依然有效。
- **后台更新检查**：每 24 小时静默检查一次 GitHub Releases 公开版本号，不上传任何本机信息，可在设置中关闭。

---

## 界面语言

默认跟随系统，内置 **简中 / 英 / 日 / 韩 / 德 / 法 / 西** 7 种语言（其余语言回落英文）。可通过环境变量或配置覆盖：

```bash
LIDKEEP_LANG=en lidkeep doctor
# 或在 config.json 中设置 "lang": "en"（支持 auto/zh/en/ja/ko/de/fr/es）
```

---

## 环境要求与已知限制

- **环境要求**：macOS 13 Ventura 及以上（Apple Silicon + Intel 通用二进制），带内建显示器。
- **已知限制**：
  1. 多数外接显示器不支持软件亮度，不会熄灭（`lidkeep doctor` 会列出不可控屏幕）。
  2. 过热保护会恢复电源方案托管的状态，但手动通过 `lidkeep nosleep on --system` 启动的守护会保留以免丢失用户意图。
  3. **熄屏不等于锁屏**，离开键盘前请先按 `⌃⌘Q` 锁屏。

---

## 常见问题

- **热键没反应？** 查看菜单栏 ⚠ 提示：常见原因为快捷键被其他软件占用、缺少修饰键，或重装后需重启一次 App。
- **自动亮度会干扰黑屏吗？** 不会，程序每 0.5 秒重设亮度 0。
- **Mac mini 等无屏主机能用吗？** 虽无背光可关，但 `lidkeep nosleep` 仍可用于保持系统唤醒。
- **会和勿扰模式 / 夜览冲突吗？** 不会，彼此独立。
- **如何彻底卸载？** 克隆仓库执行 `./uninstall.sh`（菜单栏的「卸载提权助手」仅移除助手）；配置目录位于 `~/Library/Application Support/LidKeep`。

---

## 开发与构建

需要 macOS 13+ 与 Xcode Command Line Tools（无任何第三方依赖）：

```bash
make            # 构建 CLI + App 到 build/（注意：会自动更新 Sources/Info.plist 版本占位符）
make test       # 运行端到端冒烟与文案一致性校验（设 SMOKE_FULL=1 强制实测真实关屏）
make dev-tools  # 编译调试工具到 build/dev-tools/
make clean
```

源码结构：`Sources/CLI/main.swift`（CLI）、`Sources/Bar/main.swift`（菜单栏 App）、`Sources/Shared/`（共享核心实现）、`dev-tools/`（校验与本地截图脚本）。
