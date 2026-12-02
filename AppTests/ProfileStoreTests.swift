import Foundation
import ThermikCore
import XCTest

private let acSensor = SensorID.smc("AC")
private let batterySensor = SensorID.hid("Battery")
private let primarySensor = SensorID.smc("Primary")
private let secondarySensor = SensorID.smc("Secondary")
private let customSensor = SensorID.hid("Custom")
private let alertSensor = SensorID.smc("Alert")

@MainActor
final class ProfileStoreTests: XCTestCase {
    func testCreateTrimsNameAndCapturesCurrentConfiguration() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        fixture.settings.fans.mode = .max
        fixture.settings.menuBar.primary = .temperature(.sensor(primarySensor))
        fixture.settings.alertsEnabled = false; fixture.settings.alertRules = [AlertRule(subject: .sensor(alertSensor), thresholdC: 80)]
        let profile = try fixture.store.createFromCurrent(name: " \n Quiet \t")
        XCTAssertEqual(profile.name, "Quiet")
        XCTAssertEqual(profile.fans, fixture.settings.fans)
        XCTAssertEqual(profile.menuBar, fixture.settings.menuBar)
        XCTAssertEqual(profile.alertRules, fixture.settings.alertRules); XCTAssertFalse(profile.alertsEnabled)
        XCTAssertEqual(profile.createdAt, profile.updatedAt)
    }

    func testCreateRejectsEmptyWhitespaceAndLongNamesWithoutMutation() {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        let names = ["", " \n\t ", String(repeating: "x", count: 61)]
        for name in names { assertProfileError(.invalidName) { try fixture.store.createFromCurrent(name: name) } }
        XCTAssertTrue(fixture.store.profiles.isEmpty)
        XCTAssertNil(fixture.defaults.data(forKey: SettingsStore.Key.profiles))
    }

    func testCreateAcceptsSixtyCharacters() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        let name = String(repeating: "é", count: 60)
        let profile = try fixture.store.createFromCurrent(name: name)
        XCTAssertEqual(profile.name, name)
    }

    func testCreateRejectsTrimmedCaseInsensitiveDuplicate() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        _ = try fixture.store.createFromCurrent(name: "Quiet")
        assertProfileError(.duplicateName) { try fixture.store.createFromCurrent(name: " qUIET ") }
        XCTAssertEqual(fixture.store.profiles.count, 1)
    }

    func testRenamePreservesIdentityCreationDateAndConfiguration() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        let original = try fixture.store.createFromCurrent(name: "Original")
        let renamed = try fixture.store.rename(id: original.id, to: " Renamed ")
        XCTAssertEqual(renamed.id, original.id)
        XCTAssertEqual(renamed.createdAt, original.createdAt)
        XCTAssertGreaterThan(renamed.updatedAt, original.updatedAt)
        XCTAssertEqual(renamed.fans, original.fans)
        XCTAssertEqual(renamed.menuBar, original.menuBar)
        XCTAssertEqual(renamed.alertRules, original.alertRules); XCTAssertEqual(renamed.alertsEnabled, original.alertsEnabled)
    }

    func testRenameRejectsDuplicateWithoutChangingProfile() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        _ = try fixture.store.createFromCurrent(name: "First")
        let second = try fixture.store.createFromCurrent(name: "Second")
        assertProfileError(.duplicateName) { try fixture.store.rename(id: second.id, to: " first ") }
        XCTAssertEqual(fixture.store.profile(id: second.id), second)
    }

    func testUpdatePreservesIdentityNameAndCreationDate() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        let original = try fixture.store.createFromCurrent(name: "Profile")
        fixture.settings.fans.mode = .fixed; fixture.settings.fans.fixedPercent = 65
        fixture.settings.menuBar.secondary = .temperature(.sensor(secondarySensor))
        fixture.settings.alertsEnabled = false; fixture.settings.alertRules = [AlertRule(subject: .sensor(alertSensor), thresholdC: 90)]
        let updated = try fixture.store.updateFromCurrent(id: original.id)
        XCTAssertEqual(updated.id, original.id); XCTAssertEqual(updated.name, original.name)
        XCTAssertEqual(updated.createdAt, original.createdAt); XCTAssertGreaterThan(updated.updatedAt, original.updatedAt)
        XCTAssertEqual(updated.fans, fixture.settings.fans); XCTAssertEqual(updated.menuBar, fixture.settings.menuBar)
        XCTAssertEqual(updated.alertRules, fixture.settings.alertRules); XCTAssertFalse(updated.alertsEnabled)
    }

    func testProfilesAreOrderedByMostRecentlyUpdated() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        let first = try fixture.store.createFromCurrent(name: "First")
        let second = try fixture.store.createFromCurrent(name: "Second")
        XCTAssertEqual(fixture.store.profiles.map(\.id), [second.id, first.id])
        _ = try fixture.store.rename(id: first.id, to: "First updated")
        XCTAssertEqual(fixture.store.profiles.map(\.id), [first.id, second.id])
    }

    func testProfilesPersistAsJSONAcrossStoreRecreation() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        fixture.settings.fans.curveAC = FanCurve(input: .sensor(acSensor), points: [])
        let created = try fixture.store.createFromCurrent(name: "Persisted")
        let settings = SettingsStore(defaults: fixture.defaults)
        let reopened = ProfileStore(settings: settings)
        XCTAssertEqual(reopened.profiles, [created])
        let data = try XCTUnwrap(fixture.defaults.data(forKey: SettingsStore.Key.profiles))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(json.count, 1)
    }

    func testSettingsResetRemovesPersistedProfiles() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        _ = try fixture.store.createFromCurrent(name: "Profile")
        fixture.settings.resetToDefaults()
        XCTAssertTrue(fixture.settings.profiles.isEmpty)
        XCTAssertNil(fixture.defaults.data(forKey: SettingsStore.Key.profiles))
        XCTAssertTrue(ProfileStore(settings: SettingsStore(defaults: fixture.defaults)).profiles.isEmpty)
    }

    func testSettingsResetReloadsExistingStoreAndPreventsResurrection() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        let profile = try fixture.store.createFromCurrent(name: "Profile")
        fixture.settings.resetToDefaults()
        XCTAssertTrue(fixture.store.profiles.isEmpty)
        assertProfileError(.profileNotFound(profile.id)) { try fixture.store.updateFromCurrent(id: profile.id) }
        XCTAssertTrue(fixture.store.profiles.isEmpty)
        XCTAssertNil(fixture.defaults.data(forKey: SettingsStore.Key.profiles))
    }

    func testDeleteRemovesProfileAndPersistsDeletion() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        let profile = try fixture.store.createFromCurrent(name: "Profile")
        try fixture.store.delete(id: profile.id)
        XCTAssertNil(fixture.store.profile(id: profile.id))
        XCTAssertTrue(fixture.store.profiles.isEmpty)
        XCTAssertTrue(SettingsStore(defaults: fixture.defaults).profiles.isEmpty)
    }

    func testStaleIDRenameUpdateDeleteAndApplyDoNotMutate() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        let existing = try fixture.store.createFromCurrent(name: "Existing")
        let stale = UUID(), before = fixture.store.profiles
        let persisted = fixture.defaults.data(forKey: SettingsStore.Key.profiles)
        assertProfileError(.profileNotFound(stale)) { try fixture.store.rename(id: stale, to: "Name") }
        assertProfileError(.profileNotFound(stale)) { try fixture.store.updateFromCurrent(id: stale) }
        assertProfileError(.profileNotFound(stale)) { try fixture.store.delete(id: stale) }
        assertProfileError(.profileNotFound(stale)) { try fixture.store.apply(id: stale) }
        XCTAssertEqual(fixture.store.profiles, before)
        XCTAssertEqual(fixture.store.profile(id: existing.id), existing); XCTAssertEqual(fixture.defaults.data(forKey: SettingsStore.Key.profiles), persisted)
    }

    func testApplyWithoutApplicatorDoesNotMutateConfiguration() throws {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        let profile = try fixture.store.createFromCurrent(name: "Profile")
        let fans = fixture.settings.fans, menuBar = fixture.settings.menuBar, rules = fixture.settings.alertRules
        assertProfileError(.applicatorUnavailable) { try fixture.store.apply(id: profile.id) }
        XCTAssertEqual(fixture.settings.fans, fans)
        XCTAssertEqual(fixture.settings.menuBar, menuBar)
        XCTAssertEqual(fixture.settings.alertRules, rules)
        XCTAssertEqual(fixture.store.profiles, [profile])
    }

    func testSensorIDsCoverEverySpecificReferenceLocation() {
        let profile = makeSensorReferenceProfile()
        let expected: Set<SensorID> = [acSensor, batterySensor, primarySensor, secondarySensor, customSensor, alertSensor]
        XCTAssertEqual(ProfileValidation.sensorIDs(in: profile), expected)
    }

    func testSensorValidationAcceptsAvailableReferences() {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        let ids: Set<SensorID> = [acSensor, batterySensor, primarySensor, secondarySensor, customSensor, alertSensor]
        let sensors = makeSensorStore(settings: fixture.settings, ids: ids)
        XCTAssertNoThrow(try ProfileValidation.validateSensors(makeSensorReferenceProfile(), in: sensors))
    }

    func testMissingSensorsRejectWithoutMutatingSettingsOrProfiles() {
        let fixture = makeProfileFixture(); defer { fixture.clean() }
        let sensors = makeSensorStore(settings: fixture.settings, ids: [acSensor])
        let expectedMissing = [batterySensor, primarySensor, secondarySensor, customSensor, alertSensor].sorted()
        let fans = fixture.settings.fans, menuBar = fixture.settings.menuBar, rules = fixture.settings.alertRules
        assertProfileError(.missingSensors(expectedMissing)) {
            try ProfileValidation.validateSensors(makeSensorReferenceProfile(), in: sensors)
        }
        XCTAssertEqual(fixture.settings.fans, fans); XCTAssertEqual(fixture.settings.menuBar, menuBar)
        XCTAssertEqual(fixture.settings.alertRules, rules); XCTAssertTrue(fixture.store.profiles.isEmpty)
    }
}

@MainActor
private final class ProfileTestClock {
    private var date: Date
    init(_ date: Date) { self.date = date }
    func advance() -> Date {
        date = date.addingTimeInterval(1)
        return date
    }
}

@MainActor
private struct ProfileTestFixture {
    let suite: String
    let defaults: UserDefaults
    let settings: SettingsStore
    let store: ProfileStore
    func clean() { defaults.removePersistentDomain(forName: suite) }
}

@MainActor
private func makeProfileFixture() -> ProfileTestFixture {
    let suite = "ThermikProfileTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let clock = ProfileTestClock(Date(timeIntervalSince1970: 1_000))
    let settings = SettingsStore(defaults: defaults)
    let store = ProfileStore(settings: settings, now: { clock.advance() })
    return ProfileTestFixture(suite: suite, defaults: defaults, settings: settings, store: store)
}

private func makeProfile(fans: FanUserConfig = FanUserConfig(), menuBar: MenuBarConfig = MenuBarConfig(),
                         alertRules: [AlertRule] = []) -> ThermikProfile {
    ThermikProfile(id: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!, name: "Profile",
                   createdAt: Date(timeIntervalSince1970: 100), updatedAt: Date(timeIntervalSince1970: 100),
                   fans: fans, menuBar: menuBar, alertsEnabled: true, alertRules: alertRules)
}

private func makeSensorReferenceProfile() -> ThermikProfile {
    var fans = FanUserConfig()
    fans.curveAC = FanCurve(input: .sensor(acSensor), points: [])
    fans.curveBattery = FanCurve(input: .sensor(batterySensor), points: [])
    var menuBar = MenuBarConfig()
    menuBar.primary = .temperature(.sensor(primarySensor))
    menuBar.secondary = .temperature(.sensor(secondarySensor))
    menuBar.custom = MenuBarCustomLabel(items: [MenuBarLabelItem(metric: .temperature(.sensor(customSensor))),
                                                MenuBarLabelItem(metric: .temperature(.aggregate(.cpuAverage)))])
    let alerts = [AlertRule(subject: .sensor(alertSensor)), AlertRule(subject: .aggregate(.cpuHottest))]
    return makeProfile(fans: fans, menuBar: menuBar, alertRules: alerts)
}

@MainActor
private func makeSensorStore(settings: SettingsStore, ids: Set<SensorID>) -> SensorStore {
    let store = SensorStore(settings: settings)
    store.load(inventory: makeSensorInventory(ids: ids.sorted()))
    return store
}

private func makeSensorInventory(ids: [SensorID]) -> SensorInventory {
    let identity = ChipIdentity(platformName: "test", targetType: nil, modelIdentifier: "TestMac", chipName: "TestChip",
                                isAppleSilicon: true, smcPlatform: nil)
    return SensorInventory(identity: identity, sensors: ids.map(makeSensor), headline: [:], safetySet: [],
                           fanProfile: .none, catalogStatus: .heuristic(platform: "test"), smcAvailable: true,
                           smcKeyCount: ids.count, dieLayout: [], fanNames: nil)
}

private func makeSensor(id: SensorID) -> Sensor {
    let descriptor = SensorDescriptor(key: id.key, name: id.key, group: .cpuPerformance)
    return Sensor(id: id, quantity: .temperature, descriptor: descriptor, smcType: nil, isHeuristic: false)
}

private func assertProfileError<T>(_ expected: ProfileError, _ operation: () throws -> T,
                                   file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertThrowsError(try operation(), file: file, line: line) { error in
        XCTAssertEqual(error as? ProfileError, expected, file: file, line: line)
    }
}
