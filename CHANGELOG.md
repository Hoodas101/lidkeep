# Changelog

All notable changes to LidKeep are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/), and this project adheres to
[Semantic Versioning](https://semver.org/).

Versions before v2.0.0 shipped under the name **BlankScreen**; the product was
renamed to LidKeep at v2.0.0 (CLI name, app name, and all bundle identifiers
changed).

## [Unreleased]

## [2.3.1] - 2026-12-28

### Added
- **Event-driven power source switching**: Registered `IOPSNotificationCreateRunLoopSource` so switching between AC and Battery updates active power plans in < 1 ms (down from up to 15 s polling latency).
- **Refreshed macOS Sequoia / Style B Settings UI**: Native adaptive light/dark frosted glass (`underWindowBackground`) with subtle specular card borders, top brand header bar with live power pill, native `NSSwitch` toggle rows with hairline dividers, and SF Symbols across section headers and the menu bar dropdown.

### Performance & Cleanup
- **In-process third-party remote app detection**: Replaced 11 sequential `/usr/bin/pgrep -f` subprocess spawns in `thirdPartySleepHolder()` with a single in-process `proc_listallpids` + `proc_pidpath` scan (~160× faster, zero false matches).
- **Adaptive CLI wait backoff & cached login-item lookup**: Replaced fixed 100 ms `usleep` in `waitUntil` with 5 ms exponential backoff (~20× faster) and cached `isLoginItemEnabled()` with a plist fast-path to remove main-thread `launchctl` stalls.
- **Deduplicated Bar helpers**: Consolidated duplicated CLI runners, `caffeinate` launchers, and `launchctl` agent registration into shared helpers.

### Fixed
- **CI clean-runner isolation test**: Fixed `dev-tools/regress.sh` P0 isolation check falsely failing on clean machines/runners without a pre-existing `config.json` (126/126 passing).

## [2.3.0] - 2026-12-25

### Added

- **Redesigned App Icon & Matching Menu Bar Icon**: Replaced the legacy icon with a warm ceramic matte industrial design (debossed dark screen + Braun orange-red active indicator dot), paired with a custom Retina vector `18×18pt` menu bar icon (hollow frame when display is on; filled screen + `#E84A27` active dot when display is off).
- **Reopen Settings on Dock/Finder Double-Click**: Implemented `applicationShouldHandleReopen` so double-clicking `LidKeep.app` while already running (e.g., when hidden behind a MacBook notch) opens the Settings window immediately.
- **Expanded Property Tests (`I10–I13`)**: Added property tests for `RuntimeState` per-field resilience, `saveRuntime` cache coherence, `stripSimulationEnv` isolation, and `executablePathIsOurs` basename-only matching; fixed `NSModel` patrol recovery liveness.

### Changed

- **In-Process IOKit Battery Queries**: `batteryStatus()` now queries `IOPSCopyPowerSourcesInfo()` in-process (~0.1 ms, zero `fork`/`exec`) with automatic fallback to `pmset -g batt`.
- **Event-Driven Process Takeover (`kqueue`)**: Replaced hard-coded `usleep(500_000)` / `usleep(800_000)` waits in `killSiblingInstances` and `takeoverServiceSlot` with `kqueue` (`EVFILT_PROC` + `NOTE_EXIT`).
- **Installer & Gatekeeper Experience**: Upgraded `.pkg` `postinstall` to launch the app via `launchctl asuser` (fixing silent launch failures from Installer's root context) and updated DMG `Read Me.txt` and `README-install.html` with macOS 15+ Gatekeeper instructions (`xattr -dr com.apple.quarantine`).

### Fixed

- **RuntimeState Per-Field Decode Resilience**: Changed `try` to `try?` in `RuntimeState.init(from:)` so a single mistyped field no longer wipes `lidAwake`.
- **RuntimeState Lock & Cache Coherence**: Wrapped `saveRuntime` in `withConfigLock` and synced `lastGoodRuntime` on successful writes.
- **PID Reuse Safety (`EPERM`)**: `pidIsProbablyOurs` now returns `false` when `kill(pid, 0)` reports `EPERM`, preventing recycled root/system PIDs from being mistaken for LidKeep.

## [2.2.9] - 2026-12-07

### Added

- **Property tests for the invariants the point tests cannot reach.**
  `make proptest` (and therefore `make test`) now runs 11 properties over the
  input space instead of over hand-picked samples: `sanitizeTimeout` idempotence
  and range, `timeoutText` never producing an unparsable string, `parseTimeoutArg`
  agreeing with `sanitizeTimeout`, `sanitizeLidTimeout` mapping non-finite to
  zero, `Config` encoding being a fixed point, arbitrary dirty JSON never
  yielding an out-of-range timeout, per-field resilience in `PowerPlan`, and
  `batteryReleasesAntiSleep` being true for exactly one action.

  The framework is ~100 lines in `dev-tools/proptest/main.swift` — a seeded
  RNG, shrinking, and a summary — because the project does not take third-party
  dependencies and this needs no more than that. The seed is fixed, so a failure
  is reproducible; failures shrink to a minimal counterexample before printing.

  The same file also contains a small model checker: it enumerates every
  operation sequence up to length 6 over the nosleep state machine (daemon
  level × recorded level × `pmset` switch) and asserts that the state file
  never disagrees with the daemon. Run against the pre-fix behaviour it
  reproduces the B1 path exactly (`startSystem → externalPmsetOff →
  daemonRecheck`); against the current code it holds on all 19,531 paths.

### Changed

- **`smoke.sh` waits for conditions instead of sleeping.** Six fixed waits
  around starting and stopping the daemon (`sleep 1` / `sleep 2` / `sleep 3`)
  became `wait_secs <limit> <condition>`: poll every 100 ms until the condition
  holds, give up at the limit. The constants were wrong in both directions — the
  condition usually held within 0.3 s, so most of the wait was wasted, and on a
  slower machine the same constant could be too short. The default run went from
  28.5 s to 17.4 s with the same 57 assertions passing.

  Deliberately **not** converted: waits whose meaning is "observe for N seconds
  and confirm nothing happened" (the thermal guard's "serious does not release
  for 40 s"). Returning early there would turn the assertion into a no-op.

### Fixed

- **One mistyped field in a power plan no longer discards the whole plan.**
  `PowerPlan` documents per-field resilience, but `decodeIfPresent` only returns
  nil when a key is *missing* — a type mismatch throws. So
  `{"planAC":{"keepAwake":true,"displayOn":1}}` failed the whole `PowerPlan`
  decode, and the `try?` above it replaced both plans with defaults: the user's
  "keep awake" disappeared because the field beside it was written as a number,
  with no notification. All three fields now decode through `try?`, so a broken
  field costs only that field. Found by the property test above, which is
  exactly the class of defect point tests miss.

- **A daemon that dropped to `caffeinate` level is no longer reported as "lid
  closed won't sleep".** The system-level switch (`pmset disablesleep`) can be
  turned back by another tool; the daemon notices within ten seconds, but it
  only flipped an in-memory flag. `nosleep.state` — the single source every
  reader consults, including `status`, the menu and the app's patrol — kept
  saying `system|...|1`. The menu said "on", the lid closed, the Mac slept, and
  nothing in the log looked wrong. The daemon now rewrites the state file
  through one function every time the level changes.

- **The app rebuilds a daemon that is running at the wrong level.**
  `reconcileLidDaemon` returned as soon as a pid existed, so a daemon left
  behind by a manual `lidkeep nosleep on` — the documented "AC power only"
  mode — satisfied the plan forever, and only relaunching the app rebuilt it.
  It now reads the recorded level and, when it is definitely not `system`,
  stops that daemon and starts a fresh system-level one. Unreadable state is
  left alone: one failed read must not kill a healthy daemon.

- **The downgrade notice no longer tells you to install something you already
  have.** `helperExec` comes back empty for any failure, an expired sudo
  authorisation included, and the notification read "the privileged helper is
  not installed". Following that advice changed nothing, and the only way to
  learn why was to read the log. It now says the helper is unavailable, which
  is true in both cases.

- **`make test` no longer leaves the lid daemon stopped.** Cleanup restored the
  daemon only if a snapshot taken at startup said it had been running. That
  snapshot has a structural blind spot: the app reconciles the daemon against
  the config while the tests run, so the daemon may be stopped at snapshot time
  and the snapshot is empty — the config still says "lid closed won't sleep",
  there is no daemon, and nothing is printed. Observed on 2026-12-05: one run
  cost ten minutes of lid protection, because the app had entered its ten-minute
  backoff after a failed rebuild and the next run's snapshot was therefore
  empty. The criterion is now the user's intent — `runtime.json`'s `lidAwake` —
  which is what the daemon is supposed to follow. `lidAwake=false` still starts
  nothing: turning on lid-closed keep-awake on the user's behalf would be worse
  than not restoring. The level is checked as well, since a caffeinate-level
  daemon cannot block lid-close sleep and calling it "restored" would freeze a
  fake into place.

## [2.2.8] - 2026-10-26

### Changed

- **The settings window follows the current design language.** Four tabs became
  three (Plans / Battery / General) behind a centred segmented control, the
  explanations moved into tooltips, and the plan summary line became a status
  strip: a dot, one sentence, and — only when something is not in effect — a
  second line naming the item and the reason. Cards are 14pt continuous-corner
  surfaces separated by fill instead of a 0.5pt border, which on a 2x display
  was a solid 1px line and read as wireframe. The window background is
  `.hudWindow` glass with a transparent, hidden title bar, so the content
  extends into the titlebar and the traffic lights float on one surface.

  Note that `.hudWindow` is a *dark* material: the settings window is now dark
  in light mode too. Letting it follow the system appearance would resolve
  `labelColor` to black text on dark glass.

- **Two options are renamed so their labels say what they do.** "Blank the
  built-in display when the lid closes" and "Timeout" became "Turn the internal
  display off after closing the lid" and "Lid-closed time limit", the latter
  with the consequence ("keep-awake stops, the Mac sleeps per its own settings")
  in its tooltip. Neither the old wording nor the old grouping said what happens
  when the timer expires, which is the one thing a user cannot guess.

- **The window is 600×744 instead of 600×840, and no page scrolls.** Group
  spacing, row spacing, card padding and the command fields were each tightened
  a notch (22→16, 12→9, 14→11, 44→38); the plan page's content went from 758pt
  to 666pt, so the height follows the measurement instead of leaving a hundred
  points of empty glass at the bottom. The time-limit popup also stopped being
  290pt wide: it sized itself to its longest item, "No limit (stay awake the
  whole time the lid is closed)", for a row that usually reads "30 minutes".

- **The two shell-command fields are two lines tall and full width.** A real
  lid-close command is around 300 characters; a 390pt single-line box showed
  about forty of them, so checking your own edit meant scrolling the field
  sideways. Return submits instead of inserting a newline (a newline in the
  middle of a shell command looks fine and breaks it at run time); option-Return
  still inserts one, and clicking away commits.

- **The menu bar menu has seven items instead of eleven.** The status row
  ("Screen normal") said the same thing as the toggle directly below it, and the
  menu bar icon already turns into a moon when the display is off — it is gone.
  Hotkey self-test, open log and view-on-GitHub left too: the self-test is a
  button in the settings panel, and the other two are once-a-year actions that
  were taking a permanent line each. The log and the repository are now buttons
  in the About dialog, which is where you look when something is wrong anyway.
  "Edit the other plan…" is also gone: it opened the settings panel on whichever
  page happened to be showing last, so it did not do what its title promised.
  The one conditional item that stays — the hotkey-broken warning — moved to the
  top, where an alarm belongs.

- **Machine state lives in its own file.** `lidAwake` and `lastUpdateCheckAt`
  moved from `config.json` to `runtime.json`. They are not preferences — they are
  "what this machine is currently doing" — and keeping them in the same
  whole-file-rewritten document meant that recording one timestamp could rewrite
  every setting the user had. That is exactly the failure recorded under 2.2.7: a
  single unreadable read during an update check zeroed a 301-character lid
  command, an 1800-second lid deadline, both power plans and an 80% battery
  floor. Existing installs migrate on first read: the old values are copied into
  `runtime.json` **before** the settings file is rewritten, and only when
  `runtime.json` does not exist yet — a second migration would otherwise restore
  a state the user has since turned off. Migration is not conditional on the
  settings file needing repair: an install whose settings were already valid
  would otherwise never get a `runtime.json`, and closed-lid mode would silently
  read as off.

### Added

- **Writes are serialized across processes.** The app and the CLI both do
  "read → change one field → write the whole file", and nothing stopped two of
  them from overlapping, in which case the later write silently dropped the
  earlier change. Writes to `config.json` / `runtime.json` now take a `flock` on
  `config.lock` (non-blocking poll, 500 ms budget). Missing the lock logs a line
  and writes anyway: a settings change must not fail because someone else was
  writing at that instant. The lock file is never deleted and never renamed — a
  lock taken on a different inode is not a lock.
- **`nosleep on` keeps verifying the system switch.** `pmset` can exit 0 and
  change nothing: another keep-awake tool on the same machine can flip
  `SleepDisabled` back within seconds, and a one-shot check then reports success
  for a machine that is not actually protected. While the system-level switch is
  ours it is re-checked every 10 seconds; if it was turned off from outside we
  turn it back on, and if that fails the log says so instead of leaving the
  display reading "on".

### Fixed

- **No more dark strip down the right edge of the settings window.** This
  machine has no trackpad, so `NSScroller.preferredScrollerStyle` is `.legacy`:
  the scroll view reserved 17pt and drew a full-height dark trough. Scrollers
  are overlay-style now, and the window height comes from the measured content
  so the plan page does not scroll at all.

- **Indented explanations no longer run past the card's right edge.** Indent is
  a fixed-width spacer, and the label beside it was still sized for the whole
  line — 15pt of spacer plus a 532pt label inside a 532pt parent. A `.leading`
  stack pins only the left edge, so Auto Layout reported nothing and the text
  simply overflowed.

- **"Cannot read" is no longer reported as "off".** `systemSleepDisabled()` now
  returns `Bool?`. Previously an unreadable `pmset -g` was indistinguishable from
  a confirmed-off switch, so `doctor` / `status` could announce "disablesleep
  left behind, run `nosleep off`", and recovery paths could skip a reset they
  needed or perform one they did not.
- **Temp files are created private, not made private afterwards.** Config writes
  now open the temp file with `O_CREAT | O_EXCL` and mode `0600` in one step,
  under a unique UUID name, instead of creating it under the umask and
  tightening it later. The old order left a window in which another account on
  the machine could read a file containing the user's lid commands. An existing
  `config.json` is also tightened to `0600` when it is read.
- **The `_sim-battery` test hook no longer works in production.** It is a plain
  file in the config directory, writable by any process running as the same
  user; honouring it outside a test run meant that writing `15,batt,discharging`
  into that file was enough to trigger the battery release path, with nothing but
  an ordinary low-battery line in the log. The file hook now requires an
  explicit `LIDKEEP_DATA_DIR`.
- **Installing the app is atomic.** `make install` used to `rm -rf` the old
  bundle and then `cp -R` the new one; a failed copy left the machine with no app
  at all and only a line of `cp` stderr to explain it. It now stages into
  `LidKeep.app.new`, verifies the executable and `Info.plist`, then renames —
  and puts the old bundle back if the rename fails.
- **The status line no longer disagrees with the CLI.** The menu bar app now
  watches `runtime.json` as well as `config.json`, so turning the closed-lid mode
  off from a terminal updates the menu instead of leaving it reading "on".
- **Orphaned temp files from either file are reaped at startup.** The cleanup
  only knew about `config.json.tmp.*`, so a crash between creating and renaming a
  `runtime.json` temp file left it behind forever. The lock file is deliberately
  left alone — deleting it would put the next lock on a different inode, and a
  lock nobody else can see is not a lock.

## [2.2.7] - 2026-10-11

### Added

- **Closed-lid operation now has a deadline.** "Keep awake when the lid closes"
  had no upper bound: once started it held the machine awake until something
  else stopped it. On the machine this was reported from, it had been holding
  for five hours and counting. The new `lidTimeout` (seconds, counted from the
  moment the lid closes; `0` = unlimited) is settable under **Settings ▸
  General** or with `--lid-timeout`. When it passes, the daemon releases the
  machine and exits on the normal path. The app patrols every 15 seconds and
  would otherwise restart the daemon within 15 seconds of the deadline, making
  the setting meaningless, so the timeout leaves a short-lived marker that the
  patrol respects while the lid is still shut; the marker is dropped the moment
  the lid opens, so the setting can never be permanently frozen.
- **Run your own command on lid close, and another on lid open.** New
  `lidOnCommand` / `lidOffCommand` (**Settings ▸ General**, or `--lid-on` /
  `--lid-off`) shell out through `/bin/sh -c` when the lid closes and when it
  opens again. The two are paired: `on` fires at most once per closed-lid cycle
  and `off` fires exactly once when that cycle ends — on lid open, on the
  deadline, or when the daemon is stopped — so a deadline release can never
  leave a machine with something started and nothing told to stop it. The `on`
  command runs **after** the display has gone dark, not before: `sh()` blocks,
  so running it first would leave the panel lit for up to the full 30-second
  command cap, which is the exact picture this feature exists to prevent.
  Commands get a 30-second cap, a `PATH` that includes `/opt/homebrew/bin` and
  `/usr/local/bin` (an app launched from Finder inherits almost nothing), and
  have `LIDKEEP_QUIET` stripped, so a command you asked for is still allowed to
  notify you. This is the hook for "shut the local model server down when the
  lid shuts" — the case that motivated the feature.
- **`LIDKEEP_DATA_DIR` redirects where the configuration lives.** Set it and both
  the app and the CLI read and write `config.json`, the log and the state files
  under that path instead of `~/Library/Application Support/LidKeep`. It exists so
  the development scripts can exercise configuration round-trips — and the
  invalid-value rejections — without touching the configuration a user is actually
  running on. Unset *or empty* means the standard location, exactly as before; the
  empty case is checked explicitly because an empty prefix would otherwise resolve
  to `/config.json`.

### Fixed

- **One unreadable read could wipe the entire configuration.** `Config` is
  written as a whole-file overwrite, and `updateConfig` — the path behind every
  settings change and behind the app's own update check — is "re-read, change one
  field, write everything back". Those two facts combine badly: if that re-read
  ever fails, `loadConfig()` falls back to a fresh default `Config` and the
  write-back commits it, so **a single transient read failure replaces every
  setting with factory defaults**. No destructive operation is needed for the
  failure to happen — an atomic-replace window, a file briefly moved aside, a
  disk hiccup, a momentary permission error are all enough. This was not
  hypothetical: on 2026-10-13 the update check, which only meant to bump
  `lastUpdateCheckAt`, erased a 301-character lid-close command (`launchctl
  bootout` of four local model services), a 1800-second lid timeout, both power
  plans (`planAC.lid=nothing` / `planBattery.lid=sleep`) and a battery floor of
  80 — with no message anywhere. `loadConfig()` now records whether the file
  existed but could not be read, and `saveConfig()` refuses to write in that
  case, logging once so a 15-second patrol cannot flood the log. A file that is
  genuinely absent (first run, or the user deleted it) still gets defaults, as
  before. `saveConfig()` also returns whether it actually wrote, and the two CLI
  paths that announce "saved" check it instead of reporting success for a write
  that was refused.
- **The same fallback also drove the machine's state.** Refusing to *write* the
  fallback value was only half of it: every caller that reads the config and then
  aligns the machine to it — the power-source switch, the 15-second daemon patrol,
  the automatic reload — took the factory defaults for the user's intent. A live
  check made this concrete. With an unparseable `config.json` on disk,
  `planAC.lid` read back as `sleep` instead of `nothing`, so `patrolLidDaemon`
  returned early and `reconcileLidDaemon` **stopped the lid-close daemon and reset
  `disablesleep`** — the machine lost exactly the protection this feature exists
  to provide, and the log said only "configuration reloaded". `loadConfig()` now
  returns the last configuration it read successfully, so a read failure changes
  nothing about how the machine behaves; patching the callers one by one would
  have left the next caller broken, whereas this is one point covering all of
  them. `reloadConfigIfChanged()` additionally skips the round entirely, so the
  log does not announce a reload that read nothing. Re-run against the fix, the
  same check leaves the daemon pid untouched and adds exactly one log line.
- **The log writer existed twice, byte for byte.** `blog()` in the menu bar app
  and `log()` in the CLI were identical implementations, down to the 256 KiB
  rotation threshold and the `.old` suffix. The refusal above needs to log from
  `Sources/Shared/`, where neither private copy is visible, so the writer is now
  a single `appendLogLine()` in Shared and the two names are one-line forwarders.
  No call site changed.

- **`--lid-timeout` silently turned a negative value into "no limit."**
  `config --lid-timeout -1` was accepted and stored as `0`, which means unlimited —
  so a mistyped negative produced the exact opposite of what was asked for, with
  no message at all. Its sibling in the same command, `config --timeout`, rejects
  negatives outright, so one typo behaved two different ways two flags apart. The
  comment above the code already claimed "illegal values are always an error,
  never treated as unlimited"; the code did the opposite. `--lid-timeout` now
  uses the same explicit range check as `--timeout`.
- **A command field was overwritten while it was being typed in.** The settings
  panel syncs from disk both after every commit and whenever `config.json`
  changes underneath it. Assigning `stringValue` to a field that still held the
  keyboard focus replaced whatever had been typed with the stored value — and
  silently, because the field's own action (which fires on blur) had not run yet.
  Both command fields are now skipped while they hold an editor, the same way the
  brightness slider is skipped mid-drag. Nothing is lost by skipping: the blur
  that ends editing commits first.
- **Stopping the daemon while the lid was still closed lit the built-in panel.**
  The stop path restored the saved brightness unconditionally, so the ordinary
  sequence — lid closed, then the power source switches to battery, then the
  battery plan says "sleep", then the daemon stops — ended with the panel
  glowing inside a shut lid. Measured on a real machine: the lid closed at
  08:08:31 with the brightness saved at 0.61, and at 13:09:57 the daemon
  restored 0.61 while the lid was still shut. The value is now handed off
  instead of applied: it is written to `pending-brightness` and restored only
  once something confirms the lid is open. The app's power-source watcher checks
  every 15 seconds and every CLI invocation checks at startup, so a display left
  dark by an earlier exit comes back on its own rather than staying dark until
  the next lid cycle.
- **Turning off "blank the built-in display when the lid closes" also switched
  off lid detection.** The SMC lid switch was only read when blanking was
  enabled, so the two features that are about *what else happens* on lid close —
  the deadline and the commands — went dead along with it, with no indication
  anywhere that they had. Lid detection is now independent of the blanking
  switch.
- **The deadline could be undone by things the user never did.** The "already
  released this cycle" marker was only consulted by the 15-second patrol, but
  five other paths start the daemon — switching plans, plugging or unplugging
  power, launch recovery, an external config edit, and the menu retry. All but
  the last are automatic, so plugging in a charger silently restarted the clock
  and "keep awake for 30 minutes" became "keep awake indefinitely", with a single
  "released" line in the log to show for it. The check now lives at the one
  place that starts the daemon, and only user-initiated actions (changing the
  plan, retrying from the menu) bypass it.
- **Test-hook environment variables leaked into the daemon.** `LK_SIMULATE_*`
  exists so the smoke tests can fabricate a closed lid, a low battery or a hot
  machine. The app passed its own environment straight through when spawning the
  CLI and the daemon, so starting the app from a terminal that still had
  `LK_SIMULATE_LID_CLOSED=1` exported made the daemon believe the lid was shut
  **forever**: the display stayed dark after opening, and the close/open commands
  ran only one half of the pair — with nothing unusual in the log, because the
  daemon thought everything was fine. Both spawn points now strip every
  `LK_SIMULATE_*` variable by prefix, and the rule lives in one shared function.
- **A display handed off on exit might not come back on the first try.** The
  pending-brightness consumer reads the lid state once, but it is almost always
  called right after a wake — exactly when the SMC connection is prone to having
  gone stale. A failed read now reconnects and retries once, matching what the
  daemon's own `lidClosedHealing()` has always done.
- **Changing the lid deadline only took effect from the next daemon start.** The
  deadline is handed to the daemon as a command-line argument when it is spawned
  and is never re-read, so the settings panel always stopped and restarted the
  daemon after a change. The other two ways of setting it — `lidkeep config
  --lid-timeout` and editing `config.json` by hand — arrive through the external
  config reload, which logged "config reloaded" and left the running daemon on
  the old value. Set 30 minutes and the machine stayed awake as long as it
  liked, with a single innocuous line in the log to show for it. The reload path
  now restarts the daemon when the deadline changes, through the same helper the
  panel uses, so the two call sites cannot drift apart again — and that helper
  passes `--no-touch-plan`, because restarting a daemon is not the user changing
  their mind about the power plan.
- **The battery guard rewrote the user's power plan.** When the charge reached
  `batteryFloor` while on battery, the daemon cleared the lid-awake state *and*
  reset the current plan's lid entry to `sleep` — so one dip to the threshold
  permanently discarded "keep awake with the lid closed", the very setting the
  guard exists to protect. It now clears the flag and stops without touching the
  plan. Nothing has to force the plan back afterwards: the app's own start path
  is gated on the same three conditions (`on battery`, `discharging`, `at or
  below the floor`), so it cannot raise the daemon again until the charge
  recovers — which is exactly why `nosleep off` and `--timeout` *do* need to
  reset the plan, and this path does not. The thermal guard already had this
  right (`off --no-persist`); the two sibling guards disagreed.
- **`batteryAction` was honoured by one guard and ignored by the other.** Three
  values decide what happens at the threshold, and two of them say explicitly
  *not* to let go: `restoreOnly` is "restore the screen, keep blocking sleep",
  `notifyOnly` is "notify only, do not intervene". The daemon's own battery heartbeat never looked at the value and
  released anyway, while the app's start gate exempted only `notifyOnly` — so one
  setting produced opposite behaviour on the two sides. With `notifyOnly` the app
  raised the daemon, the daemon stopped itself 30 seconds later, the app raised it
  again: a 30-second flap, two log lines per cycle. With `restoreOnly` it was
  blunter — the user had chosen "keep blocking sleep" and the daemon stopped it
  within 30 seconds. Both sides now consult one predicate,
  `batteryReleasesAntiSleep`, and only `restoreAndRelease` lets go. That predicate
  also replaces the start gate's old `notifyOnly`-only exemption, which had made
  `restoreOnly` history-dependent: a daemon already running kept going, but one
  that had stopped could not come back.
- **`--timeout` rewrote the user's power plan when it expired.** `nosleep on
  --timeout N` is a request to stay awake for N seconds; when the daemon exited it
  also reset the current plan's lid entry to `sleep`, so a temporary request
  permanently discarded "keep awake with the lid closed". Measured: running
  `nosleep on --timeout 2` while diagnosing a smoke test changed `planAC.lid` from
  `nothing` to `sleep`; the app reloaded and absorbed it within 15 seconds, and a
  later config write made it stick. The timeout now clears the flag without
  touching the plan. The rule is uniform and asserted: **only an explicit
  `nosleep off` moves the plan** — every automatic termination (battery, lid
  deadline, timeout, thermal, the app's own roll-back) leaves the user's setting
  alone, and each makes its stop stick through its own gate instead.

### Changed

- **`regress.sh` gained 5 more assertions (103 → 108).** Two read the source:
  the write guard must be declared, set in the fallback branch, cleared on a
  successful read, and consulted in `saveConfig()`; and a read failure must
  return the last good configuration rather than defaults. Two more are static
  pins on the app side — the reload must bail out instead of walking the whole
  alignment flow with fallback values, and the three CLI messages that tell the
  user "saved" must branch on what `saveConfig` actually returned. The last is
  runtime evidence that reproduces the incident — a truncated `config.json` is
  placed on disk, a "read, change, write" command is run against it, and the file
  must come back byte-identical with a non-zero exit; its mirror is mandatory,
  because the same command against a valid file must really store the new value,
  otherwise "the command never ran" would pass too. Six mutations confirm them:
  deleting the guard and dropping the fallback record each turn two assertions
  red; dropping the "clear on success" line, dropping the last-good cache, and
  removing the reload bail-out each turn one red; and making the refusal report
  success turns the runtime one red.

- **`regress.sh` gained 4 more assertions (99 → 103), and one of them caught a
  false green.** Three pin the isolation: the script must route every write
  through the temporary directory, the switch must fall back to the standard path
  when set to an empty string, and a write into the isolated directory must leave
  the user's file untouched — the last is the only one that is runtime evidence
  rather than a reading of the source. The fourth pins `smoke.sh`'s round-trip
  case, which must both enter and leave the isolated directory, because the cases
  after it need the real hook files. The first version of the static check passed
  even with a mutation that put `CFG` back on the user's file: the anchor literal
  was also written *inside the assertion itself*, so a global replacement changed
  the string being searched for along with the string it was meant to find.
  Slicing the assertion's own body out of the searched text was not enough — the
  anchors are now assembled from fragments, so no complete anchor exists anywhere
  in the source to be replaced.
- **`regress.sh` gained 2 more assertions (97 → 99).** One pins the plan rule:
  every `clearLidAwake` call site except `nosleep off` must pass `touchPlan:
  false`, and no bare call may exist — a bare call *is* the plan-resetting form.
  The other pins the battery predicate: one implementation, consulted by both the
  daemon's heartbeat and the app's start gate, with the old `notifyOnly`-only test
  gone. Five mutations were run and all five went red. The last two did not at
  first: the assertion anchored on the function *name*, which also appears in the
  comments right there, so "the check comes before the release" was trivially
  true. It now anchors on the full statements.
- **`docs/CONFIG.md` gained a table of which paths may change the power plan.**
  The old text claimed the battery guard was unconditional "and independent of
  `batteryAction`", which was the defect described above written down as if it
  were the design.

- **`regress.sh` gained 1 more assertion (96 → 97).** It pins the battery guard's
  choice: the daemon must clear the lid-awake state with `touchPlan: false` and
  must not call the plan-resetting form. Reverting it to the bare call, and
  adding one alongside it, each turn the assertion red.
- **`regress.sh` gained 3 more assertions (93 → 96), and one older assertion was
  rewritten to say what it actually checks.** Two of the new ones pin the shape and
  the ordering of the lid-deadline fix: the restart helper must exist exactly
  once, the settings panel must delegate to it instead of keeping its own copy,
  the external reload path must both notice the change and restart, and the
  restart has to follow `reconcileLidDaemon` — which returns early when the
  daemon is already up and would otherwise skip past it. All four mutations
  (restart made plan-touching, panel given its own copy, restart dropped from the
  reload path, restart moved before the reconcile) turn one of them red. The
  third new assertion guards the smoke test's own lid-deadline case, which had been flaky: it asked "is there no daemon right now", while a
  resident menu bar app is *supposed* to bring the daemon back within 15
  seconds, so a correct restart looked like a failure about one run in six; and
  it sampled at a fixed 2.6 seconds, which the daemon's start-up hand-off (up to
  3 seconds of clearing stale instances) could push past. It now watches the pid
  it started, and polls. The rewritten assertion is the one about the deadline
  marker: its wording still pointed at `patrolLidDaemon`, where the check used to
  live before it was consolidated, so a reader sent there would find nothing and
  conclude the assertion was stale.
- **`regress.sh` gained 11 more assertions (82 → 93), three of which close holes
  in the smoke tests themselves.** The closed-lid blanking case grepped for a log
  line that only "exits with the lid already open" can print, while the case
  simulates a lid that is always shut — that assertion could never pass; it just
  never ran, because the case is skipped whenever the app is running. The
  script's own `nosleep off` calls also went without `--no-touch-plan`, which
  makes `nosleep off` put the current power plan's lid setting back to sleep: the
  app then sees an external config change, stops the daemon and writes
  `lidAwake = false`, and that sequence can land *after* the script restores the
  config — so a test run could quietly erase the user's closed-lid setting. And
  the new command case now waits for the daemon to exit before reading its
  marker: `nosleep on` returns as soon as the daemon is confirmed alive, so
  reading immediately only ever saw the close half of the pair. The eleventh
  assertion pins the shape of the assertion-ownership case (see below).
- **`SMCLid` moved to `Sources/Shared/SMC.swift`.** Both ends need the lid state
  now — the CLI to detect the close, the app to decide whether a handed-off
  brightness may be restored — and this project has been bitten repeatedly by
  two copies of one implementation drifting apart.
- **`regress.sh` gained 24 assertions (58 → 82) and a guard against a `bash` 3.2
  trap.** `/bin/sh` on macOS is bash 3.2, which swallows multibyte characters
  into the variable name: `$VAR）` parses as a variable called `VAR）`. Under
  `set -u` that is a hard error; without it the variable silently expands to
  nothing and the assertion can never fail — a check that cannot fail is worse
  than no check, because it reports green. The new guard scans the script for a
  `$VAR` immediately followed by a non-ASCII byte and runs *first*, since a
  script that aborts partway never reaches a guard placed further down. Two of
  the new assertions were verified by mutation rather than by passing: the
  ordering check was run against a reordered and a deleted copy, and the
  `--lid-timeout` range check was run against the pre-fix implementation, which
  it correctly rejected.
- **The exit command now logs a start line.** The daemon's shutdown runs the
  paired `lidOffCommand`, which may take up to 30 seconds, while every process
  that waits for the daemon to stop escalates to `SIGKILL` after 3–5 seconds
  (`takeOverStaleDaemons`). When that happens the command is cut off, and
  without a start line the log shows neither a completion nor an explanation —
  "never ran" and "ran halfway and was killed" look identical. The daemon now
  logs that it is starting the command, so an interruption is visible instead of
  silent. A cleanup command should therefore be assumed interruptible: keep it
  short, or make it safe to run again.
- **`smoke.sh` pins the simulated battery.** Three cases failed on a host with
  `batteryFloor` set to 80 and a real charge of 75%: the battery guard correctly
  refused to start, and the failures read like a code regression. The suite now
  forces `LK_SIMULATE_BATTERY`, so its result depends on the code rather than on
  the machine it happens to run on.
- **The assertion-ownership smoke case was at once always-red and unfailable.**
  It required that, after turning "keep awake with the display off" back off,
  `doctor` list no self-held assertions at all. But the closed-lid daemon spawns
  its own `caffeinate`, and `doctor` attributes an assertion by parentage —
  correctly — so on any machine that actually uses the tool (lid plan "keep
  awake", daemon resident) that assertion is red every single time. The check was
  therefore unreachable, and its mirror image passed for the wrong reason: it
  only asked whether *any* self-held assertion existed, and the daemon's was
  always there, so a genuinely dead switch would still have reported green. Both
  now compare *sets* of holder PIDs against a baseline taken before the switch is
  flipped, so the daemon's assertion — present throughout — falls out of the
  difference. The case no longer has to guess which PID belongs to whom, and it
  no longer rests on a precondition that does not hold on a real user's machine.
  The `DisplaySleep` check is likewise scoped to the newly appeared assertions
  only. Verified by mutation: writing the set difference as an intersection, and
  turning the switch into a no-op, each turn one of the two assertions red.
  `regress.sh` now also pins the shape of that case — the difference operation
  must be there, and the baseline must be captured *before* the switch is
  flipped, since a baseline taken afterwards makes the difference permanently
  empty and the assertion permanently red.

## [2.2.6] - 2026-10-08

### Fixed

- **A failed lid-close daemon start retried every 15 seconds and notified on
  every attempt.** `setLidAwake` returned only a `Bool`, so the caller guessed
  the reason from `helperInstalled() ? "battery" : "helper"` — a file-existence
  check standing in for "can this actually run right now". When the privileged
  helper was installed but its authorization had gone stale, the failure was
  filed as a battery problem, and the "has this cause cleared?" test for battery
  problems (`!batteryBlocksStart`) is trivially true while on AC power. The
  patrol therefore dropped its backoff every 15 seconds, retried, failed, and
  posted another notification. One machine logged eight complete
  start → degrade-to-caffeinate → roll back → external-config-change → stop
  cycles inside two minutes. `setLidAwake` now returns a `LidAwakeBlocker`
  naming the real cause, each cause carries its own retry delay (60s for battery
  and thermal, 600s for anything the user must act on), and the patrol's
  clearing test is keyed to the specific cause. The new `helperUsable()` probe
  answers "does it work right now" where `helperInstalled()` answers "is it
  there at all".
- **The notification gate was only wired up on the app side.** The gate itself
  (`notifyGateOpen`, semantic key, 24-hour window) shipped with the app, but the
  CLI's `notify` took no key and every call went straight through. The CLI's
  own long-lived paths therefore had no dedupe at all: `nosleep on --system`
  degrading to adapter-only posted one notification per invocation, so a user
  retrying the command because it did not give the expected result got one
  notification per attempt. `notify` now takes the same key and window, and the
  two lasting conditions on the CLI side — a missing privileged helper and a
  failed brightness restore, the latter on both the one-shot daemon and the
  resident service — go through the gate. `regress.sh` asserts the CLI's
  signature carries the key, that both conditions are gated, and that the gate
  is actually called at runtime: the gap survived a previous round of fixes
  because nothing in the suite mentioned the gate, so "all green" said nothing
  about whether it was covered.
- **A persistent problem is now notified once a day, not once a cycle.** Every
  lasting condition (missing helper, stale authorization, overheating, a failed
  brightness restore) went through a bare `osascript` call, so the 15-second
  patrol turned a single problem into hundreds of notifications. `notifyUser`
  now takes a semantic key and a 24-hour window, and the key is reset when the
  condition genuinely clears. Calls that are the direct result of a user action
  pass no key and still fire every time.
- **A child process can no longer notify behind the parent's back.** The app
  spawns a fresh CLI process for every action, so an in-process dedupe table
  cannot see the duplicate. Background spawns now set `LIDKEEP_QUIET=1`, and
  both `notify` implementations return immediately when it is set.
- **The degraded rollback path was rewriting the user's power plan.** When
  system-level anti-sleep was unavailable, the rollback ran `nosleep off` with
  `--no-touch-plan` but not `--no-persist`, so the child process wrote
  `lidAwake: false` back to `config.json` while the parent kept projecting
  `true`. The config oscillated once per cycle, and the log filled with
  "power plan changed externally". Both flags are now passed.
- **Korean lost its word boundaries in the menu.** The status line is assembled
  from fragments and only inserts a separator for languages that need one;
  Korean was in the "concatenate directly" list alongside Chinese and Japanese,
  so the first line of the menu read `상태: 전원잠자지 않기`. Korean separates
  words with spaces, so it now gets the separator too.
- **A single command could permanently break the resident service, with no way
  back.** `lidkeep config --timeout 1e300` passed validation (it only checked
  `>= 0`), was written to `config.json`, and then crashed while printing the
  config — converting that `Double` to `Int` traps. Worse, the value was already
  on disk: every blackout after that hit the same trap, and the attempt to fix it
  (`config --timeout 43200`) crashed on its way out. Hand-editing the file was
  the only way back. `--timeout` now rejects anything above 31536000 seconds and
  anything non-finite, and the value is clamped on read, so a config that is
  already poisoned heals itself on the next run instead of bricking the service.
- **`--timeout` was unvalidated on three other paths.** `daemon`,
  `nosleep-daemon` and `nosleep on` took the value verbatim: `--timeout abc`
  became `nil`, which those paths read as "run forever", and it exited 0 saying
  nothing. All three validate now.
- **Quitting could leave the screen black forever.** `shutdown()` restored the
  brightness, and on failure started a retry timer — then called `exit(0)`
  immediately, so the timer never fired. The user got a notification reading
  "retrying continuously" and a black screen. Quitting now retries in-process
  and, if it still fails, writes the target brightness back to the state file so
  the next launch completes the restore.
- **The privileged helper deleted every disablesleep holder when `ps` was
  refused.** Its prune step decided "is this pid still ours?" purely from
  `ps -o comm=` output, and an empty string fell through to the catch-all branch —
  so on any machine that refuses the setuid `ps`, closing one holder turned the
  global switch off for the daemons still relying on it. It now checks liveness
  with `kill -0` first and keeps the holder whenever the process name cannot be
  read. `on` also warns instead of silently skipping its bookkeeping when the
  caller pid cannot be determined.
- **The menu bar app reloaded its own writes.** The modification-time baseline
  was only refreshed inside the reload path, while nine other write sites bypassed
  it — so every write was mistaken for an external change 0.3s later and replayed
  the full side-effect chain: re-register the hotkey, rebuild the battery timer,
  and replace the settings panel's edit copy, silently discarding whatever the
  user was in the middle of typing. All Bar-side writes now go through wrappers
  that stamp the baseline. The 225 reloads this produced (3 within 6 seconds in
  one log) are gone.
- **Battery protection could switch itself off silently.** When `pmset -g batt`
  could not be read or contained no percentage, the parsed value stayed at its
  default of 100 — every `percent <= batteryFloor` guard then passed while the UI
  showed "100%". An unreadable battery is now treated as empty, so the guards
  hold. A new `percentKnown` field distinguishes a real reading from a fallback.
- **Restoring brightness no longer forces a value the user never chose.** The
  brightness read looks only at the main display while the write covers every
  display; when the read failed, the restore silently pulled the screen to 50%.
  It now uses a low 0.35 and says so, and per-display bookkeeping lets the UI
  report which screen could not be blanked instead of claiming success.
- **Subprocess calls had no timeout.** `pmset` is called by the battery guard,
  the thermal guard and the power-source switch, and `sudo -n` waits on
  authorization. A hung child froze the main loop outright. `runCapture` now
  times out at 5s and returns nil so callers degrade; `sh` returns -1 to
  distinguish "did not run" from "ran and failed".
- **Force-quitting a stale app instance left the system switch on.** The killed
  instance never ran its cleanup. Its caffeinate children were collected, but
  `disablesleep` was not — and resetting it unconditionally would have cancelled
  a running lid daemon's work, so the reaper now only resets when no daemon
  holds it, and says what it did either way.
- **Interface language no longer needs a restart.** `L10n.lang` was a `static
  let`, evaluated once, so `lidkeep config --lang` changed the file while the
  running app kept the old language. It is now computed per access.
- **`osascript` quoting.** The privileged-install path escaped only `\` and `"`,
  but the string is re-parsed by `sh`, so a home directory containing an
  apostrophe truncated the command — and the caller reported success. It now
  uses AppleScript's `quoted form of`.
- **The menu bar app silently reset the lid-close plan every 30 seconds.**
  Reconciling the lid daemon shells out to `nosleep off`, and that command
  deliberately writes the current power plan's lid setting back to "sleep" —
  correct when the user typed it, wrong when the app merely wanted a daemon
  stopped. The periodic reconcile does exactly that, so choosing "keep awake
  when closed" lasted until the next sweep, and nothing in the log mentioned it.
  The app's own cleanup paths now pass `--no-touch-plan`; the plan is only
  rewritten when the user asks for it, or when the battery guard releases
  everything on purpose.
- **`lidkeep toggle` did nothing at all against a CLI-resident service.** The
  command file was written but never read: the CLI service only listened for
  signals, and `toggle` expressed "flip the state" as SIGUSR1, which means
  "blank". With the screen already black, `blackout()` returned on its
  `guard !blacked` and `restore()` was never reached — yet the command printed
  success and exited 0. The same command worked when the menu bar app was the
  resident process, so the behaviour depended on which of the two was running.
  The CLI service now reads the command file exactly like the app does
  (`off` / `on` / `toggle`), `toggle` no longer signals at all, and an
  unacknowledged toggle exits non-zero instead of claiming success.
- Orphaned `config.json.tmp.<pid>` files are cleaned up at startup. Thirty-one
  had accumulated on one machine, the oldest from 2026-09-21.
- **"disabled sleep again" was printed whether or not the switch moved.** Both
  the stale-daemon cleanup and the daemon's own shutdown path called
  `helperExec("off")`, discarded the result, and logged success. A privileged
  helper that is installed but no longer authorized returns nil there, so the
  log said the global sleep switch had been cleared while `SleepDisabled` was
  still 1 — the machine would not sleep, and every surface in the app said it
  would. Both paths now re-read the real state with an unprivileged `pmset -g`
  and say plainly when the reset did not take.
- **A full disk could strand the screen black.** The state file that records
  "currently blanked, and this is the brightness to come back to" was written
  with `try?`. If that write failed, the process went on to set brightness to 0
  with no record on disk, so nothing knew what to restore — including the
  next-launch recovery path. All three blanking entry points now refuse to
  blank, and say why, when the state file cannot be written.
- The quit path released one sleep assertion and not the other. `shutdown()`
  stopped `caffeinate -is` but left `caffeinate -d` to exit on its own. Both
  carry `-w <pid>`, so nothing leaked — this is about the asymmetry, which is
  the kind that gets copied the next time a third assertion is added, silently.
- **The quit-time recovery note was written with `try?` while the notification
  claimed it had been.** When the brightness could not be restored on quit,
  `shutdown()` wrote the target brightness to the state file for the next
  launch to pick up — and told the user "it will recover on next launch"
  whether or not that write succeeded. On a full disk nothing was recorded, the
  next launch had nothing to recover from, and the only thing the user had was a
  notification promising otherwise. Both the write and the message are now
  checked; when the note cannot be written, the user is told to restore the
  brightness by hand, with the value.
- **An unknown option was ignored, and the command still exited 0.**
  `lidkeep config --battary 50` — one missing `e` — matched no branch, was
  skipped whole, and the command then ran to completion reporting success. The
  user saw a successful command and a setting that had not changed, which is
  worse than an error: they act on it. `config`, `plan`, `daemon`,
  `nosleep-daemon` and `nosleep on` now reject unknown `-`-prefixed arguments
  and list the options they do accept. Bare words are left alone — those are
  subcommands, dispatched by the outer switch.
- **A missing option value was reported as an unknown option.** `lidkeep config
  --battery` failed the `i + 1 < count` guard, fell through to the unknown-option
  branch, and pointed at the wrong problem. Values-taking options are now
  pre-scanned per subcommand, and the message names the option that lost its
  value. The pre-scan looks for a following `--` rather than a following `-`, so
  `lidkeep config --timeout -1` still reaches value validation (and is still
  rejected) instead of being called incomplete.
- **`off` and `on` exited 0 even when nothing happened.** Both already said so
  in words — "指令已发送，3s 内未确认" — and then exited 0, so a script reading
  `lidkeep off && echo done` reported success with the screen still lit. Worse,
  `on` against a one-shot daemon sent SIGTERM, never checked whether the process
  actually died, and printed "已恢复显示" unconditionally. Both now wait for the
  state to change, say what really happened, and exit non-zero when it did not —
  the same rule P1-2 established for `toggle`.
- **One thermal-guard assertion had never run.** In the smoke script the shell
  function `newlog` was defined one line *after* its first use. bash resolves
  function bodies at call time, so that is not a syntax error — the call printed
  `newlog: command not found` on stderr, the script does not use `set -e`, and
  the flag it fed stayed `0`. Every run therefore skipped the check that the
  `-is` sleep assertion is released alongside the rest, which is the exact
  regression `releaseForThermal` once shipped. The report said green. The
  definition now precedes the call, and `regress.sh` asserts both the ordering
  and that the script parses (`bash -n`) — a half-run script otherwise loses
  the second half of its results without saying so.
- **Two "command sent but not confirmed" messages mixed bracket styles.** The
  Japanese translations wrapped a half-width colon inside a full-width
  opening bracket, and the Korean ones ran the bracket straight into the verb
  with no space. Both are only seen when a command fails, which is exactly the
  copy an author never sees while writing. The new `已发送恢复指令…` string went
  into all six tables, and the two existing siblings were corrected — verified
  by rendering all seven languages, since a per-fragment check cannot see a
  concatenation problem.
- **Two battery-guard cases had never run on a locked-down machine.** The smoke
  suite distinguishes the three `caffeinate` assertions (`-d` / `-is` / `-dis`)
  by reading process command lines through `ps`, and `ps` is setuid — a
  restricted environment refuses to execute it. Both cases therefore skipped
  themselves with "ps unavailable here", and they cover exactly the failure that
  matters: the battery floor failing to release a held assertion, so the Mac
  discharges itself to a shutdown with the UI still saying everything is on.
  `dev-tools/caff-args` now reads the same data through `KERN_PROCARGS2` and
  `proc_listpids`, reusing `Ownership.swift` — the approach that guard already
  uses for daemon ownership, for the same reason. It matches each parameter
  exactly, so `-d` never matches `-dis`. `make test` now depends on
  `make dev-tools`; otherwise a clean checkout skips them again on the first
  run, and the report does not look any different.
- **One battery-guard case failed for reasons outside the guard.** It also
  depends on `thermalBlocksStart()`, whose simulation hook falls back to the
  real `ProcessInfo.thermalState` whenever the hook file is absent. A machine
  that had just run the whole suite twice was genuinely at `serious`, so the
  thermal guard released both assertions inside the observation window: the
  test reported the assertion still held while the log plainly said
  `过热保护触发`. Both cases now pin the hook to `nominal` before they start.
  The judgement was never wrong; the environment was reaching in.
- **The keep-awake case could never arm its assertion.** It enabled
  `keepAwake` on the AC plan only (`plan --ac --keep-awake on`), but the app
  applies the plan for the power source it is actually on. The preceding case
  leaves the simulated battery on battery, so that edit did nothing to the
  running app and the assertion never appeared — reported as "assertion not
  armed", which points at brightness interfaces and the privileged helper,
  neither of which is involved. Both plans are now enabled, the matching
  teardown disables both, and the wait accounts for the patrol interval.
  The `caffeinate -is` battery-floor release now actually runs on this machine
  for the first time.
- **`install-remote.sh --help` printed a stray `set -u` line.** The usage text
  was sliced with hard-coded line numbers, so it broke the moment the header
  comment got shorter. It now stops at the end of the comment block.
- **The installer's fallback version was pinned at 2.2.2.** When the version
  lookup failed (rate limit, offline, CN network) it silently installed an old
  release. Bumped, and the release workflow now fails if the pinned value and
  the tag ever drift apart.
- **The test suite rewrote the user's own configuration file.** `regress.sh` wrote
  to the real `config.json` — battery floor, both power plans, `lidTimeout`,
  `lidOnCommand`, `lidOffCommand`, `timeout` — and restored it from a copy on exit.
  That restore cannot work while the menu-bar app is running: the app patrols the
  file every 15 seconds, absorbs the change into memory, and the script's `cp` only
  changes the file on disk, never the app's copy. The app then writes its in-memory
  value back on its next save, making the intermediate value permanent — and the
  *next* run of the script takes its backup from the already-polluted file, so the
  damage accumulates run over run. Found on a real machine: a user's lid-close
  command — a 301-character `launchctl` loop that shuts down four local model
  servers — had been replaced by `echo on`, with `lidTimeout` reset to 0 and
  `timeout` to a year. Both scripts now copy the configuration into a temporary
  directory and point the whole process at it with `LIDKEEP_DATA_DIR`, so the
  user's file is only ever read. `smoke.sh` isolates its configuration round-trip
  case the same way and switches back afterwards, because the later cases need the
  real hook files to observe the running app.

### Changed

- **"Not in effect" now says why, on the row it belongs to.** The menu used to
  stack two markers onto the parent plan row ("awake with the lid closed is not
  active", "stay-awake after display sleep is not active"), leaving the user to
  map each one back to the checkbox it referred to — and never saying what was
  wrong. Each marker now sits on the affected row and carries the reason:
  `When the lid closes: Keep awake (not active: install the privileged helper
  first)`. The parent row keeps a single `⚠` so the problem is visible before
  the submenu is opened. The settings panel lists the same items under
  `— not active:`, each with its reason, and only when something is actually
  wrong.
- **Two notifications removed.** Switching power source popped a notification
  restating the new plan, and startup popped another when it stopped a leftover
  daemon that the user's own plan called for. Both repeated something the menu
  already shows, and together they accounted for most of "why does this notify
  me every time I open it". The log records both; the Notification Center does
  not.
- **Settings copy cut to one line per section.** The lid, hotkey, timeout,
  battery and update sections carried three-sentence explanations of
  implementation detail. Each is now a single sentence naming the dependency or
  the default; what was cut was either already shown by the adjacent control or
  belonged in the code comment. 30 stale strings were removed from all six
  language tables, 22 new ones added.

- **Uninstall instructions.** The README now has an `## Uninstall` section for
  the common case: installed from the one-liner, no clone on disk. The installer
  used to tell you to "use the menu item", but that item only removes the
  privileged helper, and the README section it pointed at did not exist.
- Localization: `check-l10n.py` **fails** on a translation that is byte-identical
  to its Chinese key, instead of only warning — "untranslated=10" used to pass
  CI. The two Japanese/Korean entries that really were untranslated are fixed;
  entries that are legitimately identical live in an explicit whitelist.
  `make l10n-audit` now exposes the concatenation audit, which until now had no
  entry point outside the docs.
- Docs: corrected the `modFlags` value for `⌃⌥⌘` (917504 was ⇧⌃⌥), removed a
  CONTRIBUTING reference to a README section that does not exist, refreshed the
  localization notes, restored the two known limitations missing from the Chinese
  DETAILS, and noted which companion docs are Chinese-only.

### Added

- `make copy-preview` — renders the composed strings (name + marker + reason,
  joined clauses) in all seven languages so the result can be read rather than
  inferred. `check-l10n.py` proves every fragment has a translation; it cannot
  prove the fragments read correctly once concatenated, which is how the Korean
  word-boundary bug above stayed invisible.
- `dev-tools/preview-copy/main.swift` — the renderer behind that target. It is
  compiled against the real `Sources/Shared/L10n*.swift`, so it cannot drift
  from the app's strings.
- `dev-tools/regress.sh` — 58 checks covering the fixes above. Read-only with
  respect to the screen: it never runs `off`/`on`, and it restores `config.json`
  on exit. It is wired into `make test` (and `make regress`), because a
  regression suite with no entry point is a suite nobody runs.
- `dev-tools/sync-helper-to-embed.py` — copies `packaging/helper/com.lidkeep.pmset`
  into the copy embedded in `CLI/main.swift`. The two must stay byte-identical
  (smoke.sh diffs them), and the embedded one is the source of truth that
  `nosleep write-assets` writes from.
- `dev-tools/sync-timeout-l10n.py`, `sync-display-l10n.py`, `sync-p0-l10n.py`,
  `sync-toggle-l10n.py`, `sync-notify-l10n.py` — insert new strings into all six
  language tables, and delete keys that lost their call site. Editing them by
  hand is error-prone: the keys contain colons, so a regex-based edit reliably
  eats the neighbouring entry.

## [2.2.5] - 2026-10-02
- **Seven UI languages.** Chinese, English, Japanese, Korean, German, French and
  Spanish, 539 strings each at 100% coverage. Follows the system language; a
  language outside the set falls back to English. Override with `LIDKEEP_LANG`
  or `"lang"` in `config.json` (`auto` / `zh` / `en` / `ja` / `ko` / `de` /
  `fr` / `es`). The long-form help text is still Chinese/English only.
- **Thermal protection.** At `critical` thermal state the anti-sleep assertion is
  released so the machine can throttle down and cool; `serious` only notifies.
  Nothing is written to the config — heat is transient and must not leave a
  persistent mark on the user's power plan.
- **Notarization tooling.** `packaging/notarize.sh` rewritten with a `--dry-run`
  mode that exercises signing → dmg/pkg/zip → self-check using ad-hoc +
  hardened runtime, so failures surface before buying a Developer ID certificate.
- **Fix:** `/bin/bash` on macOS is 3.2 and folds a following multibyte character
  into the variable name (`$VER）` is read as `VER）`), which aborts under
  `set -u`. Script variables are now written `${VAR}`; a smoke check guards it.
- **Fix:** thermal protection now actually releases everything, and actually
  leaves the config alone. Both defects were found by *running* it — the feature
  had shipped untested, and every static check was green while it was broken:
  - Stopping the lid daemon went through `lidkeep nosleep off`, which cleared
    the persistent lid-awake flag **unconditionally**. The bar app's
    `persist: false` only stops the parent from writing; it cannot stop its own
    child. One hot compile therefore permanently dropped "keep awake when the
    lid closes" — exactly what the feature promises never to do. The command now
    accepts `--no-persist` and the thermal path passes it.
  - The "stay awake after the display sleeps" assertion (`caffeinate -is`) was
    never released at all: `syncKeepAwake()` early-returns when the assertion is
    already held, so the guard logged the release, notified the user, and left
    the machine blocked from sleeping. It is now stopped explicitly.
  - The smoke test now holds *both* assertions so that releasing only one fails
    the check, and it asserts the config is byte-identical across the whole
    cycle.

## [2.2.3] - 2026-09-21
- **Battery guard now covers "Keep the display on".** This was the only
  power-draining path the floor check missed — a laptop on battery with the
  screen forced on would drain to a hard shutdown. The floor now refuses to
  start it and releases it on hit (restore-only mode also releases it, not just
  restore-the-screen).
- **CLI respects `hotkeyEnabled`.** `lidkeep config --hotkey off` now actually
  unregisters the global hotkey in the CLI service/daemon (previously ignored).
- **Fixed a `runCapture` pipe deadlock.** `stderr` is now discarded instead of
  left on an unread pipe that could hang the caller.
- **Stopping a stale lid daemon now notifies.** When the current power plan
  doesn't require lid-closed running, the app stops a leftover daemon and tells
  the user (instead of silently undoing a manual command).
- **UX:** slider commits only on release (not every drag tick); power-source
  query is cached 1 s to avoid spawning `pmset` per UI refresh; `doctor`
  reports the actual power plans, not just the derived booleans.
- **Build:** fixed a `codesign --deep` self-lock from leftover `*.cstemp*`
  files (the app was silently stuck at linker-signed).
- Internals: removed dead code, tightened comments, added a smoke test for the
  always-on-display battery release.

## [2.2.2] - 2026-09-16
- Per-power-source plans (plugged-in vs battery), compact status line, one
  shared core compiled by both targets.
- Added donation QR codes (WeChat / Alipay).

## [2.2.1] - 2026-09-12
- Rebuilt settings panel with recordable hotkey and custom battery floor /
  battery action.
- One-line installer for machines without Xcode.

## [2.2.0] - 2026-09-11
- Automatic update checks; dropped the v1.x rename compatibility layer.

## [2.1.0] - 2026-09-11
- "Check for Updates", About panel, and GitHub link in the menu.

## [2.0.0] - 2026-09-11
- **Renamed to LidKeep** and redesigned the app icon. Breaking: CLI/app/bundle
  identifiers changed; v1.x state is not migrated.

## [1.6.5] - 2026-09-11
- Exclusive power modes, visible power assertions, atomic config writes.

## [1.6.4] - 2026-09-11
- Lid blackout gets its own switch; icon redesigned.

## [1.6.3] - 2026-09-11
- Made lid blackout actually survive closing the lid.

## [1.6.2] - 2026-09-11
- Original app icon that reads clearly at every size.

## [1.6.1] - 2026-09-10
- Fall back to English when the system language is neither Chinese nor English.

## [1.6.0] - 2026-09-10
- English/Chinese UI that follows the system language.

## [1.5.2] - 2026-09-10
- Recognize remote-control apps holding `disablesleep`; auto blackout of the
  built-in display on lid close during anti-sleep.

## [1.5.1] - 2026-09-10
- Rewrote menu wording around the three core functions.

## [1.5.0] - 2026-09-10
- One-click lid-closed anti-sleep long-running mode in the menu bar app.

## [1.4.0] - 2026-09-10
- Multi-display blackout, `disablesleep` owner accounting, `doctor`/`version`/
  `toggle`, smoke tests.

## [1.3.2] - 2026-09-09
- Drag-and-drop `.dmg` alongside the `.pkg` installer.

## [1.3.1] - 2026-09-09
- One-click `nosleep setup`; fixed helper detection for non-root users.

## [1.3.0] - 2026-09-09
- Anti-sleep (`nosleep`): keep the machine awake during blackout, incl. lid
  closed / on battery.

## [1.2.0] - 2026-09-09
- Battery guard, visible failures, release checksums, `.pkg` installer.

## [1.1.1] - 2026-09-08
- Fixed stuck-black screen, `caffeinate` orphans, pid reuse; auto-detect
  Homebrew prefix (Apple Silicon vs Intel).

## [1.1.0] - 2026-09-08
- Initial release: blank the display while keeping the Mac awake.

[Unreleased]: ../../compare/v2.2.9...HEAD
[2.2.9]: ../../compare/v2.2.8...v2.2.9
[2.2.8]: ../../compare/v2.2.7...v2.2.8
[2.2.7]: ../../compare/v2.2.6...v2.2.7
[2.2.6]: ../../compare/v2.2.5...v2.2.6
[2.2.5]: ../../compare/v2.2.3...v2.2.5
[2.2.3]: ../../compare/v2.2.2...v2.2.3
[2.2.2]: ../../compare/v2.2.1...v2.2.2
[2.2.1]: ../../compare/v2.2.0...v2.2.1
[2.2.0]: ../../compare/v2.1.0...v2.2.0
[2.1.0]: ../../compare/v2.0.0...v2.1.0
[2.0.0]: ../../compare/v1.6.5...v2.0.0
[1.6.5]: ../../compare/v1.6.4...v1.6.5
[1.6.4]: ../../compare/v1.6.3...v1.6.4
[1.6.3]: ../../compare/v1.6.2...v1.6.3
[1.6.2]: ../../compare/v1.6.1...v1.6.2
[1.6.1]: ../../compare/v1.6.0...v1.6.1
[1.6.0]: ../../compare/v1.5.2...v1.6.0
[1.5.2]: ../../compare/v1.5.1...v1.5.2
[1.5.1]: ../../compare/v1.5.0...v1.5.1
[1.5.0]: ../../compare/v1.4.0...v1.5.0
[1.4.0]: ../../compare/v1.3.2...v1.4.0
[1.3.2]: ../../compare/v1.3.1...v1.3.2
[1.3.1]: ../../compare/v1.3.0...v1.3.1
[1.3.0]: ../../compare/v1.2.0...v1.3.0
[1.2.0]: ../../compare/v1.1.1...v1.2.0
[1.1.1]: ../../compare/v1.1.0...v1.1.1
[1.1.0]: ../../releases/tag/v1.1.0
