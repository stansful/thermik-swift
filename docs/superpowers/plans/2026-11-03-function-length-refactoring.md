# Function-Length Refactoring Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Bring the previous refactoring slices into compliance with the new 10-line function limit while preserving behavior.

**Architecture:** Decompose orchestration into named steps, keeping policies and postconditions in their existing modules. Do not change public contracts.

**Tech Stack:** Swift 6, existing `thermik-probe` self-checks, Xcode build.

**Spec:** `docs/superpowers/specs/2026-11-03-function-length-refactoring-design.md`

## Global Constraints

- Every target and added function body is at most 10 physical lines.
- Preserve public APIs, operation order, retry behavior, SMC writes, sampling predicates, and export bytes.
- No commits, hardware writes, helper installation, dependencies, or unrelated rewrites.

## Review Focus

- Fan restore retries and marker cleanup must remain identical; run all 116 fan and 66 helper scenarios.
- CSV/JSON output must preserve formatting; inspect the transformation and run CSV self-checks plus app/demo compilation.
- Sampling options must retain their previous predicates and schedules; run demo ticks and inspect request construction.

### Task 1: Fan restore decomposition

- [ ] Run the structural check for `performRelease` and `completeRevertLocked`; confirm RED (>10 lines).
- [ ] Split retry, fan mode, force-bit, Ftst, state-reset, and revert-bookkeeping steps into named helpers of at most 10 lines.
- [ ] Run `scripts/lib/selftest.sh`; require helper 66/66, fans 116/116, and all other checks green.

### Task 2: History export decomposition

- [ ] Confirm RED for `exportCSV` and `exportJSON`.
- [ ] Extract row collection, row rendering, JSON model construction, and encoding helpers without changing format details.
- [ ] Run the structural check and full Debug build; require GREEN and no warnings.

### Task 3: Sampling decomposition

- [ ] Confirm RED for `systemRequest` and `SystemSampler.sample`.
- [ ] Extract named scheduling predicates and optional-reader steps, preserving every condition and default.
- [ ] Run self-checks, update tests, full Debug build, and demo sampling; require valid ticks and clean termination.

### Task 4: Final review

- [ ] Run `scripts/tests/run.sh`, `git diff --check`, and the complete structural check.
- [ ] Request an independent read-only review of the complete diff; fix any Critical/Important findings and rerun relevant checks.
- [ ] Inspect `git status --short`, remove temporary artifacts created by this pass, and leave the work uncommitted.
