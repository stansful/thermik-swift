import Darwin
import Foundation

public struct SelfMetricsSnapshot: Equatable, Sendable {
    public let cpuPercent: Double?
    public let memoryBytes: UInt64?

    public init(cpuPercent: Double?, memoryBytes: UInt64?) {
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
    }
}

public protocol SelfMetricsReading {
    func cpuTimeSeconds() -> Double?
    func memoryFootprintBytes() -> UInt64?
}

public struct DarwinSelfMetricsReader: SelfMetricsReading {
    private static let nanosecondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info.denom == 0 ? 1 : Double(info.numer) / Double(info.denom)
    }()

    public init() {}

    public func cpuTimeSeconds() -> Double? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        guard rc == 0 else { return nil }
        return Double(info.ri_user_time &+ info.ri_system_time) * Self.nanosecondsPerTick / 1_000_000_000
    }

    public func memoryFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return rc == KERN_SUCCESS ? UInt64(info.phys_footprint) : nil
    }
}

public final class SelfMetricsSampler {
    private struct CPUBaseline {
        let cpuSeconds: Double
        let timestamp: TimeInterval
    }

    private static let readInterval: TimeInterval = 10
    private let reader: any SelfMetricsReading
    private var baseline: CPUBaseline?
    private var lastReadAt: TimeInterval?
    private var latest = SelfMetricsSnapshot(cpuPercent: nil, memoryBytes: nil)

    public init(reader: any SelfMetricsReading = DarwinSelfMetricsReader()) {
        self.reader = reader
    }

    @discardableResult public func sample(at timestamp: TimeInterval) -> SelfMetricsSnapshot {
        guard timestamp.isFinite else { return latest }
        if isRollback(at: timestamp) { reset() }
        guard shouldRead(at: timestamp) else { return latest }
        return read(at: timestamp)
    }

    private func isRollback(at timestamp: TimeInterval) -> Bool {
        lastReadAt.map { timestamp < $0 } ?? false
    }

    private func reset() {
        baseline = nil
        lastReadAt = nil
        latest = SelfMetricsSnapshot(cpuPercent: nil, memoryBytes: nil)
    }

    private func shouldRead(at timestamp: TimeInterval) -> Bool {
        guard let lastReadAt else { return true }
        return timestamp - lastReadAt >= Self.readInterval
    }

    private func read(at timestamp: TimeInterval) -> SelfMetricsSnapshot {
        let cpuSeconds = reader.cpuTimeSeconds()
        let cpuPercent = cpuPercent(current: cpuSeconds, at: timestamp)
        updateBaseline(cpuSeconds, at: timestamp)
        lastReadAt = timestamp
        latest = SelfMetricsSnapshot(cpuPercent: cpuPercent, memoryBytes: reader.memoryFootprintBytes())
        return latest
    }

    private func cpuPercent(current: Double?, at timestamp: TimeInterval) -> Double? {
        guard let current, current.isFinite, let baseline else { return nil }
        let cpuDelta = current - baseline.cpuSeconds, wallDelta = timestamp - baseline.timestamp
        guard cpuDelta >= 0, wallDelta > 0, cpuDelta.isFinite, wallDelta.isFinite else { return nil }
        let percent = cpuDelta / wallDelta * 100
        return percent.isFinite && percent >= 0 ? percent : nil
    }

    private func updateBaseline(_ cpuSeconds: Double?, at timestamp: TimeInterval) {
        guard let cpuSeconds, cpuSeconds.isFinite, cpuSeconds >= 0 else { baseline = nil; return }
        baseline = CPUBaseline(cpuSeconds: cpuSeconds, timestamp: timestamp)
    }
}
