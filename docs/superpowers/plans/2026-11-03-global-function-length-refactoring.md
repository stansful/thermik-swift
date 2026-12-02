# Global Function-Length Refactoring Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Reduce every Swift function body in the project to at most 10 physical lines without changing behavior.

**Architecture:** Work in 18 disjoint file packages. Preserve existing module boundaries and public APIs; decompose orchestration into named operations and keep policies with their current owners.

**Tech Stack:** Swift 6, SwiftPM/Xcode, existing self-checks and tests, structural function inventory in `build/swift_function_inventory.py`.

**Spec:** `docs/superpowers/specs/2026-11-03-global-function-length-refactoring-design.md`

## Global Constraints

- Every existing and newly added function in assigned files must have at most 10 physical body lines.
- Preserve behavior, public contracts, operation order, safety invariants, and meaningful comments.
- No boolean-mode parameters, behavior-changing rewrites, new dependencies, commits, hardware writes, or edits outside assigned files and the plan workspace.
- Each implementer writes `task-N-report.md` with changed functions, test commands/results, and concerns. Each task receives an independent review of its file-scoped diff.

## Review Focus

- Fan/helper safety and recovery order, retries, state transitions, and marker handling.
- SMC/IOKit/HID decoding and platform-specific branches.
- Sampling cadence, history aggregation, alerts, diagnostics, and export formatting.
- SwiftUI rendering identity, drawing coordinates, AppKit selectors, and concurrency isolation.
- No violations hidden by line compaction or by moving long logic into new helpers.

### Task 1: Updates and update tests

**Files:** `Sources/ThermikUpdates/GitHubReleaseChecker.swift`, `ReleaseTransport.swift`, `Tests/ThermikUpdatesTests/GitHubReleaseCheckerTests.swift` (under `Packages/ThermikCore`).
- [ ] Refactor all 8 violations and every resulting helper to <=10 lines.
- [ ] Run update tests and the structural check for assigned files; write the report and pass review.

### Task 2: SMC

**Files:** `FanHardware.swift`, `SMCClientInspector.swift`, `SMCCodec.swift`, `SMCCore.swift` under `Packages/ThermikCore/Sources/ThermikSMC`.
- [ ] Refactor all 11 violations without changing decoding or IOKit behavior.
- [ ] Run the probe build and structural check; write the report and pass review.

### Task 3: SMC writer

**Files:** `FakeSMC.swift`, `FanWriteSequencer.swift`, `MockFanController.swift`, `SMCConnection+Write.swift`, `SMCFanController.swift`, `ThermalSafetyMonitor.swift` under `Packages/ThermikCore/Sources/ThermikSMCWriter`.
- [ ] Refactor all 16 violations while preserving write order and retries.
- [ ] Run full self-checks and structural check; write the report and pass review.

### Task 4: Helper shared

**Files:** `CodeIdentity.swift`, `HelperConnection.swift`, `LegacyHelperInstaller.swift` under `Packages/ThermikCore/Sources/ThermikHelperShared`.
- [ ] Refactor all 6 violations without changing XPC, signing, or installer scripts.
- [ ] Run full self-checks and structural check; write the report and pass review.

### Task 5: Helper core

**Files:** `HelperService.swift`, `LegacyUninstall.swift`, `PeerValidator.swift`, `PowerObserver.swift`, `RecoveryMarkerStore.swift`, `XPCServer.swift` under `Packages/ThermikCore/Sources/ThermikHelperCore`.
- [ ] Refactor all 20 violations while preserving recovery and concurrency behavior.
- [ ] Run full self-checks and structural check; write the report and pass review.

### Task 6: Core fan models and logging

**Files:** `Fans/FanControlEngine.swift`, `Logging/CSVLogLayout.swift`, `Logging/CSVLogWriter.swift`, `Model/FanModels.swift`, `Model/HistoryModels.swift` under `Packages/ThermikCore/Sources/ThermikCore`.
- [ ] Refactor every violation and helper to <=10 lines.
- [ ] Run full self-checks and structural check; write the report and pass review.

### Task 7: Core alerts and diagnostics

**Files:** `Alerts/AlertEngine.swift`, `Diagnostics/DiagnosticsEngine.swift` under `Packages/ThermikCore/Sources/ThermikCore`.
- [ ] Refactor every violation without changing rule evaluation or report output.
- [ ] Run full self-checks and structural check; write the report and pass review.

### Task 8: Core sensors

**Files:** `ChipIdentity+Read.swift`, `HIDSensorProvider.swift`, `Heuristics.swift`, `SMCSensorProvider.swift`, `SensorAggregator.swift`, `SensorCatalog.swift`, `SensorSampler.swift` under `Packages/ThermikCore/Sources/ThermikCore/Sensors`.
- [ ] Refactor all 18 violations while preserving hardware reads and aggregation.
- [ ] Run the probe build, self-checks, and structural check; write the report and pass review.

### Task 9: Core system

**Files:** `BatteryReader.swift`, `BootHistoryReader.swift`, `IOKitHelpers.swift`, `IOReport.swift`, `MachineInfoReader.swift`, `NVMeSMART.swift`, `PMSetLog.swift`, `PowerSources.swift`, `ShutdownClassifier.swift`, `SystemLoad.swift`, `SystemSampler.swift`, `TopProcesses.swift` under `Packages/ThermikCore/Sources/ThermikCore/System`.
- [ ] Refactor all 26 violations while preserving reader cadence and platform behavior.
- [ ] Run the probe build, self-checks, and structural check; write the report and pass review.

### Task 10: Demo and general probe commands

**Files:** `Demo/DemoSamplers.swift`; `Probe+Alerts.swift`, `Probe+Diagnostics.swift`, `Probe+Log.swift`, `Probe+SMC.swift`, `Probe+System.swift` under `Packages/ThermikCore/Sources/ThermikCore`.
- [ ] Refactor every violation and helper to <=10 lines.
- [ ] Run full self-checks and structural check; write the report and pass review.

### Task 11: Fan/helper/sensor probe commands

**Files:** `Probe+Fans.swift`, `Probe+Helper.swift`, `Probe+Sensors.swift` under `Packages/ThermikCore/Sources/ThermikProbe`.
- [ ] Refactor every violation while retaining each scenario and assertion.
- [ ] Run full self-checks and structural check; write the report and pass review.

### Task 12: App runtime and shared code

**Files:** `App/AppDelegate.swift`; `App/Runtime/{AppUpdater,HotKeys,LaunchAtLogin,PowerEventMonitor,SamplingCoordinator,URLRouter}.swift`; `App/Shared/{Display+Strings,EnvironmentInjection,SettingsModels}.swift`.
- [ ] Refactor every violation while preserving lifecycle, intents, cadence, and concurrency.
- [ ] Run Debug build and structural check; write the report and pass review.

### Task 13: App stores

**Files:** `App/Stores/{AlertStore,DiagnosticsStore,FanStore,HistoryStore,SensorStore,SettingsStore,SystemStore}.swift`.
- [ ] Refactor every violation while preserving store state, aggregation, persistence, and export behavior.
- [ ] Run Debug build and structural check; write the report and pass review.

### Task 14: App fan/helper/logging/alert services

**Files:** `App/Alerts/NotificationService.swift`, `App/Fans/FanControlCoordinator.swift`, `App/Helper/HelperManager.swift`, `App/Logging/CSVLoggingService.swift`.
- [ ] Refactor every violation without changing command pipelines or helper behavior.
- [ ] Run full self-checks, Debug build, and structural check; write the report and pass review.

### Task 15: Menu bar, popover, and onboarding

**Files:** `App/MenuBar/{FirstRunHint,MenuBarController,MenuBarLabel,MenuBarReadings,MenuBarVisibility,StatusItemController}.swift`; `App/Onboarding/OnboardingView.swift`; `App/Popover/{PopoverFansSection,PopoverSensorList}.swift`.
- [ ] Refactor all 34 violations while preserving drawing, layout, and panel behavior.
- [ ] Run Debug build and structural check; write the report and pass review.

### Task 16: Design system

**Files:** `App/DesignSystem/{EffectFrames,ThermikCharts,ThermikComponents,ThermikControls,ThermikEffects}.swift`.
- [ ] Refactor all 21 violations while preserving pixels, drawing order, and SwiftUI identity.
- [ ] Run Debug build and structural check; write the report and pass review.

### Task 17: Main window

**Files:** `App/MainWindow/Alerts/AlertsPage.swift`, `Battery/BatteryPage.swift`, `Diagnostics/DiagnosticsPage.swift`, `Fans/{FanCurveEditor,FanCurveSection,FansPage}.swift`, `Logs/LogsPage.swift`, `MainWindowRoot.swift`, `Sensors/{SensorInspector,SensorsPage}.swift`, `Shared/LabelStyleGallery.swift`.
- [ ] Refactor all 23 violations while preserving UI behavior and output.
- [ ] Run Debug build and structural check; write the report and pass review.

### Task 18: Settings, windows, helper entry point, and icon renderer

**Files:** `App/Settings/{SettingsRoot,SettingsTabs}.swift`, `App/Windows/{MainMenu,WindowManager}.swift`, `Helper/main.swift`, `scripts/lib/render-icon.swift`.
- [ ] Refactor all 10 violations while preserving entry-point and UI behavior.
- [ ] Run Debug build and structural check; write the report and pass review.

### Task 19: Global verification and final review

- [ ] Run the structural inventory over all 149 Swift files and require zero functions over 10 lines, including new helpers.
- [ ] Run all self-checks, update tests, script tests, Debug build, and demo sampling.
- [ ] Review the complete diff independently, inspect `git diff --check` and `git status --short`, and leave all work uncommitted.
