# Thermik — developer guide

This is the technical documentation that used to be the project README. For what Thermik does and how it looks,
see the [README](../README.md) ([по-русски](../README.ru.md)). Links, Shortcuts and hotkeys are in
[automation.md](automation.md).

Thermik is still in development. Its version is `MARKETING_VERSION` in `Config/Shared.xcconfig`; how it changes and
how releases are built is in [Releases and CI](#releases-and-ci).

## Requirements

- macOS 14 Sonoma or later (Liquid Glass on macOS 26 and later). Apple Silicon is the primary target;
  Intel is best effort.
- Xcode 27.1 or later (Swift 6).
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.46.0 or later: `brew install xcodegen`.

## Build

```sh
brew install xcodegen          # once
scripts/lib/build.sh Debug     # l10n merge → xcodegen generate → xcodebuild → codesign check
```

The app is built at `build/DerivedData/Build/Products/Debug/Thermik.app`. `scripts/lib/build.sh Release` builds
the Release configuration (`…/Products/Release/Thermik.app`). Release binaries are optimized for size (`-Osize`, also
for the package's libraries) and stripped; their symbols are in the `.dSYM` bundles next to the app, for crash reports
(releases do not ship them).

`Thermik.xcodeproj` is generated from `project.yml` and is not committed. Never edit it by hand, and do not let
Xcode "upgrade" it. Change `project.yml` and run `xcodegen generate` (or `scripts/lib/build.sh`) instead. Other
generated, git-ignored outputs: `App/Info.plist`, `Helper/Info.plist`, `build/`, `Packages/ThermikCore/.build/`.

## Run

```sh
open build/DerivedData/Build/Products/Debug/Thermik.app --args -ThermikDemo YES   # demo mode
open build/DerivedData/Build/Products/Debug/Thermik.app                           # real sensors (read-only)
```

- **Demo mode** (`-ThermikDemo YES`) uses synthetic M4-Max-like sensors, two synthetic fans, synthetic system
  data and a mock helper. It works on any Mac and never touches the hardware. It is not limited to Debug
  builds, and it survives the in-app relaunch (language change, reset). The generated Xcode scheme already
  carries the argument `-ThermikDemo NO`: change it to `YES` in the scheme editor (Run › Arguments). The next
  `xcodegen generate` (or `scripts/lib/build.sh`) puts it back to `NO`.
- **Real mode** reads the SMC and HID sensors. Reading is unprivileged and read-only. Only the installed root
  helper ever writes to the SMC (fan targets and modes).

Thermik is a menu bar agent: it has no Dock icon until one of its windows is open. It runs as a single
instance: launching another copy (Debug or Release, demo or not) shows the main window of the copy that is
already running and exits. Note that `thermik://` links go to whichever copy Launch Services picks, so with
several builds on disk use `open -a <path/to/Thermik.app> 'thermik://…'`.

## Signing and the privileged helper

Fan control needs a small root helper (`thermik-helper`, embedded in the app). Thermik picks the install mode at
runtime from the app's own code signature:

| Build | How to get it | Helper install mode |
|---|---|---|
| **Ad-hoc** ("Sign to Run Locally", the default) | nothing to do: a fresh clone builds this way, no Apple account needed | **Legacy installer**: one administrator password prompt copies the helper to `/Library/PrivilegedHelperTools/app.thermik.helper` and pins the app's code hash in a root-owned trust file. Every ad-hoc rebuild changes that hash, so the app asks you to re-authorize the helper ("Update Helper…"). |
| **Team ID** (Apple Development / Developer ID) | `cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig`, then put your Team ID in it (the file is git-ignored) | **SMAppService**: the app registers the bundled launch daemon; you approve it once in System Settings › General › Login Items & Extensions. |

Both binaries are always built with the hardened runtime (`OTHER_CODE_SIGN_FLAGS` forces `--options=runtime`,
because Xcode 27 drops it for ad-hoc signing). The app is **not** sandboxed: it needs AppleSMC access, and
`Resources/Thermik.entitlements` is an empty dictionary.

By default neither Debug nor Release builds carry the `get-task-allow` entitlement, and the helper refuses any
client that can be debugged. The helper runs as root, so a client that any same-user process could attach a
debugger to must not be able to drive the fans. `scripts/lib/build.sh` ends with a read-only peer self-check: the
built helper prints the exact client requirement it would enforce
(`thermik-helper --peer-requirement <Thermik.app>`), and `codesign --verify -R` checks every slice of the built
app against it. If that check fails, the build fails, because the helper would reject that app at runtime.

Monitoring works without the helper; only fan control needs it. The helper hands the fans back to macOS whenever
Thermik quits, crashes, hangs or loses its connection, and before the Mac sleeps.

The bundle identifiers `app.thermik.Thermik` and `app.thermik.helper` are placeholders for now.

### Helper versioning

`HELPER_BUILD_VERSION` in `Config/Shared.xcconfig` (currently 6) is the helper's bundle version. **Bump it
whenever helper code changes**: when the bundled build differs from the installed one, the app reports that the
helper needs an update and offers "Update Helper…", which reinstalls it (legacy) or re-registers it
(SMAppService). An update blocks new fan commands, switches to Auto and confirms release before installation. It then
validates the reconnected helper's build, protocol and lack of residual ownership before enabling control. A failure
leaves fan control unavailable and monitoring running, with a retry message; Thermik does not perform a privileged
rollback or restore the previous manual mode.

### Helper scripts and flags

| Command | What it does |
|---|---|
| `sudo scripts/lib/uninstall-helper.sh` | removes a legacy-installed helper; an SMAppService (Team ID) helper is only stopped, so also turn it off in System Settings › General › Login Items & Extensions or use "Uninstall…" in Thermik |
| `sudo scripts/lib/install-helper.sh [Thermik.app]` | fallback legacy install, for when the in-app "Install Helper…" does not work |
| `scripts/lib/install-helper.sh --check [Thermik.app]` | no root: verifies the bundle and prints the install plan and the client requirement |
| `scripts/lib/dev-run-helper.sh [Thermik.app]` | runs the built helper in the foreground with `--mock` (no root, the SMC is never touched) |
| `thermik-helper --mock` | foreground run against `MockFanController` |
| `thermik-helper --peer-requirement <Thermik.app>` | prints the client requirement (used by the build self-check) |

Helper logs: `log stream --predicate 'subsystem == "app.thermik.helper"' --info`.

### Debugging Thermik itself (developer opt-in)

lldb and Xcode can attach only to a `get-task-allow` build, so this needs an explicit opt-in:
`scripts/lib/build.sh Debug --debuggable`, or `THERMIK_DEBUGGABLE = YES` in `Config/Signing.local.xcconfig` for Run
from Xcode. The opt-in works only in Debug. It signs both binaries with `get-task-allow` and builds a helper that
accepts debuggable clients; the helper logs a warning at startup. Install such a helper only for a debugging
session, then reinstall the helper from a normal build.

## Project layout

| Path | Contents |
|---|---|
| `App/` | the app: SwiftUI + AppKit, stores, menu bar, panel, main window pages, settings, runtime (sampling, links, intents, hotkeys) |
| `App/DesignSystem/` | tokens, components, charts, effects (bitmaps drawn on the CPU) |
| `Helper/main.swift` | the root helper's entry point |
| `Packages/ThermikCore/` | local Swift package: all hardware access and engines, plus the `thermik-probe` CLI |
| `Config/` | xcconfigs (versions, signing, hardened runtime) |
| `Resources/` | entitlements, the helper's launchd plist |
| `scripts/` | `make-release.sh` and `build-release.sh` ([Releases and CI](#releases-and-ci)) |
| `scripts/lib/` | build, self-checks, helper install/uninstall, l10n merge, icon renderer, `version.sh` (shared by the release scripts) |
| `scripts/tests/` | tests of the release scripts and the workflows |
| `.github/` | the CI and release workflows and their scripts |

Package products and who links them. Every product is linked **statically**, and `ENABLE_DEBUG_DYLIB = NO`,
because an ad-hoc hardened-runtime binary cannot load another ad-hoc image.

| Product | Linked by | Role |
|---|---|---|
| `ThermikCore` | app | sensors, system data, fan engine, alerts, diagnostics, CSV logging, demo samplers |
| `ThermikUpdates` | app | GitHub release checks, version comparison and HTTP caching |
| `ThermikSMC` | app + helper | read-only SMC access, fan hardware discovery |
| `ThermikHelperShared` | app + helper | XPC protocol, connection, code identity, legacy installer |
| `ThermikSMCWriter` | **helper only** | SMC writes, fan write sequencer, thermal safety monitor |
| `ThermikHelperCore` | **helper only** | XPC server, control lease, peer validation, recovery |

The app never links `ThermikSMCWriter`: only the helper can write to the SMC.

## Fan control invariants

Keep these in mind when touching fan code:

- **Auto is macOS's alone.** In Auto the fan engine does not run: no curve, no thermal guard and no safety latch
  ever takes a fan from macOS. Every launch starts in Auto unless the user turns on "Restore the last fan mode
  when Thermik starts" (Settings › Fans).
- **Safety.** In Curve, Fixed and Max the app forces every controlled fan to 100 % in one tick when the smoothed
  mean of the four hottest safety sensors reaches 100 °C (or the hottest raw die reading 105 °C), and holds it
  for at least 10 s and until that mean is 6 °C lower. In Fixed, speeds also ramp toward 100 % from 90 °C. The
  helper has an independent backstop at 103 / 108 °C (release below 95 °C) that works even if the app hangs.
  These limits are not user-adjustable.
- **Fan stop.** A curve can stop the fans below its first point (Apple Silicon only; it acts as Minimum on Intel).
  The helper applies 0 rpm only while the die reads below 90 °C, its 1 Hz watchdog restarts the fans at minimum
  at 95 °C or with no reading, and stops them again below 85 °C.
  On M4 Max (macOS 27) the SMC refuses `F%dMd=0` with `0x82` while a fan stands still, so the sequencer hands
  stopped fans back by writing their minimum as the target first (all of them at once) and retrying the mode
  write every 0.5 s for up to 12 s while they spin up (`FanWriteSequencer.releaseMode`); there the SMC accepted
  it 6.1 s and 7.3 s after the new target. Before helper build 6 every restore path left both fans manual at
  0 rpm (found 2026-10-27).
- **The recovery marker means "ours".** While it is on disk every revert is forced, so a helper that restarted
  after a failed restore still hands back the fans it does not own and keeps the marker until that works. The
  app asks the helper (`isControlling`) before it calls such forcing another app.
- **Curves are always linked**: one curve drives every fan, mapped to each fan's own min–max range. Per-fan
  values exist only in Fixed mode. On M3/M4 (`Ftst` hardware) control is all-or-nothing.
- **Never fight another app.** When another app holds the fans, Thermik switches to Auto, disables its mode
  switcher and names the other app.
- The control lease ties the helper to a live app: if the app stops renewing it, the helper returns the fans to
  macOS by itself.

## Sensor catalog

Verified sensor names ship only for Apple M4 Max (`t6041`); an unverified Intel list is bundled too
(`Packages/ThermikCore/Sources/ThermikCore/Resources/SensorDB/`). Every other chip falls back to heuristics, and
the app shows an "Approximate sensor names" note. To add a chip:

- `thermik-probe sensors discover [seconds]` drafts a database from the live SMC/HID keys;
- `thermik-probe sensors resolve <db> KEY,… [--hid P,…]` dry-runs a bundled database against a key list:
  `<db>` is a file name in `SensorDB/` without `.json` (for example `intel`), or `heuristic:<platform>` for the
  heuristics alone, so add a drafted database to `SensorDB/` and rebuild the probe before resolving it.

## Sampling and power use

Thermik reads the sensors every 2 seconds by default (Settings › General › Update interval, 1–60 s) and only the
ones it needs: the headline and safety sensors, pinned sensors, alert subjects, the menu bar sensors, the fan
curve's input, the CSV log's sensor columns and the inspected sensor.

It switches to a 1-second cadence while the menu bar panel is open, while the Overview, Sensors, Fans, Battery
or System page is on screen, while the sensor inspector is open, or while Thermik drives the fans. **Every**
listed sensor is read while the panel, the Overview page or the Sensors page is visible, while the CSV log
records all sensors, and while the menu bar, an enabled alert or the fan curve uses "Hottest sensor" or "All
sensors average"; otherwise the reduced set is read. Sampling pauses while the Mac sleeps.

Live history keeps every reading for 15 minutes, then 10-second minimum/average/maximum buckets for 24 hours
(6 hours for individual sensors that are not pinned). Temperature history is also persisted by default under
`~/Library/Application Support/Thermik/TemperatureHistory`: one-minute minimum/average/maximum/count buckets
for temperature sensors and aggregates only, batched once per minute with bounded sleep/quit flushes. The store
is capped at exactly 100,000,000 bytes and 30 days, and background range queries feed 7-day/30-day envelope graphs,
range statistics and asynchronous CSV/JSON export without hydrating the full store on the main actor. Demo mode
uses a bundle-identifier-scoped `TemperatureHistory` directory below the temporary directory instead.

Turning **Save temperature history on disk** off drops pending writes but retains readable saved data. **Delete
Saved Temperature History…** requires confirmation and reports measured freed bytes. Reset Settings restores the
switch default without deleting history files. CSV logging and diagnostic black-box recording remain off by default;
non-temperature metrics and fan charts remain live-only outside explicitly authorized thermal sessions.

Thermal sessions never start or create `ThermalSessions` storage under fresh defaults. **Start Thermal Session** is
explicit consent; **Automatically capture thermal incidents** is a separate default-off setting. Automatic capture
requires a newly raised alert or heavy pressure, never overlaps sessions, ends five minutes after the trigger clears,
and has a 30-minute cooldown. Every capture has a two-hour limit. Only the already-requested temperature set is used;
active capture may add CPU/GPU/SoC readers and up to five top processes every ten seconds without forcing 1 Hz.

Session samples are appended in ten-second batches. Sleep uses an acknowledged one-second-bounded drain without ending
capture or changing post-roll/two-hour deadlines; a timeout invalidates queued writes and requires explicit retry. Quit
uses the existing bounded fan-first close. Two minutes of existing in-memory temperature pre-roll may be included;
process pre-roll is unavailable. Process names remain local and their
timelines show correlation, not causation. The production store is
`~/Library/Application Support/Thermik/ThermalSessions`; demo storage is scoped by the isolated bundle identifier below
the temporary directory. Retention is 30 days and at most 20,000,000 bytes, deleting oldest completed sessions first
and preserving active data. Relaunch marks an unfinished on-disk session interrupted and never resumes it or invents
samples. Known segment/record loss is reported to the in-memory event log and unified logging, persisted as a damage
marker, shown as incomplete, and excluded from comparison without enabling diagnostic-event history. Write failures
suspend session-only work until explicit retry. Resetting settings does not delete sessions.

CSV export contains numeric time series; JSON contains metadata, immutable fan configuration, samples, events and
process snapshots. Both are generated only after an explicit export action and destination choice. Comparison accepts
only positive-duration completed sessions with the same machine/chip. Averages use recorded, time-weighted coverage;
pre-roll is excluded, and time above threshold uses strict `>`. Temperature uses only `AggregateKind.socHottest` from
both sessions or is unavailable. Fan RPM, pressure durations, power and usage retain unavailable channels as missing,
never zero. Overlays align each session to its own start. Comparisons are indicative because workload and ambient
conditions differ; they neither change curves automatically nor produce tuning or causal recommendations.

**Settings › Profiles** stores named, current-Mac-only JSON configuration records in `SettingsStore`. Each profile contains
fan mode/configuration (including AC/battery curves), menu-bar configuration, and alert enablement/rules. Create from
current, rename, update, delete and apply use the real `ProfileStore`; apply/delete confirmations make Cancel the default.
Profiles cannot contain or change CSV, temperature-history, diagnostic-event-history or automatic-session switches.
There is no automatic switching, profile hotkey or profile-application URL command; `thermik://settings/profiles` only
opens the tab. **Apply Thermik Profile** in Shortcuts calls the same store/application path as the UI.

Every referenced sensor ID in curves, menu-bar values and alert rules is validated before mutation. Missing sensors,
fanless/unavailable control and foreign controllers reject the whole apply without substitution or partial changes.
Synchronous apply failures restore the prior fan/menu-bar/alert configuration. A later asynchronous hardware/helper
failure follows the normal Auto/recovery path and is not a profile rollback. Existing safety, helper and Max-revert rules
remain authoritative.

**Record diagnostic event history** is also off by default. Opting in records only newly observed structured event
codes, capped at 5,000,000 bytes and 72 hours; error text, paths, process names, serials, host names and user names
are excluded. Existing Copy/Save report actions never include this trail. **Copy Report with Event History** is a
separate explicit consent action, and deletion requires confirmation. After an append or flush failure, diagnostic
persistence reports one generic nonfatal error and suspends writes, retaining only the newest 2,000 pending events.
**Retry Diagnostic History Writes** or relaunching explicitly resumes persistence.

Diagnostics > **Thermik itself** keeps only 120-tick rolling sample/consumer p50/p95/max windows, current process
CPU (one-core convention) and physical footprint, sensor count/cadence, and in-memory temperature-history batch,
actual-byte and error counters. Per-tick CSV and session reader counts include only additional requests, excluding
System-page, CSV/session overlap and other readers already required without that consumer. Self CPU/memory reads occur
at most once per ten seconds. No performance log is created, no additional hardware reader runs for measurement itself,
and history I/O remains off the main actor. For local checks,
`thermik-probe system self` prints the same process metrics (the first CPU read is a baseline), and `system bench`
prints a final self-metrics snapshot; neither writes a performance log.

The local resource-budget checklist covers idle background operation, an open 1 Hz panel, 300+ sensors, active fan
control and CSV-all-sensors. Compare CPU/memory with the same machine's baseline. Consumer p95 below 10 ms is an
informational development-Mac target, not a hardware-independent alert or pass/fail threshold.

```sh
log stream --predicate 'subsystem == "app.thermik.Thermik" && category == "sampling"' --level debug
log stream --predicate 'subsystem BEGINSWITH "app.thermik"' --info      # everything, app and helper
```

## Verification

Verification includes building and running the app (demo mode works on any Mac), the update checker
[unit tests](#app-updates) and the `thermik-probe` self-checks, which act as the hardware regression suite.
`scripts/lib/selftest.sh` builds the probe and runs all of them (locally; CI runs no tests):

| Command | Checks | Exit code |
|---|---|---|
| `thermik-probe fans sim` | fan write path and safety rules against an in-memory fake SMC | prints the result, always 0 |
| `thermik-probe helper selftest` | helper safety invariants with a mock fan backend (no root, nothing installed) | 1 on failure |
| `thermik-probe alerts replay` | synthetic 1 Hz series through the default alert rules | 1 on failure |
| `thermik-probe diagnostics selftest` | synthetic frames through every diagnostics rule | 1 on failure |
| `thermik-probe log write <dir>` | writes a sample CSV log into `<dir>` (never into ~/Documents) | 1 on failure, 2 if `<dir>` is in ~/Documents |

The app coordinator race and the existing app layout tests run locally with:

```sh
xcodebuild test -project Thermik.xcodeproj -scheme Thermik -destination 'platform=macOS' -only-testing:ThermikTests
xcodebuild test -project Thermik.xcodeproj -scheme Thermik -destination 'platform=macOS' -only-testing:ThermikProfileTests
```

The profile target uses unique temporary defaults, real settings/profile/application stores and the mock helper. It covers
CRUD/relaunch persistence, Settings presentation/routing, UI-store and Shortcuts application, cancellation, logging-switch
exclusion, missing sensors and unavailable fan control without launching an installed app or accessing hardware.

The isolated session lifecycle uses only unique temporary storage/defaults and mock samplers; it performs manual
record/stop, reopen, CSV/JSON export, comparison, resource accounting, automatic opt-in and interrupted recovery without
launching the app or touching hardware:

```sh
xcodebuild test -project Thermik.xcodeproj -scheme Thermik -destination 'platform=macOS' \
  -only-testing:ThermikTests/ThermalSessionDemoLifecycleTests
```

To exercise helper maintenance without hardware, use the explicit demo fixtures (quit other Thermik instances first):

```sh
open build/DerivedData/Build/Products/Debug/Thermik.app --args -ThermikDemo YES -ThermikHelperMaintenanceFixture success
open build/DerivedData/Build/Products/Debug/Thermik.app --args -ThermikDemo YES -ThermikHelperMaintenanceFixture failure
```

Each fixture starts and stops Fixed mode, starts it again, then runs the mock upgrade. Success ends in Auto with a ready
helper; failure ends in Auto with fan controls unavailable while synthetic monitoring continues. These fixtures never
install or update the real helper and never write real SMC keys. Real privileged install/update and physical SMC
failure injection remain separate manual hardware checks, not self-test claims.

## App updates

Thermik checks the latest stable release of `stansful/thermik-swift` through GitHub's public Releases API. Manual
checks are available in **Thermik › Check for Updates…**, Settings › General and Settings › About. Daily checks
are optional and off by default. A newer version shows **Download…**, which opens that release in the browser;
the user downloads and replaces the app as usual. A check does not quit Thermik or change fan control.

This needs no GitHub account, token, repository secrets or signing-key setup. The existing ZIP/DMG releases and
release workflow supply everything the checker needs. Local source builds can check releases too.

### Local update checks

Run the update checker's unit tests without contacting GitHub:

```sh
swift test --package-path Packages/ThermikCore --filter ThermikUpdates
```

For a predictable UI check, build Debug and start a fixture. Quit any running Thermik copy first: the
single-instance guard otherwise activates it instead of launching the test copy.

```sh
scripts/lib/build.sh Debug
open build/DerivedData/Build/Products/Debug/Thermik.app --args -ThermikDemo YES -ThermikUpdateFixture available
```

Open Settings › General and press **Check for Updates…**. The fixtures `available`, `upToDate` and `offline`
exercise the new-version, current-version and network-error states without network access. Demo mode keeps
hardware access simulated.

To check a real repository while making the local version older for comparison:

```sh
open build/DerivedData/Build/Products/Debug/Thermik.app --args -ThermikUpdateRepository stansful/thermik-swift -ThermikUpdateVersion 0.0.0
```

`ThermikUpdateFixture`, `ThermikUpdateRepository` and `ThermikUpdateVersion` are Debug-only launch overrides;
Release builds ignore them. Automatic checking remains a user choice, and a manual check is available either way.

## Releases and CI

The version is `MARKETING_VERSION` in `Config/Shared.xcconfig`: X.Y.Z without "v", which is also the release's tag.
`CURRENT_PROJECT_VERSION` next to it is the build number (`CFBundleVersion`), one higher with every version.

- **New version:** `scripts/make-release.sh` shows the current version and the last release tag and asks for the
  new version (Enter takes the next patch one). The new version must be higher than the current one and every release
  tag, local or on `origin`. The script writes it and the next build number into `Config/Shared.xcconfig` and commits
  that file alone as `feat: release - version X.Y.Z`. `X.Y.Z`, `patch`, `minor` or `major` as the argument skips the
  question.
  `--yes` skips both the question (taking the next minor version) and the confirmation; `--no-commit` only writes the
  file. It never pushes and never tags.
- **Publishing:** every push to `master` runs `.github/workflows/release.yml`: the whole CI, and, when the version
  has no release yet, the GitHub release "Thermik X.Y.Z", published as the latest release with the tag `X.Y.Z` on the
  pushed commit. It holds the files of the CI's release build: the universal app, ad-hoc signed and not notarized, as
  `Thermik-X.Y.Z.zip` and on the disk image `Thermik-X.Y.Z.dmg` (next to a link to Applications), and
  `Thermik-X.Y.Z.sha256`, the checksums of both; its notes list the commit subjects since the previous release and
  how to install. A push whose version is already released only runs the checks. A version that has no tag is
  released by the next push to `master` that carries it, so the first push of the repository to GitHub releases the
  version it has. One release run goes at a time: a newer push replaces a run
  that is still waiting, and its own run releases the version. The workflow reads the tags of `origin` without
  credentials, so the repository must be public.
- **CI:** other branches and pull requests run `.github/workflows/ci.yml`: actionlint, shellcheck and the release
  build, which must leave every tracked file as committed (it regenerates `Localizable.xcstrings`) and is kept as the
  run's `release-X.Y.Z` artifact. The release build runs on GitHub's `xcode-27` runners with Xcode 27.1. CI runs no
  tests: run the release scripts' tests (`scripts/tests/run.sh`) and the self-checks (`scripts/lib/selftest.sh`)
  locally.
- **Local release build:** `scripts/build-release.sh` builds the same files into `build/release/`, from empty
  Release products as on GitHub. `--test` runs the self-checks first, `--out DIR` also copies the files to `DIR`. It
  checks the version and the build number of the built app, both architectures and the signature, then the signature
  and the version again in the app unzipped from `Thermik-X.Y.Z.zip` and on the mounted `Thermik-X.Y.Z.dmg`. With
  `Config/Signing.local.xcconfig` the app is signed with your Team ID instead of ad-hoc.

Releases need no secrets. Without a Developer ID they are ad-hoc signed, so macOS blocks the first launch of a
downloaded copy until it is allowed in System Settings › Privacy & Security; the release notes say how.

## `thermik-probe` (developer CLI)

`thermik-probe` is a command-line tool in the local Swift package. It builds without Xcode or XcodeGen. All its
subcommands are read-only on real hardware.

```sh
swift build --package-path Packages/ThermikCore
swift run --package-path Packages/ThermikCore thermik-probe smc read B0DC,B0CT,#KEY,RPlt   # raw SMC keys
swift run --package-path Packages/ThermikCore thermik-probe smc dump                       # every SMC key
swift run --package-path Packages/ThermikCore thermik-probe fans                           # a group's usage
```

The top-level `help` text is outdated. `fans`, `alerts` and `log` print their own usage when run without a
subcommand. The other groups run a default instead: `smc` dumps every key, `sensors` runs `groups`, `system` runs
`all`, `helper` runs `selftest` and `diagnostics` runs the live check. `sensors`, `system` and `helper` print
their usage for an unknown subcommand.

| Subcommand | What it shows |
|---|---|
| `sensors groups` · `snapshot` · `bench` · `watch [s] [--keys] [--wake]` · `discover [s]` · `resolve <db> KEY,…` | the sensor catalog with live values, aggregates, timings; heuristics for unknown chips; database drafting |
| `system all` (or `self`, `machine`, `battery`, `load`, `ioreport`, `smart`, `boot`, `thermal`, `pmset [n]`, `top [n]`, `bench`, `loadtest [s]`) | own CPU/memory without hardware sampling (`self` only); `bench` also prints self-metrics but performs hardware reads; plus battery, power, CPU/GPU load, frequencies, SSD SMART, boot history and thermal pressure |
| `fans profile` · `snapshot [n]` · `inspect` · `dryrun [s]` | fan hardware, live state, other apps that hold the SMC, what each preset would command (printed, never sent) |
| `fans sim` | the fan write path and safety rules against an in-memory fake SMC |
| `helper selftest` · `status` · `plan` | the helper's safety invariants with a mock fan backend; install state and the install plan |
| `alerts replay` | synthetic series through the alert rules |
| `log write <dir> [daily\|weekly\|never\|size:N]` | a sample CSV log |
| `diagnostics [--demo] [--seconds N]` · `diagnostics selftest` | the diagnostics checks and report |

`scripts/lib/render-icon.swift` regenerates the app icon renditions (see the comment at the top of the file).

## Debug-only switches

Debug builds add a "Debug" item to the main menu (Dump History Stats) and a "Debug" submenu to the status item's
right-click menu: label-style override and 3-second cycling, and simulated states (stale readings, fanless Mac,
◆ / safety badges, engaging, Max countdown, a foreign fan controller, helper states, thermal pressure, first-run
and hidden-item hints). The same states can be set with launch arguments:

`-ThermikDebugFanless YES`, `-ThermikDebugHelper <state>`, `-ThermikDebugForeign <name>`,
`-ThermikDebugStale YES`, `-ThermikDebugBadge override|safety`, `-ThermikDebugPressure <n>`,
`-ThermikDebugEngaging YES`, `-ThermikDebugMaxCountdown YES`, `-ThermikDebugCycleStyles YES`,
`-ThermikDebugStyle <style>`.

`-ThermikMaxRevertMinutes <n>` overrides the Max auto-revert timer and is **not** limited to Debug builds.

## Localization

English strings are the keys in code. Russian translations live in per-unit fragments in
`App/Resources/L10n/*.json`. A fragment value is either a plain Russian string, an object `{ "ru", "comment" }`,
or a plural form `{ "en": { "one", "other" }, "ru": { "one", "few", "many", "other" } }`.

`scripts/lib/build.sh` runs `scripts/lib/l10n-merge.py`, which regenerates `App/Resources/Localizable.xcstrings`. The
catalog is generated but committed; never edit it by hand. `python3 -I scripts/lib/l10n-merge.py --missing` lists
UI strings that have no Russian translation yet.

Siri and Spotlight phrases (App Shortcuts) are the exception: they live only in
`App/Resources/AppShortcuts.xcstrings`, which is edited by hand and not touched by the merge script.

## Privacy

Thermik has **no telemetry or analytics**. Sensor data, settings and the optional CSV logs stay on the Mac.
The update checker contacts GitHub when the user requests a check or enables daily checks. It uses the public
Releases API without credentials or cookies. The **Download…** action opens the release page in the browser.

## Legal and clean-room rules

Thermik is an independent project. When another fan-control helper is in control, Thermik does not interfere with it.

Thermik is written clean-room, and contributions must keep it that way;

- hardware facts come from Apple's public documentation, Thermik's own read-only measurements on real Macs, and
  permissively licensed (MIT, BSD, Apache) projects, with attribution in the code (see Settings › About);
- GPL projects are used for facts only, never for code.

## License

[MIT](../LICENSE) © 2026 Thermik contributors.
