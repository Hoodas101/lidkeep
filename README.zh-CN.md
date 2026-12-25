<p align="center">
  <img src="docs/social-preview.png" alt="LidKeep — 关掉屏幕，机器照常跑" width="100%">
</p>

<h3 align="center">
  <a href="../../releases/latest">⬇️ 立即下载 macOS 版 (.pkg / .dmg)</a> &nbsp;·&nbsp;
  <a href="#10-秒完成安装">Homebrew 与一键安装</a> &nbsp;·&nbsp;
  <a href="README.md">English</a>
</h3>

<p align="center">
  <a href="../../releases/latest"><img src="https://img.shields.io/github/v/release/Hoodas101/lidkeep" alt="Release"></a>
  <a href="#环境要求与文档"><img src="https://img.shields.io/badge/macOS-13%2B-blue" alt="macOS 13+"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License"></a>
  <a href="../../actions/workflows/build.yml"><img src="https://img.shields.io/github/actions/workflow/status/Hoodas101/lidkeep/build.yml?label=build" alt="Build"></a>
</p>

<p align="center">
  <strong>一个快捷键熄灭 MacBook 屏幕，后台任务与远程桌面照常运行。</strong><br>
  真黑屏零背光 · 远程桌面真实 60fps 画面 · 支持合盖运行 · 免费开源、离线原生 Swift。
</p>

---

## LidKeep 解决什么痛点？

macOS 把「熄屏」和「休眠」死死绑在了一起：系统休眠屏幕后，**ToDesk / VNC / RustDesk 远程画面直接变黑**；改用 `caffeinate` 防休眠，屏幕又得整夜亮着费电、伤屏、泄隐私。

**LidKeep 只将内建屏幕背光精准降至 0，不触发显示器休眠。** 屏幕彻底全黑省电的同时，系统、远程画面、下载编译和本地服务全部满速运行。

### 4 个高频真实场景

- **远程控机不亮屏（ToDesk / VNC / RustDesk / Parsec）**：按下 `⌃⌥⌘B`（或在 SSH 中执行 `lidkeep off`），MacBook 屏幕瞬间全黑防偷窥、省背光，远程端依然看到流畅真实画面。
- **合盖当小服务器 / 跑本地 AI / 通宵下载**：合上盖子继续跑 **Ollama 本地大模型、Xcode 编译、Docker 或大文件下载**；自带过热保护、电量下限保护和 12 小时兜底亮屏，不怕闷坏机器。
- **外接屏 / 夜间专注防刺眼**：夜晚或外接显示器办公时一键熄灭刺眼的内建屏幕，不断开显示器、不打乱窗口布局。
- **SSH 与自动化极客**：提供完整 CLI（`lidkeep off / on / status / doctor / plan`）与**合盖/开盖 Shell 钩子**（如合盖自动暂停高负载模型，开盖自动拉起）。

---

## 10 秒完成安装

### 方式一：直接下载安装包（推荐大多数用户）
1. 前往 [**Latest Release**](../../releases/latest) 下载 **`LidKeep-2.3.0.pkg`**（双击一步装好菜单栏 App + 命令行）或 **`LidKeep-2.3.0.dmg`**。
2. 安装后随时按 **`⌃⌥⌘B`** 即可一键黑屏 / 恢复显示。

### 方式二：Homebrew
```bash
brew install --cask hoodas101/tap/lidkeep
```

### 方式三：终端一键安装（自动校验 SHA256 并解除隔离，装完即用）
```bash
curl -fsSL https://raw.githubusercontent.com/Hoodas101/lidkeep/main/install-remote.sh | bash
```

<details>
<summary><strong>手动下载 / Homebrew 首次打开提示「无法验证开发者」怎么办？</strong></summary>

项目完全开源免费，未购买付费 Apple 开发者公证证书。如首次启动被系统 Gatekeeper 拦截，任选以下一种方式放行即可：
- **终端一行放行（最快）**：
  ```bash
  xattr -dr com.apple.quarantine /Applications/LidKeep.app
  ```
- **macOS 15+ 图形界面**：打开 **系统设置 → 隐私与安全性**，点击 **仍要打开**。

*（注：使用「方式三」终端一键安装的用户会自动完成此步骤，无需手动处理。）*

</details>

---

## 为什么选择 LidKeep？

| | 屏幕彻底全黑 | 远程桌面有画面 | 机器继续跑 | 支持合盖 | 权限与门槛 |
|---|:--:|:--:|:--:|:--:|---|
| 系统显示器睡眠 / `pmset` | ✅ | ❌ 黑屏 | ❌ 休眠 | — | 无 |
| 屏保 / 锁屏 | ❌ 背光仍亮 | ✅ | ⚠️ 最终休眠 | — | 无 |
| `caffeinate` | ❌ 背光仍亮 | ✅ | ✅ | ❌ 仅插电 | 无 |
| 第三方防休眠 App | ❌ 背光仍亮 | ✅ | ✅ | 部分 | 部分需授权 |
| **LidKeep** | ✅ | ✅ | ✅ | ✅ | **热键零权限** *（仅合盖模式装一次助手）* |

---

## 核心特性

- **插电 / 电池独立电源方案**：接通电源与使用电池各存一套策略，拔插电源几秒内自动切换。
- **三个独立开关 + 透明状态提示**：每套方案独立控制「息屏后保持唤醒」「保持屏幕常亮」「合盖时保持唤醒」；若因低电量或过热触发保护，菜单栏会直接告知原因并在安全后自动恢复。
- **极简菜单栏 + 不怕刘海屏遮挡**：原生 Retina 矢量图标（熄屏时亮起博朗橙红状态点）；即便菜单栏图标被刘海屏挤掉，从访达或聚焦搜索再次打开 `LidKeep.app` 就能直接唤出设置窗口。
- **原生 Swift · 零冗余**：Apple Silicon + Intel 通用二进制，非 Electron，零第三方依赖，无账号、无遥测，默认完全离线。

```bash
lidkeep off / on / status      # 熄屏 · 恢复 · 查看状态（支持 SSH）
lidkeep doctor / plan          # 环境自检 · 查看当前生效的电源方案
lidkeep nosleep setup          # 一条命令安装提权助手并开启合盖防睡眠
```

> **安全提示**：熄屏不等于锁屏，临时离座请先按 `⌃⌘Q` 锁屏。

---

## 常见问题

<details>
<summary><strong>支持 Apple Silicon（M1 / M2 / M3 / M4）和 Intel Mac 吗？</strong></summary>

完全支持。每个版本均提供原生通用二进制（`arm64` + `x86_64`），适用于 **macOS 13 Ventura 及以上系统**。

</details>

<details>
<summary><strong>合盖防睡眠会不会把 MacBook 在包里闷坏？</strong></summary>

内置机身温度监测、自定义电量下限（默认 20%）、12 小时兜底自动恢复，以及合盖/开盖 Shell 钩子，可在合盖瞬间自动停掉高功耗任务，兼顾实用与安全。

</details>

<details>
<summary><strong>支持熄灭外接显示器吗？</strong></summary>

LidKeep 通过系统 `DisplayServices` 控制 Mac 内建屏幕背光；大多数 HDMI / DP / USB-C 外接显示器不向 macOS 暴露软件级背光关断接口。

</details>

<details>
<summary><strong>如何干净卸载？</strong></summary>

先退出 LidKeep（克隆仓库用户可直接运行 `./uninstall.sh`），然后执行：
```bash
rm -rf /Applications/LidKeep.app
rm -f /opt/homebrew/bin/lidkeep /usr/local/bin/lidkeep ~/.local/bin/lidkeep
rm -f ~/Library/LaunchAgents/com.lidkeep.*.plist
rm -rf ~/Library/Application\ Support/LidKeep   # 可选：同时删除本地配置
```

</details>

---

## 环境要求与文档

- **环境要求**：macOS 13 Ventura 及以上（Apple Silicon + Intel），需具备内建显示器。
- **进阶文档**：[DETAILS.zh-CN.md](docs/DETAILS.zh-CN.md)（完整 CLI、提权助手与过热保护） · [CONFIG.md](docs/CONFIG.md)（配置项说明） · [COOKBOOK.md](docs/COOKBOOK.md)（场景配方） · [更新日志](CHANGELOG.md) · [安全策略](SECURITY.md)

## 支持项目

由个人独立开发维护。如果 LidKeep 帮你省了电或解决了远程黑屏的烦恼，欢迎点个 [**Star**](../../stargazers) 让更多 Mac 用户看到它，也欢迎参与 [Discussions 讨论](../../discussions) 或 [GitHub Sponsors](https://github.com/sponsors/Hoodas101)。

<p align="center">
  <img src="docs/donate-wechat.png" alt="微信打赏" width="190">&nbsp;&nbsp;
  <img src="docs/donate-alipay.jpg" alt="支付宝打赏" width="190">
</p>

## 许可

[MIT](LICENSE)
