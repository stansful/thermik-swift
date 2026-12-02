# Deferred Polish Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Complete the three deferred nonblocking improvements: coalesce identical persistent history reads, localize profile failures in App Intents, and verify production intent startup composition.

**Architecture:** `PersistentHistoryQueryCache` shares only view-load tasks keyed by sensor/window/revision while preserving fresh export reads. `ProfileError` adopts the existing localized intent-error contract. The real demo `AppEnvironment` and `SensorStore` drive `ThermikIntents.environment()` readiness without hardware.

**Tech Stack:** Swift 6, XCTest, AppIntents, existing production stores and mock/demo hardware only.

**Spec:** `docs/superpowers/specs/2026-11-20-reliability-history-sessions-design.md` and final-review deferred minors.

## Global Constraints

- No commits/index writes, dependencies, CI edits, real SMC/helper/launchd/login-item operations or installed-app interaction.
- New/touched functions at most ten body lines; no boolean mode parameters or if/else-if chains.
- Fresh exports remain non-retaining and are not coalesced into the view cache.
- A stale/revised query must never be joined or overwrite newer cached data.
- Tests are written and observed failing before production changes, with real components and controlled I/O gates.

## Review Focus

- Two simultaneous identical view loads must produce one repository read; a later revision must start a new read.
- Missing/deleted profile errors must expose the same localized explanation through the intent error contract.
- Intent environment must not return before first sensor tick and must return the actual production environment afterward.

---

### Task 1: Coalesce Persistent View Queries

**Files:**
- Modify: `App/Stores/PersistentHistoryQueryCache.swift`
- Test: `AppTests/PersistentHistoryQueryCacheTests.swift`

**Interfaces:**
- Preserve `load/fresh` signatures, eight-entry cache bound and invalidation semantics. Share only `load` tasks keyed by `(SeriesID, HistoryWindow, revision)`.

- [ ] **Step 1: Write failing in-flight tests**

Add a gated repository: two concurrent identical `load` calls must produce one read and identical results. A revision change while the first read is blocked must cause a second read and prevent the old result populating the new cache. `fresh` must remain an independent non-retaining read.

- [ ] **Step 2: Run tests to verify RED**

Run `xcodebuild test ... -only-testing:ThermikTests/PersistentHistoryQueryCacheTests`. Expected: first two callers trigger two reads; stale-result behavior is asserted independently.

- [ ] **Step 3: Implement revision-aware task sharing**

Share the in-flight task, remove it on success/error/cancel, and retain results only when their captured revision is still current. Do not change `fresh` or public merge behavior.

- [ ] **Step 4: Verify focused and full tests**

Run focused cache tests and full test scheme. Expected all PASS; duplicate Inspector/HistoryChartPanel UI code requires no change.

---

### Task 2: Localize Profile Errors in App Intents

**Files:**
- Modify: `App/Profiles/ProfileModels.swift` or a small Profiles error-presentation file
- Modify: `App/Shared/Display+Strings.swift`
- Test: `AppTests/ProfileApplicationTests.swift`
- Modify: `App/Resources/L10n/profiles.json` and generated catalog only if new source strings are required

**Interfaces:**
- `ProfileError` conforms to `CustomLocalizedStringResourceConvertible`, reusing the existing Settings wording. `ApplyThermikProfileIntent` continues throwing the same typed errors.

- [ ] **Step 1: Write failing localized-error tests**

Assert `localizedStringResource` exists and the non-English `settingsMessage` used by Settings has meaningful text for stale-profile, missing-sensor, fanless, unavailable and foreign-controller errors. Verify the intent still rejects without mutation.

- [ ] **Step 2: Run focused tests to verify RED**

Expected: `ProfileError` lacks `localizedStringResource`.

- [ ] **Step 3: Implement the existing error contract**

Map each case to the existing localized wording without duplicating a second independent English/Russian copy. Preserve `Equatable`, `Sendable` and apply behavior.

- [ ] **Step 4: Verify**

Run profile tests and full scheme/build. Expected all PASS and no untranslated new key.

---

### Task 3: Production Intent Startup Regression

**Files:**
- Test: `AppTests/ProfileApplicationTests.swift` or `AppTests/IntentStartupTests.swift`
- Modify: `project.yml` only if a new test file/target is required
- Modify production code only if the test exposes a concrete defect in `ThermikIntents.environment()`

**Interfaces:**
- Use real `AppEnvironment(demo: true)` composition and real `SensorStore.consume` to set readiness. No helper/SMC/real settings writes.

- [ ] **Step 1: Write the failing readiness test**

Start `ThermikIntents.environment()` with the real demo environment but no sensor tick. Assert it does not complete within a short controlled window, then deliver an empty synthetic tick through the real SensorStore and assert the awaited environment is the same instance. Add a second check that an already-ready environment returns immediately.

- [ ] **Step 2: Run test to verify RED**

Expected: if startup behavior already works, document this as a missing characterization test and use a temporary guarded seam to show the test can fail when readiness is not required. Do not weaken production behavior to create a failure.

- [ ] **Step 3: Implement only a demonstrated defect**

If the test proves current behavior, no production change is made. If it exposes a real wait/fallback bug, write the minimal correction using the existing five-second/100-ms policy and test both timeout and readiness.

- [ ] **Step 4: Verify**

Run the new regression, full test scheme and Debug build. Expected PASS without real hardware or persistent demo side effects; remove only task-created temporary state.

---

### Final Verification

- Run `swift test --package-path Packages/ThermikCore`, `scripts/lib/selftest.sh`, `scripts/tests/run.sh`, `scripts/lib/build.sh Debug`, the full Xcode test scheme, function inventory/tests and `git diff --check`.
- Integrate the reviewed worktree files back into the main workspace and repeat the standard build/test verification there.
