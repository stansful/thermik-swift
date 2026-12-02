import Foundation
import Testing
import ThermikHelperShared
@testable import ThermikCore

private actor MaintenanceCalls {
    private(set) var values: [String] = []

    func record(_ value: String) { values.append(value) }
}

private actor FakeFanHelperClient: FanHelperClient {
    private let name: String
    private let calls: MaintenanceCalls
    private let info: HelperInfo
    private let stateResponse: HelperState

    init(name: String, calls: MaintenanceCalls, info: HelperInfo = helperInfo(), state: HelperState? = nil) {
        self.name = name
        self.calls = calls
        self.info = info
        self.stateResponse = state ?? helperState(info: info)
    }

    func hello() async throws -> HelperInfo {
        await calls.record("\(name).hello")
        return info
    }

    func state() async throws -> HelperState {
        await calls.record("\(name).state")
        return stateResponse
    }

    func setFanTarget(_ index: Int, rpm: Double, leaseSeconds: Double) async throws -> Double { rpm }
    func setFanAutomatic(_ index: Int) async throws {}
    func renewLease(seconds: Double) async throws -> Bool { false }

    func resetAllFans() async throws {
        await calls.record("\(name).resetAllFans")
    }

    func uninstallLegacyHelper() async throws {}
    nonisolated func resetAllFansBlocking(timeout: TimeInterval) {}
}

private enum MaintenanceTestError: Error, Equatable {
    case reconnectFailed
}

private func helperInfo(protocolVersion: Int = ThermikHelper.protocolVersion, helperBuild: String = "42") -> HelperInfo {
    HelperInfo(protocolVersion: protocolVersion, helperVersion: "1.0", helperBuild: helperBuild, pid: 123,
               installKind: .development, fanCount: 0, scheme: "test")
}

private func helperState(info: HelperInfo = helperInfo(), isControlling: Bool = false) -> HelperState {
    HelperState(info: info, fans: [], ftst: 0, ftstSetByThermik: false, isControlling: isControlling,
                leaseRemainingSeconds: nil, safetyOverrideActive: false, foreignControllerSuspected: false,
                sleeping: false, lastRevertReason: nil, lastRevertDate: nil)
}

private func expectPostflightFailure(perform operation: () async throws -> any FanHelperClient) async {
    do {
        _ = try await operation()
        Issue.record("Expected residual ownership to fail")
    } catch HelperMaintenanceError.postflightFailed(let message) {
        #expect(!message.isEmpty)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

private func expectUpgradeIdentityFailure(info: HelperInfo, expectedError: HelperMaintenanceError) async {
    let calls = MaintenanceCalls()
    let original = FakeFanHelperClient(name: "old", calls: calls)
    let reconnected = FakeFanHelperClient(name: "new", calls: calls, info: info)
    await #expect(throws: expectedError) {
        try await HelperMaintenanceOperation.upgrade(client: original, prepareEngine: { await calls.record("prepareEngine") },
            install: { await calls.record("install") }, reconnect: { await calls.record("reconnect"); return reconnected }, expectedBuild: "42")
    }
    #expect(await calls.values == ["prepareEngine", "old.resetAllFans", "old.state", "install", "reconnect", "new.hello"])
}

private func expectInstallPostflightFailure() async {
    let calls = MaintenanceCalls()
    let original = FakeFanHelperClient(name: "old", calls: calls)
    let reconnected = FakeFanHelperClient(name: "new", calls: calls, state: helperState(isControlling: true))
    await expectPostflightFailure {
        try await HelperMaintenanceOperation.install(client: original, install: { await calls.record("install") },
            reconnect: { await calls.record("reconnect"); return reconnected }, expectedBuild: "42")
    }
    #expect(await calls.values == ["install", "reconnect", "new.hello", "new.state"])
}

private func expectUpgradePostflightFailure() async {
    let calls = MaintenanceCalls()
    let original = FakeFanHelperClient(name: "old", calls: calls)
    let reconnected = FakeFanHelperClient(name: "new", calls: calls, state: helperState(isControlling: true))
    await expectPostflightFailure {
        try await HelperMaintenanceOperation.upgrade(client: original, prepareEngine: { await calls.record("prepareEngine") },
            install: { await calls.record("install") }, reconnect: { await calls.record("reconnect"); return reconnected }, expectedBuild: "42")
    }
    #expect(await calls.values == ["prepareEngine", "old.resetAllFans", "old.state", "install", "reconnect", "new.hello", "new.state"])
}

@Suite("HelperMaintenanceTests") struct HelperMaintenanceTests {
    @Test func upgradeUsesExactSafeOrderAndReturnsVerifiedClient() async throws {
        let calls = MaintenanceCalls()
        let original = FakeFanHelperClient(name: "old", calls: calls)
        let reconnected = FakeFanHelperClient(name: "new", calls: calls)
        let result = try await HelperMaintenanceOperation.upgrade(client: original, prepareEngine: { await calls.record("prepareEngine") },
            install: { await calls.record("install") }, reconnect: { await calls.record("reconnect"); return reconnected }, expectedBuild: "42")
        #expect(result === reconnected)
        #expect(await calls.values == ["prepareEngine", "old.resetAllFans", "old.state", "install", "reconnect", "new.hello", "new.state"])
    }

    @Test func upgradeRejectsResidualOwnershipBeforeInstall() async {
        let calls = MaintenanceCalls()
        let original = FakeFanHelperClient(name: "old", calls: calls, state: helperState(isControlling: true))
        let reconnected = FakeFanHelperClient(name: "new", calls: calls)
        await #expect(throws: HelperMaintenanceError.releaseUnconfirmed) {
            try await HelperMaintenanceOperation.upgrade(client: original, prepareEngine: { await calls.record("prepareEngine") },
                install: { await calls.record("install") }, reconnect: { await calls.record("reconnect"); return reconnected }, expectedBuild: "42")
        }
        #expect(await calls.values == ["prepareEngine", "old.resetAllFans", "old.state"])
    }

    @Test func upgradeRejectsWrongBuildAndProtocol() async {
        await expectUpgradeIdentityFailure(info: helperInfo(helperBuild: "41"),
            expectedError: .unexpectedBuild(installed: "41", expected: "42"))
        await expectUpgradeIdentityFailure(info: helperInfo(protocolVersion: 999),
            expectedError: .unexpectedProtocol(installed: 999, expected: ThermikHelper.protocolVersion))
    }

    @Test func installAndUpgradeRejectResidualPostflightOwnership() async {
        await expectInstallPostflightFailure()
        await expectUpgradePostflightFailure()
    }

    @Test func failedReconnectDoesNotRunLaterSteps() async {
        let calls = MaintenanceCalls()
        let original = FakeFanHelperClient(name: "old", calls: calls)
        await #expect(throws: MaintenanceTestError.reconnectFailed) {
            try await HelperMaintenanceOperation.upgrade(client: original, prepareEngine: { await calls.record("prepareEngine") },
                install: { await calls.record("install") },
                reconnect: { await calls.record("reconnect"); throw MaintenanceTestError.reconnectFailed }, expectedBuild: "42")
        }
        #expect(await calls.values == ["prepareEngine", "old.resetAllFans", "old.state", "install", "reconnect"])
    }

    @Test func reauthorizationPreparesInstallsAndVerifiesWithoutPreflight() async throws {
        let calls = MaintenanceCalls()
        let reconnected = FakeFanHelperClient(name: "new", calls: calls)
        let result = try await HelperMaintenanceOperation.reauthorize(prepareEngine: { await calls.record("prepareEngine") },
            install: { await calls.record("install") }, reconnect: { await calls.record("reconnect"); return reconnected }, expectedBuild: "42")
        #expect(result === reconnected)
        #expect(await calls.values == ["prepareEngine", "install", "reconnect", "new.hello", "new.state"])
    }

    @Test func installDoesNotRequirePreflightRelease() async throws {
        let calls = MaintenanceCalls()
        let original = FakeFanHelperClient(name: "old", calls: calls)
        let reconnected = FakeFanHelperClient(name: "new", calls: calls)
        let result = try await HelperMaintenanceOperation.install(client: original, install: { await calls.record("install") },
            reconnect: { await calls.record("reconnect"); return reconnected }, expectedBuild: "42")
        #expect(result === reconnected)
        #expect(await calls.values == ["install", "reconnect", "new.hello", "new.state"])
    }
}
