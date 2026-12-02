import Foundation
import ThermikCore
import ThermikHelperShared
import XCTest

@MainActor
final class FanControlCoordinatorTests: XCTestCase {
    func testMaintenanceInvalidatesLateManualReply() async {
        let client = BlockingFanHelperClient()
        let provider = FakeFanHelperProvider(client: client)
        let coordinator = FanControlCoordinator(helper: provider)
        var phases: [FanControlCoordinator.Phase] = []
        coordinator.onStateChange = { phases.append(coordinator.phase) }
        coordinator.apply([0: .rpm(4_200)])
        await waitUntil { client.isManualCallWaiting }
        await finishMaintenanceRace(coordinator, client: client)
        assertMaintenanceRelease(coordinator, client: client, phases: phases)
    }

    private func finishMaintenanceRace(_ coordinator: FanControlCoordinator, client: BlockingFanHelperClient) async {
        coordinator.apply([0: .system])
        coordinator.prepareForMaintenance()
        await waitUntil { client.resetCount == 1 }
        client.completeManualReply()
        await settleTasks()
    }

    private func assertMaintenanceRelease(_ coordinator: FanControlCoordinator, client: BlockingFanHelperClient,
                                          phases: [FanControlCoordinator.Phase]) {
        XCTAssertEqual(coordinator.phase, .idle)
        XCTAssertEqual(coordinator.lastSent, [0: .system])
        XCTAssertEqual(client.manualTargets, [4_200])
        XCTAssertEqual(client.resetCount, 1)
        XCTAssertEqual(client.renewalCount, 0)
        XCTAssertFalse(phases.contains(.engaged))
        XCTAssertFalse(coordinator.mayHoldFans)
    }

    private func waitUntil(_ condition: @escaping () -> Bool) async {
        for _ in 0..<100 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for the fake helper")
    }

    private func settleTasks() async {
        for _ in 0..<10 { await Task.yield() }
    }
}

@MainActor
private final class FakeFanHelperProvider: FanHelperClientProviding {
    var client: any FanHelperClient
    var isReady = true
    init(client: any FanHelperClient) { self.client = client }
    func refresh() async {}
}

private final class BlockingFanHelperClient: FanHelperClient, @unchecked Sendable {
    private let lock = NSLock()
    private var manualReply: CheckedContinuation<Double, Never>?
    private var targets: [Double] = []
    private var resets = 0
    private var renewals = 0
    private let info = HelperInfo(protocolVersion: ThermikHelper.protocolVersion, helperVersion: "test", helperBuild: "1",
                                  pid: 1, installKind: .development, fanCount: 1, scheme: "test")

    var isManualCallWaiting: Bool { lock.withLock { manualReply != nil } }
    var manualTargets: [Double] { lock.withLock { targets } }
    var resetCount: Int { lock.withLock { resets } }
    var renewalCount: Int { lock.withLock { renewals } }

    func completeManualReply() {
        let reply = lock.withLock { () -> CheckedContinuation<Double, Never>? in
            defer { manualReply = nil }
            return manualReply
        }
        reply?.resume(returning: 4_200)
    }

    func setFanTarget(_ index: Int, rpm: Double, leaseSeconds: Double) async throws -> Double {
        lock.withLock { targets.append(rpm) }
        return await withCheckedContinuation { continuation in
            lock.withLock { manualReply = continuation }
        }
    }

    func hello() async throws -> HelperInfo { info }
    func state() async throws -> HelperState {
        HelperState(info: info, fans: [], ftst: nil, ftstSetByThermik: false, isControlling: false,
                    leaseRemainingSeconds: nil, safetyOverrideActive: false, foreignControllerSuspected: false,
                    sleeping: false, lastRevertReason: nil, lastRevertDate: nil)
    }
    func setFanAutomatic(_ index: Int) async throws {}
    func renewLease(seconds: Double) async throws -> Bool { lock.withLock { renewals += 1 }; return false }
    func resetAllFans() async throws { lock.withLock { resets += 1 } }
    func uninstallLegacyHelper() async throws {}
    func resetAllFansBlocking(timeout: TimeInterval) { lock.withLock { resets += 1 } }
}
