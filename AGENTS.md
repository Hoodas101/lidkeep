# AGENTS.md

Entry index for anyone — human or agent — changing this repo. It **points** at the
code; it does not restate it. When this file and the code disagree, the code is
right and this file is a bug: fix it in the same commit.

## Shape of the repo

Two targets compile one shared layer:

- `Sources/Bar/main.swift` — the menu bar app (LSUIElement). Owns the menu, the
  settings window, the 15-second patrol and the reconcile logic.
- `Sources/CLI/main.swift` — the `lidkeep` command. Also spawns `nosleep-daemon`.
- `Sources/Shared/` — compiled into **both**. This is the single implementation of
  everything they have in common. Logic needed by both targets goes here, not
  copy-pasted into each.

## Find the right place

| You want to change | Read first | Then check |
|---|---|---|
| A setting's field, default, or validation | `Sources/Shared/Config.swift`, `docs/CONFIG.md` | `dev-tools/regress.sh` (config round-trip) |
| A menu item or the settings window | `Sources/Bar/main.swift` (`buildMenu`, `SettingsPanel`) | `--uitest` (see below) |
| A CLI command or flag | `Sources/CLI/main.swift` | `lidkeep help`, `dev-tools/smoke.sh` §2 |
| When the lid daemon starts or stops | `reconcileLidDaemon` in `Sources/Bar/main.swift` | `dev-tools/regress.sh` |
| What happens when the lid-close timer expires | `lidTimeoutFired` in `Sources/Shared/SystemState.swift` | `dev-tools/smoke.sh` §8 |
| Whether a low battery releases anti-sleep | `batteryReleasesAntiSleep` in `Sources/Shared/Config.swift` | `dev-tools/regress.sh` |
| A user-visible string | `Sources/Shared/L10n.swift` + the six `L10nXX.swift` tables | `make test`, then `make l10n-audit` |
| The privileged helper | `packaging/helper/`, `helperExec` in `Sources/Shared/SystemState.swift` | `dev-tools/smoke.sh` §9 |
| Packaging or the installer | `packaging/*.sh`, `install-remote.sh` | `make dmg`, `make pkg` |

## Boundaries

- **`Sources/Shared/` is the only place for shared logic.** The two targets have
  drifted apart before; that is why this rule exists.
- **`config.json` is written as a whole file.** Every read-modify-write runs under
  `config.lock` (flock). Do not add a second writer that skips the lock, and do not
  put machine state back into it — that lives in `runtime.json`.
- **`reconcileLidDaemon` is the only entry point for starting or stopping the lid
  daemon.** Automatic end paths pass `touchPlan: false`; only a user-typed
  `nosleep off` is allowed to reset the plan.
- **`com.lidkeep.pmset` accepts exactly `on` / `off` / `status` / `detect`.**
  Nothing user-supplied may flow through it.
- **Tests must not write the user's real configuration.** Set `LIDKEEP_DATA_DIR`
  to a temp copy instead (see the header of `dev-tools/regress.sh`).
- **The Chinese string is the translation key.** Adding one string means adding it
  to six tables with the key byte-identical to `L10nEN.swift`.

## Verify

```sh
make test            # check-l10n.py -> regress.sh -> smoke.sh
make l10n-audit      # after touching any L() fragment or adding a language
make install         # after changing the app or the CLI: both ends must match
```

`regress.sh` is static/source assertions plus isolated runtime checks — seconds,
no screen. `smoke.sh` is end-to-end on the real machine: it really stops the lid
daemon and puts it back afterwards. Do not "fix" a failing assertion by weakening
it; every assertion in `regress.sh` was mutation-tested against the change it
guards.

For UI work, `LidKeep --uitest` dumps the window frame, the page heights and the
menu titles to the log, then exits. It is the only reliable way to measure the
settings window — do not guess at sizes.

## The prose

- `README.md` / `README.zh-CN.md` — user-facing, **must stay in sync**.
- `docs/DETAILS.md` / `docs/DETAILS.zh-CN.md` — behaviour and design rationale, in sync.
- `docs/CONFIG.md` — every field in `config.json` and `runtime.json`.
- `docs/COOKBOOK.md` — task recipes. Chinese only.
- `CONTRIBUTING.md` — setup, test philosophy, localization rules, release signing.
- `CHANGELOG.md` — `[Unreleased]` first; release notes are written in English.
