<p align="center">
  <img src="docs/social-preview.png" alt="LidKeep — Turn your Mac's display off. Keep everything running." width="100%">
</p>

<h3 align="center">
  <a href="../../releases/latest">⬇️ Download for macOS (.pkg / .dmg)</a> &nbsp;·&nbsp;
  <a href="#install-in-10-seconds">Homebrew &amp; CLI</a> &nbsp;·&nbsp;
  <a href="README.zh-CN.md">简体中文</a>
</h3>

<p align="center">
  <a href="../../releases/latest"><img src="https://img.shields.io/github/v/release/Hoodas101/lidkeep" alt="Release"></a>
  <a href="#requirements--docs"><img src="https://img.shields.io/badge/macOS-13%2B-blue" alt="macOS 13+"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License"></a>
  <a href="../../actions/workflows/build.yml"><img src="https://img.shields.io/github/actions/workflow/status/Hoodas101/lidkeep/build.yml?label=build" alt="Build"></a>
</p>

<p align="center">
  <strong>Turn off your MacBook's screen in one shortcut — without sleeping the display or breaking remote desktop.</strong><br>
  Zero backlight glow · Real 60fps remote frames · Closed-lid keep-awake · 100% free, offline, native Swift.
</p>

---

## What LidKeep Solves

macOS ties **screen off** and **system sleep** together. Sleep the display and ToDesk / VNC / RustDesk goes black; run `caffeinate` and your MacBook panel burns bright all night.

**LidKeep cuts only the built-in backlight to 0.** Your screen goes completely dark to save power and privacy, while macOS—and every app, remote session, and background job—keeps running at full speed.

### Built for 4 Everyday Mac Workflows

- **Remote Desktop Without a Glowing Screen** — Using **ToDesk, VNC, RustDesk, Parsec, or Jump Desktop**? Hit `⌃⌥⌘B` (or run `lidkeep off` over SSH). The MacBook panel goes pitch-black while your remote viewer keeps live, real frames.
- **Closed-Lid Home Server, Local AI & Overnight Downloads** — Close the lid and keep **Ollama / local LLMs, Xcode builds, Docker, or large downloads** running—guarded by automatic thermal protection, battery floor, and a 12-hour safety fallback.
- **Clamshell & Dark-Room Focus** — Kill the distracting built-in screen glare when working on an external monitor or sleeping in the same room, without disconnecting displays or scrambling window layouts.
- **SSH & Automation Ready** — Full CLI (`lidkeep off / on / status / doctor / plan`) plus **lid-close / lid-open shell hooks** (e.g., auto-pause heavy local models when you close the lid, resume when you open it).

---

## Install in 10 Seconds

### Option 1: Direct Download (Recommended for Most Users)
1. Download **`LidKeep-2.3.0.pkg`** (one-click installer for App + CLI) or **`LidKeep-2.3.0.dmg`** from [**Latest Release**](../../releases/latest).
2. Double-click to install, then press **`⌃⌥⌘B`** anytime to black out or restore your screen.

### Option 2: Homebrew
```bash
brew install --cask hoodas101/tap/lidkeep
```

### Option 3: One-Line Terminal Install (Auto-verifies SHA256 & Clears Quarantine)
```bash
curl -fsSL https://raw.githubusercontent.com/Hoodas101/lidkeep/main/install-remote.sh | bash
```

<details>
<summary><strong>First-launch note for manual / Homebrew installs (macOS Gatekeeper)</strong></summary>

LidKeep is open-source, ad-hoc signed, and not paid-notarized by Apple. If macOS Gatekeeper blocks the first launch:
- **Terminal (fastest)**:
  ```bash
  xattr -dr com.apple.quarantine /Applications/LidKeep.app
  ```
- **macOS 15+ GUI**: Open **System Settings → Privacy & Security** and click **Open Anyway**.

*(Tip: If you used Option 3's one-line installer, this is already handled for you automatically.)*

</details>

---

## Why LidKeep vs. Alternatives?

| | Screen Pitch-Black | Live Remote Frames | Machine Keeps Running | Closed-Lid Mode | Setup / Permissions |
|---|:--:|:--:|:--:|:--:|---|
| macOS Display Sleep / `pmset` | ✅ | ❌ Black screen | ❌ Sleeps | — | None |
| Screensaver / Lock Screen | ❌ Backlight on | ✅ | ⚠️ Sleeps eventually | — | None |
| `caffeinate` | ❌ Backlight on | ✅ | ✅ | ❌ AC only | None |
| Other Keep-Awake Apps | ❌ Backlight on | ✅ | ✅ | Partial | Often required |
| **LidKeep** | ✅ | ✅ | ✅ | ✅ | **Zero permissions for hotkey** *(one-time helper for lid mode)* |

---

## Key Features

- **AC & Battery Power Plans** — Configure plugged-in and battery behavior separately; switches automatically within seconds of unplugging.
- **3 Independent Switches per Plan** — *Stay awake after display sleep*, *Keep display on*, and *Keep awake when lid closes*. If a switch pauses due to low battery or high temperature, the menu bar tells you why and resumes automatically when safe.
- **Menu Bar + Always-Reachable Settings** — Minimal Retina menu bar icon (turns on a subtle orange-red indicator dot while blacked out). Hidden behind a MacBook notch? Just open `LidKeep.app` from Finder or Spotlight to bring up Settings immediately.
- **Native Swift · Zero Bloat** — Universal binary (Apple Silicon + Intel), no Electron, zero third-party dependencies, no account, no telemetry, offline by default.

```bash
lidkeep off / on / status      # black out · restore · inspect (SSH-friendly)
lidkeep doctor / plan          # environment self-check · active power plan
lidkeep nosleep setup          # install privileged helper + enable closed-lid mode
```

> **Security note**: Turning off the screen does **not** lock macOS. Press `⌃⌘Q` to lock before stepping away.

---

## FAQ

<details>
<summary><strong>Does LidKeep support Apple Silicon (M1 / M2 / M3 / M4) and Intel Macs?</strong></summary>

Yes. Every release ships as a native universal binary (`arm64` + `x86_64`) for **macOS 13 Ventura and later**.

</details>

<details>
<summary><strong>Will closed-lid mode overheat my MacBook in a backpack?</strong></summary>

LidKeep includes built-in thermal monitoring, a configurable battery floor (default 20%), a 12-hour safety auto-restore fallback, and optional lid-close shell hooks so you can automatically stop heavy workloads (like local LLMs) the moment you close the lid.

</details>

<details>
<summary><strong>Does it turn off external monitors?</strong></summary>

LidKeep controls Apple's built-in display backlight via `DisplayServices`. External monitors connected over HDMI / DisplayPort / USB-C generally do not expose software backlight shutoff to macOS.

</details>

<details>
<summary><strong>How do I uninstall LidKeep cleanly?</strong></summary>

Quit LidKeep first (or run `./uninstall.sh` from a clone), then run:
```bash
rm -rf /Applications/LidKeep.app
rm -f /opt/homebrew/bin/lidkeep /usr/local/bin/lidkeep ~/.local/bin/lidkeep
rm -f ~/Library/LaunchAgents/com.lidkeep.*.plist
rm -rf ~/Library/Application\ Support/LidKeep   # optional: remove saved settings
```

</details>

---

## Requirements & Docs

- **Requirements**: macOS 13 Ventura or later (Apple Silicon & Intel) with a built-in display.
- **Deep-Dive Docs**: [DETAILS.md](docs/DETAILS.md) (full CLI, privileged helper, thermal guard) · [CONFIG.md](docs/CONFIG.md) (中文) · [COOKBOOK.md](docs/COOKBOOK.md) (中文) · [Changelog](CHANGELOG.md) · [Security](SECURITY.md)

## Support

Built and maintained independently. If LidKeep saved your battery or fixed your remote desktop setup, consider giving it a [**Star**](../../stargazers) so more Mac users can find it — or join [Discussions](../../discussions) / [GitHub Sponsors](https://github.com/sponsors/Hoodas101).

<p align="center">
  <img src="docs/donate-wechat.png" alt="WeChat Pay" width="190">&nbsp;&nbsp;
  <img src="docs/donate-alipay.jpg" alt="Alipay" width="190">
</p>

## License

[MIT](LICENSE)
