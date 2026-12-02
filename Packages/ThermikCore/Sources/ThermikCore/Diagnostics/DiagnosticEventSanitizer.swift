import Foundation

public enum DiagnosticEventSanitizer {
    static let maxTokenBytes = 128
    private static let allowedBytes = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:_->()".utf8)
    private static let helperRevertReasons: Set<String> = [
        "leaseExpired", "leaseLost", "macOSReclaimed", "clientGone", "sleep", "startupRecovery",
        "sensorFailure", "overTemperature", "restoreRetry", "resetAll", "released", "uninstall",
        "overrideWriteFailed", "overrideReleased", "overrideReleaseFailed", "stopRestartFailed",
    ]

    public static func token(for payload: AppEventPayload) -> String? {
        validated(rawToken(for: payload))
    }

    static func isValidToken(_ token: String) -> Bool {
        let bytes = Array(token.utf8)
        return !bytes.isEmpty && bytes.count <= maxTokenBytes && bytes.allSatisfy(allowedBytes.contains)
    }

    private static func rawToken(for payload: AppEventPayload) -> String {
        switch payload {
        case .alertRaised: return "alert_raised"
        case .alertCleared: return "alert_cleared"
        case .fanModeChanged(let change): return "mode:\(change.from.rawValue)->\(change.to.rawValue)(\(change.reason.rawValue))"
        case .helperReverted(let reason): return helperRevertToken(reason)
        case .helperStatus, .safetyOverride, .systemWillSleep, .systemDidWake, .powerSourceChanged, .thermalPressureChanged:
            return stateToken(payload)
        case .appLaunched: return "launch"
        case .error: return "error"
        }
    }

    private static func stateToken(_ payload: AppEventPayload) -> String {
        switch payload {
        case .helperStatus(let status): return "helper:\(status?.rawValue ?? "ready")"
        case .safetyOverride(let engaged, _): return engaged ? "safety_on" : "safety_off"
        case .systemWillSleep: return "sleep"
        case .systemDidWake: return "wake"
        case .powerSourceChanged(let source): return "power:\(source.rawValue)"
        case .thermalPressureChanged(let pressure): return "pressure:\(pressure.rawValue)"
        default: return ""
        }
    }

    private static func helperRevertToken(_ reason: String) -> String {
        guard helperRevertReasons.contains(reason) else { return "helper_revert" }
        return "helper_revert:\(reason)"
    }

    private static func validated(_ token: String) -> String? {
        isValidToken(token) ? token : nil
    }
}
