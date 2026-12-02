import Foundation
import Testing
@testable import ThermikCore

private func stateDate(_ second: TimeInterval) -> Date {
    Date(timeIntervalSince1970: second)
}

private func automaticUpdate(_ machine: inout ThermalSessionStateMachine, at second: TimeInterval,
                             alert: Bool = false, pressure: ThermalPressure = .nominal,
                             enabled: Bool = true) -> ThermalSessionStateMachine.Transition? {
    let input = ThermalSessionStateMachine.Input(date: stateDate(second), automaticEnabled: enabled,
                                                 alertRaised: alert, pressure: pressure)
    return machine.update(input)
}

@Suite("ThermalSessionStateMachineTests") struct ThermalSessionStateMachineTests {
    @Test func defaultOffDoesNotStartForActiveIncident() {
        var machine = ThermalSessionStateMachine()
        let transition = automaticUpdate(&machine, at: 0, alert: true, pressure: .heavy, enabled: false)
        #expect(transition == nil && machine.phase == .inactive)
    }

    @Test func manualStartAndStopDoNotUseCooldown() {
        var machine = ThermalSessionStateMachine()
        let start = machine.startManual(at: stateDate(10))
        let stop = machine.stop(at: stateDate(20))
        #expect(start == .started(trigger: .manual, at: stateDate(10)))
        #expect(stop == .ended(trigger: .manual, at: stateDate(20)) && machine.phase == .inactive)
    }

    @Test(arguments: [(true, ThermalPressure.nominal, ThermalSessionTrigger.alert),
                      (false, ThermalPressure.heavy, ThermalSessionTrigger.thermalPressure)])
    func automaticIncidentStartsOnlyAfterOptIn(alert: Bool, pressure: ThermalPressure,
                                               trigger: ThermalSessionTrigger) {
        var machine = ThermalSessionStateMachine()
        _ = automaticUpdate(&machine, at: 0, alert: alert, pressure: pressure, enabled: false)
        let disabled = automaticUpdate(&machine, at: 1, alert: alert, pressure: pressure, enabled: true)
        let clear = automaticUpdate(&machine, at: 2)
        let enabled = automaticUpdate(&machine, at: 3, alert: alert, pressure: pressure)
        #expect(disabled == nil && clear == nil)
        #expect(enabled == .started(trigger: trigger, at: stateDate(3)))
    }

    @Test func automaticTriggerClearEndsAfterExactFiveMinutes() {
        var machine = ThermalSessionStateMachine()
        _ = automaticUpdate(&machine, at: 0, alert: true)
        _ = automaticUpdate(&machine, at: 10)
        let before = automaticUpdate(&machine, at: 309)
        let exact = automaticUpdate(&machine, at: 310)
        #expect(before == nil && exact == .ended(trigger: .alert, at: stateDate(310)))
        #expect(machine.phase == .cooldown)
    }

    @Test func triggerReturningCancelsPostRoll() {
        var machine = ThermalSessionStateMachine()
        _ = automaticUpdate(&machine, at: 0, pressure: .heavy)
        _ = automaticUpdate(&machine, at: 10)
        _ = automaticUpdate(&machine, at: 100, pressure: .heavy)
        let oldDeadline = automaticUpdate(&machine, at: 310)
        #expect(oldDeadline == nil && machine.isCapturing)
    }

    @Test func automaticCooldownBlocksUntilExactThirtyMinutesAfterEnd() {
        var machine = ThermalSessionStateMachine()
        _ = automaticUpdate(&machine, at: 0, alert: true)
        _ = automaticUpdate(&machine, at: 1)
        _ = automaticUpdate(&machine, at: 301)
        _ = automaticUpdate(&machine, at: 400, alert: true)
        let blocked = automaticUpdate(&machine, at: 2_100, alert: true)
        let exact = automaticUpdate(&machine, at: 2_101, alert: true)
        #expect(blocked == nil && exact == .started(trigger: .alert, at: stateDate(2_101)))
    }

    @Test func sessionsNeverOverlapAndManualStopOwnsManualCapture() {
        var machine = ThermalSessionStateMachine()
        _ = machine.startManual(at: stateDate(0))
        let automatic = automaticUpdate(&machine, at: 1, alert: true)
        let duplicate = machine.startManual(at: stateDate(2))
        let clear = automaticUpdate(&machine, at: 3)
        let stop = machine.stop(at: stateDate(4))
        #expect(automatic == nil && duplicate == nil && clear == nil)
        #expect(stop == .ended(trigger: .manual, at: stateDate(4)) && machine.phase == .inactive)
    }

    @Test func manualStartOverridesAutomaticCooldown() {
        var machine = ThermalSessionStateMachine()
        _ = automaticUpdate(&machine, at: 0, alert: true)
        _ = automaticUpdate(&machine, at: 1)
        _ = automaticUpdate(&machine, at: 301)
        let manual = machine.startManual(at: stateDate(302))
        _ = machine.stop(at: stateDate(303))
        #expect(manual == .started(trigger: .manual, at: stateDate(302)) && machine.phase == .inactive)
    }

    @Test func disablingAutomaticCaptureEndsItWithoutTouchingManualCapture() {
        var automatic = ThermalSessionStateMachine(), manual = ThermalSessionStateMachine()
        _ = automaticUpdate(&automatic, at: 0, alert: true)
        _ = manual.startManual(at: stateDate(0))
        let stopped = automaticUpdate(&automatic, at: 5, alert: true, enabled: false)
        let manualResult = automaticUpdate(&manual, at: 5, alert: true, enabled: false)
        #expect(stopped == .ended(trigger: .alert, at: stateDate(5)) && automatic.phase == .cooldown)
        #expect(manualResult == nil && manual.isCapturing)
    }

    @Test func clockRollbackDoesNotStopOrExtendExistingDeadlines() {
        var machine = ThermalSessionStateMachine()
        _ = automaticUpdate(&machine, at: 1_000, alert: true)
        _ = automaticUpdate(&machine, at: 1_010)
        let rollback = automaticUpdate(&machine, at: 20)
        let before = automaticUpdate(&machine, at: 1_309)
        let exact = automaticUpdate(&machine, at: 1_310)
        #expect(rollback == nil && before == nil && exact == .ended(trigger: .alert, at: stateDate(1_310)))
    }

    @Test(arguments: [true, false]) func twoHourLimitStopsAtExactDeadline(manual: Bool) {
        var machine = ThermalSessionStateMachine()
        _ = manual ? machine.startManual(at: stateDate(100)) : automaticUpdate(&machine, at: 100, alert: true)
        let before = automaticUpdate(&machine, at: 7_299, alert: !manual)
        let exact = automaticUpdate(&machine, at: 7_300, alert: !manual)
        let trigger: ThermalSessionTrigger = manual ? .manual : .alert
        #expect(before == nil && exact == .ended(trigger: trigger, at: stateDate(7_300)))
        #expect(machine.phase == (manual ? .inactive : .cooldown))
    }

    @Test func rollbackBeforeManualStartKeepsCoherentStartAndLimit() {
        var machine = ThermalSessionStateMachine()
        _ = automaticUpdate(&machine, at: 1_000, enabled: false)
        let start = machine.startManual(at: stateDate(10))
        let coherentStart = machine.captureStart
        let before = automaticUpdate(&machine, at: 8_199)
        let exact = automaticUpdate(&machine, at: 8_200)
        #expect(start == .started(trigger: .manual, at: stateDate(1_000)))
        #expect(coherentStart == stateDate(1_000))
        #expect(before == nil && exact == .ended(trigger: .manual, at: stateDate(8_200)))
    }

    @Test func stopAfterRollbackDoesNotPrecedeLatestObservedTick() {
        var machine = ThermalSessionStateMachine()
        _ = machine.startManual(at: stateDate(1_000))
        _ = automaticUpdate(&machine, at: 1_100)
        let stop = machine.stop(at: stateDate(50))
        #expect(stop == .ended(trigger: .manual, at: stateDate(1_100)))
    }
}
