# LidKeep — Complete Reference

Long-form companion to [README.md](../README.md), covering the full CLI, anti-sleep and privileged-helper architecture, brightness behavior, thermal protection, FAQ, and development guide.

- [Usage & CLI](#usage--cli)
- [Anti-Sleep & Closed-Lid Mode](#anti-sleep--closed-lid-mode)
- [How It Works](#how-it-works)
- [Thermal Protection & Safeguards](#thermal-protection--safeguards)
- [Language](#language)
- [Requirements & Limitations](#requirements--limitations)
- [FAQ](#faq)
- [Development](#development)

---

## Usage & CLI

**Menu bar icon (☀ / 🌙)**:
- **Turn Display Off (`⌃⌥⌘B`)**: Cuts the backlight immediately while keeping the Mac awake (global hotkeys require at least one modifier key).
- **Status: … ▸**: Displays live status (e.g., `Status: Power · Keep awake`) and edits the active power plan.
- **Install Privileged Helper (first use)…**: Enables "When the lid closes ▸ Keep awake" on battery and closed lid (one-time admin prompt).
- **Settings… / Launch at Login / Check for Updates… / About LidKeep**.

**CLI commands**:

```bash
lidkeep off                    # black out now (12h safety fallback by default)
lidkeep off --timeout 3600     # custom fallback timeout (seconds)
lidkeep on                     # restore display (works over SSH)
lidkeep toggle                 # toggle blackout
lidkeep status                 # show state, power source, and battery level
lidkeep doctor                 # self-check (display control, processes, leftovers, remote apps)
lidkeep version                # print version
lidkeep bright 0.5             # read/write system brightness directly
lidkeep service install        # run CLI as a launchd service (menu bar app optional)

# Configuration & power plans
lidkeep config --key 11 --mods ctrl,alt,cmd --timeout 43200
lidkeep config --battery 20                 # battery floor % (0 = off)
lidkeep config --auto-nosleep               # link anti-sleep to blackout
lidkeep config --lid-timeout 7200           # closed-lid cap in seconds (0 = unlimited)
lidkeep config --lid-on  "pkill llama-server"   # run after lid closes
lidkeep config --lid-off "open -a Ollama"       # run on lid open / deadline / stop

lidkeep plan                                # view both plans & active plan
lidkeep plan --ac --lid nothing             # keep awake with lid closed on AC
lidkeep plan --battery --keep-awake off --display-on on
lidkeep plan --keep-awake on                # omit --ac/--battery to update both
```

> **Multiple displays**: Blackout targets all online displays, though most HDMI/DVI/DP external monitors do not expose software brightness control. `lidkeep doctor` lists any uncontrollable display.

---

## Anti-Sleep & Closed-Lid Mode

Blackout only cuts the backlight; the system still sleeps on schedule unless anti-sleep is enabled:

```bash
lidkeep nosleep setup                  # install helper + link blackout + start anti-sleep
lidkeep nosleep on                     # process-level (caffeinate, AC power only)
lidkeep nosleep on --system            # system-level (battery + lid; requires helper)
lidkeep nosleep on --timeout 3600      # auto-stop after duration
lidkeep nosleep status                 # show level, power source, uptime
lidkeep nosleep off                    # stop and reset
```

### Closed-lid mode
Select **When the lid closes ▸ Keep awake** in the menu bar. The daemon polls the SMC lid sensor (`MSLD` key): on lid close it zeroes built-in brightness (leaving external displays untouched), and restores it on lid open. If the daemon exits while the lid is still shut, brightness stays off until the lid is confirmed open.

- **Deadline (`lidTimeout`)**: Starts when the lid closes and stops the daemon on expiry; stays released until the lid opens again.
- **Transition hooks (`lidOnCommand` / `lidOffCommand`)**: Run via `/bin/sh -c` as your user (30s timeout, `PATH` padded with `/opt/homebrew/bin` and `/usr/local/bin`). `on` runs at most once per closed-lid cycle; `off` runs on open, deadline, or stop so background services are cleanly shut down.

### Why a privileged helper?
`caffeinate -s` only works on AC power. Covering battery and closed-lid operation requires `pmset disablesleep`, which needs root:

```bash
sudo lidkeep nosleep install-helper
sudo lidkeep nosleep uninstall-helper  # resets disablesleep 0 before removal
```

- **Least privilege**: Whitelisted script accepting only `on` / `off` / `status` / `detect`, locked down in sudoers for a single user.
- **Self-healing & accounting**: A boot LaunchDaemon and startup checks reset crashed states; `/var/db/lidkeep-nosleep` (root-owned) tracks active owners so one caller never disables another's assertion.
- **Remote-control coexistence**: `lidkeep doctor` recognizes active remote apps (ToDesk / Sunlogin / UURemote / TeamViewer) holding `disablesleep` and won't flag them as leftovers.

---

## How It Works

Instead of triggering macOS display sleep (which tears down the framebuffer and breaks remote capture), LidKeep zeroes system brightness and holds `caffeinate -di`:

| Probe | Normal | LidKeep Blackout |
|---|---|---|
| Screen capture | Rendered | Fully rendered (real remote frames) |
| Built-in brightness | e.g., 0.41 | **0.0** (backlight off) |
| `CGDisplayIsAsleep()` | 0 | **0** (display stays awake) |
| Display power state | 4 (max) | **4** (max) |

This trades ~0.5–1.5 W vs. true display sleep to keep remote control reliable.

---

## Thermal Protection & Safeguards

- **Thermal guard**: Polls `ProcessInfo.thermalState` every 30s (no permissions needed). Notifies once at `serious`, and releases all assertions (blackout, anti-sleep, display-on) at `critical` so the Mac can cool down. Config is untouched, and your plan re-engages once temperatures return to `nominal`/`fair`.
- **Battery guard**: Active only when discharging on battery; refuses or exits blackout below the floor (default 20%, configurable via `batteryAction` in [CONFIG.md](CONFIG.md)).
- **No Accessibility grants**: Global hotkeys use Carbon `RegisterEventHotKey`, surviving rebuilds without losing TCC permissions.
- **Background update checks**: Reads the public GitHub Releases version once every 24h without uploading machine data (toggleable in Settings).

---

## Language

Ships with **Chinese, English, Japanese, Korean, German, French, and Spanish** (follows system language, falls back to English). Override anytime:

```bash
LIDKEEP_LANG=en lidkeep doctor
# or set "lang": "en" in config.json (auto / zh / en / ja / ko / de / fr / es)
```

---

## Requirements & Limitations

- **Requirements**: macOS 13 Ventura+ (universal binary: Apple Silicon + Intel) with a built-in display.
- **Limitations**:
  1. External monitors without software brightness support remain lit (`lidkeep doctor` lists them).
  2. Thermal guard restores plan-managed assertions on cooldown, but manually started `lidkeep nosleep on --system` daemons are left intact.
  3. **Blanking is not locking**—press `⌃⌘Q` before stepping away.

---

## FAQ

- **Hotkey not firing?** Look for ⚠ in the menu bar: usually a conflict with another app, missing modifier keys, or a fresh reinstall (relaunch once).
- **Does auto-brightness interfere?** No—LidKeep re-asserts `0.0` brightness twice per second.
- **Headless Macs (Mac mini)?** No backlight to cut, but `lidkeep nosleep` still keeps the machine awake for remote access.
- **Conflicts with Focus / Night Shift?** None—they are separate subsystems.
- **Uninstall?** Run `./uninstall.sh` from a clone (the menu's **Uninstall Privileged Helper** only removes the helper); config lives in `~/Library/Application Support/LidKeep`.

---

## Development

Requires macOS 13+ and Xcode Command Line Tools (zero third-party dependencies):

```bash
make            # build CLI + App into build/ (stamps version into Sources/Info.plist)
make test       # run smoke & l10n parity tests (set SMOKE_FULL=1 to test live blackout)
make dev-tools  # build debug helpers into build/dev-tools/
make clean
```

Layout: `Sources/CLI/main.swift` (CLI), `Sources/Bar/main.swift` (menu bar app), `Sources/Shared/` (shared core), `dev-tools/` (verification & promo capture scripts).
