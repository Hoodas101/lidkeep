<p align="center">
  <img src="docs/icon.png" width="88" alt="LidKeep 图标">
</p>

<h1 align="center">LidKeep</h1>

<p align="center">
  <strong>关掉屏幕，机器照常跑。</strong><br>
  只切断 Mac 内建屏幕背光，不让显示器进入睡眠 —— 屏幕全黑省电的同时，远程桌面保持真实画面，下载、构建与 SSH 不断线。
</p>

<p align="center">
  <a href="../../releases/latest"><img src="https://img.shields.io/github/v/release/Hoodas101/lidkeep" alt="Release"></a>
  <a href="#环境要求与文档"><img src="https://img.shields.io/badge/macOS-13%2B-blue" alt="macOS 13+"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License"></a>
  <a href="../../actions/workflows/build.yml"><img src="https://img.shields.io/github/actions/workflow/status/Hoodas101/lidkeep/build.yml?label=build" alt="Build"></a>
</p>

<p align="center">
  <a href="README.md">English</a> ·
  <a href="CHANGELOG.md">更新日志</a> ·
  <a href="docs/DETAILS.zh-CN.md">详细文档</a> ·
  <a href="CONTRIBUTING.md">贡献指南</a> ·
  <a href="SECURITY.md">安全策略</a>
</p>

```bash
curl -fsSL https://raw.githubusercontent.com/Hoodas101/lidkeep/main/install-remote.sh | bash

lidkeep off      # 切断背光，系统保持唤醒
lidkeep on       # 恢复显示（SSH 里同样有效）
```

> **原生 Swift · 默认离线。** Apple Silicon + Intel 通用二进制，零第三方依赖、无账号、无遥测、MIT 开源。

---

## 为什么需要 LidKeep？

macOS 把「熄屏」和「休眠」绑在了一起：显示器休眠会让远程桌面黑屏，而 `caffeinate` 防休眠又会让屏幕整夜亮着费电、伤屏。

| | 屏幕全黑 | 远程画面 | 机器继续跑 | 支持合盖 | 权限要求 |
|---|:--:|:--:|:--:|:--:|---|
| 系统显示器睡眠 / `pmset` | ✅ | ❌ 黑屏 | ❌ 休眠 | — | 无 |
| 屏保 / 锁屏 | ❌ 亮屏 | ✅ | ⚠️ 最终休眠 | — | 无 |
| `caffeinate` | ❌ 亮屏 | ✅ | ✅ | ❌ 仅插电 | 无 |
| 第三方防休眠 App | ❌ 亮屏 | ✅ | ✅ | 部分 | 部分需授权 |
| **LidKeep** | ✅ | ✅ | ✅ | ✅ | **热键无需授权**（合盖模式装一次助手） |

---

## 核心特性

- **真黑屏，不断帧** — 将内建屏幕背光降至 0 而不触发显示器睡眠；ToDesk / VNC / RustDesk 正常传画面，屏幕零背光功耗。
- **插电 / 电池独立电源方案** — 拔插电源自动切换，每套方案独立控制「息屏后保持唤醒」「保持屏幕常亮」「合盖时保持唤醒」。
- **多重安全兜底** — 默认 12 小时自动恢复亮屏、自定义电量下限保护、机身过热保护，以及合盖/开盖 Shell 钩子（如合盖自动暂停本地大模型）。
- **菜单栏 + SSH 友好 CLI** — 全局热键（`⌃⌥⌘B`）、极简 Retina 菜单栏图标（熄屏时亮起橙红状态点）与完整命令行控制。

---

## 快速上手

### 菜单栏与热键
- **`⌃⌥⌘B`（关闭显示器）**：立即切断背光，系统照常运行；再按一次即可恢复。
- **状态：… ▸**：一眼查看当前生效方案及未生效原因（缺少助手、电量过低或温度过高），条件恢复后自动接管。
- **随时唤出设置**：若菜单栏图标被刘海屏遮挡，直接从访达或聚焦搜索再次打开 `LidKeep.app` 即可弹出设置窗口。

### 常用命令
```bash
lidkeep off / on / status      # 熄屏 · 恢复 · 查看状态（支持 SSH）
lidkeep doctor / plan          # 环境自检 · 查看当前生效的电源方案
lidkeep nosleep setup          # 一条命令安装提权助手并开启防睡眠
```

> **提示**：关屏不等于锁屏，临时离座请先按 `⌃⌘Q` 锁屏。

---

## 安装与卸载

- **一键安装（推荐）**：执行顶部 `curl` 命令，自动下载最新版、校验 `SHA256SUMS`、安装 App 与 CLI、解除隔离并启动。
- **Homebrew**：`brew install --cask hoodas101/tap/lidkeep`
- **手动安装**：前往 [Releases](../../releases/latest) 下载 `.pkg` 或 `.dmg`。

> **Homebrew / 手动下载首次打开提示**：由于项目未购买付费 Apple 公证证书，如遇 Gatekeeper 拦截，在终端执行一次即可放行：
> ```bash
> xattr -dr com.apple.quarantine /Applications/LidKeep.app
> ```
> 或在 macOS 15+ 中前往 **系统设置 → 隐私与安全性** 点击 **仍要打开**。

**卸载**（先退出 LidKeep；克隆仓库的用户也可直接执行 `./uninstall.sh`）：

```bash
rm -rf /Applications/LidKeep.app
rm -f /opt/homebrew/bin/lidkeep /usr/local/bin/lidkeep ~/.local/bin/lidkeep
rm -f ~/Library/LaunchAgents/com.lidkeep.*.plist
rm -rf ~/Library/Application\ Support/LidKeep   # 可选：同时删除热键与电源方案配置
```

---

## 环境要求与文档

- **环境要求**：macOS 13 Ventura 及以上（Apple Silicon + Intel 通用二进制），需具备内建显示器（外接显示器通常不支持软件背光控制）。
- **详细文档**：[DETAILS.zh-CN.md](docs/DETAILS.zh-CN.md)（完整命令、提权助手、过热保护与 FAQ） · [CONFIG.md](docs/CONFIG.md)（配置项说明） · [COOKBOOK.md](docs/COOKBOOK.md)（场景配方）

## 打赏支持

由个人独立开发维护，欢迎 [点个 Star](../../stargazers) · [参与讨论](../../discussions) · [GitHub Sponsors](https://github.com/sponsors/Hoodas101)。

<p align="center">
  <img src="docs/donate-wechat.png" alt="微信打赏" width="200">&nbsp;&nbsp;
  <img src="docs/donate-alipay.jpg" alt="支付宝打赏" width="200">
</p>

## 许可

[MIT](LICENSE)
