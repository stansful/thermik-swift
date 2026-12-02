# Helper Recovery and Safe Maintenance Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Prove fan recovery under injected failures and make helper install/upgrade block control until release and postflight validation succeed.

**Architecture:** Add fault-injection controls to the existing mock/fake hardware and keep end-to-end scenarios in `thermik-probe`. Put app-independent maintenance sequencing in `ThermikCore`; let `HelperManager` own platform installation/connection state and `FanStore` stop/refrain from engine commands through the existing composition root.

**Tech Stack:** Swift 6, Swift Testing, Foundation, anonymous NSXPC, existing `MockFanController`, `FakeSMC`, `HelperService`, `FanHelperClient`.

**Spec:** `docs/superpowers/specs/2026-11-20-reliability-history-sessions-design.md`

## Global Constraints

- macOS 14+, Swift 6 strict concurrency; no new dependencies.
- No CI workflow changes, commits, pushes, real SMC writes, privileged installation or privileged rollback.
- Only the helper links `ThermikSMCWriter`; the app never gains an SMC write path.
- Preserve helper protocol version, launchd plist bytes, bundle identifiers and existing safety limits.
- Upgrade ends in Auto; never silently restore a previous Curve/Fixed/Max mode.
- A failed release or postflight check leaves fan control unavailable while monitoring remains operational.
- New and touched functions have at most ten body lines; no new boolean mode parameters or if/else-if chains.
- Existing untracked files under `docs/superpowers/` are not modified except this plan and its approved spec.

## Review Focus

- A late reply from a pre-upgrade manual command must not re-engage fans; Task 3 adds `AppTests/FanControlCoordinatorTests.swift` with a gated fake XPC client.
- A partially restored fan set must keep the recovery marker and retry; Task 1 adds `testPartialRestoreKeepsOwnershipAndMarker` through the probe scenario runner.
- A corrupt marker on Ftst hardware must recover without touching an unowned non-Ftst setup; Task 1 adds corrupt-marker cases for both profiles.
- Postflight must reject the right protocol with the wrong bundled build and any residual ownership; Task 2 adds separate failing tests for each condition.
- Sleep during a blocked Ftst unlock must not allow the delayed write to resurrect ownership after recovery; Task 1 adds `sleepDuringUnlockRestoresWithoutResurrectingOwnership`.

---

### Task 1: Recovery Fault Injection and End-to-End Scenarios

**Files:**
- Modify: `Packages/ThermikCore/Sources/ThermikSMCWriter/MockFanController.swift`
- Modify: `Packages/ThermikCore/Sources/ThermikSMCWriter/FakeSMC.swift`
- Modify: `Packages/ThermikCore/Sources/ThermikProbe/Probe+Helper.swift:150-216,622-631,706-810`
- Create: `Packages/ThermikCore/Sources/ThermikProbe/HelperRecoveryScenarios.swift`
- Modify: `Packages/ThermikCore/Sources/ThermikHelperCore/HelperService.swift` only if a scenario exposes a verified invariant violation

**Interfaces:**
- Consumes: existing `HelperService`, `RecoveryMarkerStore`, `MockFanController`, `FakeSMC`, anonymous XPC fixture and `HelperSelfTest.check(_:_:)`.
- Produces: `HelperRecoveryScenarios.runAll(work: String) async` for `HelperSelfTest.additionalChecks`; mock controls `simulatedManualFailures: [Int: Int]`, `simulatedAutomaticFailures: [Int: Int]`, `simulatedRestoreFailures: [Int: Int]`, where each count is consumed once per matching attempted operation.

- [ ] **Step 1: Add the failing recovery scenarios**

Create `HelperRecoveryScenarios` with these named checks:
- `partialRestoreKeepsOwnershipAndMarker`: fan 0 restores, fan 1 fails once; marker remains, fan 1 remains owned/manual, and the next forced restore clears both and removes the marker.
- `corruptMarkersRecoverOnlyOwnedSchemes`: truncated and malformed markers on an Ftst profile force recovery; no marker on a clean profile leaves the controller log empty.
- `manualWriteFailureDoesNotCreateOwnership`: an injected `setManual` error returns a typed error and leaves no owned fan or marker when no prior marker exists.
- `automaticWriteFailureKeepsMarkerUntilRestore`: an injected `setAutomatic` error does not drop ownership/marker; reset/retry completes recovery.
- `sleepDuringUnlockRestoresWithoutResurrectingOwnership`: use a blocked mock unlock, trigger sleep while it is blocked, and assert the final state is System with no live lease or marker after the delayed operation unwinds.
- `foreignControllerDuringRecoveryIsNotFought`: without a Thermik marker, injected foreign forcing is not reset; with a valid Thermik marker, only the marked recovery path is forced.

Use existing `HelperSelfTest.check` by making its enum accessible within the module rather than duplicating result accounting.

- [ ] **Step 2: Run the new scenarios to verify the missing controls fail**

Run: `swift run --package-path Packages/ThermikCore thermik-probe helper selftest`

Expected: compilation FAIL because `HelperRecoveryScenarios` or its injected failure controls do not exist yet; if a scenario compiles against an existing control, its assertion must fail rather than being weakened.

- [ ] **Step 3: Implement deterministic mock/fake failures**

Add per-fan consumed failure counts to `MockFanController`. A failed manual/automatic operation throws `FanWriteError.smc` and does not mutate that fan. A failed restore returns that fan in the existing `[String]` failure result, preserves its ownership/mode and leaves Ftst owned while any owned fan remains.

Add only the FakeSMC timing/error controls required to reproduce the same transitions through the real `SMCFanController` path. Keep all controls in test/mock types and never in the app target.

- [ ] **Step 4: Implement recovery orchestration checks and fix only confirmed violations**

Wire `await HelperRecoveryScenarios.runAll(work: work)` into `HelperSelfTest.additionalChecks`. Reuse existing fixture creation and marker configuration; do not install launchd jobs or use `/var/run` in tests. If a scenario fails, identify the exact violated invariant before changing `HelperService`; preserve `marker before first write`, `marker until complete restore`, and `no touch without ownership evidence`.

- [ ] **Step 5: Run the helper self-check**

Run: `swift run --package-path Packages/ThermikCore thermik-probe helper selftest`

Expected: every scenario prints PASS and the final line matches `helper selftest: N/N PASS` with no FAIL.

---

### Task 2: Testable Helper Maintenance Operation

**Files:**
- Modify: `Packages/ThermikCore/Package.swift:24-50`
- Create: `Packages/ThermikCore/Sources/ThermikCore/Helper/HelperMaintenanceOperation.swift`
- Create: `Packages/ThermikCore/Tests/ThermikCoreTests/HelperMaintenanceTests.swift`

**Interfaces:**
- Consumes: `FanHelperClient`, `HelperInfo`, `HelperState`, `ThermikHelper.protocolVersion` from the existing modules.
- Produces:
  - `HelperMaintenanceError.releaseUnconfirmed`, `.postflightFailed(String)`, `.unexpectedBuild(installed: String, expected: String)`, `.unexpectedProtocol(installed: Int, expected: Int)`.
  - `HelperMaintenanceOperation.install(client: any FanHelperClient, install: () async throws -> Void, reconnect: () async throws -> any FanHelperClient, expectedBuild: String) async throws -> any FanHelperClient`.
  - `HelperMaintenanceOperation.upgrade(client: any FanHelperClient, prepareEngine: () async -> Void, install: () async throws -> Void, reconnect: () async throws -> any FanHelperClient, expectedBuild: String) async throws -> any FanHelperClient`.
  - Upgrade order is `prepareEngine` → `client.resetAllFans()` → `client.state()` and require no ownership → `install` → `reconnect` → `hello` → build/protocol validation → `state` and require no ownership. Install omits engine preparation and preflight release.

- [ ] **Step 1: Write failing Swift Testing tests**

Add a `ThermikCoreTests` test target depending on `ThermikCore` and `ThermikHelperShared`. Use a fake `FanHelperClient` that records calls and programmable `HelperInfo`/`HelperState`.

Tests:
- `upgradeUsesExactSafeOrderAndReturnsVerifiedClient`: assert the complete call order and returned client identity.
- `upgradeRejectsResidualOwnershipBeforeInstall`: `isControlling == true` throws `releaseUnconfirmed`; installer is never called.
- `upgradeRejectsWrongBuildAndProtocol`: separate cases throw the typed error and never return a usable client.
- `installAndUpgradeRejectResidualPostflightOwnership`: both operations throw `postflightFailed` when the new state still controls fans.
- `failedReconnectDoesNotRunLaterSteps`: reconnect failure propagates and no postflight `hello/state` occurs.
- `installDoesNotRequirePreflightRelease`: a not-installed client can run install → reconnect → postflight without an initial reset call.

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --package-path Packages/ThermikCore --filter HelperMaintenanceTests`

Expected: compilation FAIL because `HelperMaintenanceOperation` is absent.

- [ ] **Step 3: Implement the maintenance state sequence**

Implement explicit `install` and `upgrade` operations with no boolean mode switch. Validate exact protocol/build values and `isControlling == false`; return only the reconnected, verified client. Keep the operation free of AppKit, ServiceManagement, UserDefaults, SwiftUI and concrete `HelperManager` types.

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift test --package-path Packages/ThermikCore --filter HelperMaintenanceTests`

Expected: all `HelperMaintenanceTests` PASS.

---

### Task 3: Wire Maintenance into HelperManager and FanStore

**Files:**
- Modify: `App/Helper/HelperManager.swift:33-97,179-208,244-275,305-356`
- Modify: `App/Stores/FanStore.swift:124-143,614-628,731-800`
- Modify: `App/Fans/FanControlCoordinator.swift:59-227`
- Create: `App/Helper/FanHelperClientProviding.swift`
- Create: `AppTests/FanControlCoordinatorTests.swift`
- Modify: `project.yml:107-115` to compile the coordinator/provider and test into `ThermikTests`
- Modify: `App/AppEnvironment.swift:29-49`
- Modify: `App/Shared/MockFanHelperClient.swift`
- Modify: `App/Resources/L10n/unit*.json` for new user-facing maintenance errors
- Modify: `docs/development.md:53-105,136-164,197-209`
- Modify: `README.md` and `README.ru.md` only where they describe helper update behaviour

**Interfaces:**
- Consumes: Task 2 `HelperMaintenanceOperation.install/upgrade` and Task 1 verified helper invariants.
- Produces:
  - `HelperManager.prepareEngineForMaintenance: () async -> Void`, installed by `AppEnvironment` and forwarding to `FanStore.prepareForHelperMaintenance()`.
  - `FanStore.prepareForHelperMaintenance()`: cancels fan test/wake work, changes to Auto with a maintenance reason, invalidates late coordinator replies and requests no re-apply while the manager is not ready.
  - `FanHelperClientProviding` exposes the existing `client`, readiness and `refresh()` needs of `FanControlCoordinator`; `HelperManager` conforms, and tests supply a fake provider.
  - `FanControlCoordinator.prepareForMaintenance()` invalidates in-flight generations, stops lease renewal and releases through the existing reset path.
  - `HelperManager` returns a ready client only after Task 2 postflight validation; failure leaves a non-ready state and localized `lastError`.

- [ ] **Step 1: Add a failing coordinator maintenance race test**

Create `FanControlCoordinatorTests` with a fake `FanHelperClientProviding` and a fake client whose `setFanTarget` waits on a continuation. Start a manual command, call `prepareForMaintenance()`, complete the reset, then resume the old manual reply. Assert the coordinator remains idle, its desired state stays System, no lease restarts and no new manual target is sent.

Run after generating the updated test target:
```sh
xcodegen generate
xcodebuild test -project Thermik.xcodeproj -scheme Thermik -destination 'platform=macOS' -only-testing:ThermikTests/FanControlCoordinatorTests
```

Expected: compilation FAIL because `FanHelperClientProviding` and `FanControlCoordinator.prepareForMaintenance()` do not exist.

- [ ] **Step 2: Wire engine preparation and command gating**

Make `FanControlCoordinator` depend on `FanHelperClientProviding`, implemented by `HelperManager`, without changing its public command semantics. Set the manager non-ready before maintenance so `FanStore.canControl` becomes false. `prepareForHelperMaintenance` cancels test/wake tasks, records the user-visible transition to Auto, and calls `coordinator.prepareForMaintenance()` so late replies cannot resurrect state. Do not add a second fan engine or bypass the existing coordinator.

- [ ] **Step 3: Replace install/upgrade sequences with the tested operations**

`HelperManager.upgrade()` supplies the current client, engine-preparation closure, existing platform installer and reconnect closure to `HelperMaintenanceOperation.upgrade`. `install()` and approval completion use the same postflight rules through `install`. Apply the verified client/state only after success; on error keep monitoring and expose retry, without automatic privileged rollback.

Retain the existing bounded refresh for launchd settling, but its result must feed the same build/protocol/no-ownership validation rather than being treated as success merely because polling stopped.

- [ ] **Step 4: Update demo/mock and documentation**

Make the mock path support the same maintenance sequence without real installation. Update localization and any comments/documentation that say upgrade ignores reset errors or that polling alone marks an upgrade successful. Document that real privileged updates are not exercised by self-tests.

- [ ] **Step 5: Run focused and full local verification**

Run:
```sh
swift test --package-path Packages/ThermikCore
scripts/lib/selftest.sh
scripts/lib/build.sh Debug
xcodebuild test -project Thermik.xcodeproj -scheme Thermik -destination 'platform=macOS' -only-testing:ThermikTests
```

Expected: package and app tests PASS; `All self-checks passed.`; Debug build and peer-signature self-check succeed.

- [ ] **Step 6: Exercise the deliverable in demo mode**

Run the built app with `-ThermikDemo YES`; start/stop fan modes and run the mock maintenance/failure fixture. Verify UI returns to Auto, no previous manual mode is silently restored, failure states leave controls unavailable, and monitoring continues. Do not install or update the real helper.

Expected: the complete mock scenario works end-to-end; any unperformed real-hardware verification is reported explicitly.
