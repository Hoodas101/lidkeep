<img src="docs/icon.png" width="50" align="right" alt="LidKeep app icon">

# LidKeep

**Turn the display off. Keep the machine running.**

LidKeep cuts the built-in backlight without putting the display to sleep. Your screen goes completely black to save power, while remote desktop (ToDesk / VNC) keeps real frames and downloads, builds, and SSH sessions continue uninterrupted.

[![Release](https://img.shields.io/github/v/release/Hoodas101/lidkeep)](../../releases/latest)
[![Platform](https://img.shields.io/badge/macOS-13%2B-blue)](#requirements)
[![License](https://img.shields.io/badge/license-MIT-green)](LICENSE)
[![Build](https://img.shields.io/github/actions/workflow/status/Hoodas101/lidkeep/build.yml?label=build)](../../actions/workflows/build.yml)

[中文 README](README.zh-CN.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)

```bash
curl -fsSL https://raw.githubusercontent.com/Hoodas101/lidkeep/main/install-remote.sh | bash

lidkeep off      # screen goes black, system keeps running
lidkeep on       # display restored (works over SSH too)
```

> **Local and offline.** No account, no telemetry, zero third-party dependencies, MIT licensed. The only optional network request is a daily check for the latest release version.

---

## Why LidKeep?

macOS ties "display off" and "system sleep" together—so turning off your screen breaks remote desktop, and keeping the machine awake leaves the panel glowing all night.

| | Screen off | Remote frames | Machine runs | Closed-lid | Permissions |
|---|:--:|:--:|:--:|:--:|---|
| macOS display sleep / `pmset` | ✅ | ❌ lost | ❌ sleeps | — | None |
| Screensaver / lock screen | ❌ lit | ✅ | ⚠️ sleeps eventually | — | None |
| `caffeinate` | ❌ lit | ✅ | ✅ | ❌ AC only | None |
| Third-party keep-awake apps | ❌ lit | ✅ | ✅ | Partial | Often required |
| **LidKeep** | ✅ | ✅ | ✅ | ✅ | **None for hotkey** (one-time helper for lid mode) |

---

## How to Use

### Menu bar & hotkey
- **Turn Display Off (`⌃⌥⌘B`)**: Cuts the backlight immediately while keeping the Mac awake.
- **Status: … ▸**: Shows live status and lets you configure the active power plan.

### Power plans (AC vs. Battery)
Plugged-in and battery plans are stored separately and switch automatically within seconds of unplugging. Each plan has three independent switches:
1. **Stay awake after display sleeps**
2. **Keep display on**
3. **When the lid closes** (e.g., keep awake for downloads/builds)

If any switch cannot activate (missing helper, low battery, or high temperature), it shows **not active** with the exact reason and resumes automatically once conditions recover.

### Common setups
- **Remote host (ToDesk / VNC / SSH)**: Run `lidkeep off` and walk away. A 12-hour safety fallback automatically restores the screen if you forget.
- **Closed-lid work**: Enable **When the lid closes ▸ Keep awake**, set a safety deadline in **Settings ▸ General**, and optionally run hook commands (e.g., stop heavy local models on lid close, restart on open) to prevent overheating in a bag.
- **Stepping away**: Press `⌃⌘Q` to lock first—blanking the screen does not lock macOS.

```bash
lidkeep off / on / status      # black out · restore · inspect (SSH-friendly)
lidkeep doctor / plan          # self-check · active power plan
lidkeep nosleep setup          # install privileged helper + enable anti-sleep
```

---

## Install & Uninstall

- **One-liner (recommended)**: The `curl` command above downloads the latest release, verifies `SHA256SUMS`, installs the app + CLI, clears quarantine, and launches LidKeep.
- **Homebrew**: `brew install --cask hoodas101/tap/lidkeep`
- **Manual**: Download `.pkg` or `.dmg` from [Releases](../../releases/latest).

> **First-launch note for Homebrew / manual downloads**: Releases are ad-hoc signed (not Apple-notarized). Run this once if Gatekeeper blocks the app:
> ```bash
> xattr -dr com.apple.quarantine /Applications/LidKeep.app
> ```

**Uninstall** (quit LidKeep first, or run `./uninstall.sh` from a clone):

```bash
rm -rf /Applications/LidKeep.app
rm -f /opt/homebrew/bin/lidkeep /usr/local/bin/lidkeep ~/.local/bin/lidkeep
rm -f ~/Library/LaunchAgents/com.lidkeep.*.plist
rm -rf ~/Library/Application\ Support/LidKeep   # optional: remove saved settings
```

---

## Requirements & Docs

- **Requirements**: macOS 13 Ventura or later (Apple Silicon + Intel) with a built-in display (external monitors typically do not expose software backlight control).
- **Documentation**: [DETAILS.md](docs/DETAILS.md) (full CLI, helper, thermal protection, FAQ) · [CONFIG.md](docs/CONFIG.md) (中文) · [COOKBOOK.md](docs/COOKBOOK.md) (中文)

## Support

Built and maintained by one developer. [Star the repo](../../stargazers) · [Discussions](../../discussions) · [GitHub Sponsors](https://github.com/sponsors/Hoodas101)

<p align="center">
  <img src="docs/donate-wechat.png" alt="WeChat Pay" width="200">&nbsp;&nbsp;
  <img src="docs/donate-alipay.jpg" alt="Alipay" width="200">
</p>

## License

[MIT](LICENSE)
