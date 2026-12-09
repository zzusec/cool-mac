import Testing
@testable import CoolMacCore

/// A system shutdown, an OS upgrade or a power loss kills the controller before
/// it can finish its shutdown handshake, which leaves the ownership journal
/// behind. That is routine, not a control failure: releasing the fans and
/// verifying the readback is the whole recovery, so it must not latch the
/// takeover lock and force a fresh safety check.
@Test func leftoverOwnershipJournalWithoutRecordedFaultIsNotAFault() {
    #expect(StartupJournal.condition(hasOwnershipJournal: true, hasRecordedFault: false) == .interrupted)
}

/// A fault the failing session recorded stays latched, with or without the
/// journal: that is the case where the hardware or the handshake really failed.
@Test func recordedFaultKeepsTheTakeoverLock() {
    #expect(StartupJournal.condition(hasOwnershipJournal: true, hasRecordedFault: true) == .faulted)
    #expect(StartupJournal.condition(hasOwnershipJournal: false, hasRecordedFault: true) == .faulted)
}

@Test func nothingDurableLeftBehindIsClean() {
    #expect(StartupJournal.condition(hasOwnershipJournal: false, hasRecordedFault: false) == .clean)
}

@Test func interruptedMessageDiffersFromLatchedFaultMessage() {
    #expect(StartupJournal.interruptedMessage != StartupJournal.faultMessage(recorded: nil))
    #expect(!StartupJournal.interruptedMessage.contains("故障"))
}

@Test func faultMessageKeepsTheRecordedReasonOnOneLine() {
    let message = StartupJournal.faultMessage(recorded: "监督进程失联，已停止接管；\n需要重新安全自检\n")
    #expect(message == "上次控制发生故障：监督进程失联，已停止接管； 需要重新安全自检；请先恢复再重新安全自检")
}

@Test func faultMessageFallsBackWhenNothingWasRecorded() {
    let fallback = "上次控制发生故障；已停止接管，请先恢复再重新安全自检"
    #expect(StartupJournal.faultMessage(recorded: nil) == fallback)
    #expect(StartupJournal.faultMessage(recorded: "  \n\t ") == fallback)
}

@Test func faultMessageIsBounded() {
    let message = StartupJournal.faultMessage(recorded: String(repeating: "长", count: 400))
    #expect(message.count < 200)
    #expect(message.hasSuffix("；请先恢复再重新安全自检"))
}

@Test func restoringAutomaticHardwareDoesNotClearARecordedControlFault() {
    #expect(StartupJournal.phaseAfterRestore(hasRecordedFault: true) == .fault)
    #expect(StartupJournal.phaseAfterRestore(hasRecordedFault: false) == .system)
}

@Test func commissioningFingerprintSurvivesAppVersionUpdatesAndMigratesLegacyFormat() {
    let fans = [FanReading(id: 0, actualRPM: 0, minimumRPM: 1199, maximumRPM: 7199, targetRPM: 0, manual: false)]
    let fresh = CommissioningFingerprint.current(schema: 1, model: "Mac14,7", osVersion: "Version 15.1", fans: fans)
    #expect(fresh == "smc-v1|Mac14,7|Version 15.1|0:1199.0:7199.0")
    #expect(CommissioningFingerprint.matches(stored: fresh, schema: 1, model: "Mac14,7", osVersion: "Version 15.1", fans: fans))
    // Pre-schema 1.x.y fingerprints from previous app versions stay valid on the same OS/hardware.
    let legacy = "1.1.29|Mac14,7|Version 15.1|0:1199.0:7199.0"
    #expect(CommissioningFingerprint.matches(stored: legacy, schema: 1, model: "Mac14,7", osVersion: "Version 15.1", fans: fans))
    // OS updates, fan bounds changes, or a future SMC schema bump invalidate commissioning.
    #expect(!CommissioningFingerprint.matches(stored: fresh, schema: 1, model: "Mac14,7", osVersion: "Version 15.2", fans: fans))
    #expect(!CommissioningFingerprint.matches(stored: legacy, schema: 2, model: "Mac14,7", osVersion: "Version 15.1", fans: fans))
    let changedFans = [FanReading(id: 0, actualRPM: 0, minimumRPM: 1200, maximumRPM: 7199, targetRPM: 0, manual: false)]
    #expect(!CommissioningFingerprint.matches(stored: fresh, schema: 1, model: "Mac14,7", osVersion: "Version 15.1", fans: changedFans))
}

@Test func commissioningCheckExitsEarlyOnceFanRespondsAndEnforcesCeiling() {
    let idleFan = FanReading(id: 0, actualRPM: 0, minimumRPM: 1199, maximumRPM: 7199, targetRPM: 0, manual: false)
    let target = CommissioningCheck.targetRPM(for: idleFan)
    #expect(target == 1799)
    // High-speed fan target never exceeds the 80% hardware safety ceiling.
    let fastFan = FanReading(id: 0, actualRPM: 6500, minimumRPM: 1199, maximumRPM: 7199, targetRPM: 6500, manual: false)
    #expect(CommissioningCheck.targetRPM(for: fastFan) <= 7199 * Enhancement.maximumManualFraction)

    let rampedFan = FanReading(id: 0, actualRPM: 1350, minimumRPM: 1199, maximumRPM: 7199, targetRPM: 1799, manual: true)
    // Must observe for at least minimumDuration before passing early.
    #expect(CommissioningCheck.evaluate(fans: [rampedFan], targets: [0: target], elapsed: 0.8) == .waiting)
    // Early exit at 1.3s instead of waiting the full 6s!
    #expect(CommissioningCheck.evaluate(fans: [rampedFan], targets: [0: target], elapsed: 1.3) == .passed)

    // Slow fan keeps waiting before 6s, fails at 6s if still unresponsive.
    let stuckFan = FanReading(id: 0, actualRPM: 0, minimumRPM: 1199, maximumRPM: 7199, targetRPM: 1799, manual: true)
    #expect(CommissioningCheck.evaluate(fans: [stuckFan], targets: [0: target], elapsed: 3.0) == .waiting)
    if case .failed = CommissioningCheck.evaluate(fans: [stuckFan], targets: [0: target], elapsed: 6.0) {} else {
        Issue.record("Stuck fan did not fail commissioning at the 6s deadline")
    }
}
