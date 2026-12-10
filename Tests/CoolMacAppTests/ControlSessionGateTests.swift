import Foundation
import Testing
import CoolMacCore
@testable import CoolMacApp

private func readyStatus(mode: CoolingMode = .cool, phase: ControlPhase = .system,
                         commissioned: Bool = true, sampledAt: Double = 100,
                         supported: Bool = true, manual: Bool = false) -> ServiceStatus {
    ServiceStatus(available: true, commissioned: commissioned, selectedMode: mode, phase: phase,
                  message: "fixture control state", snapshot: HardwareSnapshot(
                    sampledAt: sampledAt, model: "Mac14,7",
                    temperatures: [TemperatureReading(key: "test", name: "test", celsius: 40, group: "cpu")],
                    fans: [FanReading(id: 0, actualRPM: 1200, minimumRPM: 1200, maximumRPM: 7200,
                                      targetRPM: 1200, manual: manual)],
                    thermalPressure: 0, supported: supported,
                    issues: supported ? [] : ["unsupported fixture"]))
}

private func evaluate(_ gate: inout ControlSessionGate, status: ServiceStatus = readyStatus(),
                      controlling: Bool = true, commissioning: Bool = false,
                      preferredMode: CoolingMode = .cool, conflict: String? = nil,
                      failure: String? = nil, now: Double = 100) -> ControlSessionGate.Decision {
    gate.evaluate(status: status, conflict: conflict, controlling: controlling,
                  commissioning: commissioning, preferredMode: preferredMode, failure: failure,
                  now: now, wallTime: 100)
}

@Test func conflictingSoftwareBlocksStartupEvenForASavedSystemMode() {
    for mode: CoolingMode in [.system, .cool] {
        var gate = ControlSessionGate(now: 100)
        let reason = gate.checkConflict("Stats")
        #expect(reason?.contains("Stats") == true)
        #expect(!gate.hasStarted)
        #expect(evaluate(&gate, status: readyStatus(mode: mode), preferredMode: mode) == .stop(reason!))
    }
}

@Test func connectedForeignOwnershipKeepsItsActualCauseAndNeverStarts() {
    var gate = ControlSessionGate(now: 100)
    var status = readyStatus(phase: .unavailable, manual: true)
    status.message = "其他控制器已接管风扇，请先恢复系统自动"
    #expect(evaluate(&gate, status: status) == .stop(status.message))
    #expect(!gate.hasStarted)
}

@Test func disconnectedBackendCannotBeReplacedByFreshLocalSensorReadings() {
    var gate = ControlSessionGate(now: 100)
    var status = readyStatus()
    status.available = false
    status.message = "fixture transport unavailable"
    #expect(evaluate(&gate, status: status) == .stop(status.message))
    #expect(!gate.hasStarted)
}

@Test func authenticationAndProtocolErrorsPreventStartupDespiteAHealthyCachedStatus() {
    for reason in ["unauthorized: fixture", "后台协议版本不兼容", "timeout: fixture"] {
        var gate = ControlSessionGate(now: 100)
        #expect(evaluate(&gate, failure: reason) == .stop(reason))
        #expect(!gate.hasStarted)
        #expect(evaluate(&gate) == .stop(reason))
    }
}

@Test func commissioningAndUnacknowledgedModeSelectionsStayBehindTheStartupGate() {
    var gate = ControlSessionGate(now: 100)
    #expect(evaluate(&gate, status: readyStatus(phase: .cooling, commissioned: false),
                     commissioning: true) == .preparing)
    #expect(evaluate(&gate, status: readyStatus(mode: .system), controlling: false) == .preparing)
    #expect(evaluate(&gate, controlling: false) == .preparing)
    #expect(!gate.hasStarted)
    #expect(evaluate(&gate) == .running)
    #expect(gate.hasStarted)
}

@Test func acknowledgedCoolPolicyMayRunWithThePhysicalFanInAutomaticMode() {
    var gate = ControlSessionGate(now: 100)
    #expect(evaluate(&gate, status: readyStatus(mode: .cool, phase: .system, manual: false)) == .running)
    #expect(gate.hasStarted)
}

@Test func explicitSystemPreferenceStillRequiresACommissionedHealthyBackend() {
    var gate = ControlSessionGate(now: 100)
    #expect(evaluate(&gate, status: readyStatus(mode: .system, commissioned: false),
                     controlling: false, preferredMode: .system) == .preparing)
    #expect(!gate.hasStarted)
    #expect(evaluate(&gate, status: readyStatus(mode: .system),
                     controlling: false, preferredMode: .system) == .running)
}

@Test func startupWaitHasABoundedDeadlineWithoutAcceptingStaleSamples() {
    for status in [readyStatus(sampledAt: 90), readyStatus(phase: .monitoring),
                   readyStatus(phase: .restoring), readyStatus(commissioned: false)] {
        var gate = ControlSessionGate(now: 100)
        #expect(evaluate(&gate, status: status, now: 119) == .preparing)
        if case .stop = evaluate(&gate, status: status, now: 120) {} else { Issue.record("Startup did not time out") }
        #expect(!gate.hasStarted)
    }
}

@Test func manualSafetyCheckGetsItsOwnDeadlineAfterTheUserAnswers() {
    var gate = ControlSessionGate(now: 100)
    gate.allowSafetyCheck(now: 200)
    #expect(evaluate(&gate, status: readyStatus(commissioned: false), now: 201) == .preparing)
    #expect(evaluate(&gate, now: 208) == .running)
}

@Test func unsupportedHardwareAndRecordedFaultsNeverCountAsStartupSuccess() {
    for status in [readyStatus(supported: false), readyStatus(phase: .fault)] {
        var gate = ControlSessionGate(now: 100)
        if case .stop = evaluate(&gate, status: status) {} else { Issue.record("Unsafe startup accepted") }
        #expect(!gate.hasStarted)
    }
}

@Test func aRunningControllerStopsForNewSoftwareOrForeignOwnershipWithoutReacquiring() {
    for conflict in [true, false] {
        var gate = ControlSessionGate(now: 100)
        #expect(evaluate(&gate) == .running)
        let decision = evaluate(&gate, status: readyStatus(phase: conflict ? .system : .unavailable),
                                conflict: conflict ? "Macs Fan Control" : nil)
        if case .stop = decision {} else { Issue.record("Running conflict did not stop control") }
        #expect(evaluate(&gate) == decision)
    }
}

@Test func runtimeDisconnectionAndExpiredSamplesStopTheController() {
    for disconnected in [true, false] {
        var gate = ControlSessionGate(now: 100)
        #expect(evaluate(&gate) == .running)
        var status = readyStatus(sampledAt: disconnected ? 100 : 90)
        status.available = !disconnected
        if case .stop = evaluate(&gate, status: status) {} else { Issue.record("Invalid control stayed running") }
    }
}

@Test func expiredControlLeaseCannotLeaveAConnectedControllerRunningWithoutItsPolicy() {
    var gate = ControlSessionGate(now: 100)
    #expect(evaluate(&gate) == .running)
    #expect(gate.evaluate(status: readyStatus(mode: .system), conflict: nil, controlling: false,
                          commissioning: false, preferredMode: .cool, transitioning: true,
                          now: 101, wallTime: 100) == .preparing)
    if case .stop = evaluate(&gate, status: readyStatus(mode: .system), controlling: false) {
    } else { Issue.record("Expired lease was treated as a running controller") }
}

@Test func aLegitimateSystemHandoffWaitsForAutomaticReadbackAndThenRemainsRunning() {
    var gate = ControlSessionGate(now: 100)
    #expect(evaluate(&gate, status: readyStatus(mode: .boost, phase: .boosting, manual: true)) == .running)
    // Worker.restore can initially emit the pre-restore manual snapshot. The
    // mode-selection confirmation owns this transition until a new sample arrives.
    #expect(gate.evaluate(status: readyStatus(mode: .system, manual: true), conflict: nil,
                          controlling: false, commissioning: false, preferredMode: .system,
                          transitioning: true, now: 101, wallTime: 100) == .preparing)
    for time in [102.0, 108.0, 120.0] {
        #expect(evaluate(&gate, status: readyStatus(mode: .system), controlling: false,
                         preferredMode: .system, now: time) == .running)
    }
}

@Test func wakingReconfirmsTheModeAndNewSamplesWithinABoundedWindow() {
    for mode: CoolingMode in [.system, .cool] {
        var gate = ControlSessionGate(now: 100)
        #expect(evaluate(&gate, status: readyStatus(mode: mode), controlling: mode != .system,
                         preferredMode: mode) == .running)
        gate.beginReconfirmation(now: 200, wallTime: 200)
        #expect(gate.evaluate(status: readyStatus(mode: mode), conflict: nil, controlling: false,
                              commissioning: false, preferredMode: mode, now: 200, wallTime: 200) == .preparing)
        #expect(gate.evaluate(status: readyStatus(mode: .system, sampledAt: 100, manual: true),
                              conflict: nil, controlling: false, commissioning: false,
                              preferredMode: mode, now: 200, wallTime: 200) == .preparing)
        #expect(gate.evaluate(status: readyStatus(mode: .system, phase: .restoring, sampledAt: 201),
                              conflict: nil, controlling: false, commissioning: false,
                              preferredMode: mode, now: 201, wallTime: 201) == .preparing)
        #expect(gate.evaluate(status: readyStatus(mode: mode, sampledAt: 202), conflict: nil,
                              controlling: mode != .system, commissioning: false,
                              preferredMode: mode, now: 202, wallTime: 202) == .running)
    }
}

@Test func wakeOrCancelledUpdateCannotWaitForeverForAWorkingController() {
    var gate = ControlSessionGate(now: 100)
    #expect(evaluate(&gate) == .running)
    gate.beginReconfirmation(now: 200, wallTime: 200)
    if case .stop = gate.evaluate(status: readyStatus(), conflict: nil, controlling: false,
                                  commissioning: false, preferredMode: .cool, now: 220, wallTime: 220) {
    } else { Issue.record("Reconfirmation did not time out") }
}

@Test func pausedSessionRecoversCleanlyOnceConflictClears() {
    var gate = ControlSessionGate(now: 100)
    _ = gate.checkConflict("Macs Fan Control")
    #expect(gate.isStopped)
    if case .stop = evaluate(&gate) {} else { Issue.record("Conflict did not pause gate") }
    gate.recoverAfterPause(now: 150, wallTime: 150)
    #expect(!gate.isStopped)
    let resumed = gate.evaluate(status: readyStatus(sampledAt: 151), conflict: nil, controlling: true,
                                commissioning: false, preferredMode: .cool, now: 151, wallTime: 151)
    #expect(resumed == .running)
    #expect(gate.hasStarted)
}

@Test func deadlineProbeDoesNotLatchStoppedStateDuringEarlyDaemonStartup() {
    let gate = ControlSessionGate(now: 100)
    #expect(!gate.hasDeadlineExpired(now: 100))
    #expect(!gate.hasDeadlineExpired(now: 119.999))
    #expect(gate.hasDeadlineExpired(now: 120))
    #expect(!gate.isStopped)
}
