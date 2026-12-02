# Configuration Profiles Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add local named configuration profiles with safe all-or-rejected application and a Shortcuts action, without enabling any persistent logging through profiles.

**Architecture:** `ProfileStore` owns CRUD/persistence; `ProfileApplicator` validates all sensor/fan requirements and coordinates settings/FanStore with synchronous rollback. AppEnvironment composes them; SwiftUI and App Intents call the same application path.

**Tech Stack:** Swift 6, Foundation, SwiftUI, AppIntents, XCTest, existing UserDefaults JSON configuration and mock fan/helper paths.

**Spec:** `docs/superpowers/specs/2026-11-20-reliability-history-sessions-design.md` (Slice 5)

## Global Constraints

- Profiles contain only fan mode/configuration, menu-bar configuration and alert enablement/rules.
- Profiles never contain or enable CSV, temperature-history, diagnostic-event or automatic-session switches.
- Sensor-linked values keep stable SensorIDs and are local to the current Mac. Any missing sensor rejects apply without substitution or dropped rules.
- Validate the entire profile before mutation. Unavailable/synchronously rejected fan control rejects the whole apply; synchronous settings failure restores the previous configuration. Later asynchronous hardware failure follows normal Auto/recovery and is not presented as rollback.
- Existing helper availability, foreign-controller, safety and Max-revert rules remain authoritative.
- No automatic switching, profile hotkeys/URL commands, cloud sync, import/export or new dependencies.
- No commits/index writes, CI edits, real SMC/helper/launchd/login-item operations or installed-app interaction.
- New/touched functions at most ten body lines; no boolean mode parameters or if/else-if chains.
- Demo uses isolated defaults/mock fan control and cleans only task-created fixtures.

## Review Focus

- A missing sensor in any curve/menu-bar/alert rule must reject before any setting changes; Task 1 owns reference enumeration and Task 2 owns apply regression.
- Fanless/unavailable/foreign control must not leave menu-bar/alerts partially applied; Task 2 owns validation order.
- A profile can never change any logging/persistence switch; Task 2 owns an explicit unchanged-keys regression.
- Deleted/stale Shortcut selections must fail cleanly and not apply anything; Task 2 owns entity/intent validation.
- Cancelled UI apply/delete must not mutate configuration; Task 3 owns presentation/action tests.

---

### Task 1: Profile Model, CRUD and Validation

**Files:**
- Create: `App/Profiles/ProfileModels.swift`
- Create: `App/Profiles/ProfileStore.swift`
- Create: `App/Profiles/ProfileValidation.swift`
- Modify: `App/Stores/SettingsStore.swift` for persisted `[ThermikProfile]` under `profiles.list`, included in reset
- Create: `AppTests/ProfileStoreTests.swift`
- Modify: `project.yml` for focused sources

**Interfaces:**
- Consumes: existing `FanUserConfig`, `MenuBarConfig`, `AlertRule`, `SensorStore`, `SettingsStore`.
- Produces:
  - `ThermikProfile` (UUID, bounded unique name, created/updated dates, fan/menu-bar/alert configuration).
  - `ProfileStore` with `createFromCurrent(name:)`, `rename(id:to:)`, `updateFromCurrent(id:)`, `delete(id:)`, `profile(id:)` and published ordered profiles.
  - `ProfileValidation.sensorIDs(in:)` and `validateSensors(in: SensorStore)` covering specific fan-curve inputs, menu-bar primary/secondary/custom values and alert `.sensor` subjects.
  - `ProfileStore.apply(id:)` as the single application entry point once Task 2 attaches the applicator.

- [ ] **Step 1: Write failing CRUD/persistence/validation tests**

Cover empty/whitespace/long/duplicate names, stable UUID/created date on rename/update, newest ordering, persistence across store recreation, reset behavior, delete, stale IDs, every sensor-reference location and missing-sensor rejection without mutation.

- [ ] **Step 2: Run focused tests to verify RED**

Run `ProfileStoreTests` through xcodebuild. Expected: FAIL because profile model/store/validation is absent.

- [ ] **Step 3: Implement model, CRUD and sensor validation**

Store configuration as existing JSON-in-UserDefaults settings, not the binary log stores. Trim names, enforce 60-character and case-insensitive uniqueness bounds. Keep created identity stable and reject unknown/missing IDs explicitly. Do not implement apply mutation in this task.

- [ ] **Step 4: Run focused tests and build**

Run ProfileStoreTests and Debug build; expected PASS and no function-length violations.

---

### Task 2: Atomic Application and Shortcuts

**Files:**
- Create: `App/Profiles/ProfileApplicator.swift`
- Modify: `App/Profiles/ProfileStore.swift`
- Modify: `App/Stores/FanStore.swift` for a throwing profile-mode operation using the existing change path
- Modify: `Packages/ThermikCore/Sources/ThermikCore/Model/FanModels.swift` for `FanModeChangeReason.profile`
- Modify: `App/Shared/Display+Strings.swift` for the localized reason
- Modify: `App/AppEnvironment.swift` and `App/Shared/EnvironmentInjection.swift`
- Modify: `App/Runtime/Intents.swift`
- Create: `AppTests/ProfileApplicationTests.swift`
- Modify: `project.yml` and localization fragments as needed

**Interfaces:**
- Consumes: Task 1 profile/store/validation and existing fan/settings/control APIs.
- Produces:
  - `ProfileApplicator.apply(_ profile: ThermikProfile)` with complete prevalidation, previous-settings snapshot and synchronous rollback on failure.
  - `FanStore.applyProfileConfiguration(_:)` which validates required control and applies config/mode with `.profile`, throwing on synchronous refusal.
  - `ProfileStore.apply(id:)` using the attached applicator.
  - `ThermikProfileEntity`, `EntityQuery` and `ApplyThermikProfileIntent` using `AppEnvironment.current`; deleted/unknown entities throw without mutation.

- [ ] **Step 1: Write failing application and intent tests**

Cover successful apply of every configuration section; no changes to CSV/temperature/diagnostic/session settings; missing sensor; fanless/unavailable/foreign control; synchronous fan refusal with rollback; later asynchronous failure remaining on the normal safety path; deleted profile; Shortcuts query/apply through the same store path. Verify no operation is reported as a rollback after asynchronous hardware failure.

- [ ] **Step 2: Run tests to verify RED**

Run ProfileApplicationTests and any focused intent test. Expected: FAIL because applicator/entity/mode operation is absent.

- [ ] **Step 3: Implement validated atomic application**

Validate sensor references and required fan control before any settings mutation. Snapshot previous values, apply as one user action and restore synchronously on failure. Use FanStore's existing mode/engine path; never write SMC from profile code. No profile application toggles notifications authorization or persistent logging.

- [ ] **Step 4: Implement App Intent and composition**

Attach one applicator to ProfileStore in AppEnvironment. Add the Shortcuts action with a dynamic entity query and existing intent environment/fan checks. No URL command, global hotkey, automatic switching or App Shortcuts phrase is required; the action appears in Shortcuts through AppIntents.

- [ ] **Step 5: Run focused tests and full test scheme**

Expected: all profile tests PASS, existing fan/helper behavior remains green.

---

### Task 3: Settings UI, Routing, Localization and Demo Verification

**Files:**
- Create: `App/Profiles/ProfilesSettingsTab.swift`
- Modify: `App/Shared/Routing.swift` for `SettingsTab.profiles`
- Modify: `App/Settings/SettingsRoot.swift`, `App/Settings/SettingsPage.swift`, `App/Shared/Display+Strings.swift`
- Modify: `App/MainWindow/MainWindowRoot.swift` only if settings navigation needs it
- Create: `AppTests/ProfilePresentationTests.swift`
- Modify: `project.yml`, localization fragments, `README.md`, `README.ru.md`, `docs/development.md`, `docs/automation.md`

**Interfaces:**
- Consumes: Tasks 1–2 CRUD/apply and existing Settings navigation.
- Produces: localized Profiles tab with create-from-current, rename, update, delete and apply actions, explicit confirmation summaries and `thermik://settings/profiles` support.

- [ ] **Step 1: Write failing presentation/routing tests**

Cover tab ordering/title/icon/route, create/rename/update/delete/apply action mapping, confirmation content, cancelled apply/delete no-op, unavailable errors and disabled/loading states. Do not require native UI automation for these read-model tests.

- [ ] **Step 2: Run tests to verify RED**

Run ProfilePresentationTests; expected absent Profiles tab/presentation APIs.

- [ ] **Step 3: Implement Settings UI and routing**

Add a dedicated tab after Fans. Use forms/list/edit sheets consistent with existing settings. Confirm apply with profile/fan-mode summary and Cancel by default; confirm destructive deletion. Show localized validation/apply errors. No logging controls are duplicated into profiles.

- [ ] **Step 4: Localize and document**

Add English/Russian strings, regenerate the catalog normally and document profile contents, validation/rollback limits, Settings route and Shortcuts action. Update comments describing tab counts/order.

- [ ] **Step 5: Run full verification and isolated demo**

Run full package tests, selftest, script tests, Debug build, full test scheme, function inventory/tests and `git diff --check`. In isolated demo, create/rename/update profiles, verify relaunch persistence, apply different fan/menu-bar/alert configurations through the same UI-store path and Shortcuts intent, prove logging switches unchanged and cancelled/missing-sensor/fan-unavailable paths leave settings intact. Clean only task-created fixtures; disclose native UI/real-hardware limitations.
