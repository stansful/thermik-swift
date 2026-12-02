# Thermik reliability, persistent temperature history, sessions and profiles

## Intent

Make fan-control failures and helper upgrades safer to verify, add bounded local temperature history that survives relaunches, and let an explicitly started thermal session explain and compare cooling behaviour. Preserve Thermik's local-only privacy model and avoid background disk writes except for the default temperature history.

This is a multi-part project implemented as sequential, independently usable vertical slices. Every slice includes domain rules, adapters, UI where applicable, localization, documentation and local verification. CI workflows are not changed.

## Decisions from the user

- No Developer ID, notarization, automatic application updates or compatibility-report package.
- No claim that model-specific sensor names or SMC behaviour can be verified without the corresponding Mac. Existing capability detection, heuristics and safe fallback remain the compatibility strategy.
- All persistent logs are off by default except temperature history.
- Temperature history uses no more than 100 MB and supports graphs over time.
- The diagnostic black box is off by default.
- SSD wear matters: batch writes, bound every new store and do not persist general metrics by default.
- Use versioned binary segment files, not SQLite, CSV or JSON, for the new local data stores.
- Proceed in sequential vertical slices.

## Goals

1. Verify end-to-end fan ownership and recovery through realistic local fault-injection scenarios without requiring CI or real SMC writes.
2. Make helper install/upgrade stop control before maintenance and verify the resulting helper before enabling control again.
3. Add an opt-in, bounded, privacy-filtered persistent diagnostic event trail.
4. Measure Thermik's own CPU, memory, sampling latency and storage-write behaviour without enabling a log.
5. Persist only temperature sensors and temperature aggregates by default, bounded to 100 MB, and merge stored data with live in-memory graphs and exports.
6. Add manually started thermal sessions by default; automatic incident capture requires a separate opt-in.
7. Compare completed fan-curve sessions without claiming controlled benchmark conditions or automatically tuning hardware.
8. Add local configuration profiles for fan behaviour, menu-bar presentation and alerts without changing logging switches.

## Non-goals and anti-goals

- No cloud sync, telemetry, accounts, automatic upload or remote diagnosis.
- No Developer ID/notarization work, app auto-update or bundle-identifier migration.
- No changes to CI workflows and no dependency on CI for verification.
- No sensor-database reporting package or new model-specific sensor claims.
- No microphone-based noise measurement and no claim that RPM alone measures loudness.
- No automatic fan optimization, per-application profile switching or power-source profile switching.
- No new ambient process sampling while sessions and alert bodies do not need it.
- No persistence of fan RPM, power, CPU/GPU usage, thermal pressure, processes or general events in the default configuration.
- No change to the existing in-memory event log's availability. When the black box is off, its events never reach disk.
- No deletion of existing CSV logs. Existing CSV logging remains off by default and keeps its current independent retention rules.
- Resetting settings does not delete saved temperature history, sessions or diagnostic files; deletion is always a separate explicit action.

## Existing boundaries to preserve

- `ThermikCore` owns hardware-independent models and engines; hardware access stays in the existing package targets.
- Only the helper links `ThermikSMCWriter`; the app never gains an SMC write path.
- `HelperManager` owns install/connection state, `FanStore` owns user fan mode and engine decisions, and the helper remains the final safety boundary.
- `HistoryStore` owns live raw and 10-second in-memory series. Binary files are adapters, not SwiftUI models.
- `SamplingCoordinator` remains the single tick scheduler and the only place that expands sampling requests.
- `AppEnvironment` and `AppDelegate` remain the composition roots. Views do not open files or construct storage adapters.
- Existing sensor IDs and `SeriesID.exportKey` values are the stable persisted keys. Localized/display names are resolved at read time.
- New and touched Swift functions follow the project's clean-architecture limit of at most ten body lines; mode-specific boolean parameters are not introduced.

## Chosen approach and alternatives

### Chosen: shared binary segment mechanism, feature-owned codecs

A small reusable binary segment reader/writer owns framing, append, valid-prefix recovery, segment rotation and byte-budget enforcement. Each feature owns its payload schema and retention policy. Three stores use it: temperature history, thermal sessions and the diagnostic black box.

This avoids a database dependency and makes size pruning deletion of old sealed segments rather than rewriting whole logs. The mechanism is shared only after these three concrete consumers; there is no generic business repository.

### Rejected: SQLite

System SQLite is available and would simplify queries, but the user selected binary segments.

### Rejected: CSV/JSON append-only history

These formats would require rewriting growing files to enforce age and byte limits, increasing SSD writes and complicating crash recovery. Existing import/export formats remain unchanged at the user boundary.

### Rejected: infrastructure-first big bang

Building every store and UI before wiring one complete scenario would delay verification of fan safety and storage behaviour. Vertical slices provide a working, testable result at each step.

## Binary storage design

### Location and ownership

Each store has a separate directory below `~/Library/Application Support/Thermik/`:

- `TemperatureHistory/`
- `ThermalSessions/`
- `DiagnosticEvents/`

Directories are created only when their feature first needs to read or write persistent data. They use user-only permissions where supported; files are regular files with a Thermik-specific extension. Cleanup never follows symlinks and never touches unrelated files or the existing CSV folder.

### Framing

- A header contains magic, format version, store kind and creation time.
- Records contain payload length, payload and CRC-32; all numeric fields have a defined little-endian encoding.
- A schema version belongs to each feature's payload. Unknown record kinds and newer versions are skipped or make that segment unreadable without crashing the app.
- The reader accepts the valid prefix of a segment, ignores an incomplete final record and reports damage through the in-memory event log and unified logging.
- A damaged active segment is not appended to. The writer rotates to a fresh segment; a read error never deletes the original file.
- Writes are append-only. Segment close, sleep and orderly quit perform a bounded flush/synchronize; ordinary appends do not `fsync` every record.

### Rotation and size enforcement

- Policies specify maximum total bytes, target segment size and optional maximum age.
- The writer rotates before an append would exceed the target segment size.
- After a successful rotation/append, the oldest sealed segments are deleted until the store, including the active segment and metadata, fits its hard byte cap.
- Startup also enforces age and size limits. The active segment is never the only file deleted merely to satisfy retention.
- File sizes are measured, not estimated. UI displays actual usage and the fixed limit.
- Write failures leave live monitoring operational, surface one non-modal error and stop repeated writes until the next launch or explicit user retry.

### Shared mechanism boundary

The segment mechanism knows nothing about sensors, sessions, alerts or fan modes. Feature codecs translate typed values to records. Pure retention and merge rules are testable without filesystem access; integration checks use real temporary directories.

## Slice 1: recovery and safe helper maintenance

### Fault-injection coverage

Extend the local `thermik-probe` verification rather than adding CI. Reuse the anonymous XPC listener, mock fan controller and fake SMC. Add end-to-end state sequences for:

- app/client disappearance followed by helper restart;
- helper restart with valid, truncated and malformed recovery markers;
- partial fan restoration and a failed final restore;
- SMC timeout, rejected write and read-back disagreement during manual control;
- sleep while an Ftst unlock or fan test is in progress;
- another controller appearing during ownership and during recovery;
- interrupted helper upgrade and post-upgrade protocol/identity failure.

Each scenario asserts ownership, actual target/mode, marker lifetime, user-visible state and the final invariant: either Thermik explicitly owns control with a live lease, or every owned fan is restored to macOS. A failure exits nonzero and prints the failed transition. Normal self-tests never install a root helper or write real SMC keys.

### Safe install/upgrade sequence

Introduce an explicit maintenance state shared by `HelperManager` and `FanStore` through composition-root wiring, not a reverse dependency from the manager to the view/store implementation.

For upgrade:

1. Block new manual commands and prevent the fan engine from re-applying a mode.
2. Return all Thermik-owned fans to Auto.
3. Read helper state and require `isControlling == false`; abort the upgrade if release cannot be confirmed.
4. Reset the XPC connection and perform the existing install/register operation.
5. Reconnect and require valid identity, compatible protocol, the bundled helper build and a readable state.
6. Require no residual manual ownership before marking the helper ready.
7. Leave the app in Auto and monitoring available; do not silently restore a previous Curve/Fixed/Max mode.

On failure, fan control remains disabled with a concrete retry/recovery message. There is no automatic privileged rollback. The existing admin authorization flow and launchd property-list bytes remain unchanged.

Install and approval completion use the same postflight validation. Demo/mock clients exercise the same state machine without hardware access.

## Slice 2: persistent temperature history

### Defaults and data selection

- `Save temperature history on disk` defaults to true.
- Only `SeriesID.sensor` and temperature `SeriesID.aggregate` values are persisted.
- Non-temperature series retain their current in-memory-only behaviour.
- History never expands the sensor request set. It records only values already sampled for existing UI, alerts, fan control, menu bar, CSV or pinned-sensor needs; gaps remain gaps.
- Disabling persistence stops new writes and clears the pending buffer but keeps existing saved history available for reading until the user deletes it.

### Resolution and retention

- Current raw samples and 10-second in-memory buckets remain unchanged.
- A separate one-minute min/average/max/count bucket per temperature series is persisted.
- Stored history is retained for at most 30 days and 100 MB (100,000,000 bytes), whichever limit is reached first.
- One-minute writes are buffered and appended in one batch per minute, plus bounded sleep/quit flushing. A crash can lose at most the current buffered minute.
- The fixed cap and 30-day limit are not profile settings. UI offers the enable switch, actual disk usage, retention explanation and `Delete Saved Temperature History…` with confirmation.

### Read model and memory bound

Do not hydrate the entire 100 MB into `HistoryStore`.

- A background actor reads only segments relevant to the requested series and time range.
- `HistoryStore` retains the live series and a bounded, invalidated-on-write cache of completed persistent queries.
- Views request a persistent query for the selected series/window; an observable revision redraws when the result arrives. Main-actor rendering never waits for file I/O.
- A per-series persisted-through boundary merges older stored buckets with newer raw/in-memory buckets without double-counting the overlap.
- Query results preserve gaps and are downsampled/enveloped only after merge.

### Graphs, statistics and export

- Add 7-day and 30-day choices to the existing history-range picker for temperature graphs.
- Long ranges use average lines and min/max envelopes; axis labels include dates where necessary.
- Existing 5-minute through 24-hour graphs show restored data after relaunch, at one-minute resolution for the persisted portion.
- Windowed min/average/max and CSV/JSON export include the merged stored/live range. Export runs asynchronously and preserves the existing file formats.
- Sensor `since launch` statistics and non-temperature graphs are not silently redefined to include persistent data.
- Debug history summaries distinguish live memory, persistent bytes and cached query bytes.

## Slice 3: opt-in diagnostic black box

- A separate `Record diagnostic event history` switch defaults to false.
- When off, no diagnostic-event directory or files are created and existing in-memory events behave as today.
- When on, persist a bounded 5 MB, 72-hour trail of structured state transitions: app lifecycle, helper state/protocol/maintenance results, fan ownership/mode changes, safety/revert reasons, sensor availability and sleep/wake.
- Do not persist arbitrary free-form error messages, paths, process names, serial numbers, host names or user names. Use an allowlist of structured event codes and bounded technical values.
- Routine events are batched; rare safety/helper failures are appended promptly. The store remains bounded and all file errors are non-fatal.
- Reports exclude the trail by default. When recording exists, Diagnostics offers a separate explicit `Copy Report with Event History` action.
- Settings shows the switch, actual size and a confirmed deletion action. OS unified logging remains as it is and is not presented as a Thermik history file.

## Slice 4: thermal sessions and curve comparison

### Capture defaults and triggers

- No automatic session recording by default and no background session metric/process sampling.
- `Start Thermal Session` is always an explicit user action and authorizes the additional capture for that session.
- A separate `Automatically capture thermal incidents` switch defaults to false. When enabled, an alert becoming raised or thermal pressure reaching the heavy level can start a session.
- Automatic capture does not create overlapping sessions. Design-owner default: the 30-minute cooldown starts when the previous automatic session ends.

### Session model

A session has an ID, start/end, trigger, completion/interruption state, machine/chip identity, fan mode and immutable curve/preset snapshot. It stores:

- temperature sensors and aggregates;
- fan actual/target RPM and mode transitions;
- CPU/GPU usage, available power channels and thermal pressure;
- up to five top user processes at ten-second intervals while capture is active.

Process names stay local and are presented as correlated load, never proof of causation. No process history is captured before session start.

### Timeline and limits

- Two minutes of pre-roll come from existing in-memory history; process pre-roll is unavailable.
- Automatic sessions end after the trigger clears plus five minutes. Manual sessions end on demand.
- A session has a two-hour safety limit, and quitting closes it cleanly. Relaunch can recover an interrupted segment and marks the session incomplete rather than inventing missing data.
- Design-owner default: capture does not force all temperature sensors to be read, even while a session is active. It uses the temperature set already requested by existing consumers.
- CPU/GPU usage, available SoC/power channels and top-process readers may be enabled solely by active capture, including when no session UI is visible; they stop when capture ends.
- Additional readers follow existing hardware availability. Sampling gaps remain visible.
- Session records append in ten-second batches and flush on close/sleep/quit. The store retains at most 30 days and 20 MB, deleting oldest sealed session segments first.

### Sessions UI

Add a `Sessions` page to the existing sidebar/routing, localized in English and Russian:

- start/stop control and automatic-capture setting;
- session list with date, trigger, duration, peak temperature and completion state;
- detail timeline with aligned temperature/RPM/load/pressure graphs and event markers;
- top processes shown with sampling time and the correlation caveat;
- explicit delete and export actions. Design-owner default: CSV exports numeric time series at their stored granularity; JSON exports session metadata, trigger, curve snapshot, events and process samples. Both are generated on demand and are not another background log.

The page does not force all sensors to be sampled in the background. While its live detail is visible, normal visibility rules may request the displayed data.

### Curve comparison

Allow selection of two completed sessions on the same machine/chip with identifiable curve snapshots. Show side-by-side and overlaid:

- peak/average temperature and time above a user-selected threshold;
- average/peak RPM and time at maximum;
- thermal-pressure duration and available power/usage summaries.

Always label comparisons indicative because workloads and ambient conditions differ. Missing metrics produce `not available`, not zero. No automatic curve changes or tuning recommendations are applied.

## Slice 5: profiles

Profiles are local configuration records in `SettingsStore`, not log data. A named profile contains:

- fan mode and fan configuration, including AC/battery curves;
- menu-bar configuration;
- alert enablement and rules.

They do not contain CSV, temperature-history, black-box or automatic-session switches; profile application cannot enable disk logging. Design-owner default: profiles are stored and used only on the current Mac, but sensor-linked curves, alert rules and menu-bar values keep their stable sensor IDs inside the profile. Application validates every referenced sensor; a missing sensor rejects the apply rather than substituting another sensor or silently dropping a rule.

The user can create a profile from current settings, rename, update and delete it. Applying a profile shows a concise summary when it changes fan mode or takes manual control. Existing safety, helper availability, foreign-controller and Max auto-revert rules remain authoritative.

Add an `Apply Thermik Profile` Shortcuts action using the existing app-intent environment and fan-control checks. Design-owner default: validate all sensor references, settings and required fan availability before changing anything; an unavailable or synchronously rejected fan request rejects the whole apply with no menu-bar/alert changes. After validation, save the previous configuration, apply the profile as one user action and restore the previous configuration if a synchronous apply step fails. A later asynchronous hardware failure follows the normal Auto/recovery path and is shown explicitly; it is not presented as a successful rollback and does not silently revert the applied profile. Profile-specific global hotkeys, URL commands and automatic switching are excluded.

## Own resource budget and instrumentation

Add in-memory self-metrics; no persistent performance log:

- process CPU time delta normalized like Activity Monitor and current physical memory;
- sensor/system sampling duration and consumer duration per tick;
- p50/p95/max over bounded rolling windows, sensor count and cadence;
- temperature-history batches, bytes and write failures as counters only;
- additional reader counts for sessions and CSV.

Diagnostics gains a `Thermik itself` card with current CPU/memory and rolling tick timings. Existing benchmark commands expose the same measurements to local runs/stdout. The release checklist measures idle background, open 1 Hz panel, 300+ sensors, active fan control and CSV-all-sensors scenarios.

Initial targets on the available development Mac are: no persistent non-temperature writes by default, no session-only reader work while sessions are off, no history I/O on the main actor, and consumer p95 below 10 ms. CPU/memory results are reported against the machine baseline rather than treated as universal pass/fail thresholds across all Macs.

## Verification

All verification remains local:

- Binary codec round trips, little-endian fixtures, unknown versions, bad lengths/CRC, partial tails and damaged active segments.
- Real temporary-directory append/reopen/rotation/age/cap tests, including exact 100 MB policy boundaries with scaled test policies.
- Temperature selection, one-minute aggregation, no additional sensor requests, merge overlap/gaps, restart queries, 7/30-day charts and asynchronous CSV/JSON export.
- Black-box default-off proof: no directory/files after a full demo run; opt-in persistence, redaction, cap and explicit report inclusion.
- Helper ownership/maintenance state transitions through anonymous XPC and fake installers/controllers, with nonzero failure results.
- Session manual consent, automatic default-off, pre/post-roll, no overlap, interruption, missing metrics and comparison calculations.
- Profile validation/application, logging-switch exclusion, Shortcuts behaviour and preservation of fan safety invariants.
- `swift test --package-path Packages/ThermikCore`, `scripts/lib/selftest.sh`, `scripts/tests/run.sh`, `scripts/lib/build.sh Debug`, and the release verification path without changing CI.
- Demo end-to-end: fresh defaults write only temperature history; relaunch restores graphs; black box and automatic sessions create no files; manual session capture/export/compare works; profiles apply; helper maintenance works through the mock path.
- Real privileged install/upgrade and real SMC failure injection are not performed implicitly. Any remaining real-hardware verification is stated explicitly rather than claimed from mock results.

## Documentation and migration

- Update README English/Russian, automation and development documentation for history defaults, storage limits, sessions, profiles and local checks.
- Replace comments that currently describe all history as in-memory only.
- Existing settings and CSV files require no migration. New stores are additive and versioned.
- No change to the app/helper identifiers, launchd plist or protocol unless the maintenance implementation exposes a compatibility defect; such a defect would be called out before changing the wire contract.
