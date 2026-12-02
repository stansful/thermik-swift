import Foundation

enum TemperatureHistoryLocation {
    static func demo(temporary: URL, bundleIdentifier: String) -> URL {
        temporary.appendingPathComponent("ThermikHistoryDemo", isDirectory: true)
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("TemperatureHistory", isDirectory: true)
    }
}

enum TemperatureHistorySettings {
    static let enabledKey = "history.temperatureEnabled"

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }
}
