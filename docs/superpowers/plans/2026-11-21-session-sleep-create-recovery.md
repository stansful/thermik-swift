# Session Sleep/Create Recovery Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make explicit retry after sleep-timeout during an unresolved session create clear stale submission state and finish exactly one reconciled session.

**Architecture:** Use the existing session generation/lifecycle and repository reconciliation. Do not change the state machine, storage schema or comparison.

**Tech Stack:** Swift 6, XCTest, existing ThermalSessionStore command pump.

**Spec:** `docs/superpowers/specs/2026-11-20-reliability-history-sessions-design.md` and thermal-sessions final-review finding.

## Global Constraints

- No commits/index writes, dependencies, CI edits, real hardware/helper/installed-app/UI operations or subagents beyond the assigned implementer/reviewer.
- Preserve consent, bounded close/sleep, idempotent repository operations and all previous fixes.
- New/touched functions at most ten body lines.

## Review Focus

- Old create resolving after sleep timeout must not clear current retry state or submit against the old generation.
- Retry must reuse/reconcile one session, finish capture and resume only allowed work.

---

### Task 1: Reset Stale Session Start on Sleep Timeout

**Files:**
- Modify: `App/Stores/ThermalSessionStore.swift`
- Test: `AppTests/ThermalSessionStoreTests.swift`

**Interfaces:**
- Consumes: existing `sleepBlocking(timeout:)`, `retryWriting()`, pending-start and repository reconciliation APIs.
- Produces: timeout invalidation also releases stale start-in-flight state; no new public API.

- [ ] **Step 1: Write the failing regression**

Gate create so it remains unresolved when `sleepBlocking` times out. Release the old create only after timeout, invoke explicit retry and require one reconciled session, successful finish/continuation, no duplicate session and no stale submission flag. Add normal established-session timeout as a control if needed.

- [ ] **Step 2: Run focused test to verify RED**

Run the new test through `xcodebuild test -only-testing:ThermikTests/ThermalSessionStoreTests/...`. Expected: retry does not finish because `startInFlight` remains true.

- [ ] **Step 3: Implement stale-start invalidation**

Clear/rebuild start-submission state when sleep work is invalidated, while keeping pending start/samples and existing generation checks. Preserve write suspension until explicit retry and do not create a background retry.

- [ ] **Step 4: Verify**

Run focused store tests, full test scheme, Debug build, function inventory/tests and `git diff --check`. Expected all PASS/zero violations.

- [ ] **Step 5: Report**

Record exact RED/GREEN commands/output, changed files and remaining actual-sleep/UI/hardware limits.
