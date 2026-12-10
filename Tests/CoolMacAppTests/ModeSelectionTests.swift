import Foundation
import Testing
import CoolMacCore
import CoolMacHardware
@testable import CoolMacApp

private enum ModeSamplingFailure: Error { case disconnected }

@MainActor @Test func modeSelectionWaitsForWorkerAcknowledgmentInsteadOfTheRequestReceipt() async throws {
    let initial = ServiceStatus(available: true, commissioned: true, phase: .system)
    var samples = 0
    let confirmed = try await ModeSelection.confirm(.cool, initial: initial, sample: {
        samples += 1
        if samples < 3 { return initial }
        return ServiceStatus(available: true, commissioned: true, selectedMode: .cool, phase: .cooling)
    }, pause: {})
    #expect(samples == 3)
    #expect(confirmed.selectedMode == .cool)
    #expect(confirmed.phase == .cooling)
}

@MainActor @Test func coolModeBelowTheTemperatureThresholdIsStillAnAcknowledgedSelection() async throws {
    let initial = ServiceStatus(available: true, commissioned: true, selectedMode: .cool, phase: .system)
    var sampled = false
    let confirmed = try await ModeSelection.confirm(.cool, initial: initial, sample: {
        sampled = true
        return initial
    }, pause: {})
    #expect(!sampled)
    #expect(confirmed.selectedMode == .cool)
}

@MainActor @Test func modeSelectionDoesNotReportSuccessForFaultedOrRestoringStatus() async throws {
    let fault = ServiceStatus(available: true, commissioned: true, selectedMode: .cool, phase: .fault, message: "fixture fault")
    await #expect(throws: HardwareError.self) {
        try await ModeSelection.confirm(.cool, initial: fault, sample: { fault }, pause: {})
    }
    let restoring = ServiceStatus(available: true, commissioned: true, selectedMode: .cool, phase: .restoring)
    await #expect(throws: HardwareError.self) {
        try await ModeSelection.confirm(.cool, initial: restoring, sample: { restoring }, pause: {})
    }
}

@MainActor @Test func missingModeAcknowledgmentStopsAtTheBoundedDeadline() async throws {
    let initial = ServiceStatus(available: true, commissioned: true, phase: .system)
    var samples = 0
    await #expect(throws: HardwareError.self) {
        try await ModeSelection.confirm(.cool, initial: initial, sample: {
            samples += 1
            return initial
        }, pause: {})
    }
    #expect(samples == 14)
}

@MainActor @Test func modeAcknowledgmentDoesNotRetryTransportFailures() async throws {
    let initial = ServiceStatus(available: true, commissioned: true, phase: .system)
    var samples = 0
    await #expect(throws: ModeSamplingFailure.disconnected) {
        try await ModeSelection.confirm(.cool, initial: initial, sample: {
            samples += 1
            throw ModeSamplingFailure.disconnected
        }, pause: {})
    }
    #expect(samples == 1)
}

@MainActor @Test func supersededModeSelectionCanCancelTheAcknowledgmentWait() async throws {
    let initial = ServiceStatus(available: true, commissioned: true, phase: .system)
    await #expect(throws: CancellationError.self) {
        try await ModeSelection.confirm(.cool, initial: initial, sample: {
            throw CancellationError()
        }, pause: {})
    }
}

@MainActor @Test func systemSelectionWaitsForFreshAutomaticHardwareReadback() async throws {
    let initial = ServiceStatus(available: true, commissioned: true, selectedMode: .system, phase: .restoring)
    var samples = 0
    let confirmed = try await ModeSelection.confirm(.system, initial: initial, sample: {
        samples += 1
        return ServiceStatus(available: true, commissioned: true, phase: .system, snapshot: HardwareSnapshot(
            sampledAt: samples == 1 ? 0 : Date().timeIntervalSince1970, model: "test", temperatures: [],
            fans: [FanReading(id: 0, actualRPM: 1200, minimumRPM: 1200, maximumRPM: 7200,
                              targetRPM: 1200, manual: samples < 3)],
            thermalPressure: 0, supported: true, issues: []))
    }, pause: {})
    #expect(samples == 3)
    #expect(confirmed.snapshot?.fans.first?.manual == false)
}

@MainActor @Test func systemSelectionDoesNotSucceedWithMissingReadbackOrLostConnection() async throws {
    for available in [true, false] {
        let status = ServiceStatus(available: available, commissioned: true, phase: .system)
        await #expect(throws: HardwareError.self) {
            try await ModeSelection.confirm(.system, initial: status, sample: { status }, pause: {})
        }
    }
}

@Test func restorationCannotBeConfirmedFromEmptyStaleOrPreRequestSamples() {
    func status(fans: [FanReading], sampledAt: Double, phase: ControlPhase = .system) -> ServiceStatus {
        ServiceStatus(available: true, phase: phase, snapshot: HardwareSnapshot(
            sampledAt: sampledAt, model: "test", temperatures: [], fans: fans,
            thermalPressure: 0, supported: true, issues: []))
    }
    let automatic = FanReading(id: 0, actualRPM: 1200, minimumRPM: 1200, maximumRPM: 7200,
                               targetRPM: 1200, manual: false)
    #expect(!ModeSelection.systemRestored(status(fans: [], sampledAt: 100), sampledAfter: 99, now: 100))
    #expect(!ModeSelection.systemRestored(status(fans: [automatic], sampledAt: 90), sampledAfter: 80, now: 100))
    #expect(!ModeSelection.systemRestored(status(fans: [automatic], sampledAt: 99), sampledAfter: 100, now: 100))
    #expect(!ModeSelection.systemRestored(status(fans: [automatic], sampledAt: 100, phase: .restoring), sampledAfter: 99, now: 100))
    #expect(ModeSelection.systemRestored(status(fans: [automatic], sampledAt: 100), sampledAfter: 99, now: 100))
    #expect(ModeSelection.systemRestored(status(fans: [automatic], sampledAt: 100, phase: .fault), sampledAfter: 99, now: 100))
}

@MainActor @Test func systemSelectionSucceedsWhenFaultLatchedAfterAutomaticRestore() async throws {
    let now = Date().timeIntervalSince1970
    let faultedButAutomatic = ServiceStatus(
        available: true,
        commissioned: false,
        selectedMode: .system,
        phase: .fault,
        message: "上次控制发生故障；已恢复系统自动",
        snapshot: HardwareSnapshot(
            sampledAt: now,
            model: "Mac14,7",
            temperatures: [],
            fans: [FanReading(id: 0, actualRPM: 1200, minimumRPM: 1200, maximumRPM: 7200, targetRPM: 1200, manual: false)],
            thermalPressure: 0,
            supported: true,
            issues: []
        )
    )
    let confirmed = try await ModeSelection.confirm(
        .system,
        initial: faultedButAutomatic,
        sampledAfter: now - 1,
        sample: { faultedButAutomatic },
        pause: {}
    )
    #expect(confirmed.selectedMode == .system)
    #expect(confirmed.phase == .fault)
}
