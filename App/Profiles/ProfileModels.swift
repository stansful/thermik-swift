import Foundation
import ThermikCore

struct ThermikProfile: Codable, Identifiable, Hashable, Sendable {
    static let nameLimit = 60

    let id: UUID
    var name: String
    let createdAt: Date
    var updatedAt: Date
    var fans: FanUserConfig
    var menuBar: MenuBarConfig
    var alertsEnabled: Bool
    var alertRules: [AlertRule]
}

enum ProfileError: Error, Equatable, Sendable {
    case invalidName
    case duplicateName
    case profileNotFound(UUID)
    case applicatorUnavailable
    case missingSensors([SensorID])
    case fanless
    case fanControlUnavailable
    case foreignController
}
