# Diagnostic Recovery Ordering Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Prevent stale write-success notifications from clearing a later diagnostic-storage failure or hiding its explicit retry path.

**Architecture:** Keep pump suspension authoritative and distinguish ordinary append success from successful explicit retry. Preserve all other reviewed diagnostic behavior.

**Tech Stack:** Swift 6, XCTest, existing DiagnosticEventService command pump.

**Spec:** `docs/superpowers/specs/2026-11-20-reliability-history-sessions-design.md` and diagnostics plan final-review finding.

## Global Constraints

- No commits/index writes, dependencies, CI edits, real hardware/helper/installed-app operations or subagents beyond the assigned implementer/reviewer.
- Default-off consent, redaction, bounded pending events, bounded close and all previous fixes remain unchanged.
- New/touched functions at most ten body lines.

## Review Focus

- Success notice queued before a failure must not clear the later suspension even when delivered last.
- Only successful explicit retry may clear suspension; a failed retry leaves it active.

---

### Task 1: Sequence Diagnostic Recovery Notifications

**Files:**
- Modify: `App/Logging/DiagnosticEventService.swift`
- Test: `AppTests/DiagnosticEventServiceTests.swift`

**Interfaces:**
- Consumes: existing pump notices and `retryAfterWriteFailure()` API.
- Produces: a retry-specific completion signal or equivalent sequenced state reconciliation; ordinary `.wrote` never clears a failure.

- [ ] **Step 1: Write failing ordering regressions**

Add deterministic tests for success A queued before failure B but delivered after B, requiring suspension and Retry to remain available; and failed explicit retry leaving suspension active. Successful explicit retry must clear it only after the pump confirms recovery.

- [ ] **Step 2: Run focused tests to verify RED**

Run `xcodebuild test ... -only-testing:ThermikTests/DiagnosticEventServiceTests`. Expected: the stale-success ordering test fails on the current implementation.

- [ ] **Step 3: Implement retry-specific recovery**

Remove recovery from ordinary write success. Add a distinct retry-success notice or compare a sequenced pump generation so stale notices cannot clear newer failure state. Preserve UI/error/report behavior and ten-body-line functions.

- [ ] **Step 4: Verify**

Run focused tests, full test scheme, Debug build, function inventory/tests and `git diff --check`. Expected: all PASS; no new violations.

- [ ] **Step 5: Report**

Record exact RED/GREEN commands/results, changed files and remaining real-disk/UI/hardware limitations in the task report.
