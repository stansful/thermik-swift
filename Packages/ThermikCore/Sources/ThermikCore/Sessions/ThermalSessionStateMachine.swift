import Foundation

public struct ThermalSessionStateMachine: Equatable, Sendable {
    public struct Configuration: Equatable, Sendable {
        public let postRoll: TimeInterval
        public let cooldown: TimeInterval
        public let maximumDuration: TimeInterval

        public init(postRoll: TimeInterval = 300, cooldown: TimeInterval = 1_800,
                    maximumDuration: TimeInterval = 7_200) {
            self.postRoll = postRoll
            self.cooldown = cooldown
            self.maximumDuration = maximumDuration
        }
    }

    public struct Input: Equatable, Sendable {
        public let date: Date
        public let automaticEnabled: Bool
        public let alertRaised: Bool
        public let pressure: ThermalPressure

        public init(date: Date, automaticEnabled: Bool, alertRaised: Bool, pressure: ThermalPressure) {
            self.date = date
            self.automaticEnabled = automaticEnabled
            self.alertRaised = alertRaised
            self.pressure = pressure
        }

        var hasTrigger: Bool { alertRaised || pressure >= .heavy }
        var trigger: ThermalSessionTrigger? {
            if alertRaised { return .alert }
            return pressure >= .heavy ? .thermalPressure : nil
        }
    }

    public enum Phase: Equatable, Sendable {
        case inactive
        case active(ThermalSessionTrigger)
        case cooldown
    }

    public enum Transition: Equatable, Sendable {
        case started(trigger: ThermalSessionTrigger, at: Date)
        case ended(trigger: ThermalSessionTrigger, at: Date)

        public var at: Date {
            switch self {
            case .started(_, let date), .ended(_, let date): return date
            }
        }
    }

    private struct Capture: Equatable, Sendable {
        let trigger: ThermalSessionTrigger
        let start: Date
        var elapsed: TimeInterval = 0
        var clearElapsed: TimeInterval?
    }

    private let configuration: Configuration
    private var capture: Capture?
    private var cooldownRemaining: TimeInterval = 0
    private var lastDate: Date?
    private var hadTrigger = false
    private var wasAutomaticEnabled = false
    private var hasObservedInput = false
    private var automaticStartBlocked = false

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    public var phase: Phase {
        if let capture { return .active(capture.trigger) }
        return cooldownRemaining > 0 ? .cooldown : .inactive
    }

    public var isCapturing: Bool { capture != nil }
    public var captureTrigger: ThermalSessionTrigger? { capture?.trigger }
    public var captureStart: Date? { capture?.start }

    @discardableResult
    public mutating func startManual(at date: Date) -> Transition? {
        guard capture == nil else { return nil }
        _ = advanceClock(to: date)
        let start = lastDate ?? date
        cooldownRemaining = 0
        capture = Capture(trigger: .manual, start: start)
        return .started(trigger: .manual, at: start)
    }

    @discardableResult
    public mutating func stop(at date: Date) -> Transition? {
        guard let active = capture else { return nil }
        _ = advanceClock(to: date)
        let end = max(lastDate ?? date, active.start)
        capture = nil
        if active.trigger != .manual { cooldownRemaining = configuration.cooldown }
        return .ended(trigger: active.trigger, at: end)
    }

    @discardableResult
    public mutating func update(_ input: Input) -> Transition? {
        let wasCoolingDown = cooldownRemaining > 0
        let elapsed = advanceClock(to: input.date)
        updateAutomaticConsent(input)
        defer { hadTrigger = input.hasTrigger }
        if capture != nil { return updateCapture(input, elapsed: elapsed) }
        return startAutomatic(input, afterCooldown: wasCoolingDown)
    }

    private mutating func advanceClock(to date: Date) -> TimeInterval {
        let elapsed = lastDate.map { max(0, date.timeIntervalSince($0)) } ?? 0
        lastDate = lastDate.map { max($0, date) } ?? date
        cooldownRemaining = max(0, cooldownRemaining - elapsed)
        capture?.elapsed += elapsed
        return elapsed
    }

    private mutating func updateAutomaticConsent(_ input: Input) {
        if !input.hasTrigger { automaticStartBlocked = false }
        let enabling = hasObservedInput && input.automaticEnabled && !wasAutomaticEnabled && input.hasTrigger
        if enabling { automaticStartBlocked = true }
        wasAutomaticEnabled = input.automaticEnabled
        hasObservedInput = true
    }

    private mutating func updateCapture(_ input: Input, elapsed: TimeInterval) -> Transition? {
        guard var active = capture else { return nil }
        updatePostRoll(&active, input: input, elapsed: elapsed)
        capture = active
        guard shouldEnd(active, input: input) else { return nil }
        return stop(at: input.date)
    }

    private func updatePostRoll(_ active: inout Capture, input: Input, elapsed: TimeInterval) {
        guard active.trigger != .manual else { return }
        if input.hasTrigger { active.clearElapsed = nil; return }
        if active.clearElapsed != nil { active.clearElapsed! += elapsed; return }
        active.clearElapsed = 0
    }

    private func shouldEnd(_ active: Capture, input: Input) -> Bool {
        if active.elapsed >= configuration.maximumDuration { return true }
        guard active.trigger != .manual else { return false }
        let postRollEnded = !input.hasTrigger && (active.clearElapsed ?? 0) >= configuration.postRoll
        return !input.automaticEnabled || postRollEnded
    }

    private mutating func startAutomatic(_ input: Input, afterCooldown: Bool) -> Transition? {
        guard input.automaticEnabled, !automaticStartBlocked, cooldownRemaining <= 0 else { return nil }
        guard !hadTrigger || afterCooldown, let trigger = input.trigger else { return nil }
        let start = lastDate ?? input.date
        capture = Capture(trigger: trigger, start: start)
        return .started(trigger: trigger, at: start)
    }
}
