import Foundation
import ThermikCore

enum HistoryChartPresentation {
    static func rangeTitle(_ window: HistoryWindow) -> String {
        switch window {
        case .m5: String(localized: "5 min")
        case .m15: String(localized: "15 min")
        case .h1: String(localized: "1 h")
        case .h6: String(localized: "6 h")
        case .h24: String(localized: "24 h")
        case .d7: String(localized: "7 d")
        case .d30: String(localized: "30 d")
        }
    }

    static func usesEnvelope(_ window: HistoryWindow) -> Bool {
        window.rawValue >= HistoryWindow.h6.rawValue
    }

    static func showsPlaceholder(sampleCounts: [Int]) -> Bool {
        sampleCounts.allSatisfy { $0 < 2 }
    }

    static func axisLabel(_ date: Date, window: HistoryWindow, locale: Locale = .current,
                          timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle(locale: locale)
        style.timeZone = timeZone
        if window.rawValue >= HistoryWindow.d7.rawValue { return date.formatted(style.day().month()) }
        return date.formatted(style.hour().minute())
    }

    static func lineSegments(_ samples: [Sample], window: HistoryWindow) -> [[Sample]] {
        let expectedSpacing = max(60, window.rawValue / 300)
        return HistoryStore.segments(samples, maximumGap: 3 * expectedSpacing)
    }

    static func envelopeSegments(_ samples: [Sample], window: HistoryWindow) -> [[Sample]] {
        envelopeSegments(samples, at: \.time, window: window)
    }

    static func envelopeSegments<T>(_ values: [T], at time: (T) -> Date, window: HistoryWindow) -> [[T]] {
        guard let first = values.first else { return [] }
        let maximumGap = 3 * max(60, window.rawValue / 360)
        var segments = [[first]]
        for value in values.dropFirst() {
            if time(value).timeIntervalSince(time(segments[segments.count - 1].last!)) > maximumGap { segments.append([]) }
            segments[segments.count - 1].append(value)
        }
        return segments
    }
}
