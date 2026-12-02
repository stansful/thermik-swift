import ServiceManagement
import ThermikCore
import ThermikHelperShared
import XCTest

private func managerHelperInfo(build: String = "42") -> HelperInfo {
    HelperInfo(protocolVersion: ThermikHelper.protocolVersion, helperVersion: "test", helperBuild: build, pid: 1,
               installKind: .development, fanCount: 2, scheme: "test")
}

@MainActor
private func expectPostflightFailure(_ operation: @MainActor () async throws -> Void) async {
    do { try await operation(); XCTFail("Expected postflight failure") }
    catch HelperMaintenanceError.postflightFailed {}
    catch { XCTFail("Unexpected error: \(error)") }
}

@MainActor
private func refreshAsReady(_ manager: HelperManager) async {
    manager.refreshProbe = { .ready(managerHelperInfo()) }
    await manager.refresh()
}

private func prepareApprovalRetry(_ mock: MockFanHelperClient) async {
    mock.residualOwnershipAfterMaintenance = false
    try? await mock.resetAllFans()
}

@MainActor
private final class ApprovalProbe {
    var status: SMAppService.Status = .enabled
    var states: [HelperManager.State] = [.requiresApproval, .ready(managerHelperInfo())]
    func nextState() -> HelperManager.State { states.removeFirst() }
}

@MainActor
private func approvalManager() throws -> (HelperManager, MockFanHelperClient, ApprovalProbe) {
    let manager = HelperManager(demo: true, bundledHelperBuild: "42")
    let mock = try XCTUnwrap(manager.client as? MockFanHelperClient)
    let probe = ApprovalProbe()
    manager.maintenanceStateProbe = { probe.nextState() }
    manager.approvalStatusProbe = { probe.status }
    return (manager, mock, probe)
}

private typealias OperationResult = Result<Void, Error>

private actor MaintenanceGate {
    private var entered = false
    private var releaseRequested = false
    private var entryContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func enter() async {
        if entered { return }
        entered = true
        entryContinuation?.resume()
        entryContinuation = nil
        if releaseRequested { return }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitForEntry() async {
        if entered { return }
        await withCheckedContinuation { entryContinuation = $0 }
    }

    func release() {
        releaseRequested = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

@MainActor
private func concurrentUpgrades(_ manager: HelperManager, mock: MockFanHelperClient) async
        -> (first: OperationResult, second: OperationResult, calls: [String]) {
    let gate = MaintenanceGate()
    mock.maintenanceHook = { await gate.enter() }
    let first = Task { try await manager.upgrade() }
    await gate.waitForEntry()
    let second = Task { try await manager.upgrade() }
    let secondResult = await second.result
    await gate.release()
    return (await first.result, secondResult, mock.maintenanceCalls)
}

@MainActor
final class HelperManagerTests: XCTestCase {
    func testNeedsUpgradeReleasesInstallsAndReconnects() async throws {
        let manager = HelperManager(demo: true, bundledHelperBuild: "42")
        let mock = try XCTUnwrap(manager.client as? MockFanHelperClient)
        manager.apply(.needsUpgrade(installed: "41", bundled: "42"))
        XCTAssertFalse(manager.isReady)
        XCTAssertTrue(manager.client is UnavailableFanHelperClient)
        try await manager.upgrade()
        XCTAssertEqual(mock.maintenanceCalls, ["release", "state", "install", "hello", "state", "hello"])
        XCTAssertTrue(manager.isReady)
        XCTAssertTrue(manager.client === mock)
    }

    func testNeedsUpgradePreflightUsesExistingConnection() {
        let manager = HelperManager(demo: false, bundledHelperBuild: "42")
        manager.apply(.needsUpgrade(installed: "41", bundled: "42"))
        XCTAssertFalse(manager.isReady)
        XCTAssertTrue(manager.client is UnavailableFanHelperClient)
        XCTAssertTrue(manager.upgradePreflightClient is HelperConnection)
    }

    func testRejectedLegacyPreflightReachesInstallationAndVerifiedReconnect() async throws {
        let manager = HelperManager(demo: true, bundledHelperBuild: "42")
        let mock = try XCTUnwrap(manager.client as? MockFanHelperClient)
        manager.apply(.needsUpgrade(installed: "41", bundled: "42"))
        mock.rejectsClient = true
        manager.legacyClientRejected = true
        try await manager.upgrade()
        XCTAssertEqual(mock.maintenanceCalls, ["install", "hello", "state", "hello"])
        XCTAssertTrue(manager.isReady)
    }

    func testUnrelatedPreflightHardwareFailureStillAborts() async throws {
        let manager = HelperManager(demo: true, bundledHelperBuild: "42")
        let mock = try XCTUnwrap(manager.client as? MockFanHelperClient)
        manager.apply(.needsUpgrade(installed: "41", bundled: "42"))
        mock.resetError = NSError.thermikHelper(.hardwareFailure, "injected preflight failure")
        do { try await manager.upgrade(); XCTFail("Expected preflight failure") }
        catch { XCTAssertEqual((error as NSError).thermikHelperCode, .hardwareFailure) }
        XCTAssertEqual(mock.maintenanceCalls, ["release"])
        XCTAssertFalse(manager.isReady)
    }

    func testConcurrentUpgradeRejectsSecondBeforeItCanSuspend() async throws {
        let manager = HelperManager(demo: true, bundledHelperBuild: "42")
        let mock = try XCTUnwrap(manager.client as? MockFanHelperClient)
        let result = await concurrentUpgrades(manager, mock: mock)
        guard case .failure(let error) = result.second else { return XCTFail("Second upgrade overlapped") }
        XCTAssertEqual(error as? HelperLifecycleError, .operationInProgress)
        if case .failure(let error) = result.first { XCTFail("First upgrade failed: \(error)") }
        XCTAssertEqual(result.calls.filter { $0 == "install" }.count, 1)
        XCTAssertTrue(manager.isReady)
    }

    func testMissingBundledBuildPreparesAutoBeforeFailing() async throws {
        let manager = HelperManager(demo: true)
        XCTAssertNil(manager.bundledHelperBuild)
        let mock = try XCTUnwrap(manager.client as? MockFanHelperClient)
        _ = try await mock.setFanTarget(0, rpm: 2500, leaseSeconds: 30)
        manager.prepareEngineForMaintenance = { try? await mock.resetAllFans() }
        await expectPostflightFailure { try await manager.upgrade() }
        let state = try await mock.state()
        XCTAssertFalse(state.isControlling)
        XCTAssertEqual(mock.maintenanceCalls, ["release", "release", "state", "state"])
    }

    func testPostflightFailureRefreshStaysUnavailableUntilVerifiedRetry() async throws {
        let manager = HelperManager(demo: true, bundledHelperBuild: "42")
        let mock = try XCTUnwrap(manager.client as? MockFanHelperClient)
        mock.residualOwnershipAfterMaintenance = true
        await expectPostflightFailure { try await manager.upgrade() }
        await refreshAsReady(manager)
        XCTAssertFalse(manager.isReady)
        mock.residualOwnershipAfterMaintenance = false
        try await manager.upgrade()
        XCTAssertTrue(manager.isReady)
    }

    func testInstallRequiresApprovalReturnsThenAwaitApprovalVerifiesReady() async throws {
        let fixture = try approvalManager()
        try await fixture.0.install()
        XCTAssertEqual(fixture.0.state, .requiresApproval)
        XCTAssertFalse(fixture.0.isReady)
        let approved = await fixture.0.awaitApproval()
        XCTAssertTrue(approved)
        XCTAssertTrue(fixture.0.isReady)
        XCTAssertEqual(fixture.1.maintenanceCalls, ["install", "install", "hello", "state", "hello"])
    }

    func testApprovalTimeoutCannotClearVerificationLatch() async throws {
        let fixture = try approvalManager()
        try await fixture.0.install()
        XCTAssertEqual(fixture.0.state, .requiresApproval)
        await refreshAsReady(fixture.0)
        let approved = await fixture.0.awaitApproval(timeout: .zero)
        XCTAssertFalse(approved)
        XCTAssertFalse(fixture.0.isReady)
        XCTAssertEqual(fixture.0.state, .requiresApproval)
    }

    func testApprovalCompletionAfterPostflightFailureRequiresVerification() async throws {
        let manager = HelperManager(demo: true, bundledHelperBuild: "42")
        let mock = try XCTUnwrap(manager.client as? MockFanHelperClient)
        mock.residualOwnershipAfterMaintenance = true
        let rejected = await manager.finishApproval()
        XCTAssertFalse(rejected)
        await refreshAsReady(manager)
        XCTAssertFalse(manager.isReady)
        await prepareApprovalRetry(mock)
        let approved = await manager.finishApproval()
        XCTAssertTrue(approved)
    }
}
