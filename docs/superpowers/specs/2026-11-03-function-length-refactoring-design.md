# Function-length refactoring design

## Intent

Apply the updated clean-architecture rules to the previous refactoring slices without changing behavior: every new and rewritten function body must fit within 10 physical lines, and control flow should avoid cascading nesting.

## Scope

- Fan restore: `FanWriteSequencer.performRelease` and `HelperService.completeRevertLocked`.
- History export: `HistoryStore.exportCSV` and `exportJSON`.
- Sampling: `SamplingCoordinator.systemRequest` and `SystemSampler.sample`.

Other historical long functions are outside this pass; a whole-project mechanical rewrite would be unsafe and is not required by the task.

## Approach

Use named steps and small strategies instead of flag-driven helpers. Preserve operation order, retries, SMC writes, marker handling, timestamps, output bytes, sampling predicates, and public signatures. No new dependencies, architectural folders, commits, hardware writes, or helper installation.

Alternatives considered: rewriting every function over 10 lines (rejected as high-risk churn), or applying the rule only to new code (rejected because it would leave the previous refactoring slices non-compliant).

## Verification

A structural RED/GREEN check covers every target and added helper. Existing fan/helper/CSV self-checks, update tests, script tests, full Debug build, and demo sampling verify behavior. An independent reviewer checks the final diff and the 10-line limit.
