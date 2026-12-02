import AppIntents
import Foundation
import ThermikCore
import ThermikHelperShared
import ThermikSMC
import XCTest

private let presentationSensor = SensorID.smc("PresentationSensor")
private let missingPresentationSensor = SensorID.smc("MissingPresentationSensor")

@MainActor
final class ProfilePresentationTests: XCTestCase {
    func testProfilesTabFollowsFansAndHasLocalizedTitleAndIcon() {
        let tabs = SettingsTab.allCases
        let fans = tabs.firstIndex(of: .fans), alerts = tabs.firstIndex(of: .alerts)
        XCTAssertEqual(tabs.firstIndex(of: .profiles), fans.map { $0 + 1 })
        XCTAssertEqual(alerts, fans.map { $0 + 2 })
        XCTAssertEqual(SettingsTab.profiles.title, "Profiles")
        XCTAssertEqual(ProfilesSettingsPresentation.tabSymbol, "rectangle.stack")
    }

    func testSettingsURLRoutesToProfilesTab() {
        let url = URL(string: "thermik://settings/profiles")!
        XCTAssertEqual(URLRouter.parse(url), .settings(.profiles))
    }

    func testCreateActionCapturesCurrentConfiguration() async throws {
        let fixture = makeProfilePresentationFixture(); defer { fixture.clean() }
        fixture.settings.fans.mode = .max; fixture.settings.menuBar.style = .gauge
        fixture.settings.alertsEnabled = false
        let model = fixture.presentation
        model.beginCreate(); model.nameDraft = "  Evening  "
        await model.submitName()
        let profile = try XCTUnwrap(fixture.store.profile(named: "Evening"))
        XCTAssertEqual(profile.fans, fixture.settings.fans)
        XCTAssertEqual(profile.menuBar, fixture.settings.menuBar)
        XCTAssertEqual(profile.alertsEnabled, false); XCTAssertNil(model.editor)
    }

    func testRenameActionPreservesIdentityAndConfiguration() async throws {
        let fixture = makeProfilePresentationFixture(); defer { fixture.clean() }
        let profile = try await createProfile("Original", in: fixture.presentation)
        fixture.presentation.beginRename(id: profile.id)
        fixture.presentation.nameDraft = "Renamed"
        await fixture.presentation.submitName()
        let renamed = try XCTUnwrap(fixture.store.profile(id: profile.id))
        XCTAssertEqual(renamed.name, "Renamed"); XCTAssertEqual(renamed.createdAt, profile.createdAt)
        XCTAssertEqual(renamed.fans, profile.fans); XCTAssertNil(fixture.presentation.editor)
    }

    func testUpdateActionReplacesSavedConfigurationFromCurrentSettings() async throws {
        let fixture = makeProfilePresentationFixture(); defer { fixture.clean() }
        let profile = try await createProfile("Profile", in: fixture.presentation)
        fixture.settings.fans.mode = .fixed; fixture.settings.fans.fixedPercent = 64
        fixture.settings.menuBar.style = .ringTemp; fixture.settings.alertsEnabled = false
        await fixture.presentation.update(id: profile.id)
        let updated = try XCTUnwrap(fixture.store.profile(id: profile.id))
        XCTAssertEqual(updated.fans, fixture.settings.fans)
        XCTAssertEqual(updated.menuBar, fixture.settings.menuBar)
        XCTAssertEqual(updated.alertsEnabled, false); XCTAssertEqual(updated.name, profile.name)
    }

    func testConfirmedApplyUsesTheRealStoreAndApplicator() async throws {
        let fixture = makeApplicableProfilePresentationFixture(); defer { fixture.clean() }
        fixture.settings.fans.mode = .fixed; fixture.settings.fans.fixedPercent = 67
        fixture.settings.menuBar.style = .gauge; fixture.settings.alertsEnabled = false
        let profile = try await createProfile("Apply", in: fixture.presentation)
        fixture.settings.fans.mode = .system; fixture.settings.menuBar.style = .iconOnly
        fixture.settings.alertsEnabled = true
        fixture.presentation.requestApply(id: profile.id); await fixture.presentation.confirm()
        XCTAssertEqual(fixture.settings.fans, profile.fans); XCTAssertEqual(fixture.fans.mode, .fixed)
        XCTAssertEqual(fixture.settings.menuBar, profile.menuBar)
        XCTAssertEqual(fixture.settings.alertsEnabled, false); XCTAssertNil(fixture.presentation.errorMessage)
    }

    func testConfirmedDeleteRemovesProfile() async throws {
        let fixture = makeProfilePresentationFixture(); defer { fixture.clean() }
        let profile = try await createProfile("Delete", in: fixture.presentation)
        fixture.presentation.requestDelete(id: profile.id)
        XCTAssertEqual(fixture.presentation.confirmation?.kind, .delete)
        await fixture.presentation.confirm()
        XCTAssertNil(fixture.store.profile(id: profile.id)); XCTAssertNil(fixture.presentation.confirmation)
    }

    func testApplyConfirmationContainsProfileAndFanModeWithCancelDefault() async throws {
        let fixture = makeProfilePresentationFixture(); defer { fixture.clean() }
        fixture.settings.fans.mode = .fixed
        let profile = try await createProfile("Quiet Night", in: fixture.presentation)
        fixture.presentation.requestApply(id: profile.id)
        let confirmation = try XCTUnwrap(fixture.presentation.confirmation)
        XCTAssertEqual(confirmation.title, "Apply “Quiet Night”?")
        XCTAssertEqual(confirmation.message, "Fan mode: Fixed. Menu bar and alert settings will also be applied.")
        XCTAssertEqual(confirmation.defaultAction, .cancel)
    }

    func testDeleteConfirmationExplainsThatCurrentSettingsStayIntact() async throws {
        let fixture = makeProfilePresentationFixture(); defer { fixture.clean() }
        let profile = try await createProfile("Old", in: fixture.presentation)
        fixture.presentation.requestDelete(id: profile.id)
        let confirmation = try XCTUnwrap(fixture.presentation.confirmation)
        XCTAssertEqual(confirmation.title, "Delete “Old”?")
        XCTAssertEqual(confirmation.message, "The saved profile is deleted. Current fan, menu bar and alert settings are unchanged.")
        XCTAssertEqual(confirmation.defaultAction, .cancel)
    }

    func testCancelledApplyDoesNotMutateSettings() async throws {
        let fixture = makeApplicableProfilePresentationFixture(); defer { fixture.clean() }
        fixture.settings.fans.mode = .max
        let profile = try await createProfile("Maximum", in: fixture.presentation)
        fixture.settings.fans.mode = .system
        let before = ProfilePresentationSnapshot(settings: fixture.settings)
        fixture.presentation.requestApply(id: profile.id); fixture.presentation.cancelConfirmation()
        XCTAssertEqual(ProfilePresentationSnapshot(settings: fixture.settings), before)
        XCTAssertEqual(fixture.fans.mode, .system); XCTAssertNil(fixture.presentation.confirmation)
    }

    func testCancelledDeleteDoesNotRemoveProfile() async throws {
        let fixture = makeProfilePresentationFixture(); defer { fixture.clean() }
        let profile = try await createProfile("Keep", in: fixture.presentation)
        fixture.presentation.requestDelete(id: profile.id); fixture.presentation.cancelConfirmation()
        XCTAssertEqual(fixture.store.profile(id: profile.id), profile)
        XCTAssertNil(fixture.presentation.confirmation)
    }

    func testValidationErrorIsLocalizedAndKeepsEditorOpen() async throws {
        let fixture = makeProfilePresentationFixture(); defer { fixture.clean() }
        _ = try await createProfile("Duplicate", in: fixture.presentation)
        fixture.presentation.beginCreate(); fixture.presentation.nameDraft = " duplicate "
        await fixture.presentation.submitName()
        XCTAssertEqual(fixture.presentation.errorMessage, "A profile with this name already exists.")
        XCTAssertEqual(fixture.presentation.editor, .create)
        XCTAssertEqual(fixture.store.profiles.count, 1)
    }

    func testUnavailableApplicatorShowsLocalizedErrorWithoutMutation() async throws {
        let fixture = makeProfilePresentationFixture(); defer { fixture.clean() }
        let profile = try await createProfile("Unavailable", in: fixture.presentation)
        let before = ProfilePresentationSnapshot(settings: fixture.settings)
        fixture.presentation.requestApply(id: profile.id); await fixture.presentation.confirm()
        XCTAssertEqual(fixture.presentation.errorMessage, "Profile application is unavailable. Relaunch Thermik and try again.")
        XCTAssertEqual(ProfilePresentationSnapshot(settings: fixture.settings), before)
    }

    func testFanUnavailableErrorLeavesSettingsUnchanged() async throws {
        let fixture = makeApplicableProfilePresentationFixture(); defer { fixture.clean() }
        fixture.settings.fans.mode = .fixed
        let profile = try await createProfile("Fixed", in: fixture.presentation)
        fixture.settings.fans.mode = .system; fixture.helper.apply(.unreachable("test"))
        let before = ProfilePresentationSnapshot(settings: fixture.settings)
        fixture.presentation.requestApply(id: profile.id); await fixture.presentation.confirm()
        XCTAssertEqual(fixture.presentation.errorMessage, "Fan control is unavailable. Check the Thermik helper and try again.")
        XCTAssertEqual(ProfilePresentationSnapshot(settings: fixture.settings), before)
    }

    func testMissingSensorErrorLeavesSettingsUnchanged() async throws {
        let fixture = makeApplicableProfilePresentationFixture(); defer { fixture.clean() }
        fixture.settings.fans.curveAC = FanCurve(input: .sensor(missingPresentationSensor), points: [])
        let profile = try await createProfile("Missing", in: fixture.presentation)
        fixture.settings.fans.curveAC.input = .aggregate(.cpuAverage)
        let before = ProfilePresentationSnapshot(settings: fixture.settings)
        fixture.presentation.requestApply(id: profile.id); await fixture.presentation.confirm()
        XCTAssertEqual(fixture.presentation.errorMessage, "This profile cannot be applied because these sensors are missing: \(missingPresentationSensor.description).")
        XCTAssertEqual(ProfilePresentationSnapshot(settings: fixture.settings), before)
    }

    func testActivityReadModelDisablesActionsAndShowsProgress() {
        let busy = ProfileActivityPresentation(isPerforming: true)
        let idle = ProfileActivityPresentation(isPerforming: false)
        XCTAssertTrue(busy.actionsDisabled); XCTAssertTrue(busy.showsProgress)
        XCTAssertFalse(idle.actionsDisabled); XCTAssertFalse(idle.showsProgress)
    }

    func testConcurrentSubmissionsCreateOnlyOneProfile() async {
        let fixture = makeProfilePresentationFixture(); defer { fixture.clean() }
        fixture.presentation.beginCreate(); fixture.presentation.nameDraft = "Once"
        let first = Task { await fixture.presentation.submitName() }
        let second = Task { await fixture.presentation.submitName() }
        await first.value; await second.value
        XCTAssertEqual(fixture.store.profiles.count, 1)
        XCTAssertFalse(fixture.presentation.activity.actionsDisabled)
    }

    func testDemoCreateRenameUpdatePersistAcrossRelaunch() async throws {
        let fixture = makeProfilePresentationFixture(); defer { fixture.clean() }
        let original = try await createProfile("Original", in: fixture.presentation)
        fixture.presentation.beginRename(id: original.id); fixture.presentation.nameDraft = "Renamed"
        await fixture.presentation.submitName()
        fixture.settings.fans.mode = .max; fixture.settings.menuBar.style = .ringTemp; fixture.settings.alertsEnabled = false
        await fixture.presentation.update(id: original.id)
        let expected = try XCTUnwrap(fixture.store.profile(id: original.id))
        let reopenedSettings = SettingsStore(defaults: fixture.defaults), reopened = ProfileStore(settings: reopenedSettings)
        XCTAssertEqual(reopened.profiles, [expected]); XCTAssertEqual(reopened.profiles[0].name, "Renamed")
    }

    func testDemoUIAndShortcutApplyDifferentProfilesWithoutLoggingChanges() async throws {
        let fixture = makeApplicableProfilePresentationFixture(); defer { fixture.clean(); AppEnvironment.current = nil }
        fixture.settings.log.enabled = true; fixture.settings.temperatureHistoryEnabled = false
        fixture.settings.diagnosticHistoryEnabled = true; fixture.settings.automaticThermalSessionsEnabled = true
        let before = fixture.defaults.persistentDomain(forName: fixture.suite)
        let first = try await makeDemoProfile("Fixed", mode: .fixed, style: .gauge, alerts: false, in: fixture)
        let second = try await makeDemoProfile("Maximum", mode: .max, style: .ringTemp, alerts: true, in: fixture)
        fixture.presentation.requestApply(id: first.id); await fixture.presentation.confirm()
        assertDemoConfiguration(first, in: fixture); assertDemoLoggingKeys(before, in: fixture)
        try await applyWithShortcut(second, in: fixture)
        assertDemoConfiguration(second, in: fixture); assertDemoLoggingKeys(before, in: fixture)
    }
}

@MainActor
private struct ProfilePresentationFixture {
    let suite: String
    let defaults: UserDefaults
    let settings: SettingsStore
    let sensors: SensorStore
    let helper: HelperManager
    let fans: FanStore
    let store: ProfileStore
    let presentation: ProfilesSettingsPresentation
    func clean() { defaults.removePersistentDomain(forName: suite) }
}

@MainActor
private struct ProfilePresentationSnapshot: Equatable {
    let fans: FanUserConfig
    let menuBar: MenuBarConfig
    let alertsEnabled: Bool
    let alertRules: [AlertRule]

    init(settings: SettingsStore) {
        fans = settings.fans; menuBar = settings.menuBar
        alertsEnabled = settings.alertsEnabled; alertRules = settings.alertRules
    }
}

@MainActor
private func makeProfilePresentationFixture() -> ProfilePresentationFixture {
    let suite = "ThermikProfilePresentationTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
    let settings = SettingsStore(defaults: defaults), sensors = SensorStore(settings: settings)
    let helper = HelperManager(demo: true), events = EventLogStore(), router = AppRouter()
    let fans = FanStore(settings: settings, sensors: sensors, system: SystemStore(), helper: helper, events: events, router: router)
    sensors.load(inventory: makePresentationInventory()); fans.load(profile: makePresentationHardware(), names: nil)
    let store = ProfileStore(settings: settings)
    return ProfilePresentationFixture(suite: suite, defaults: defaults, settings: settings, sensors: sensors,
        helper: helper, fans: fans, store: store, presentation: ProfilesSettingsPresentation(store: store))
}

@MainActor
private func makeApplicableProfilePresentationFixture() -> ProfilePresentationFixture {
    let fixture = makeProfilePresentationFixture()
    fixture.store.attach(ProfileApplicator(settings: fixture.settings, sensors: fixture.sensors, fans: fixture.fans))
    return fixture
}

@MainActor
private func createProfile(_ name: String, in model: ProfilesSettingsPresentation) async throws -> ThermikProfile {
    model.beginCreate(); model.nameDraft = name
    await model.submitName()
    return try XCTUnwrap(model.profiles.first { $0.name == name })
}

@MainActor
private func makeDemoProfile(_ name: String, mode: FanMode, style: MenuBarStyle, alerts: Bool,
                             in fixture: ProfilePresentationFixture) async throws -> ThermikProfile {
    fixture.settings.fans.mode = mode; fixture.settings.fans.fixedPercent = 43
    fixture.settings.menuBar.style = style; fixture.settings.menuBar.primary = .temperature(.sensor(presentationSensor))
    fixture.settings.alertsEnabled = alerts
    fixture.settings.alertRules = [AlertRule(subject: .sensor(presentationSensor), thresholdC: alerts ? 90 : 75)]
    return try await createProfile(name, in: fixture.presentation)
}

@MainActor
private func applyWithShortcut(_ profile: ThermikProfile, in fixture: ProfilePresentationFixture) async throws {
    AppEnvironment.current = AppEnvironment(settings: fixture.settings, sensors: fixture.sensors,
                                            fans: fixture.fans, profiles: fixture.store)
    let entity = try await ThermikProfileQuery().entities(for: [profile.id])[0]
    let intent = ApplyThermikProfileIntent(); intent.profile = entity
    _ = try await intent.perform()
}

@MainActor
private func assertDemoConfiguration(_ profile: ThermikProfile, in fixture: ProfilePresentationFixture) {
    XCTAssertEqual(fixture.settings.fans, profile.fans); XCTAssertEqual(fixture.fans.mode, profile.fans.mode)
    XCTAssertEqual(fixture.settings.menuBar, profile.menuBar)
    XCTAssertEqual(fixture.settings.alertsEnabled, profile.alertsEnabled)
    XCTAssertEqual(fixture.settings.alertRules, profile.alertRules)
}

@MainActor
private func assertDemoLoggingKeys(_ before: [String: Any]?, in fixture: ProfilePresentationFixture) {
    let keys = [SettingsStore.Key.log, SettingsStore.Key.temperatureHistoryEnabled,
                SettingsStore.Key.diagnosticHistoryEnabled, SettingsStore.Key.automaticThermalSessionsEnabled]
    let after = fixture.defaults.persistentDomain(forName: fixture.suite)
    for key in keys { XCTAssertEqual(after?[key] as? NSObject, before?[key] as? NSObject) }
}

private func makePresentationHardware() -> FanHardwareProfile {
    let fan = FanDescriptor(index: 0, name: "Fan", minRPM: 1200, maxRPM: 5000, targetType: .flt,
                            modeKey: .fan(FanHardwareProfile.modeUpper, 0))
    return FanHardwareProfile(fans: [fan], scheme: .appleSilicon(modeKeyTemplate: FanHardwareProfile.modeUpper, hasFtst: true))
}

private func makePresentationInventory() -> SensorInventory {
    let identity = ChipIdentity(platformName: "test", targetType: nil, modelIdentifier: "TestMac", chipName: "TestChip",
                                isAppleSilicon: true, smcPlatform: nil)
    let descriptor = SensorDescriptor(key: presentationSensor.key, name: presentationSensor.key, group: .cpuPerformance)
    let sensor = Sensor(id: presentationSensor, quantity: .temperature, descriptor: descriptor, smcType: nil, isHeuristic: false)
    return SensorInventory(identity: identity, sensors: [sensor], headline: [:], safetySet: [], fanProfile: makePresentationHardware(),
                           catalogStatus: .heuristic(platform: "test"), smcAvailable: true, smcKeyCount: 1,
                           dieLayout: [], fanNames: nil)
}

private extension ProfileStore {
    func profile(named name: String) -> ThermikProfile? {
        profiles.first { $0.name == name }
    }
}
