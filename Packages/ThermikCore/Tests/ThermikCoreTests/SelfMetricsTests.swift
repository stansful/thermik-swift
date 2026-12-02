import Foundation
import Testing
@testable import ThermikCore

private final class FakeSelfMetricsReader: SelfMetricsReading {
    private var cpuValues: [Double?]
    private var memoryValues: [UInt64?]
    private(set) var readCount = 0

    init(cpu: [Double?], memory: [UInt64?]) {
        cpuValues = cpu
        memoryValues = memory
    }

    func cpuTimeSeconds() -> Double? {
        let index = min(readCount, cpuValues.count - 1)
        return cpuValues[index]
    }

    func memoryFootprintBytes() -> UInt64? {
        let index = min(readCount, memoryValues.count - 1)
        let value = memoryValues[index]
        readCount += 1
        return value
    }
}

@Suite("SelfMetricsTests") struct SelfMetricsTests {
    @Test func testFirstReadBaselinesCPUAndCadenceCachesBothMetrics() {
        let reader = FakeSelfMetricsReader(cpu: [1, 6], memory: [100, 300])
        let sampler = SelfMetricsSampler(reader: reader)
        #expect(sampler.sample(at: 0) == SelfMetricsSnapshot(cpuPercent: nil, memoryBytes: 100))
        #expect(sampler.sample(at: 5) == SelfMetricsSnapshot(cpuPercent: nil, memoryBytes: 100))
        #expect(sampler.sample(at: 10) == SelfMetricsSnapshot(cpuPercent: 50, memoryBytes: 300))
        #expect(reader.readCount == 2)
    }

    @Test func testNegativeCPUDeltaStartsANewBaseline() {
        let reader = FakeSelfMetricsReader(cpu: [2, 1, 3], memory: [100])
        let sampler = SelfMetricsSampler(reader: reader)
        _ = sampler.sample(at: 0)
        #expect(sampler.sample(at: 10).cpuPercent == nil)
        #expect(sampler.sample(at: 20).cpuPercent == 20)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func testNonFiniteCPUDeltasAreRejected(_ invalid: Double) {
        let reader = FakeSelfMetricsReader(cpu: [1, invalid, 2, 7], memory: [100])
        let sampler = SelfMetricsSampler(reader: reader)
        _ = sampler.sample(at: 0)
        #expect(sampler.sample(at: 10).cpuPercent == nil)
        #expect(sampler.sample(at: 20).cpuPercent == nil)
        #expect(sampler.sample(at: 30).cpuPercent == 50)
    }

    @Test func testClockRollbackClearsCPUAndStartsANewBaseline() {
        let reader = FakeSelfMetricsReader(cpu: [1, 3, 10, 12], memory: [100, 200, 300, 400])
        let sampler = SelfMetricsSampler(reader: reader)
        _ = sampler.sample(at: 0)
        #expect(sampler.sample(at: 10).cpuPercent == 20)
        #expect(sampler.sample(at: 5) == SelfMetricsSnapshot(cpuPercent: nil, memoryBytes: 300))
        #expect(sampler.sample(at: 15).cpuPercent == 20)
    }

    @Test func testNonFiniteTimestampDoesNotReadOrChangeSnapshot() {
        let reader = FakeSelfMetricsReader(cpu: [1], memory: [100])
        let sampler = SelfMetricsSampler(reader: reader)
        #expect(sampler.sample(at: .nan) == SelfMetricsSnapshot(cpuPercent: nil, memoryBytes: nil))
        #expect(reader.readCount == 0)
        #expect(sampler.sample(at: 0).memoryBytes == 100)
    }

    @Test func testDarwinReaderReturnsOwnProcessMetrics() {
        let reader = DarwinSelfMetricsReader()
        let cpu = reader.cpuTimeSeconds()
        #expect(cpu != nil && cpu?.isFinite == true && cpu! >= 0)
        #expect((reader.memoryFootprintBytes() ?? 0) > 0)
    }
}
