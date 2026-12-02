import SwiftUI

struct SelfPerformanceCard: View {
    @Environment(PerformanceStore.self) private var performance

    var body: some View {
        PageCard(title: String(localized: "Thermik itself"), symbol: "speedometer") {
            VStack(alignment: .leading, spacing: 8) {
                resourceRows
                tickRows
                readerRows
                historyRows
                notes
            }
        }
    }

    private var resourceRows: some View {
        Group {
            DetailRow(label: String(localized: "CPU (one core)"), value: cpuText, monospaced: true)
            DetailRow(label: String(localized: "Physical memory"), value: memoryText, monospaced: true)
        }
    }

    private var tickRows: some View {
        Group {
            DetailRow(label: String(localized: "Sample p50 / p95 / max"), value: timingText(performance.sampleMetrics), monospaced: true)
            DetailRow(label: String(localized: "Consumer p50 / p95 / max"), value: timingText(performance.consumerMetrics), monospaced: true)
            DetailRow(label: String(localized: "Sensors per tick"), value: performance.sensorCount.formatted(), monospaced: true)
            DetailRow(label: String(localized: "Cadence"), value: cadenceText, monospaced: true)
        }
    }

    private var readerRows: some View {
        Group {
            DetailRow(label: String(localized: "Additional CSV readers"), value: performance.additionalReaderCounts.csv.formatted(), monospaced: true)
            DetailRow(label: String(localized: "Additional session readers"), value: performance.additionalReaderCounts.sessions.formatted(), monospaced: true)
        }
    }

    private var historyRows: some View {
        Group {
            DetailRow(label: String(localized: "History batches written"), value: performance.historyCounters.batches.formatted(), monospaced: true)
            DetailRow(label: String(localized: "History bytes written"), value: WindowFormat.bytes(performance.historyCounters.bytes), monospaced: true)
            DetailRow(label: String(localized: "History write errors"), value: performance.historyCounters.errors.formatted(), monospaced: true)
        }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Informational target: consumer p95 below 10 ms on the development Mac. CPU and memory depend on this machine and workload; they are not universal alerts.")
                .font(ThermikFont.caption).foregroundStyle(.secondary)
            Text("In memory only. No performance log is written.")
                .font(ThermikFont.caption).foregroundStyle(.secondary)
        }
    }

    private var cpuText: String {
        performance.cpuPercent.map { WindowFormat.percent($0, decimals: 1) } ?? "—"
    }

    private var memoryText: String {
        performance.memoryBytes.map(WindowFormat.bytes) ?? "—"
    }

    private var cadenceText: String {
        String(localized: "\(WindowFormat.number(performance.cadenceSeconds, decimals: 1)) s")
    }

    private func timingText(_ summary: RollingMetricSummary) -> String {
        let p50 = timing(summary.p50), p95 = timing(summary.p95), max = timing(summary.max)
        return String(localized: "\(p50) / \(p95) / \(max) ms")
    }

    private func timing(_ value: Double?) -> String {
        value.map { WindowFormat.number($0, decimals: 2) } ?? "—"
    }
}
