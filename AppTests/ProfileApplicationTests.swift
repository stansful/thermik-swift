import AppIntents
import Foundation
import ThermikCore
import ThermikHelperShared
import ThermikSMC
import XCTest

private let applicationSensor = SensorID.smc("ProfileSensor")
private let missingApplicationSensor = SensorID.smc("MissingProfileSensor")

@MainActor
final class ProfileApplicationTests: XCTestCase {
    func testProfileErrorIntentResourcesReuseLocalizedSettingsWording() throws {
        let bundle = try applicationBundle()
        for (error, english, russian) in profileErrorMessages() {
            let convertible: any CustomLocalizedStringResourceConvertible = error
            XCTAssertEqual(error.settingsMessage, english)
            XCTAssertEqual(String(localized: convertible.localizedStringResource), english)
            XCTAssertEqual(localizedProfileMessage(convertible, bundle: bundle, locale: Locale(identifier: "ru")), russian)
        }
    }

    func testApplyUpdatesEveryConfigurationSectionWithProfileReason() throws {
        let profile = makeApplicationProfile(), fixture = makeApplicationFixture(profile: profile)
        defer { fixture.clean() }
        try fixture.store.apply(id: profile.id)
        XCTAssertEqual(fixture.settings.fans, profile.fans)
        XCTAssertEqual(fixture.settings.menuBar, profile.menuBar)
        XCTAssertEqual(fixture.settings.alertsEnabled, profile.alertsEnabled)
        XCTAssertEqual(fixture.settings.alertRules, profile.alertRules)
        XCTAssertEqual(fixture.fans.mode, profile.fans.mode)
        XCTAssertEqual(modeChanges(in: fixture).map(\.reason), [.profile])
        XCTAssertEqual(SettingsStore(defaults: fixture.defaults).menuBar, profile.menuBar)
    }

    func testApplyDoesNotChangeLoggingOrPersistenceKeys() throws {
        let fixture = makeApplicationFixture(profile: makeApplicationProfile())
        defer { fixture.clean() }
        fixture.settings.log.enabled = true
        fixture.settings.temperatureHistoryEnabled = false
        fixture.settings.diagnosticHistoryEnabled = true
        fixture.settings.automaticThermalSessionsEnabled = true
        let keys = persistenceKeys(), before = fixture.defaults.persistentDomain(forName: fixture.suite)
        try fixture.store.apply(id: fixture.store.profiles[0].id)
        assertKeys(keys, unchangedFrom: before, in: fixture)
    }

    func testMissingSensorRejectsBeforeAnyMutation() {
        var profile = makeApplicationProfile()
        profile.alertRules = [AlertRule(subject: .sensor(missingApplicationSensor))]
        let fixture = makeApplicationFixture(profile: profile)
        defer { fixture.clean() }
        let before = SettingsSnapshot(settings: fixture.settings)
        assertApplicationError(.missingSensors([missingApplicationSensor])) { try fixture.store.apply(id: profile.id) }
        XCTAssertEqual(SettingsSnapshot(settings: fixture.settings), before)
    }

    func testFanlessMacRejectsBeforeAnyMutation() {
        let profile = makeApplicationProfile()
        let fixture = makeApplicationFixture(profile: profile, hardware: .none)
        defer { fixture.clean() }
        let before = SettingsSnapshot(settings: fixture.settings)
        assertApplicationError(.fanless) { try fixture.store.apply(id: profile.id) }
        XCTAssertEqual(SettingsSnapshot(settings: fixture.settings), before)
    }

    func testUnavailableHelperRejectsBeforeAnyMutation() {
        let fixture = makeApplicationFixture(profile: makeApplicationProfile())
        defer { fixture.clean() }
        fixture.helper.apply(.unreachable("test"))
        let before = SettingsSnapshot(settings: fixture.settings)
        assertApplicationError(.fanControlUnavailable) { try fixture.store.apply(id: fixture.store.profiles[0].id) }
        XCTAssertEqual(SettingsSnapshot(settings: fixture.settings), before)
    }

    func testForeignControllerRejectsBeforeAnyMutation() {
        let profile = makeApplicationProfile()
        let fixture = makeApplicationFixture(profile: profile, demoHelper: false)
        defer { fixture.clean() }
        let date = Date().addingTimeInterval(30)
        fixture.fans.consume(makeFanTick(mode: .manual, date: date))
        fixture.fans.consume(makeFanTick(mode: .manual, date: date.addingTimeInterval(1)))
        let before = SettingsSnapshot(settings: fixture.settings)
        assertApplicationError(.foreignController) { try fixture.store.apply(id: profile.id) }
        XCTAssertEqual(SettingsSnapshot(settings: fixture.settings), before)
    }

    func testSynchronousFanFailureRestoresPreviousConfiguration() {
        let profile = makeApplicationProfile(), fixture = makeApplicationFixture(profile: profile)
        defer { fixture.clean() }
        let applicator = ProfileApplicator(settings: fixture.settings, sensors: fixture.sensors, fans: fixture.fans) {
            fixture.settings.fans = $0
            throw ProfileApplicationTestError.refused
        }
        let before = SettingsSnapshot(settings: fixture.settings)
        XCTAssertThrowsError(try applicator.apply(profile))
        XCTAssertEqual(SettingsSnapshot(settings: fixture.settings), before)
    }

    func testRealFanStoreRefusalAfterValidationRestoresPreviousConfiguration() {
        let profile = makeApplicationProfile(), fixture = makeApplicationFixture(profile: profile)
        defer { fixture.clean() }
        fixture.fans.profileModeChangeWillBegin = { fixture.helper.apply(.unreachable("control lost")) }
        let before = SettingsSnapshot(settings: fixture.settings)
        assertApplicationError(.fanControlUnavailable) { try fixture.store.apply(id: profile.id) }
        XCTAssertEqual(SettingsSnapshot(settings: fixture.settings), before)
        XCTAssertEqual(fixture.fans.mode, .system)
        XCTAssertTrue(modeChanges(in: fixture).isEmpty)
    }

    func testLaterHelperFailureUsesNormalAutoPathWithoutProfileRollback() async throws {
        let profile = makeApplicationProfile()
        let fixture = makeApplicationFixture(profile: profile, hardware: makeFanHardware(index: 2))
        defer { fixture.clean() }
        try fixture.store.apply(id: profile.id)
        fixture.fans.consume(makeFanTick(index: 2))
        await waitForAuto(in: fixture.fans)
        XCTAssertEqual(modeChanges(in: fixture).map(\.reason), [.profile, .helperUnavailable])
        XCTAssertEqual(fixture.settings.menuBar, profile.menuBar)
        XCTAssertEqual(fixture.settings.alertRules, profile.alertRules)
        XCTAssertEqual(fixture.settings.fans.fixedPercent, profile.fans.fixedPercent)
    }

    func testDeletedProfileFailsWithoutMutation() throws {
        let profile = makeApplicationProfile(), fixture = makeApplicationFixture(profile: profile)
        defer { fixture.clean() }
        try fixture.store.delete(id: profile.id)
        let before = SettingsSnapshot(settings: fixture.settings)
        assertApplicationError(.profileNotFound(profile.id)) { try fixture.store.apply(id: profile.id) }
        XCTAssertEqual(SettingsSnapshot(settings: fixture.settings), before)
    }

    func testShortcutQueryUsesCurrentProfileStore() async throws {
        let profile = makeApplicationProfile(), fixture = makeApplicationFixture(profile: profile)
        defer { fixture.clean(); AppEnvironment.current = nil }
        AppEnvironment.current = AppEnvironment(fixture: fixture)
        let query = ThermikProfileQuery()
        let suggested = try await query.suggestedEntities()
        let selected = try await query.entities(for: [profile.id])
        let unknown = try await query.entities(for: [UUID()])
        XCTAssertEqual(suggested.map(\.id), [profile.id])
        XCTAssertEqual(selected.map(\.name), [profile.name])
        XCTAssertTrue(unknown.isEmpty)
    }

    func testShortcutApplyUsesStorePathAndProfileReason() async throws {
        let profile = makeApplicationProfile(), fixture = makeApplicationFixture(profile: profile)
        defer { fixture.clean(); AppEnvironment.current = nil }
        AppEnvironment.current = AppEnvironment(fixture: fixture)
        let entity = try await ThermikProfileQuery().entities(for: [profile.id])[0]
        let intent = ApplyThermikProfileIntent()
        intent.profile = entity
        _ = try await intent.perform()
        XCTAssertEqual(fixture.settings.menuBar, profile.menuBar)
        XCTAssertEqual(fixture.settings.alertRules, profile.alertRules)
        XCTAssertEqual(modeChanges(in: fixture).map(\.reason), [.profile])
    }

    func testDeletedShortcutEntityFailsWithoutMutation() async throws {
        let profile = makeApplicationProfile(), fixture = makeApplicationFixture(profile: profile)
        defer { fixture.clean(); AppEnvironment.current = nil }
        AppEnvironment.current = AppEnvironment(fixture: fixture)
        let entity = try await ThermikProfileQuery().entities(for: [profile.id])[0]
        try fixture.store.delete(id: profile.id)
        let intent = ApplyThermikProfileIntent()
        intent.profile = entity
        let before = SettingsSnapshot(settings: fixture.settings)
        await assertIntentError(.profileNotFound(profile.id), intent: intent)
        XCTAssertEqual(SettingsSnapshot(settings: fixture.settings), before)
    }

    func testMissingSensorShortcutFailsWithoutMutation() async throws {
        var profile = makeApplicationProfile()
        profile.alertRules = [AlertRule(subject: .sensor(missingApplicationSensor))]
        let fixture = makeApplicationFixture(profile: profile)
        defer { fixture.clean(); AppEnvironment.current = nil }
        AppEnvironment.current = AppEnvironment(fixture: fixture)
        let intent = ApplyThermikProfileIntent()
        intent.profile = ThermikProfileEntity(profile: profile)
        let before = SettingsSnapshot(settings: fixture.settings)
        await assertIntentError(.missingSensors([missingApplicationSensor]), intent: intent)
        XCTAssertEqual(SettingsSnapshot(settings: fixture.settings), before)
    }
}

@MainActor
final class AppEnvironment {
    static var current: AppEnvironment?
    let settings: SettingsStore
    let sensors: SensorStore
    let fans: FanStore
    let profiles: ProfileStore
    let sensorSampler: any SensorSampling
    let router: AppRouter
    let visibility: VisibilityTracker

    fileprivate init(fixture: ProfileApplicationFixture) {
        settings = fixture.settings
        sensors = fixture.sensors
        fans = fixture.fans
        profiles = fixture.store
        sensorSampler = DemoSensorSampler()
        router = AppRouter()
        visibility = VisibilityTracker()
    }

    init(settings: SettingsStore, sensors: SensorStore, fans: FanStore, profiles: ProfileStore) {
        self.settings = settings; self.sensors = sensors; self.fans = fans; self.profiles = profiles
        sensorSampler = DemoSensorSampler(); router = AppRouter(); visibility = VisibilityTracker()
    }
}

private enum ProfileApplicationTestError: Error { case refused }

@MainActor
private struct SettingsSnapshot: Equatable {
    let fans: FanUserConfig
    let menuBar: MenuBarConfig
    let alertsEnabled: Bool
    let alertRules: [AlertRule]

    init(settings: SettingsStore) {
        fans = settings.fans
        menuBar = settings.menuBar
        alertsEnabled = settings.alertsEnabled
        alertRules = settings.alertRules
    }
}

@MainActor
private struct FanApplicationFixture {
    let events: EventLogStore
    let helper: HelperManager
    let sensors: SensorStore
    let fans: FanStore
}

@MainActor
private struct ProfileApplicationFixture {
    let suite: String
    let defaults: UserDefaults
    let settings: SettingsStore
    let core: FanApplicationFixture
    let store: ProfileStore
    var events: EventLogStore { core.events }
    var helper: HelperManager { core.helper }
    var sensors: SensorStore { core.sensors }
    var fans: FanStore { core.fans }
    func clean() { defaults.removePersistentDomain(forName: suite) }
}

@MainActor
private func makeApplicationFixture(profile: ThermikProfile, hardware: FanHardwareProfile = makeFanHardware(),
                                    demoHelper: Bool = true) -> ProfileApplicationFixture {
    let suite = "ThermikProfileApplicationTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
    let settings = SettingsStore(defaults: defaults)
    settings.profiles = [profile]
    let core = makeFanFixture(settings: settings, hardware: hardware, demoHelper: demoHelper)
    let store = ProfileStore(settings: settings)
    store.attach(ProfileApplicator(settings: settings, sensors: core.sensors, fans: core.fans))
    return ProfileApplicationFixture(suite: suite, defaults: defaults, settings: settings, core: core, store: store)
}

@MainActor
private func makeFanFixture(settings: SettingsStore, hardware: FanHardwareProfile,
                            demoHelper: Bool) -> FanApplicationFixture {
    let events = EventLogStore(), helper = HelperManager(demo: demoHelper), router = AppRouter()
    let sensors = SensorStore(settings: settings), system = SystemStore()
    let fans = FanStore(settings: settings, sensors: sensors, system: system, helper: helper, events: events, router: router)
    sensors.load(inventory: makeSensorInventory(hardware: hardware))
    fans.load(profile: hardware, names: nil)
    sensors.consume(makeFanTick())
    return FanApplicationFixture(events: events, helper: helper, sensors: sensors, fans: fans)
}

private func makeApplicationProfile() -> ThermikProfile {
    let alerts = [AlertRule(subject: .sensor(applicationSensor), thresholdC: 88)]
    return ThermikProfile(id: UUID(), name: "Application", createdAt: Date(), updatedAt: Date(),
                          fans: makeApplicationFans(), menuBar: makeApplicationMenuBar(),
                          alertsEnabled: false, alertRules: alerts)
}

private func makeApplicationFans() -> FanUserConfig {
    var fans = FanUserConfig()
    fans.mode = .fixed
    fans.fixedPercent = 72
    fans.curveAC = FanCurve(input: .sensor(applicationSensor), points: [CurvePoint(50, 40)])
    return fans
}

private func makeApplicationMenuBar() -> MenuBarConfig {
    var menuBar = MenuBarConfig()
    menuBar.style = .custom
    menuBar.primary = .temperature(.sensor(applicationSensor))
    menuBar.custom = MenuBarCustomLabel(items: [MenuBarLabelItem(metric: .temperature(.sensor(applicationSensor)))])
    return menuBar
}

private func makeFanHardware(index: Int = 0) -> FanHardwareProfile {
    let fan = FanDescriptor(index: index, name: "Fan", minRPM: 1350, maxRPM: 5777, targetType: .flt,
                            modeKey: .fan(FanHardwareProfile.modeUpper, index))
    return FanHardwareProfile(fans: [fan], scheme: .appleSilicon(modeKeyTemplate: FanHardwareProfile.modeUpper, hasFtst: true))
}

private func makeSensorInventory(hardware: FanHardwareProfile) -> SensorInventory {
    let identity = ChipIdentity(platformName: "test", targetType: nil, modelIdentifier: "TestMac", chipName: "TestChip",
                                isAppleSilicon: true, smcPlatform: nil)
    let descriptor = SensorDescriptor(key: applicationSensor.key, name: applicationSensor.key, group: .cpuPerformance)
    let sensor = Sensor(id: applicationSensor, quantity: .temperature, descriptor: descriptor, smcType: nil, isHeuristic: false)
    return SensorInventory(identity: identity, sensors: [sensor], headline: [:], safetySet: [], fanProfile: hardware,
                           catalogStatus: .heuristic(platform: "test"), smcAvailable: true, smcKeyCount: 1,
                           dieLayout: [], fanNames: nil)
}

private func makeFanTick(index: Int = 0, mode: FanModeValue = .auto, date: Date = Date()) -> Tick {
    let snapshot = FanSnapshot(index: index, actualRPM: 2000, targetRPM: 2000, mode: mode, dutyCycle: nil, timestamp: date)
    let state = FanControlState(ftst: mode == .manual ? 1 : 0, forceBits: nil, fans: [snapshot])
    let frame = SensorFrame(date: date, values: [applicationSensor: 50], raw: [applicationSensor: 50], gated: [],
                            fans: state, power: .empty, isPostWake: false)
    return Tick(sequence: 1, date: date, dt: 1, sensors: frame, system: nil, isFirstAfterWake: false)
}

@MainActor
private func modeChanges(in fixture: ProfileApplicationFixture) -> [FanModeChange] {
    fixture.events.events.compactMap { event in
        guard case .fanModeChanged(let change) = event.payload else { return nil }
        return change
    }
}

private func persistenceKeys() -> [String] {
    [SettingsStore.Key.log, SettingsStore.Key.temperatureHistoryEnabled,
     SettingsStore.Key.diagnosticHistoryEnabled, SettingsStore.Key.automaticThermalSessionsEnabled]
}

@MainActor
private func assertKeys(_ keys: [String], unchangedFrom before: [String: Any]?, in fixture: ProfileApplicationFixture) {
    let after = fixture.defaults.persistentDomain(forName: fixture.suite)
    for key in keys { XCTAssertEqual(after?[key] as? NSObject, before?[key] as? NSObject) }
}

@MainActor
private func waitForAuto(in fans: FanStore) async {
    for _ in 0..<100 {
        if fans.mode == .system { return }
        await Task.yield()
    }
    XCTFail("Expected the normal fan failure path to return to Auto")
}

@MainActor
private func applicationBundle() throws -> Bundle {
    let products = Bundle(for: ProfileApplicationTests.self).bundleURL.deletingLastPathComponent()
    return try XCTUnwrap(Bundle(url: products.appendingPathComponent("Thermik.app")))
}

private func profileErrorMessages() -> [(ProfileError, String, String)] {
    return [
        (.invalidName, "Enter a profile name of 1 to 60 characters.", "Введите название профиля длиной от 1 до 60 символов."),
        (.duplicateName, "A profile with this name already exists.", "Профиль с таким названием уже существует."),
        (.profileNotFound(UUID()), "The selected profile no longer exists.", "Выбранный профиль больше не существует."),
        (.applicatorUnavailable, "Profile application is unavailable. Relaunch Thermik and try again.", "Применение профиля недоступно. Перезапустите Thermik и повторите попытку."),
        (.missingSensors([missingApplicationSensor]), "This profile cannot be applied because these sensors are missing: smc:MissingProfileSensor.", "Невозможно применить профиль: отсутствуют датчики: smc:MissingProfileSensor."),
        (.fanless, "This profile requires fan control, but this Mac has no fans.", "Для этого профиля требуется управление вентиляторами, но на этом Mac их нет."),
        (.fanControlUnavailable, "Fan control is unavailable. Check the Thermik helper and try again.", "Управление вентиляторами недоступно. Проверьте помощник Thermik и повторите попытку."),
        (.foreignController, "Another app is controlling the fans. Stop it before applying this profile.", "Вентиляторами управляет другое приложение. Остановите его перед применением профиля."),
    ]
}

private func localizedProfileMessage(_ convertible: any CustomLocalizedStringResourceConvertible,
                                     bundle: Bundle, locale: Locale) -> String {
    let source = convertible.localizedStringResource
    let resource = LocalizedStringResource(source.defaultValue, table: source.table, locale: locale,
                                           bundle: .atURL(bundle.bundleURL))
    return String(localized: resource)
}

private func assertApplicationError(_ expected: ProfileError, _ operation: () throws -> Void) {
    XCTAssertThrowsError(try operation()) { XCTAssertEqual($0 as? ProfileError, expected) }
}

private func assertIntentError(_ expected: ProfileError, intent: ApplyThermikProfileIntent) async {
    do { _ = try await intent.perform(); XCTFail("Expected profile application to fail") }
    catch { XCTAssertEqual(error as? ProfileError, expected) }
}
