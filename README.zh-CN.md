<img src="docs/icon.png" width="50" align="right" alt="LidKeep 图标">

# LidKeep

**关掉屏幕，机器照常跑。**

LidKeep 只切断内建屏幕背光，不让显示器进入睡眠。屏幕全黑省电的同时，远程桌面（ToDesk / VNC）依然看到真实画面，下载、构建与 SSH 连接也不会中断。

[![Release](https://img.shields.io/github/v/release/Hoodas101/lidkeep)](../../releases/latest)
[![Platform](https://img.shields.io/badge/macOS-13%2B-blue)](#环境要求与文档)
[![License](https://img.shields.io/badge/license-MIT-green)](LICENSE)
[![Build](https://img.shields.io/github/actions/workflow/status/Hoodas101/lidkeep/build.yml?label=build)](../../actions/workflows/build.yml)

[English README](README.md) · [更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md) · [安全策略](SECURITY.md)

```bash
curl -fsSL https://raw.githubusercontent.com/Hoodas101/lidkeep/main/install-remote.sh | bash

lidkeep off      # 屏幕熄灭，系统继续运行
lidkeep on       # 恢复显示（SSH 里同样有效）
```

> **本地运行，不联网。** 无账号、无遥测、零第三方依赖、MIT 开源。唯一可选的网络请求是每日检查一次最新版本号。

---

## 为什么需要 LidKeep？

macOS 把「熄屏」和「休眠」绑在了一起：熄屏会导致远程桌面黑屏，而用 `caffeinate` 防休眠又会让屏幕整夜亮着费电、伤屏。

| | 屏幕全黑 | 远程画面 | 机器继续跑 | 支持合盖 | 权限要求 |
|---|:--:|:--:|:--:|:--:|---|
| 系统显示器睡眠 / `pmset` | ✅ | ❌ 黑屏 | ❌ 休眠 | — | 无 |
| 屏保 / 锁屏 | ❌ 亮屏 | ✅ | ⚠️ 最终休眠 | — | 无 |
| `caffeinate` | ❌ 亮屏 | ✅ | ✅ | ❌ 仅插电 | 无 |
| 第三方防休眠 App | ❌ 亮屏 | ✅ | ✅ | 部分 | 部分需授权 |
| **LidKeep** | ✅ | ✅ | ✅ | ✅ | **热键无需授权**（合盖模式装一次助手） |

---

## 怎么用

### 菜单栏与热键
- **关闭显示器（`⌃⌥⌘B`）**：立即切断背光，屏幕全黑但系统照常运行。
- **状态：… ▸**：直接显示当前状态，点开可调整当前生效的电源方案。

### 电源方案（插电 / 电池独立配置）
沿用 Windows「电源选项」的思路，插电与电池各存一套，拔掉电源几秒内自动切换。每套方案提供三个互不冲突的开关：
1. **息屏后保持唤醒**
2. **保持屏幕常亮**
3. **合盖时保持唤醒**（适合下载、构建或当小服务器）

若某个开关因缺少助手、电量过低或机身过热而无法生效，会在对应行标明「未生效」及具体原因，条件恢复后自动启动。

### 常见场景
- **远程主机（ToDesk / VNC / SSH）**：执行 `lidkeep off` 即可离开；默认 12 小时兜底自动亮屏，防止忘记恢复。
- **合盖收纳运行**：开启**合盖时 ▸ 保持唤醒**，建议在**设置 ▸ 通用**中设好时限，并可配置合盖/开盖钩子命令（如合盖时停掉本地大模型、开盖再拉起），避免在包里过热。
- **临时离座**：⚠️ 关屏不等于锁屏，离开前请先按 `⌃⌘Q` 锁屏。

```bash
lidkeep off / on / status      # 熄屏 · 恢复 · 查看状态（支持 SSH）
lidkeep doctor / plan          # 环境自检 · 查看当前生效的电源方案
lidkeep nosleep setup          # 一条命令安装提权助手并开启防睡眠
```

---

## 安装与卸载

- **一键安装（推荐）**：执行顶部 `curl` 命令，自动下载最新版、校验 `SHA256SUMS`、安装 App 与 CLI、解除隔离并启动。
- **Homebrew**：`brew install --cask hoodas101/tap/lidkeep`
- **手动安装**：前往 [Releases](../../releases/latest) 下载 `.pkg` 或 `.dmg`。

> **Homebrew / 手动下载首次打开提示**：由于项目未购买付费 Apple 开发者公证证书，Gatekeeper 可能会拦截首次启动，运行一次即可放行：
> ```bash
> xattr -dr com.apple.quarantine /Applications/LidKeep.app
> ```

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
