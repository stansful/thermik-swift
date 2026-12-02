import Foundation

enum ThermalSessionLocation {
    static func production(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Thermik/ThermalSessions", isDirectory: true)
    }

    static func demo(temporary: URL, bundleIdentifier: String) -> URL {
        temporary.appendingPathComponent("ThermikSessionDemo", isDirectory: true)
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("ThermalSessions", isDirectory: true)
    }
}
