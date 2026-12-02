# History Storage Follow-up Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the remaining sparse-chart gap, crash-interrupted rewrite cleanup and deletion-measurement defects in persistent temperature history.

**Architecture:** Use the existing chart presentation splitter, binary segment ownership/startup policy and serial deletion result. Do not broaden storage features or redesign the history stack.

**Tech Stack:** Swift 6, Swift Testing/XCTest, Foundation, existing Thermik history/chart code.

**Spec:** `docs/superpowers/specs/2026-11-20-reliability-history-sessions-design.md` plus `docs/superpowers/plans/2026-11-20-persistent-temperature-history.md`

## Global Constraints

- No commits/index writes, dependencies, CI edits, real hardware/helper operations or installed-app interaction.
- Preserve 100,000,000-byte/30-day limits, valid data, ownership/symlink safety and default-on temperature-only persistence.
- New/touched functions at most ten body lines; final inventory zero violations.
- Duplicate inspector-query coalescing (M5) remains deferred.

## Review Focus

- Two distant samples and a three-sample outlier gap must split both line and area; normal regular samples remain joined.
- A stale owned rewrite temp must be cleaned/counted without following symlinks or deleting unrelated files.
- Post-delete usage failure must not turn actual deletion into zero-byte success.

---

### Task 1: Sparse Gaps and Storage Cleanup Corrections

**Files:**
- Modify: `App/Stores/HistoryStore.swift` and/or `App/MainWindow/Shared/HistoryChartPresentation.swift`
- Modify: `App/DesignSystem/ThermikCharts.swift` only if the current segment consumers need adjustment
- Modify: `Packages/ThermikCore/Sources/ThermikCore/Persistence/BinarySegmentStore.swift`
- Modify: `App/Stores/TemperatureHistoryService.swift`
- Modify: `App/MainWindow/Shared/LoggingSettingsSection.swift` only if result presentation needs adjustment
- Test: `AppTests/PersistentHistoryPresentationTests.swift`
- Test: `Packages/ThermikCore/Tests/ThermikCoreTests/BinarySegmentStoreTests.swift`
- Test: `AppTests/TemperatureHistoryServiceTests.swift`

**Interfaces:**
- Consumes: existing reviewed history/store APIs and final-fix behavior.
- Produces: gap segmentation correct for two/three/sparse samples; startup cleanup of owned stale rewrite temporaries; typed deletion result whose measured removed bytes remain truthful when post-delete usage is unavailable.

- [ ] **Step 1: Write failing regressions**

Add two-point distant and three-point outlier-gap tests for both line/area consumers, plus regular-spacing control data. Add a stale `.rewrite-*.tmp` startup test with cap/usage assertions and symlink/unrelated-file controls. Add a deletion test where actual deletion succeeds but the following usage measurement fails; result must not report zero bytes/success ambiguity.

- [ ] **Step 2: Run focused tests to verify RED**

Run the specific new AppTests and BinarySegmentStoreTests. Expected: each new regression fails for the stated behavior before the fix.

- [ ] **Step 3: Implement sparse-aware gap segmentation**

Use an explicit maximum expected spacing derived from the displayed range/resolution in addition to the existing relative-gap rule; do not let a single huge gap become its own median justification. Preserve genuine samples and split both line and area paths. Document the chosen threshold through the test values.

- [ ] **Step 4: Implement crash-safe temp cleanup and truthful deletion results**

At first store operation, remove only owned regular stale rewrite temporaries without following symlinks; include them in safety/cap accounting until removed. Keep atomic replacement behavior. Make deletion return measured bytes actually removed by the serial delete operation, or otherwise distinguish successful deletion from a later measurement error without reporting zero freed for a known nonempty store.

- [ ] **Step 5: Run focused and final verification**

Run the new tests, full package tests, full AppTests, `scripts/lib/selftest.sh`, `scripts/lib/build.sh Debug`, function inventory/tests and `git diff --check`. Expected: all PASS and zero function-length violations.

- [ ] **Step 6: Report evidence**

Write implementation, exact RED/GREEN commands/results, files and remaining visual/hardware limits to the task report. No demo/UI reruns are required unless presentation code changes beyond the tested splitter.
