# Global function-length refactoring design

## Intent and success criterion

Apply the updated clean-architecture rules globally to all Swift source files in App, Helper, Packages/ThermikCore (Sources and Tests), and scripts. The starting inventory contains 1,439 functions in 149 files, with 373 functions over 10 physical body lines in 109 files. Success is zero such functions, including every helper added during the work.

## Approach

Partition the 109 affected files into 18 disjoint implementation packages. Each package must preserve public behavior and bring every function in its files to at most 10 physical body lines using named operations, extraction, early returns, and composition. The package is complete only after the structural checker reports no violations in its files and the relevant build/tests pass. Every package receives an independent read-only review; the entire diff receives a final review.

## Constraints

- Preserve observable behavior, public contracts, safety invariants, wire formats, persistence keys, concurrency semantics, and hardware operation order.
- No boolean-mode parameters, implementation inheritance tricks, new dependencies, or new architectural folders.
- Do not compress multiple statements onto one line merely to satisfy the metric.
- Preserve meaningful hardware, safety, concurrency, security, and attribution comments.
- Run relevant tests per package and the full suite at the end: fan/helper/alerts/diagnostics/log self-checks, update tests, script tests, Debug build, and demo sampling.
- No commits, pushes, real SMC writes, privileged-helper installation, or changes outside the assigned files and plan workspace.

## Alternatives

A single whole-tree rewrite was rejected as unreviewable. Limiting the work to new code or previous slices was explicitly rejected by the user. Disjoint packages provide global coverage with reviewable boundaries.
