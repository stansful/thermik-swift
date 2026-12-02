# Persistent Temperature History Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add default-on, 100 MB-bounded persistent temperature history with binary segments, restored long-range graphs and asynchronous export without increasing ambient sensor sampling.

**Architecture:** A feature-agnostic binary segment actor owns framing, append, recovery and retention. Temperature-owned codecs/aggregation sit above it; `HistoryStore` merges bounded background query results with its existing live rings. Composition roots inject storage and lifecycle; SwiftUI never performs file I/O.

**Tech Stack:** Swift 6, Foundation, Swift Testing, existing `HistoryStore`, custom SwiftUI charts, binary `Data`, no external storage library.

**Spec:** `docs/superpowers/specs/2026-11-20-reliability-history-sessions-design.md` (Binary storage + Slice 2)

## Global Constraints

- Temperature persistence defaults ON; every other persistent log remains OFF by default.
- Only temperature sensors and temperature aggregates persist. Fan RPM, power, usage, pressure, processes and events remain in memory by default.
- Hard temperature-store cap: 100,000,000 bytes; maximum age: 30 days; persisted resolution: one-minute min/avg/max/count buckets.
- No new sensor requests for history; record only values already requested by existing consumers and preserve gaps.
- Batch appends once per minute; bounded flush on sleep/quit; no per-record `fsync` and no main-actor file I/O.
- Do not hydrate the full store into memory; bound persistent query caches and invalidate them on writes/deletion.
- Disabling persistence stops writes but retains readable saved data; deletion requires explicit confirmation. Reset Settings does not delete data.
- Preserve existing CSV/JSON export formats and current in-memory behavior for non-temperature series.
- No CI changes, commits, index writes, new dependencies, real SMC writes or privileged operations.
- New/touched functions have at most ten body lines; no boolean mode parameters or if/else-if chains.
- Reuse the existing detached worktree and leave the real installed Thermik process/settings untouched.

## Review Focus

- A truncated/corrupt active segment must preserve its valid prefix, rotate safely and never crash a launch; Task 1 owns `testDamagedActiveSegmentReadsValidPrefixAndRotates`.
- Cap enforcement must include active/metadata bytes and delete only Thermik-owned sealed segments, never symlinks/unrelated files; Task 1 owns exact scaled-cap tests.
- Backward wall-clock movement, sleep gaps and overlapping persisted/live buckets must not stall or double-count history; Tasks 2–3 own pure regression tests.
- Selecting 30 days for a sensor with sparse/no data must show a real gap/empty state rather than zeros; Task 3 owns sparse-merge tests and Task 4 owns chart verification.
- A fresh default demo run must create only temperature-history data, while black-box/session/CSV paths remain absent; Task 4 owns the isolated end-to-end check.

---

### Task 1: Binary Segment Storage

**Files:**
- Create: `Packages/ThermikCore/Sources/ThermikCore/Persistence/BinaryDataCoding.swift`
- Create: `Packages/ThermikCore/Sources/ThermikCore/Persistence/BinarySegmentFormat.swift`
- Create: `Packages/ThermikCore/Sources/ThermikCore/Persistence/BinarySegmentStore.swift`
- Create: `Packages/ThermikCore/Tests/ThermikCoreTests/BinarySegmentStoreTests.swift`

**Interfaces:**
- Consumes: Foundation only and the existing `ThermikCoreTests` target.
- Produces:
  - `BinarySegmentRecord(timestamp: Date, kind: UInt32, payload: Data)` with Equatable/Sendable values.
  - `SegmentPolicy(storeKind: UInt32, formatVersion: UInt16, maxBytes: Int, targetSegmentBytes: Int, maxAge: TimeInterval?)`.
  - `BinarySegmentStore(directory: URL, policy: SegmentPolicy, now: @Sendable () -> Date)` as an actor.
  - `append(_ records: [BinarySegmentRecord]) async throws`, `read(from: Date?, to: Date?) async throws -> [BinarySegmentRecord]`, `flush() async throws`, `usage() async throws -> Int`, `deleteAll() async throws`.
  - Header/record framing includes magic, store kind, version, timestamps, payload length and CRC-32; numeric fields are little-endian. Init performs no I/O; reading an absent directory returns empty without creating it.

- [ ] **Step 1: Write failing storage tests**

Cover round-trip records, exact little-endian fixtures, CRC/length rejection, unknown store/version, valid-prefix recovery from a partial tail, damaged-active rotation, absent-directory read, append/reopen, age pruning, scaled cap rotation/deletion, actual usage, deletion and symlink/unrelated-file refusal. `testDamagedActiveSegmentReadsValidPrefixAndRotates` must prove a later append creates a new segment instead of modifying the damaged tail.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path Packages/ThermikCore --filter BinarySegmentStoreTests`
Expected: FAIL because the persistence types are absent.

- [ ] **Step 3: Implement bounded coding and segment framing**

Implement checked little-endian Data append/read helpers, CRC-32 and bounded length decoding. Reject impossible lengths before allocation. A bad record ends that segment's readable prefix; other segments remain usable. Keep business payload meaning out of the framing layer.

- [ ] **Step 4: Implement actor append/read/lifecycle and retention**

Create directories/files only on append. Rotate before crossing target segment size, enforce age and total byte cap using measured file sizes, and delete oldest sealed owned segments only after a successful new write. `flush` synchronizes the active file; `deleteAll` removes only known owned segment files. Reads run inside the actor and select possible segments by time metadata before decoding/filtering records.

- [ ] **Step 5: Run focused tests**

Run: `swift test --package-path Packages/ThermikCore --filter BinarySegmentStoreTests`
Expected: all storage tests PASS with no filesystem leftovers outside test temporary directories.

---

### Task 2: Temperature Codec, Repository and One-Minute Recorder

**Files:**
- Create: `Packages/ThermikCore/Sources/ThermikCore/History/TemperatureHistoryModels.swift`
- Create: `Packages/ThermikCore/Sources/ThermikCore/History/TemperatureHistoryCodec.swift`
- Create: `Packages/ThermikCore/Sources/ThermikCore/History/TemperatureHistoryRepository.swift`
- Create: `Packages/ThermikCore/Sources/ThermikCore/History/TemperatureHistoryAccumulator.swift`
- Create: `Packages/ThermikCore/Tests/ThermikCoreTests/TemperatureHistoryRepositoryTests.swift`
- Create: `App/Stores/TemperatureHistoryService.swift`
- Modify: `App/Stores/SettingsStore.swift` for `temperatureHistoryEnabled` (key absent = true, included in reset keys)

**Interfaces:**
- Consumes: Task 1 store; existing `SeriesID`, `SensorID`, `Tick`, `TickConsumer`, `SettingsStore`, `SensorStore` and `EventLogStore`.
- Produces:
  - `TemperatureBucket(series: SeriesID, start: Date, min: Float, avg: Float, max: Float, count: UInt32)`.
  - `TemperatureHistoryRepository(directory: URL, now: @Sendable () -> Date)` with `append`, `buckets(for: [SeriesID], from: Date, to: Date)`, `flush`, `usage`, `deleteAll`; default policy is exactly 100,000,000 bytes/30 days/4,000,000-byte target segments.
  - `TemperatureHistoryAccumulator.record(_ values: [SeriesID: Double], at: Date)` and `takeCompletedBuckets(before: Date)`.
  - `TemperatureHistoryService` as a `TickConsumer`; `flush()`, `closeBlocking(timeout:)`, `usage()`, `deleteSavedHistory()` and observable `lastError`/write revision for later UI attachment.

- [ ] **Step 1: Write failing temperature tests**

Test codec round trips, rejection of non-temperature `SeriesID`, min/avg/max/count aggregation, per-series isolation, finite-value filtering, partial-minute retention, wall-clock rollback reset, append/reopen queries, 30-day/100 MB policy values, sparse ranges and deletion. Repository integration uses Task 1's real store in temporary directories.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path Packages/ThermikCore --filter TemperatureHistory`
Expected: FAIL because temperature history types are absent.

- [ ] **Step 3: Implement temperature models, codec and repository**

Persist series definitions using stable `SeriesID.exportKey`; bucket records refer to compact per-segment numeric IDs. Decode keys back to sensor/aggregate IDs and ignore unknown future record kinds without losing other valid records. Repository rejects every non-sensor/non-aggregate series and never resolves display names into persisted keys.

- [ ] **Step 4: Implement the app recorder**

Consume smoothed sensor/aggregate values already present after `SensorStore`, aggregate by wall-clock minute and submit completed buckets asynchronously once per minute. The service exposes no sensor request set and adds no system/process readers. While `settings.temperatureHistoryEnabled` is false, no directory is created and pending records are dropped; existing data remains readable through the repository.

- [ ] **Step 5: Implement bounded lifecycle and failure reporting**

Flush on demand/sleep and use a bounded close on quit. A write error preserves live history, reports one in-memory event/unified-log error and suspends repeated failing writes until explicit retry/relaunch. Do not write arbitrary paths/user information into the persistent temperature records.

- [ ] **Step 6: Run focused tests and function inventory**

Run:
```sh
swift test --package-path Packages/ThermikCore --filter TemperatureHistory
python3 scripts/lib/swift-function-inventory.py
```
Expected: temperature tests PASS; no new function-length violation.

---

### Task 3: Persistent Read Model, Merge and Long Ranges

**Files:**
- Modify: `Packages/ThermikCore/Sources/ThermikCore/Model/HistoryModels.swift:5-35`
- Create: `Packages/ThermikCore/Sources/ThermikCore/History/TemperatureHistoryMerge.swift`
- Create: `Packages/ThermikCore/Tests/ThermikCoreTests/TemperatureHistoryMergeTests.swift`
- Modify: `App/Stores/HistoryStore.swift`
- Create: `App/Stores/PersistentHistoryQueryCache.swift`
- Modify: `App/AppEnvironment.swift`
- Modify: `App/AppDelegate.swift`
- Modify: `App/MainWindow/MainWindowRoot.swift` to adopt asynchronous export in the same task

**Interfaces:**
- Consumes: Task 2 repository/recorder and existing `HistoryStore` raw/10-second tiers.
- Produces:
  - `HistoryWindow.d7 = 604800` and `.d30 = 2592000`.
  - `TemperatureHistoryMerge` pure operations for samples, buckets and weighted stats using per-series persisted-through boundaries.
  - `HistoryStore.loadPersistent(ids: [SeriesID], window: HistoryWindow) async`, `persistentUsage() async`, `deleteSavedTemperatureHistory() async`.
  - Existing synchronous `samples/buckets/stats` return live data merged with completed cached queries; asynchronous `exportCSV/exportJSON` include the loaded persistent range.

- [ ] **Step 1: Write failing merge/range tests**

Cover restored-only data, live-only data, exact overlap boundary, multiple disjoint gaps, weighted average counts, min/max preservation, backward timestamps, empty/sparse 7/30-day ranges, non-temperature passthrough and cache invalidation after a new persistent write. Assert no duplicate minute is counted at the live boundary.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path Packages/ThermikCore --filter TemperatureHistoryMerge`
Expected: FAIL because merge operations/ranges are absent.

- [ ] **Step 3: Implement pure merge and window support**

Use each persisted bucket's end as the cut; live samples/buckets after that cut win and persistent records before it remain. Preserve true gaps and never synthesize zeros. Add d7/d30 and route them through the existing long-window revision/envelope path.

- [ ] **Step 4: Implement bounded background queries**

`PersistentHistoryQueryCache` keys by series/window, holds at most eight completed series-range results and invalidates on repository write/delete revision. File reads occur in the repository actor. `HistoryStore` publishes a persistent revision and merges cached results without blocking the main actor; a cold query returns live data until the async result arrives.

- [ ] **Step 5: Wire composition and lifecycle**

Create one repository/recorder in `AppEnvironment`, attach its query/write revisions to `HistoryStore`, and insert the recorder after live `HistoryStore` in the existing consumer order. Flush on sleep and close after sampling stops on quit, without delaying the existing mandatory fan release. In the same task, update `MainWindowRoot` to await the asynchronous export APIs, prevent duplicate export clicks and present errors so the app target continues to build.

- [ ] **Step 6: Run merge and package verification**

Run: `swift test --package-path Packages/ThermikCore`
Expected: all existing and new package tests PASS.

---

### Task 4: Graphs, Settings, Export, Localization and End-to-End Verification

**Files:**
- Modify: `App/MainWindow/Shared/HistoryChartPanel.swift`
- Modify: `App/MainWindow/Sensors/SensorInspector.swift`
- Modify: `App/MainWindow/MainWindowRoot.swift`
- Modify: `App/MainWindow/MainWindowModel.swift`
- Modify: `App/MainWindow/Shared/LoggingSettingsSection.swift`
- Modify: `App/DesignSystem/ThermikCharts.swift` for range titles/date axes
- Modify: `App/Shared/EnvironmentInjection.swift` only if the new service is not already reachable through `HistoryStore`
- Modify: `App/Resources/L10n/*.json` and generated `App/Resources/Localizable.xcstrings`
- Modify: `README.md`, `README.ru.md`, `docs/development.md`
- Create: `AppTests/PersistentHistoryPresentationTests.swift` only for testable presentation/merge helpers that do not require broad app fixtures

**Interfaces:**
- Consumes: Tasks 1–3 public storage/history APIs.
- Produces: default-on setting UI, actual usage/delete controls, d7/d30 temperature charts, asynchronous export and a demo-verifiable persistent history lifecycle.

- [ ] **Step 1: Add failing presentation/default checks**

Add focused tests for absent setting = true, explicit false surviving decode, 7/30-day labels and sparse/empty chart input behavior. If a SettingsStore test requires unrelated app sources, isolate the default policy in a small testable value rather than expanding the test target to the whole app.

Run the focused AppTests/package tests and record the expected RED result.

- [ ] **Step 2: Load and render persistent temperature queries**

`HistoryChartPanel` requests the displayed IDs/window with `.task`, redraws on persistent revision and uses envelope charts for h6/h24/d7/d30. Sensor range statistics request the same query. Non-temperature metric/fan charts keep live-only behavior. Long-range axis ticks include day/month where needed; accessibility descriptors receive the merged data.

- [ ] **Step 3: Add history settings and safe deletion**

In Logging settings, add a distinct Temperature History section above CSV: save switch (default true), actual usage of 100 MB, one-minute/30-day explanation and confirmed deletion. Disabling does not delete; deleting invalidates caches and reports actual freed storage. Reset Settings restores defaults without deleting files.

- [ ] **Step 4: Verify asynchronous export presentation**

Exercise the Task 3 export path for restored temperature data, duplicate-click prevention and error presentation. Preserve existing CSV/JSON schemas. Non-temperature columns continue to use live history only; missing values remain empty.

- [ ] **Step 5: Update comments, localization and documentation**

Replace statements that all history is memory-only. Document default-on temperature storage, exact 100 MB/30-day/one-minute limits, write batching, disable/delete semantics and the unchanged default-off CSV/black-box/session behavior. Generate the string catalog through the normal build script rather than editing it as source.

- [ ] **Step 6: Run full local verification**

Run:
```sh
swift test --package-path Packages/ThermikCore
scripts/lib/selftest.sh
scripts/tests/run.sh
scripts/lib/build.sh Debug
xcodebuild test -project Thermik.xcodeproj -scheme Thermik -destination 'platform=macOS' -only-testing:ThermikTests
python3 scripts/lib/swift-function-inventory.py
git diff --check
```

Expected: all tests/checks/build PASS and no new function-length violation.

- [ ] **Step 7: Exercise isolated demo persistence end to end**

Use a temporary demo-only app copy/identifier and isolated defaults, never the installed real Thermik. Launch fresh defaults, record demo temperatures, relaunch and verify restored graphs/export and actual disk usage. Verify only `TemperatureHistory` is created by default, no CSV/session/black-box files appear, disabling creates no new writes, deletion is explicit, and 7/30-day views do not block the main actor. Remove only task-created temporary fixtures/defaults afterward.

Expected: default-on temperature persistence survives relaunch within the fixed budget; all other persistent logs remain off. Report any UI or real-hardware limitation explicitly.
