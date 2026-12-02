# Thermal Sessions and Curve Comparison Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add explicitly consented thermal-session capture, restored session timelines/export and indicative fan-curve comparison using bounded binary storage.

**Architecture:** A versioned session codec/repository owns per-session binary segment stores. A main-actor session store coordinates capture through existing ticks and a pure state machine; SamplingCoordinator adds session-only readers only while capture is active. SwiftUI presents repository read models, never file I/O; comparison is pure Core logic.

**Tech Stack:** Swift 6, Foundation, Swift Testing/XCTest, existing binary segments, binary property-list payloads inside framed records, existing custom charts, AppKit save panels.

**Spec:** `docs/superpowers/specs/2026-11-20-reliability-history-sessions-design.md` (Slice 4)

## Global Constraints

- No automatic session recording by default; manual start explicitly authorizes additional capture. No ambient session storage/process/IOReport work while inactive.
- Active capture does not force all temperature sensors and does not by itself force 1 Hz cadence. Use the existing requested temperature set; session-only CPU/GPU/SoC/process readers run only during capture.
- Store 30 days and at most 20,000,000 bytes across sessions; batch samples every ten seconds; two-hour capture limit; bounded sleep/quit flush.
- Automatic trigger: alert raised or pressure >= heavy; five-minute post-roll; 30-minute cooldown after automatic session end; no overlap.
- No process pre-roll, no causal claim, no automatic tuning/recommendations and no profile implementation in this plan.
- Only completed sessions on the same machine/chip are compared. Missing metrics are unavailable, never zero.
- CSV export contains numeric time series; JSON export contains metadata/curve/events/processes. Export is on demand, never a background log.
- No commits/index writes, dependencies, CI changes, real SMC/helper/launchd/login-item operations or installed-app interaction.
- New/touched functions at most ten body lines; no boolean mode parameters or if/else-if chains.
- Use isolated demo storage/settings/processes and clean up only task-created fixtures.

## Review Focus

- Fresh default launch must create no ThermalSessions directory and perform no top-process/session-only reads; Task 2 owns default-off instrumentation.
- Relaunch with an active-on-disk session must mark it interrupted, never resume it silently or invent samples; Tasks 1–2 own recovery tests.
- Per-session deletion and root retention must never delete active/foreign/symlinked data; Task 1 owns ownership/cap tests.
- Different machine/chip, incomplete sessions and missing metrics must not produce misleading comparison numbers; Task 4 owns validation tests.
- Disable/automatic cooldown, write failure and close timeout must not leave queued capture writing later; Task 2 owns generation/lifecycle tests.

---

### Task 1: Versioned Per-Session Binary Repository

**Files:**
- Create: `Packages/ThermikCore/Sources/ThermikCore/Sessions/ThermalSessionModels.swift`
- Create: `Packages/ThermikCore/Sources/ThermikCore/Sessions/ThermalSessionCodec.swift`
- Create: `Packages/ThermikCore/Sources/ThermikCore/Sessions/ThermalSessionRepository.swift`
- Create: `Packages/ThermikCore/Tests/ThermikCoreTests/ThermalSessionRepositoryTests.swift`

**Interfaces:**
- Consumes: reviewed `BinarySegmentStore`, `BinarySegmentRecord`, `FanUserConfig`, `ProcessCPU`, `SeriesID` and thermal models.
- Produces:
  - `ThermalSessionTrigger` (`manual`, `alert`, `thermalPressure`), `ThermalSessionState` (`active`, `completed`, `interrupted`).
  - Immutable `ThermalSessionMetadata` (UUID, start/end, trigger/state, machine/chip, fan mode and `FanUserConfig` snapshot), `ThermalSessionSample`, `ThermalSessionEvent`, `ThermalSessionSummary` and `ThermalSession`.
  - `ThermalSessionRepository(directory: URL, now: @Sendable () -> Date)` with `create`, `append(samples:to:)`, `append(events:to:)`, `finish(id:at:state:)`, `summaries()`, `session(id:)`, `delete(id:)`, `deleteAll()`, `flush()`, `usage()`.
  - Per-session `ThermalSessions/<UUID>/` stores; root retention 30 days/20,000,000 bytes; target segment 1,000,000 bytes.

- [ ] **Step 1: Write failing repository tests**

Cover metadata/config/samples/events round-trip and reopen, multiple sessions, chronological ordering, invalid/non-finite values, unknown record kinds, valid-prefix recovery, per-session deletion, actual usage, 30-day retention and scaled root-cap deletion. Verify active sessions are never retention-deleted, symlink/unrelated paths are untouched, and active metadata is marked interrupted on a new repository without adding samples or resuming capture.

- [ ] **Step 2: Run tests to verify RED**

Run: `swift test --package-path Packages/ThermikCore --filter ThermalSessionRepository`
Expected: FAIL because session models/repository are absent.

- [ ] **Step 3: Implement models and versioned record codec**

Use compact typed payloads encoded as binary property lists inside the existing CRC-framed binary records; no JSON/CSV persistence. Record kinds distinguish metadata, samples, events and a finish-time summary. Summary reads do not decode sample payloads. Validate finite timestamps/values, bounded collection/string sizes and supported versions at decode. Stable series keys remain machine identifiers, not display names.

- [ ] **Step 4: Implement per-session lifecycle, reads and retention**

Create directories only for an actual started session. Keep writes actor-ordered. List summaries without decoding sample payloads into the UI model. Delete only known UUID-owned session directories; never an active session. Enforce root age/cap using measured sizes and oldest completed sessions, retaining active data. Recover unfinished on-disk metadata as interrupted.

- [ ] **Step 5: Run focused tests**

Run the repository suite; expected all PASS with real temporary directories and no external leftovers.

---

### Task 2: Consent-Aware Capture State Machine and Sampling

**Files:**
- Create: `Packages/ThermikCore/Sources/ThermikCore/Sessions/ThermalSessionStateMachine.swift`
- Create: `Packages/ThermikCore/Tests/ThermikCoreTests/ThermalSessionStateMachineTests.swift`
- Create: `App/Stores/ThermalSessionStore.swift`
- Modify: `App/Stores/SettingsStore.swift` for `automaticThermalSessionsEnabled` (absent = false, reset included)
- Modify: `App/Shared/Tick.swift` with optional `topProcesses: [ProcessCPU]?`
- Modify: `App/Runtime/SamplingCoordinator.swift`
- Modify: `App/Stores/EventLogStore.swift` only if composition needs a second observer path
- Modify: `App/AppEnvironment.swift` and `App/AppDelegate.swift`
- Create: `App/Stores/ThermalSessionLocation.swift` or shared demo-location equivalent
- Create: `AppTests/ThermalSessionStoreTests.swift`
- Modify: `project.yml`

**Interfaces:**
- Consumes: Task 1 repository, existing stores/samplers/history/events and SettingsStore.
- Produces:
  - Pure `ThermalSessionStateMachine` transitions for manual start/stop, automatic trigger/clear, post-roll, cooldown and two-hour limit.
  - `ThermalSessionStore` with `startManual()`, `stop()`, `consume(_ tick:)`, `flush()`, `closeBlocking(timeout:)`, `detail(id:) async`, summaries/current state, usage/delete forwarding and a named `sessionReaderCount` for PerformanceStore wiring.
  - Sampling requests expose session-only reader/process needs only while capture is active.

- [ ] **Step 1: Write failing state-machine tests**

Cover default-off no-op, manual start/stop, alert/heavy triggers only after opt-in, trigger clear + five minutes, 30-minute cooldown from automatic end, no overlap, manual/automatic precedence, clock rollback and exact two-hour stop.

- [ ] **Step 2: Write failing capture/lifecycle tests**

Cover no directory/process/extra readers while inactive; explicit manual capture; two-minute in-memory pre-roll without process pre-roll; ten-second sample batches; only currently requested temperatures; failure suspension/one generic error/retry; bounded pending samples; normal close drain and timeout invalidation; relaunch interruption. Use controlled repository/sampler doubles and real temporary-directory integration.

- [ ] **Step 3: Run tests to verify RED**

Run the Core state-machine suite and focused AppTests. Expected: FAIL because session state/capture APIs are absent.

- [ ] **Step 4: Implement capture and sampling wiring**

Start with immutable config/machine metadata and existing two-minute in-memory history. On capture, add only CPU/GPU/SoC readers and top-five user processes at ten-second process intervals; do not force all sensors or 1 Hz solely for sessions. Attach optional process results to Tick. Record gaps and unavailable values honestly. Stop readers immediately after capture/post-roll ends.

- [ ] **Step 5: Wire consent, events and lifecycle**

Compose alert observation without displacing diagnostic recording. Automatic setting remains off and never backfills an incident. Insert session consumption after sensors/system/history/fans/alerts have updated. On quit release fans first, then close sessions within its bound; sleep flushes without ending the session. Failure keeps monitoring alive and produces only generic nonpersistent error text.

- [ ] **Step 6: Run focused tests**

Run Core/session AppTests and full package tests; expected all PASS.

---

### Task 3: Sessions Page, Timeline, Storage Controls and Export

**Files:**
- Modify: `App/Shared/Routing.swift`, `App/Shared/Display+Strings.swift`, `App/MainWindow/MainWindowModel.swift`, `App/MainWindow/MainWindowRoot.swift`, `App/Windows/MainMenu.swift`, `App/Runtime/URLRouter.swift`
- Create: `App/MainWindow/Sessions/SessionsPage.swift`
- Create: `App/MainWindow/Sessions/SessionDetailView.swift`
- Create: `App/MainWindow/Sessions/SessionTimelineChart.swift`
- Create: `App/MainWindow/Sessions/SessionExport.swift`
- Modify: `App/MainWindow/Shared/LoggingSettingsSection.swift`
- Modify: `App/Shared/EnvironmentInjection.swift`
- Create: `AppTests/ThermalSessionPresentationTests.swift`
- Modify: `project.yml` and localization fragments

**Interfaces:**
- Consumes: Tasks 1–2 repository/store and existing chart/design components.
- Produces: `Route.sessions`/`Route.Page.sessions`, localized Sessions page, detail read models, gap-aware aligned charts and asynchronous CSV/JSON export.

- [ ] **Step 1: Write failing routing/presentation/export tests**

Cover `thermik://open?page=sessions`, page ordering/shortcut, empty/list/detail states, missing-metric display, line/area gaps, event alignment, process correlation disclaimer, CSV numeric columns and JSON metadata/config/events/process content. Verify export is generated only on demand.

- [ ] **Step 2: Run focused tests to verify RED**

Run the new presentation tests; expected missing session routing/presentation/export types.

- [ ] **Step 3: Implement Sessions navigation and page**

Add the page to every route switch, sidebar/menu/URL and environment injection. Provide Start/Stop, automatic-capture switch (default off), session list with trigger/duration/peak/state, and detail with aligned temperature/RPM/load/pressure charts, event markers and timestamped top processes. No all-sensor background request is introduced by the page.

- [ ] **Step 4: Implement storage controls and export**

Show actual usage/20 MB/30-day policy, confirmed per-session deletion and Delete All. Export numeric CSV and full structured JSON asynchronously through save panels, with busy/error handling and off-main final writes. Interrupted/missing data remains visibly incomplete.

- [ ] **Step 5: Localize and verify**

Add English/Russian strings and run focused tests/full AppTests/Debug build. Do not claim native visual/save-panel verification unless actually performed.

---

### Task 4: Curve Comparison, Resource Accounting and End-to-End Demo

**Files:**
- Create: `Packages/ThermikCore/Sources/ThermikCore/Sessions/ThermalSessionComparison.swift`
- Create: `Packages/ThermikCore/Tests/ThermikCoreTests/ThermalSessionComparisonTests.swift`
- Create: `App/MainWindow/Sessions/SessionComparisonView.swift`
- Modify: `App/MainWindow/Sessions/SessionsPage.swift`
- Modify: `App/Stores/PerformanceStore.swift` and `App/Runtime/SamplingCoordinator.swift` to replace the session zero placeholder with actual counts
- Modify: localization fragments, `README.md`, `README.ru.md`, `docs/development.md`, `docs/automation.md`
- Modify: `project.yml`/AppTests for comparison presentation if needed

**Interfaces:**
- Consumes: completed Task 1–3 sessions and existing additional-reader budget.
- Produces: `ThermalSessionComparison.compare(_:_:thresholdC:) throws` with per-session peak/average temperature, time above threshold, average/peak RPM, time at maximum, pressure duration and available power/usage summaries; comparison UI and real session reader counts. Temperature statistics always use `AggregateKind.socHottest` from both sessions; if either lacks it, temperature results are unavailable rather than substituting different sensors.

- [ ] **Step 1: Write failing comparison tests**

Cover weighted/unweighted durations as applicable, threshold direction strictly above, missing metrics as unavailable, fanless sessions, different machine/chip rejection, interrupted/active rejection, zero-duration rejection and no inferred causal/tuning recommendation. Add actual reader-count tests for inactive/active/System-page/CSV-overlap states.

- [ ] **Step 2: Run tests to verify RED**

Run the comparison Core suite and focused performance tests; expected absent comparison/session-count implementation.

- [ ] **Step 3: Implement pure comparison and UI**

Validate eligibility before calculating. Show side-by-side values and overlays with an explicit different-workload/ambient caveat. Never substitute zero for unavailable data. Add threshold selection and curve/preset/mode labels from immutable snapshots. Wire actual session reader counts without adding readers for measurement itself.

- [ ] **Step 4: Update documentation and run full verification**

Document consent/defaults, storage/write limits, process correlation, export and comparison limitations. Run full package tests, selftest, script tests, Debug build, full test scheme, function inventory/tests and `git diff --check`. Expected all PASS, zero violations.

- [ ] **Step 5: Exercise isolated demo end to end**

Using only temporary demo copies/identifiers/defaults/mock data: prove fresh default creates no session store/work; manually record/stop two sessions, relaunch with restored details, export CSV/JSON, compare eligible sessions and verify actual resource counts. Prove automatic mode remains off unless explicitly enabled and an interrupted on-disk session does not resume. Clean up only task-created fixtures. Report visual/native/real-hardware limits explicitly.
