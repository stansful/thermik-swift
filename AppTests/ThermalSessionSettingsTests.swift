import Foundation
import XCTest

@MainActor final class ThermalSessionSettingsTests: XCTestCase {
    func testAutomaticCaptureDefaultsOffPersistsAndResetsToAbsent() {
        let suite = "ThermalSessionSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(SettingsStore(defaults: defaults).automaticThermalSessionsEnabled)
        let settings = SettingsStore(defaults: defaults)
        settings.automaticThermalSessionsEnabled = true
        XCTAssertTrue(SettingsStore(defaults: defaults).automaticThermalSessionsEnabled)
        settings.resetToDefaults()
        XCTAssertFalse(settings.automaticThermalSessionsEnabled)
        XCTAssertNil(defaults.object(forKey: SettingsStore.Key.automaticThermalSessionsEnabled))
    }

    func testDemoAndProductionSessionLocationsAreDistinct() {
        let home = URL(fileURLWithPath: "/tmp/ThermikSessionHome")
        let production = ThermalSessionLocation.production(home: home)
        let demo = ThermalSessionLocation.demo(temporary: home, bundleIdentifier: "test.bundle")
        XCTAssertNotEqual(production, demo)
        XCTAssertEqual(production.lastPathComponent, "ThermalSessions")
        XCTAssertTrue(demo.path.contains("test.bundle"))
    }
}
