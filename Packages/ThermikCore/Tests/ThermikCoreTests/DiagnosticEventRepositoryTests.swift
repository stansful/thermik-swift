import Foundation
import Testing
@testable import ThermikCore

private let diagnosticRuleID = UUID(uuidString: "6F1C0001-0000-4000-8000-000000000001")!

private func diagnosticDate(_ second: TimeInterval) -> Date {
    Date(timeIntervalSince1970: second)
}

private func diagnosticEvent(_ second: TimeInterval, _ payload: AppEventPayload) -> AppEvent {
    AppEvent(date: diagnosticDate(second), payload: payload)
}

private func persistedDiagnostic(_ second: TimeInterval, _ token: String) -> PersistentDiagnosticEvent {
    PersistentDiagnosticEvent(date: diagnosticDate(second), token: token)
}

private func diagnosticRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
}

private func diagnosticRepository(_ directory: URL, now: Date = diagnosticDate(1_000)) -> DiagnosticEventRepository {
    DiagnosticEventRepository(directory: directory, now: { now })
}

private func diagnosticPolicy(maxBytes: Int, targetSegmentBytes: Int = 1) -> SegmentPolicy {
    let base = DiagnosticEventRepository.defaultPolicy
    return SegmentPolicy(storeKind: base.storeKind, formatVersion: base.formatVersion, maxBytes: maxBytes,
                         targetSegmentBytes: targetSegmentBytes, maxAge: nil)
}

private func diagnosticRepository(_ directory: URL, policy: SegmentPolicy) -> DiagnosticEventRepository {
    DiagnosticEventRepository(directory: directory, policy: policy, now: { diagnosticDate(1_000) })
}

private func diagnosticSegments(in directory: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("segment-") && $0.pathExtension == "thermik" }
}

private func appendSeparately(_ events: [AppEvent], to repository: DiagnosticEventRepository,
                              clock: DiagnosticTestClock) async throws {
    for event in events {
        try await repository.append([event])
        clock.advance(by: 1)
    }
}

private final class DiagnosticTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) { self.date = date }

    var value: Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        date = date.addingTimeInterval(interval)
        lock.unlock()
    }
}

@Suite("DiagnosticEventSanitizerTests") struct DiagnosticEventSanitizerTests {
    @Test func alertRaisedDropsRuleSensorAndValue() {
        let sensor = SensorID.hid("private sensor /Users/alice")
        let payload = AppEventPayload.alertRaised(ruleID: diagnosticRuleID, subject: .sensor(sensor), value: 98.7, sensorID: sensor)
        #expect(DiagnosticEventSanitizer.token(for: payload) == "alert_raised")
    }

    @Test func alertClearedDropsRuleID() {
        #expect(DiagnosticEventSanitizer.token(for: .alertCleared(ruleID: diagnosticRuleID)) == "alert_cleared")
    }

    @Test func fanModeUsesOnlyStructuredEnums() {
        let change = FanModeChange(from: .curve, to: .max, reason: .helperMaintenance)
        #expect(DiagnosticEventSanitizer.token(for: .fanModeChanged(change)) == "mode:curve->max(helperMaintenance)")
    }

    @Test func helperRevertAllowlistKeepsKnownReason() {
        #expect(DiagnosticEventSanitizer.token(for: .helperReverted(reason: "leaseExpired")) == "helper_revert:leaseExpired")
    }

    @Test func helperRevertDropsUnknownFreeFormReason() {
        let reason = "/Users/alice/Library/Safari C02ABCDEF1"
        #expect(DiagnosticEventSanitizer.token(for: .helperReverted(reason: reason)) == "helper_revert")
    }

    @Test func helperStatusUsesReadyOrStructuredAvailability() {
        #expect(DiagnosticEventSanitizer.token(for: .helperStatus(nil)) == "helper:ready")
        #expect(DiagnosticEventSanitizer.token(for: .helperStatus(.requiresApproval)) == "helper:requiresApproval")
    }

    @Test func safetyOverrideDropsTemperature() {
        #expect(DiagnosticEventSanitizer.token(for: .safetyOverride(engaged: true, temperatureC: 106)) == "safety_on")
        #expect(DiagnosticEventSanitizer.token(for: .safetyOverride(engaged: false, temperatureC: .nan)) == "safety_off")
    }

    @Test func sleepAndWakeUseFixedTokens() {
        #expect(DiagnosticEventSanitizer.token(for: .systemWillSleep) == "sleep")
        #expect(DiagnosticEventSanitizer.token(for: .systemDidWake) == "wake")
    }

    @Test(arguments: [PowerSourceKind.ac, .battery, .ups, .unknown])
    func powerSourceUsesStructuredToken(_ source: PowerSourceKind) {
        #expect(DiagnosticEventSanitizer.token(for: .powerSourceChanged(source)) == "power:\(source.rawValue)")
    }

    @Test(arguments: [ThermalPressure.nominal, .moderate, .heavy, .trapping, .sleeping])
    func thermalPressureUsesStructuredToken(_ pressure: ThermalPressure) {
        #expect(DiagnosticEventSanitizer.token(for: .thermalPressureChanged(pressure)) == "pressure:\(pressure.rawValue)")
    }

    @Test func launchDropsFreeFormVersion() {
        #expect(DiagnosticEventSanitizer.token(for: .appLaunched(version: "1.2 /Users/alice")) == "launch")
    }

    @Test func errorPersistsOnlyGenericToken() {
        let text = "Safari failed at \(NSHomeDirectory())/secret C02ABCDEF1 \(diagnosticRuleID.uuidString)"
        #expect(DiagnosticEventSanitizer.token(for: .error(text)) == "error")
    }
}

private func invalidDiagnosticRecords() -> [BinarySegmentRecord] {
    [
        BinarySegmentRecord(timestamp: diagnosticDate(1), kind: 999, payload: Data("sleep".utf8)),
        BinarySegmentRecord(timestamp: diagnosticDate(2), kind: 1, payload: Data([0xff])),
        BinarySegmentRecord(timestamp: diagnosticDate(3), kind: 1, payload: Data()),
        BinarySegmentRecord(timestamp: diagnosticDate(4), kind: 1, payload: Data("sleep\nwake".utf8)),
        BinarySegmentRecord(timestamp: diagnosticDate(5), kind: 1, payload: Data(repeating: 0x61, count: 129)),
    ]
}

private func sensitiveDiagnosticEvents() -> [AppEvent] {
    let sensor = SensorID.hid("private sensor")
    let host = ProcessInfo.processInfo.hostName
    return [
        diagnosticEvent(1, .alertRaised(ruleID: diagnosticRuleID, subject: .sensor(sensor), value: 99, sensorID: sensor)),
        diagnosticEvent(2, .helperReverted(reason: "/Users/alice/Library")),
        diagnosticEvent(3, .appLaunched(version: "\(host) \(NSHomeDirectory())")),
        diagnosticEvent(4, .error("Safari /Users/alice C02ABCDEF1 \(diagnosticRuleID.uuidString)")),
    ]
}

private func sensitiveDiagnosticStrings() -> [String] {
    ["/Users/alice", "Safari", "C02ABCDEF1", diagnosticRuleID.uuidString,
     NSHomeDirectory(), ProcessInfo.processInfo.hostName, "private sensor"]
}

@Suite("DiagnosticEventRepositoryTests") struct DiagnosticEventRepositoryTests {
    @Test func roundTripReopenReturnsChronologicalEvents() async throws {
        let root = diagnosticRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("diagnostics")
        let events = [diagnosticEvent(2, .systemDidWake), diagnosticEvent(1, .error("secret"))]
        let repository = diagnosticRepository(directory)
        try await repository.append(events)
        try await repository.flush()
        let reopened = diagnosticRepository(directory)
        #expect(try await reopened.events() == [persistedDiagnostic(1, "error"), persistedDiagnostic(2, "wake")])
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func nonFiniteDatesAreRejected(_ second: Double) async throws {
        let root = diagnosticRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = diagnosticRepository(root.appendingPathComponent("diagnostics"))
        await #expect(throws: (any Error).self) { try await repository.append([diagnosticEvent(second, .error("secret"))]) }
        #expect(try await repository.events().isEmpty)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func nonFiniteOuterRecordsAreRejected(_ second: Double) {
        let record = BinarySegmentRecord(timestamp: diagnosticDate(second), kind: 1, payload: Data("sleep".utf8))
        #expect(DiagnosticEventCodec.decode([record]).isEmpty)
    }

    @Test func tokenByteBoundariesAccept128AndReject129() {
        let accepted = String(repeating: "a", count: 128), rejected = accepted + "b"
        let records = [BinarySegmentRecord(timestamp: diagnosticDate(1), kind: 1, payload: Data(accepted.utf8)),
                       BinarySegmentRecord(timestamp: diagnosticDate(2), kind: 1, payload: Data(rejected.utf8))]
        #expect(DiagnosticEventSanitizer.isValidToken(accepted))
        #expect(!DiagnosticEventSanitizer.isValidToken(rejected))
        #expect(DiagnosticEventCodec.decode(records).map(\.token) == [accepted])
    }

    @Test func defaultPolicyHasExactDiagnosticLimits() {
        let policy = DiagnosticEventRepository.defaultPolicy
        #expect(policy.maxBytes == 5_000_000)
        #expect(policy.maxAge == TimeInterval(72 * 60 * 60))
        #expect(policy.targetSegmentBytes == 1_000_000)
        #expect(policy.formatVersion == 1)
    }

    @Test func retentionDropsEventsOlderThanSeventyTwoHours() async throws {
        let root = diagnosticRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = DiagnosticTestClock(diagnosticDate(10_000))
        let repository = DiagnosticEventRepository(directory: root.appendingPathComponent("diagnostics"), now: { clock.value })
        try await repository.append([diagnosticEvent(10_000, .systemWillSleep)])
        clock.advance(by: 72 * 60 * 60 + 1)
        try await repository.append([diagnosticEvent(clock.value.timeIntervalSince1970, .systemDidWake)])
        #expect(try await repository.events() == [persistedDiagnostic(clock.value.timeIntervalSince1970, "wake")])
    }

    @Test func byteCapDeletesOldestSegments() async throws {
        let root = diagnosticRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("diagnostics")
        let clock = DiagnosticTestClock(diagnosticDate(1_000))
        let repository = DiagnosticEventRepository(directory: directory, policy: diagnosticPolicy(maxBytes: 90), now: { clock.value })
        try await appendSeparately([diagnosticEvent(1, .error("a")), diagnosticEvent(2, .error("b")), diagnosticEvent(3, .error("c"))], to: repository, clock: clock)
        let events = try await repository.events()
        #expect(events == [persistedDiagnostic(2, "error"), persistedDiagnostic(3, "error")])
        #expect(try await repository.usage() == 86)
    }

    @Test func deleteAllRemovesEventsAndUsage() async throws {
        let root = diagnosticRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = diagnosticRepository(root.appendingPathComponent("diagnostics"))
        try await repository.append([diagnosticEvent(1, .systemWillSleep)])
        #expect(try await repository.usage() > 0)
        try await repository.deleteAll()
        #expect(try await repository.usage() == 0)
        #expect(try await repository.events().isEmpty)
    }

    @Test func invalidAndUnknownStoredRecordsAreSkipped() async throws {
        let root = diagnosticRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("diagnostics")
        let store = BinarySegmentStore(directory: directory, policy: DiagnosticEventRepository.defaultPolicy, now: { diagnosticDate(1_000) })
        try await store.append(invalidDiagnosticRecords())
        let repository = diagnosticRepository(directory)
        try await repository.append([diagnosticEvent(6, .systemWillSleep)])
        #expect(try await repository.events() == [persistedDiagnostic(6, "sleep")])
    }

    @Test func sensitiveValuesNeverAppearInBinarySegments() async throws {
        let root = diagnosticRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("diagnostics")
        try await diagnosticRepository(directory).append(sensitiveDiagnosticEvents())
        let segments = try diagnosticSegments(in: directory)
        #expect(!segments.isEmpty)
        for segment in segments {
            let data = try Data(contentsOf: segment)
            #expect(sensitiveDiagnosticStrings().allSatisfy { data.range(of: Data($0.utf8)) == nil })
        }
    }

    @Test func persistedMarkdownHasDistinctEmptySection() {
        #expect(DiagnosticsEngine.persistedEventsMarkdown([], limit: 50) == "\n### Diagnostic event history\n\n_none_\n")
    }

    @Test func persistedMarkdownUsesNewestLastLimitAndTokens() {
        let events = [persistedDiagnostic(1, "sleep"), persistedDiagnostic(2, "wake"), persistedDiagnostic(3, "error")]
        let expected = "\n### Diagnostic event history\n\n```\n\(DiagnosticsEngine.iso(diagnosticDate(2)))  wake\n\(DiagnosticsEngine.iso(diagnosticDate(3)))  error\n```\n"
        #expect(DiagnosticsEngine.persistedEventsMarkdown(events, limit: 2) == expected)
    }

    @Test func persistedMarkdownUsesExistingRedaction() {
        let secret = "/Users/alice \(NSHomeDirectory()) \(ProcessInfo.processInfo.hostName) C02ABCDEF1 \(diagnosticRuleID.uuidString)"
        let markdown = DiagnosticsEngine.persistedEventsMarkdown([persistedDiagnostic(1, secret)], limit: 1)
        #expect(sensitiveDiagnosticStrings().allSatisfy { !markdown.contains($0) })
        #expect(markdown.contains("[uuid]") && markdown.contains("[serial]"))
    }
}
