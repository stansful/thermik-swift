import Foundation
import ThermikCore
import XCTest

@MainActor
final class IntentStartupTests: XCTestCase {
    func testEnvironmentWaitsForRealFirstSensorTick() async throws {
        let environment = AppEnvironment(demo: true), completion = IntentStartupCompletion()
        XCTAssertNil(environment.sensors.lastUpdate)
        let pending = Task { try await waitForEnvironment(marking: completion) }
        try await Task.sleep(for: .milliseconds(200))
        let finishedBeforeTick = await completion.finished
        XCTAssertFalse(finishedBeforeTick)
        environment.sensors.consume(makeIntentStartupTick())
        let returned = try await pending.value
        XCTAssertTrue(returned === environment)
    }

    func testEnvironmentReturnsImmediatelyWhenAlreadyReady() async throws {
        let environment = AppEnvironment(demo: true)
        environment.sensors.consume(makeIntentStartupTick())
        let start = ContinuousClock.now
        let returned = try await ThermikIntents.environment()
        XCTAssertTrue(returned === environment)
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(100))
    }
}

// Unhosted xctest has no UserNotifications app-bundle proxy. Replace only that platform boundary;
// the tests still use the real demo AppEnvironment, stores, samplers, and SensorStore.consume.
enum NotificationAction: Sendable, Equatable {
    case open(Route?)
    case setFansMax
    case snooze1h
}

struct AlertNotification: Sendable {
    var id: String
    var title: String
    var body: String
    var threadID: String
    var route: Route?
    var offerFanActions: Bool
    var soundName: String?
}

@MainActor final class NotificationService {
    var onAction: (NotificationAction) -> Void = { _ in }
    func authorizationStatus() async -> NotificationAuthorization { .unknown }
    func requestAuthorization() async -> NotificationAuthorization { .unknown }
    func post(_ notification: AlertNotification) async {}
    func openSystemSettings() {}
}

private actor IntentStartupCompletion {
    private(set) var finished = false
    func markFinished() { finished = true }
}

@MainActor
private func waitForEnvironment(marking completion: IntentStartupCompletion) async throws -> AppEnvironment {
    let environment = try await ThermikIntents.environment()
    await completion.markFinished()
    return environment
}

private func makeIntentStartupTick() -> Tick {
    let date = Date()
    return Tick(sequence: 1, date: date, dt: 1, sensors: .empty(date), system: nil, isFirstAfterWake: false)
}
