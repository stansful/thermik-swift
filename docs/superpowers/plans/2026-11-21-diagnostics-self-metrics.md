# Diagnostic History and Self-Metrics Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add an opt-in bounded diagnostic event trail and nonpersistent self-resource/tick-latency instrumentation without changing Thermik's default logging behavior.

**Architecture:** Reuse the reviewed binary segment actor through a diagnostic-owned sanitizer/codec/repository. `EventLogStore` remains in-memory and emits only newly observed events to an opt-in service. A separate in-memory performance store receives scheduler timings and lightweight self-metrics; none of these views owns I/O or hardware logic.

**Tech Stack:** Swift 6, Foundation, Swift Testing/XCTest, Darwin `proc_pid_rusage`/`task_info`, existing SwiftUI Diagnostics/Settings and `thermik-probe`.

**Spec:** `docs/superpowers/specs/2026-11-20-reliability-history-sessions-design.md` (Slices 3 and Own resource budget)

## Global Constraints

- Diagnostic event persistence defaults OFF; CSV remains off; only temperature history is on by default.
- Diagnostic store cap 5,000,000 bytes, age 72 hours, target segment 1,000,000 bytes.
- No backfill: only events observed after enabling are eligible for persistence. Free-form error text, paths, process names, serials, host/user names never persist.
- Existing in-memory event log and default report behavior remain; persisted history is included only through a separate explicit report action.
- No new sampling for the black box. Self-metrics never create a persistent performance log.
- No commits/index writes, dependencies, CI changes, real SMC/helper/launchd/login-item operations or installed-app interaction.
- New/touched functions at most ten body lines; no boolean mode parameters or if/else-if chains.
- Reuse the existing isolated worktree; demo data/settings/storage must be isolated and cleaned up.

## Review Focus

- Disabling while a write is queued must prevent execution without waiting for another event; Task 2 owns the no-new-event regression.
- An error containing a path/serial/user name must persist at most a generic error code, never the text; Task 1 owns sanitizer tests.
- Enabling must not persist events that occurred before consent; Task 2 owns the event-timeline test.
- Default demo run must not create DiagnosticEvents or a performance log; Task 2 owns the default-off proof.
- Rolling performance history and self-CPU sampling must stay bounded and must not become a new per-tick heavyweight reader; Task 3 owns capacity/cadence tests.

---

### Task 1: Sanitized Diagnostic Event Repository

**Files:**
- Create: `Packages/ThermikCore/Sources/ThermikCore/Diagnostics/PersistentDiagnosticEvent.swift`
- Create: `Packages/ThermikCore/Sources/ThermikCore/Diagnostics/DiagnosticEventSanitizer.swift`
- Create: `Packages/ThermikCore/Sources/ThermikCore/Diagnostics/DiagnosticEventRepository.swift`
- Create: `Packages/ThermikCore/Tests/ThermikCoreTests/DiagnosticEventRepositoryTests.swift`
- Modify: `Packages/ThermikCore/Sources/ThermikCore/Diagnostics/DiagnosticsEngine.swift` for a token-based persisted-event Markdown renderer

**Interfaces:**
- Consumes: reviewed `BinarySegmentStore`, `BinarySegmentRecord`, `AppEventPayload`, `DiagnosticsEngine.redact`.
- Produces:
  - `PersistentDiagnosticEvent(date: Date, token: String)` with Sendable/Equatable values.
  - `DiagnosticEventSanitizer.token(for: AppEventPayload) -> String?`; `.error(String)` returns only `error`, never its contents.
  - `DiagnosticEventRepository(directory: URL, now: @Sendable () -> Date)` with `append(_ events:)`, `events()`, `flush()`, `usage()`, `deleteAll()`.
  - Default policy exactly 5,000,000 bytes/72 hours/1,000,000-byte target segments.
  - `DiagnosticsEngine.persistedEventsMarkdown(_ events: [PersistentDiagnosticEvent], limit: Int) -> String`.

- [ ] **Step 1: Write failing sanitizer/codec/repository tests**

Cover every AppEventPayload case, generic error dropping, paths/serials/UUID/host/home redaction, token length/control-character bounds, non-finite dates, round-trip/reopen, chronological order, default policy, retention/cap and deletion. Use real binary segments in temporary directories.

- [ ] **Step 2: Run focused tests to verify RED**

Run: `swift test --package-path Packages/ThermikCore --filter DiagnosticEvent`
Expected: FAIL because diagnostic persistence types are absent.

- [ ] **Step 3: Implement the allowlisted sanitizer and binary codec**

Build tokens from structured payload fields rather than persisting arbitrary `csvToken` error text. Persist bounded UTF-8 tokens as record payloads with the outer timestamp. No display names or free-form diagnostics are added. Unknown/invalid records are skipped according to the reviewed segment rules.

- [ ] **Step 4: Implement repository and report rendering**

Use one actor repository around the shared store. Render persisted events as a distinct `Diagnostic event history` Markdown section using the existing ISO/redaction conventions; do not change the existing `eventsMarkdown` or default report section.

- [ ] **Step 5: Run focused tests**

Run: `swift test --package-path Packages/ThermikCore --filter DiagnosticEvent`
Expected: all diagnostic repository/sanitizer tests PASS.

---

### Task 2: Opt-In Recorder, Settings and Explicit Report Inclusion

**Files:**
- Create: `App/Logging/DiagnosticEventService.swift`
- Modify: `App/Stores/EventLogStore.swift`
- Modify: `App/Stores/SettingsStore.swift` for `diagnosticHistoryEnabled` (absent = false, immediate transition callback, reset included)
- Modify: `App/Stores/DiagnosticsStore.swift`
- Modify: `App/AppEnvironment.swift`
- Modify: `App/AppDelegate.swift`
- Modify: `App/Shared/EnvironmentInjection.swift`
- Modify: `App/MainWindow/Diagnostics/DiagnosticsPage.swift`
- Modify: `App/MainWindow/Shared/LoggingSettingsSection.swift`
- Create: `App/Stores/DiagnosticEventLocation.swift` or a shared demo-storage equivalent
- Create: `AppTests/DiagnosticEventServiceTests.swift`
- Modify: `project.yml` for focused test sources
- Modify: `App/Resources/L10n/*.json` and generated Localizable catalog

**Interfaces:**
- Consumes: Task 1 repository/event model and existing EventLogStore/DiagnosticsStore/UI.
- Produces:
  - `DiagnosticEventService.record(payload: AppEventPayload, date: Date)`, `events() async`, `usage() async`, `deleteSavedEvents() async`, `flush()`, `closeBlocking(timeout:)`.
  - `DiagnosticsStore.makeReportWithEventHistory() async throws -> String`; existing `makeReport()` remains unchanged.
  - `EventLogStore.onRecord` observation that does not alter its current in-memory/CSV behavior.

- [ ] **Step 1: Write failing service tests**

Cover absent-default false, no directory/write while off, no backfill when enabled, only post-enable sanitized events persisted, no-write-after-disable without another event, routine batching, prompt safety/helper append, bounded close and timeout invalidation, explicit report inclusion/exclusion, deletion and actual usage. Use controlled repository doubles plus at least one real temporary-directory integration test.

- [ ] **Step 2: Run focused AppTests to verify RED**

Run the new `DiagnosticEventServiceTests` through `xcodebuild test`. Expected: FAIL because the service/setting/report path is absent.

- [ ] **Step 3: Implement consent-aware event recording**

Attach one EventLogStore observer in composition. While off, record only in memory as today. Enabling starts with an empty persistence session and never drains existing events. Use a generation/state transition checked immediately before repository append; disable and timed-out close invalidate queued writes. Routine events batch for five seconds; safety/helper/error codes may append promptly without free-form text.

- [ ] **Step 4: Wire lifecycle, settings and report action**

Create one service in AppEnvironment with production/demo-specific isolated directories, close it after fan release on bounded quit and flush on sleep. Add Settings > Logging controls for default-off diagnostic history, actual 5 MB/72-hour usage and confirmed deletion. Add a separate busy-aware `Copy Report with Event History` action; Copy/Save default report never loads persisted history.

- [ ] **Step 5: Localize and verify default-off behavior**

Add English/Russian strings through fragments and regenerate through the normal build. Run focused tests and full AppTests. In isolated demo, prove fresh default execution creates no DiagnosticEvents directory even when in-memory events/errors exist; enabling records only later events and relaunch makes them available only to the explicit report action. Clean up only task-created fixtures.

---

### Task 3: Self-Metrics, Tick Budgets, Diagnostics UI and Verification

**Files:**
- Create: `Packages/ThermikCore/Sources/ThermikCore/System/SelfMetrics.swift`
- Create: `Packages/ThermikCore/Tests/ThermikCoreTests/SelfMetricsTests.swift`
- Create: `App/Stores/PerformanceStore.swift`
- Modify: `App/Runtime/SamplingCoordinator.swift`
- Modify: `App/Stores/TemperatureHistoryService.swift` for in-memory batch/byte/error counters only
- Modify: `Packages/ThermikCore/Sources/ThermikCore/Persistence/BinarySegmentStore.swift` and `Packages/ThermikCore/Sources/ThermikCore/History/TemperatureHistoryRepository.swift` to return actual newly written byte counts through a discardable result
- Modify: `App/AppEnvironment.swift`
- Modify: `App/Shared/EnvironmentInjection.swift`
- Create: `App/MainWindow/Diagnostics/SelfPerformanceCard.swift`
- Modify: `App/MainWindow/Diagnostics/DiagnosticsPage.swift`
- Modify: `Packages/ThermikCore/Sources/ThermikProbe/Probe+System.swift`
- Create: `AppTests/PerformanceStoreTests.swift`
- Modify: `project.yml`, localization fragments, `README.md`, `README.ru.md`, `docs/development.md`

**Interfaces:**
- Consumes: existing sampling timings, TemperatureHistoryService lifecycle/counters, Darwin process/task APIs and Diagnostics UI.
- Produces:
  - `SelfMetricsSnapshot(cpuPercent: Double?, memoryBytes: UInt64?)` and a stateful `SelfMetricsSampler.sample(at:)`.
  - Bounded `PerformanceStore.recordTick(sampleMilliseconds:consumerMilliseconds:sensorCount:interval:at:)`, rolling p50/p95/max, current CPU/memory and history write counters.
  - Diagnostics `Thermik itself` card and probe `system self`/bench self-metrics output.

- [ ] **Step 1: Write failing self-metric and rolling-window tests**

Cover CPU delta normalization against one core, first/baseline behavior, nonfinite/negative delta rejection, memory footprint read through a testable low-level port, bounded rolling capacity, exact p50/p95/max, clock rollback reset and self-read cadence no more than once per ten seconds.

- [ ] **Step 2: Run tests to verify RED**

Run: `swift test --package-path Packages/ThermikCore --filter SelfMetrics` and the focused PerformanceStore AppTests. Expected: FAIL because the readers/store are absent.

- [ ] **Step 3: Implement lightweight self-metrics and rolling instrumentation**

Read self `proc_pid_rusage` and `task_info` memory through small Darwin adapters. Record existing scheduler sample/consumer durations; no additional hardware reader is introduced. Sample self-metrics at most once per ten seconds, keep bounded rolling windows and expose only in-memory counters. History byte counters use measured successful append results; no performance file is created.

- [ ] **Step 4: Add Diagnostics card and probe output**

Show current CPU/memory, tick sample/consumer p50/p95/max, sensor count/cadence and history batch/byte/error counters. Display the 10 ms consumer-p95 target as informational, not a universal hardware-independent alert. Add read-only `thermik-probe system self` and include self-metrics in the existing bench output without writing logs.

- [ ] **Step 5: Update localization/documentation and run final verification**

Document default-off diagnostic history, explicit report consent, redaction/limits, self-metrics memory-only behavior and local resource-budget scenarios. Run:
```sh
swift test --package-path Packages/ThermikCore
scripts/lib/selftest.sh
scripts/tests/run.sh
scripts/lib/build.sh Debug
xcodebuild test -project Thermik.xcodeproj -scheme Thermik -destination 'platform=macOS' -only-testing:ThermikTests
python3 scripts/lib/swift-function-inventory.py
git diff --check
```
Expected: all PASS, zero function-length violations. Demo/default-off evidence comes from Task 2; do not claim visual/real-hardware verification without performing it.
