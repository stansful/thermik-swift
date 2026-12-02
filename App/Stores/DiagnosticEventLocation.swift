import Foundation

enum DiagnosticEventLocation {
    static func production(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Thermik/DiagnosticEvents", isDirectory: true)
    }

    static func demo(temporary: URL, bundleIdentifier: String) -> URL {
        temporary.appendingPathComponent("ThermikDiagnosticEventsDemo", isDirectory: true)
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("DiagnosticEvents", isDirectory: true)
    }
}

enum DiagnosticEventSettings {
    static let enabledKey = "diagnostics.eventHistoryEnabled"

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? false
    }

    static func reset(in defaults: UserDefaults) {
        defaults.removeObject(forKey: enabledKey)
    }
}
