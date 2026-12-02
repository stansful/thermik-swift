import Foundation
import ThermikHelperCore
import ThermikHelperShared
import ThermikSMC
import ThermikSMCWriter

enum HelperRecoveryScenarios {
    private typealias Fixture = HelperSelfTest.Fixture

    static func runAll(work: String) async {
        await partialRestoreKeepsOwnershipAndMarker(work: work)
        await corruptMarkersRecoverOnlyOwnedSchemes(work: work)
        corruptNonFtstMarkerDoesNotTouchForeignManualState(work: work)
        await manualWriteFailureDoesNotCreateOwnership(work: work)
        await automaticWriteFailureKeepsMarkerUntilRestore(work: work)
        await sleepDuringUnlockRestoresWithoutResurrectingOwnership(work: work)
        await foreignControllerDuringRecoveryIsNotFought(work: work)
    }

    private static func partialRestoreKeepsOwnershipAndMarker(work: String) async {
        guard let f = mockFixture(work: work, name: "partial-restore") else { return missingFixture("partialRestoreKeepsOwnershipAndMarker") }
        defer { cleanup(f) }
        let ok = await partialRestoreSequence(f)
        HelperSelfTest.check(ok, "partialRestoreKeepsOwnershipAndMarker")
    }

    private static func partialRestoreSequence(_ f: Fixture) async -> Bool {
        let fan0 = await setManual(f, index: 0), fan1 = await setManual(f, index: 1)
        guard fan0 && fan1 else { return false }
        f.setMock { $0.simulatedRestoreFailures[1] = 1 }
        try? await f.client.resetAllFans()
        let held = partialRestoreHeld(f)
        try? await f.client.resetAllFans()
        return held && fullyRestored(f)
    }

    private static func partialRestoreHeld(_ f: Fixture) -> Bool {
        let s = f.service.stateSnapshot()
        return f.ownedFans() == [1] && f.applied()[0] == nil && f.applied()[1] == 2500
            && f.fm.fileExists(atPath: f.markerPath) && s.fans.map(\.modeRaw) == [0, 1]
            && s.leaseRemainingSeconds == nil && s.ftstSetByThermik
    }

    private static func corruptMarkersRecoverOnlyOwnedSchemes(work: String) async {
        let truncated = corruptMarkerRecovery(work: work, name: "truncated", data: Data("{\"pid\":".utf8))
        let malformed = corruptMarkerRecovery(work: work, name: "malformed", data: Data("not a recovery marker".utf8))
        let clean = cleanProfileIsUntouched(work: work)
        HelperSelfTest.check(truncated && malformed && clean, "corruptMarkersRecoverOnlyOwnedSchemes")
    }

    private static func corruptMarkerRecovery(work: String, name: String, data: Data) -> Bool {
        let path = markerPath(work: work, name: name)
        guard (try? data.write(to: URL(fileURLWithPath: path))) != nil else { return false }
        let service = HelperSelfTest.makeService(markerPath: path)
        defer { service.shutdown(reason: "selftest") }
        let log = service.withController { ($0 as? MockFanController)?.log ?? [] }
        let s = service.stateSnapshot()
        return log.contains("forceRestoreAll(reason: startupRecovery)") && !FileManager.default.fileExists(atPath: path)
            && !s.isControlling && !s.ftstSetByThermik && s.ftst == 0 && s.lastRevertReason == "startupRecovery"
    }

    private static func cleanProfileIsUntouched(work: String) -> Bool {
        let path = markerPath(work: work, name: "clean")
        let service = HelperSelfTest.makeService(markerPath: path)
        defer { service.shutdown(reason: "selftest") }
        let log = service.withController { ($0 as? MockFanController)?.log ?? [] }
        return log.isEmpty && !service.stateSnapshot().isControlling && !FileManager.default.fileExists(atPath: path)
    }

    private static func corruptNonFtstMarkerDoesNotTouchForeignManualState(work: String) {
        let f = foreignFixture(work: work, name: "corrupt-non-ftst", generation: .m5)
        let ok = corruptNonFtstSequence(f)
        HelperSelfTest.check(ok, "corruptNonFtstMarkerDoesNotTouchForeignManualState")
    }

    private static func corruptNonFtstSequence(_ f: ForeignFixture) -> Bool {
        let keys: [FourCC] = ["F0md", "F1md", "F0Tg", "F1Tg"]
        let before = keys.map { f.smc.bytes($0) }
        let corrupt = Data("not a recovery marker".utf8)
        guard (try? corrupt.write(to: URL(fileURLWithPath: f.markerPath))) != nil else { return false }
        f.service.start()
        f.service.shutdown(reason: "selftest")
        let unchanged = keys.map { f.smc.bytes($0) } == before
        return unchanged && f.smc.writeLog.isEmpty
    }

    private static func manualWriteFailureDoesNotCreateOwnership(work: String) async {
        guard let f = mockFixture(work: work, name: "manual-failure") else { return missingFixture("manualWriteFailureDoesNotCreateOwnership") }
        defer { cleanup(f) }
        f.setMock { $0.simulatedManualFailures[0] = 1 }
        let error = await manualFailure(f)
        let typed = error.map { HelperSelfTest.isHelperError($0, .hardwareFailure) } ?? false
        let failedCleanly = typed && fullyRestored(f) && f.mockLog().isEmpty
        let retried = await setManual(f, index: 0)
        try? await f.client.resetAllFans()
        HelperSelfTest.check(failedCleanly && retried && fullyRestored(f), "manualWriteFailureDoesNotCreateOwnership")
    }

    private static func manualFailure(_ f: Fixture) async -> NSError? {
        do { _ = try await f.client.setFanTarget(0, rpm: 2500, leaseSeconds: 30); return nil }
        catch { return error as NSError }
    }

    private static func automaticWriteFailureKeepsMarkerUntilRestore(work: String) async {
        guard let mock = mockFixture(work: work, name: "automatic-mock"),
              let real = realFixture(work: work, name: "automatic-smc") else { return missingFixture("automaticWriteFailureKeepsMarkerUntilRestore") }
        defer { cleanup(mock) }
        defer { cleanup(real.probe) }
        let mockOK = await automaticFailureSequence(mock) { mock.setMock { $0.simulatedAutomaticFailures[0] = 1 } }
        let realOK = await automaticFailureSequence(real.probe) { real.smc.simulatedWriteFailures[.fan("F%dMd", 0)] = 1 }
        HelperSelfTest.check(mockOK && realOK, "automaticWriteFailureKeepsMarkerUntilRestore")
    }

    private static func automaticFailureSequence(_ f: Fixture, inject: () -> Void) async -> Bool {
        let fan0 = await setManual(f, index: 0), fan1 = await setManual(f, index: 1)
        guard fan0 && fan1 else { return false }
        inject()
        let error = await automaticFailure(f, index: 0)
        let typed = error.map { HelperSelfTest.isHelperError($0, .hardwareFailure) } ?? false
        let held = typed && automaticFailureHeld(f)
        let retried = (try? await f.client.setFanAutomatic(0)) != nil
        let released = retried && automaticRetryHeld(f)
        try? await f.client.resetAllFans()
        return held && released && fullyRestored(f)
    }

    private static func automaticRetryHeld(_ f: Fixture) -> Bool {
        let s = f.service.stateSnapshot()
        return f.ownedFans() == [1] && f.fm.fileExists(atPath: f.markerPath)
            && s.fans.map(\.modeRaw) == [0, 1] && s.leaseRemainingSeconds != nil
    }

    private static func automaticFailure(_ f: Fixture, index: Int) async -> NSError? {
        do { try await f.client.setFanAutomatic(index); return nil }
        catch { return error as NSError }
    }

    private static func automaticFailureHeld(_ f: Fixture) -> Bool {
        let s = f.service.stateSnapshot()
        return f.ownedFans() == [0, 1] && f.fm.fileExists(atPath: f.markerPath) && s.leaseRemainingSeconds != nil
            && s.fans.allSatisfy { $0.modeRaw == 1 && $0.ownedByThermik }
    }

    private static func sleepDuringUnlockRestoresWithoutResurrectingOwnership(work: String) async {
        guard let f = mockFixture(work: work, name: "sleep-unlock") else { return missingFixture("sleepDuringUnlockRestoresWithoutResurrectingOwnership") }
        defer { cleanup(f) }
        let handshake = UnlockHandshake()
        installSleepEntryHook(f, handshake: handshake)
        f.setMock { $0.simulatedUnlockBlock = handshake.block }
        let ok = await blockedUnlockSleepSequence(f, handshake: handshake)
        HelperSelfTest.check(ok, "sleepDuringUnlockRestoresWithoutResurrectingOwnership")
    }

    private static func installSleepEntryHook(_ f: Fixture, handshake: UnlockHandshake) {
#if DEBUG
        f.service.onSystemWillSleepEntered = handshake.markSleepEntry
#endif
    }

    private static func blockedUnlockSleepSequence(_ f: Fixture, handshake: UnlockHandshake) async -> Bool {
        let client = f.client, service = f.service
        let command = Task { try? await client.setFanTarget(0, rpm: 2500, leaseSeconds: 30) }
        let blocked = await handshake.waitForBlock()
        DispatchQueue.global().async { handshake.requestSleep(service.systemWillSleep) }
        let sleepEntered = await handshake.waitForSleepEntry()
        handshake.unblock()
        let applied = await command.value
        let restored = await HelperSelfTest.waitUntil(2) { f.service.stateSnapshot().lastRevertReason == "sleep" }
        return blocked && sleepEntered && applied != nil && restored != nil && fullyRestored(f)
    }

    private final class UnlockHandshake: @unchecked Sendable {
        private let entered = DispatchSemaphore(value: 0)
        private let resume = DispatchSemaphore(value: 0)
        private let sleepEntry = DispatchSemaphore(value: 0)

        func block() {
            entered.signal()
            resume.wait()
        }

        func requestSleep(_ body: () -> Void) {
#if !DEBUG
            markSleepEntry()
#endif
            body()
        }

        func markSleepEntry() { sleepEntry.signal() }

        func waitForBlock() async -> Bool {
            await HelperSelfTest.waitUntil(1) { entered.wait(timeout: .now()) == .success } != nil
        }

        func waitForSleepEntry() async -> Bool {
            await HelperSelfTest.waitUntil(1) { sleepEntry.wait(timeout: .now()) == .success } != nil
        }

        func unblock() { resume.signal() }
    }

    private static func foreignControllerDuringRecoveryIsNotFought(work: String) async {
        let untouched = foreignControllerWithoutMarker(work: work)
        let recovered = foreignControllerWithMarker(work: work)
        HelperSelfTest.check(untouched && recovered, "foreignControllerDuringRecoveryIsNotFought")
    }

    private static func foreignControllerWithoutMarker(work: String) -> Bool {
        let f = foreignFixture(work: work, name: "foreign-unmarked")
        defer { f.service.shutdown(reason: "selftest") }
        f.service.start()
        f.service.systemWillSleep()
        let s = f.service.stateSnapshot()
        return foreignModes(f.smc) == [1, 1] && f.smc.bytes(FanHardwareProfile.ftstKey)?.first == 1
            && f.smc.writeLog.isEmpty && s.foreignControllerSuspected && !s.isControlling
            && !FileManager.default.fileExists(atPath: f.markerPath)
    }

    private static func foreignControllerWithMarker(work: String) -> Bool {
        let f = foreignFixture(work: work, name: "foreign-marked")
        defer { f.service.shutdown(reason: "selftest") }
        guard writeRecoveryMarker(path: f.markerPath) else { return false }
        f.service.start()
        let s = f.service.stateSnapshot()
        return foreignModes(f.smc) == [0, 0] && f.smc.bytes(FanHardwareProfile.ftstKey)?.first == 0
            && !f.smc.writeLog.isEmpty && !FileManager.default.fileExists(atPath: f.markerPath)
            && !s.isControlling && s.lastRevertReason == "startupRecovery"
    }

    private struct RealFixture {
        let probe: Fixture
        let smc: FakeSMC
    }

    private struct ForeignFixture {
        let service: HelperService
        let smc: FakeSMC
        let markerPath: String
    }

    private static func mockFixture(work: String, name: String) -> Fixture? {
        HelperSelfTest.makeFixture(work: work, markerPath: markerPath(work: work, name: name))
    }

    private static func realFixture(work: String, name: String) -> RealFixture? {
        let path = markerPath(work: work, name: name), clock = SimulatedClock()
        let smc = FakeSMC(.m1Direct, clock: clock)
        let fans = SMCFanController(device: smc, appleSilicon: true, clock: clock, log: { _ in })
        fans.markerPath = path
        let probe = HelperSelfTest.makeFixture(work: work, markerPath: path, fans: fans)
        return probe.map { RealFixture(probe: $0, smc: smc) }
    }

    private static func foreignFixture(work: String, name: String,
                                       generation: FakeSMC.Generation = .m1Direct) -> ForeignFixture {
        let path = markerPath(work: work, name: name), clock = SimulatedClock()
        let smc = FakeSMC(generation, clock: clock)
        let fans = SMCFanController(device: smc, appleSilicon: true, clock: clock, log: { _ in })
        fans.markerPath = path
        smc.simulateForeignController(targetRPM: 2500)
        smc.clearLog()
        let service = HelperService(fans: fans, installKind: .development, config: HelperSelfTest.recoveryConfig(path: path))
        return ForeignFixture(service: service, smc: smc, markerPath: path)
    }

    private static func setManual(_ f: Fixture, index: Int) async -> Bool {
        (try? await f.client.setFanTarget(index, rpm: 2500, leaseSeconds: 30)) != nil
    }

    private static func fullyRestored(_ f: Fixture) -> Bool {
        let s = f.service.stateSnapshot()
        return f.ownedFans().isEmpty && !f.fm.fileExists(atPath: f.markerPath) && !s.isControlling
            && s.leaseRemainingSeconds == nil && !s.ftstSetByThermik
            && s.fans.allSatisfy { $0.modeRaw == 0 && !$0.ownedByThermik }
    }

    private static func foreignModes(_ smc: FakeSMC) -> [UInt8?] {
        [smc.bytes("F0Md")?.first, smc.bytes("F1Md")?.first]
    }

    private static func writeRecoveryMarker(path: String) -> Bool {
        do { try RecoveryMarkerStore(path: path).write(RecoveryMarker(pid: 4244, ftstSetByUs: true, fans: [0, 1], createdAt: Date())); return true }
        catch { return false }
    }

    private static func markerPath(work: String, name: String) -> String { work + "/recovery-" + name + ".json" }

    private static func missingFixture(_ name: String) {
        HelperSelfTest.check(false, name + ": cannot create fixture")
    }

    private static func cleanup(_ f: Fixture) {
        f.service.shutdown(reason: "selftest")
        f.client.reset()
        f.listener.invalidate()
    }
}
