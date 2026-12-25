<p align="center">
  <img src="docs/icon.png" width="88" alt="LidKeep app icon">
</p>

<h1 align="center">LidKeep</h1>

<p align="center">
  <strong>Turn your Mac's display off. Keep the machine running.</strong><br>
  Cuts the built-in backlight without sleeping the display — zero screen glow, live remote desktop frames, uninterrupted builds, downloads, and SSH.
</p>

<p align="center">
  <a href="../../releases/latest"><img src="https://img.shields.io/github/v/release/Hoodas101/lidkeep" alt="Release"></a>
  <a href="#requirements--docs"><img src="https://img.shields.io/badge/macOS-13%2B-blue" alt="macOS 13+"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License"></a>
  <a href="../../actions/workflows/build.yml"><img src="https://img.shields.io/github/actions/workflow/status/Hoodas101/lidkeep/build.yml?label=build" alt="Build"></a>
</p>

<p align="center">
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="CHANGELOG.md">Changelog</a> ·
  <a href="docs/DETAILS.md">Docs</a> ·
  <a href="CONTRIBUTING.md">Contributing</a> ·
  <a href="SECURITY.md">Security</a>
</p>

```bash
curl -fsSL https://raw.githubusercontent.com/Hoodas101/lidkeep/main/install-remote.sh | bash

lidkeep off      # cut backlight, keep system awake
lidkeep on       # restore display (works over SSH too)
```

> **Native Swift · Offline by default.** Universal binary (Apple Silicon + Intel), zero third-party dependencies, no account, no telemetry, MIT licensed.

---

## Why LidKeep?

macOS couples "display off" with "system sleep": sleeping the display kills remote desktop video, while `caffeinate` leaves the panel lit all night.

| | Screen off | Live remote frames | Machine runs | Closed-lid | Permissions |
|---|:--:|:--:|:--:|:--:|---|
| macOS display sleep / `pmset` | ✅ | ❌ black | ❌ sleeps | — | None |
| Screensaver / lock screen | ❌ lit | ✅ | ⚠️ sleeps eventually | — | None |
| `caffeinate` | ❌ lit | ✅ | ✅ | ❌ AC only | None |
| Third-party keep-awake apps | ❌ lit | ✅ | ✅ | Partial | Often required |
| **LidKeep** | ✅ | ✅ | ✅ | ✅ | **None for hotkey** (one-time helper for lid mode) |

---

## Highlights

- **True blackout, live frames** — Drops built-in backlight to zero without display sleep; ToDesk, VNC, and RustDesk keep real frames while saving panel power.
- **AC & Battery power plans** — Separate plans for plugged-in and battery that switch automatically, each with independent toggles for *stay awake after display sleep*, *keep display on*, and *closed-lid keep-awake*.
- **Built-in safety guards** — 12-hour auto-restore fallback, configurable battery floor, thermal throttling protection, and lid close/open shell hooks (e.g., pause local LLMs when closing the lid).
- **Menu bar + SSH-ready CLI** — Global hotkey (`⌃⌥⌘B`), minimal Retina menu bar icon (orange-red indicator when blacked out), and full CLI control.

---

## Quick Usage

### Menu bar & hotkey
- **`⌃⌥⌘B` (Turn Display Off)**: Cuts the backlight immediately while keeping macOS awake. Press again or move/tap to restore.
- **Status: … ▸**: View active power plan, live blockers (missing helper, low battery, or high temperature), and toggle switches in one click.
- **Re-open Settings anytime**: Launching `LidKeep.app` again from Finder or Spotlight opens Settings directly—even if the menu bar icon is tucked behind a MacBook notch.

### CLI commands
```bash
lidkeep off / on / status      # black out · restore · inspect (SSH-friendly)
lidkeep doctor / plan          # environment self-check · active power plan
lidkeep nosleep setup          # install privileged helper + enable anti-sleep
```

> **Tip**: Blanking the screen does not lock macOS. Press `⌃⌘Q` before stepping away.

---

## Install & Uninstall

- **One-liner (recommended)**: Run the `curl` script above — downloads the latest release, verifies `SHA256SUMS`, installs App + CLI, clears quarantine, and launches LidKeep.
- **Homebrew**: `brew install --cask hoodas101/tap/lidkeep`
- **Manual**: Download `.pkg` or `.dmg` from [Releases](../../releases/latest).

> **First-launch note (Homebrew / manual downloads)**: Releases are ad-hoc signed (not Apple-notarized). If macOS Gatekeeper blocks launch, run once in Terminal:
> ```bash
> xattr -dr com.apple.quarantine /Applications/LidKeep.app
> ```
> Or on macOS 15+: open **System Settings → Privacy & Security** and click **Open Anyway**.

**Uninstall** (quit LidKeep first, or run `./uninstall.sh` from a clone):

```bash
rm -rf /Applications/LidKeep.app
rm -f /opt/homebrew/bin/lidkeep /usr/local/bin/lidkeep ~/.local/bin/lidkeep
rm -f ~/Library/LaunchAgents/com.lidkeep.*.plist
rm -rf ~/Library/Application\ Support/LidKeep   # optional: remove saved settings
```

---

## Requirements & Docs

- **Requirements**: macOS 13 Ventura or later (Apple Silicon + Intel) with a built-in display (external monitors usually do not expose software backlight control).
- **Documentation**: [DETAILS.md](docs/DETAILS.md) (full CLI, helper, thermal protection, FAQ) · [CONFIG.md](docs/CONFIG.md) (中文) · [COOKBOOK.md](docs/COOKBOOK.md) (中文)

## Support

Built and maintained by one developer. [Star the repo](../../stargazers) · [Discussions](../../discussions) · [GitHub Sponsors](https://github.com/sponsors/Hoodas101)

<p align="center">
  <img src="docs/donate-wechat.png" alt="WeChat Pay" width="200">&nbsp;&nbsp;
  <img src="docs/donate-alipay.jpg" alt="Alipay" width="200">
</p>

## License

[MIT](LICENSE)
