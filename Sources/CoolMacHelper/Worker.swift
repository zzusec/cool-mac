import Foundation
import Darwin
import CoolMacCore
import CoolMacHardware

private struct PreconditionRejected: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

final class Worker {
    private let hardware: FanHardware
    private var policy = FanPolicy()
    private var status = ServiceStatus(available: true, phase: .system, message: "系统自动控制")
    private var deadline: Double = 0
    private var boostUntil: Double = 0
    private var commissionStartedAt: Double?
    private var commissionUntil: Double?
    private var commissionTargets: [Int: Double] = [:]
    private var expectedTargets: [Int: Double] = [:]
    private var targetChangedAt: Double = 0
    private var responseFailures = 0
    private var automaticConfirmed = false
    private var enhancement = 0
    private var lastTick: Double = 0
    private var lastConflictCheck: Double = -10
    private var cachedConflict: String?
    private let input = LineBuffer()
    private var lockFD: Int32 = -1
    private let recoveryOnly: Bool

    init(recoveryOnly: Bool) throws {
        self.recoveryOnly = recoveryOnly
        let descriptor = open(statePath("writer.lock"), O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw HardwareError("无法打开受保护的风扇写入锁") }
        var initialized = false
        defer {
            if !initialized {
                close(descriptor)
            }
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw HardwareError("旧控制进程仍持有写入锁，禁止并发接管") }
        hardware = try FanHardware(discoverSensors: !recoveryOnly)
        status.workerPID = getpid()
        // Read the durable state before recovery runs. A leftover ownership
        // journal means the previous controller was terminated without its
        // shutdown handshake, which is routine (system shutdown, OS upgrade,
        // power loss). Release the fans and verify the readback; only a fault
        // the previous session recorded keeps the takeover lock.
        let startup = StartupJournal.condition(
            hasOwnershipJournal: hasState("armed"),
            hasRecordedFault: hasState("fault")
        )
        if hasState("armed") {
            try restore()
            status.message = StartupJournal.interruptedMessage
        }
        if recoveryOnly {
            lockFD = descriptor
            initialized = true
            return
        }
        let snapshot = try hardware.sample()
        status.snapshot = snapshot
        automaticConfirmed = snapshot.fans.allSatisfy { !$0.manual }
        let storedFingerprint = try? String(contentsOfFile: statePath("commissioned"), encoding: .utf8)
        let currentFingerprint = fingerprint(snapshot)
        let matched = CommissioningFingerprint.matches(
            stored: storedFingerprint,
            model: snapshot.model,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            fans: snapshot.fans
        )
        if matched && storedFingerprint != currentFingerprint {
            try? putState("commissioned", text: currentFingerprint)
        }
        if startup == .faulted {
            status.commissioned = false
            status.phase = .fault
            status.message = StartupJournal.faultMessage(recorded: try? String(contentsOfFile: statePath("fault"), encoding: .utf8))
        } else {
            status.commissioned = matched
            status.phase = .system
            if startup == .clean {
                status.message = "系统自动控制"
            }
        }
        if snapshot.fans.contains(where: \.manual) {
            status.phase = .unavailable
            status.message = "风扇已处于其他程序的手动模式；请先在原程序恢复系统自动"
        }
        lockFD = descriptor
        initialized = true
    }

    deinit { if lockFD >= 0 { close(lockFD) } }

    private func fingerprint(_ snapshot: HardwareSnapshot) -> String {
        CommissioningFingerprint.current(
            model: snapshot.model,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            fans: snapshot.fans
        )
    }

    private func emit(restored: Bool = false, commissioned: Bool = false) throws {
        status.updatedAt = Date().timeIntervalSince1970
        try FileHandle.standardOutput.write(contentsOf: encodeLine(WorkerEvent(status: status, progress: AwakeClock.now, restored: restored, commissioningCompleted: commissioned)))
    }

    private func currentConflict(now: Double, force: Bool = false) throws -> String? {
        if force || now - lastConflictCheck >= 3.0 {
            cachedConflict = try hardware.conflictingController()
            lastConflictCheck = now
        }
        return cachedConflict
    }

    private func restore(resetPolicy: Bool = true, preserveMode: Bool = false, clearEnhancement: Bool = true) throws {
        automaticConfirmed = false
        if hasState("armed") {
            let record = try JSONDecoder().decode(OwnershipRecord.self, from: Data(contentsOf: URL(fileURLWithPath: statePath("armed"))))
            let mode = try hardware.smc.number("F0Md")
            if mode == 1 {
                let target = try hardware.smc.number("F0Tg")
                guard record.permitsManualRecovery(target: target) else {
                    try removeState("armed")
                    throw HardwareError("目标已被其他控制器改变；已放弃所有权，不覆盖外部手动控制")
                }
                try hardware.restoreSystem()
            } else if mode != 0 {
                throw HardwareError("恢复时发现未知模式，禁止写入")
            }
            try removeState("armed")
            guard try hardware.smc.number("F0Md") == 0 else { throw HardwareError("自动模式最终确认失败") }
        } else if !recoveryOnly {
            let count = (try? hardware.smc.number("FNum")) ?? 0
            if count >= 1 {
                guard try hardware.smc.number("F0Md") == 0 else {
                    throw PreconditionRejected("手动模式不属于本程序，未擅自覆盖其他控制器")
                }
            }
        }
        automaticConfirmed = true
        expectedTargets = [:]
        responseFailures = 0
        if resetPolicy { policy.reset() }
        if clearEnhancement {
            enhancement = 0
            status.enhancement = 0
        }
        if !preserveMode {
            status.selectedMode = .system
        }
        status.phase = StartupJournal.phaseAfterRestore(hasRecordedFault: hasState("fault"))
        if status.phase == .fault {
            status.message = StartupJournal.faultMessage(recorded: try? String(contentsOfFile: statePath("fault"), encoding: .utf8))
        }
        status.boostRemaining = nil
        status.commandedRPM = nil
        commissionStartedAt = nil
        commissionUntil = nil
        commissionTargets = [:]
    }

    private func arm(targets: [Int: Double]) throws {
        // Both the previous and next target are ours during an interrupted update.
        let allowed = Array(Set(Array(expectedTargets.values) + Array(targets.values)))
        automaticConfirmed = false
        let record = OwnershipRecord(allowedTargets: allowed, enteringManual: expectedTargets.isEmpty, writtenAt: Date().timeIntervalSince1970)
        try putState("armed", text: String(decoding: try JSONEncoder().encode(record), as: UTF8.self))
    }

    private func commitTargets(_ targets: [Int: Double]) throws {
        let record = OwnershipRecord(allowedTargets: Array(targets.values), enteringManual: false, writtenAt: Date().timeIntervalSince1970)
        try putState("armed", text: String(decoding: try JSONEncoder().encode(record), as: UTF8.self))
        expectedTargets = targets
    }

    private func fail(_ error: Error) throws {
        if error is HardwareOwnershipLost { try removeState("armed") }
        let reason = error.localizedDescription
        deadline = 0
        commissionStartedAt = nil
        commissionUntil = nil
        commissionTargets = [:]
        status.selectedMode = .system
        do {
            try restore()
            status.message = "已交还系统：" + reason
        } catch {
            status.message = "恢复未确认：\(error.localizedDescription)；原始错误：\(reason)"
        }
        status.phase = .fault
        status.commissioned = false
        try putState("fault", text: status.message)
        try emit(restored: automaticConfirmed)
    }

    private func accept(_ command: WorkerCommand) throws -> Bool {
        let now = ContinuousClock.now
        switch command.operation {
        case .sample: break
        case .shutdown:
            try restore()
            try emit(restored: true)
            return false
        case .restore:
            try restore()
            if status.phase != .fault { status.message = "已确认系统自动控制" }
            try emit(restored: true)
        case .commission:
            guard commissionUntil == nil else { throw PreconditionRejected("安全自检正在进行") }
            let snapshot = try hardware.sample()
            status.snapshot = snapshot
            guard snapshot.supported else { throw PreconditionRejected("硬件自检不受支持") }
            if let conflict = try currentConflict(now: now, force: true) {
                throw PreconditionRejected("请先退出 \(conflict)，避免两个程序争用风扇")
            }
            guard snapshot.fans.allSatisfy({ !$0.manual }) else {
                throw PreconditionRejected("安全自检要求风扇先处于系统自动")
            }
            let highSystemDemand = snapshot.fans.contains { fan in
                max(fan.actualRPM, fan.targetRPM) > max(fan.minimumRPM, fan.maximumRPM * Enhancement.maximumManualFraction)
            }
            guard !highSystemDemand else {
                throw PreconditionRejected("系统当前正在高转速散热，请待温度回落后再执行安全自检")
            }
            status.commissioned = false
            status.phase = .monitoring
            status.message = "安全自检：正在确认系统自动模式"
            try emit()
            try hardware.restoreSystem()
            let targets = Dictionary(uniqueKeysWithValues: snapshot.fans.map { fan in
                (fan.id, CommissioningCheck.targetRPM(for: fan))
            })
            try arm(targets: targets)
            try hardware.setTargets(targets, ownedTargets: expectedTargets)
            try commitTargets(targets)
            targetChangedAt = now
            responseFailures = 0
            commissionStartedAt = now
            commissionTargets = targets
            commissionUntil = now + CommissioningCheck.maximumDuration
            deadline = min(command.deadline, now + 10)
            status.phase = .cooling
            status.message = "正在安全自检：短时升速后验证恢复系统自动"
            try emit()
        case .select:
            guard let mode = command.mode else { throw PreconditionRejected("缺少预置模式") }
            if mode == .system {
                try restore()
                if status.phase != .fault { status.message = "已确认系统自动控制" }
                try emit(restored: true)
                break
            }
            guard status.commissioned, !hasState("fault"), status.phase != .fault else {
                throw PreconditionRejected("请先完成安全自检")
            }
            guard commissionUntil == nil else { throw PreconditionRejected("安全自检尚未结束") }
            guard hasState("armed") || status.snapshot?.fans.allSatisfy({ !$0.manual }) == true else {
                throw PreconditionRejected("其他控制器已接管风扇，拒绝争用")
            }
            if let conflict = try currentConflict(now: now, force: true) {
                throw PreconditionRejected("请先退出 \(conflict)")
            }
            let nextEnhancement = command.enhancement ?? 0
            guard Enhancement.isValid(nextEnhancement) else { throw PreconditionRejected("增强档位无效") }
            if mode != status.selectedMode || nextEnhancement != enhancement {
                let wasArmed = hasState("armed")
                if wasArmed {
                    try restore(resetPolicy: false, clearEnhancement: false)
                    // Observe spin-down for 5s so rotor inertia is not captured as a new system base.
                    policy.resetForResampling(now: now, mode: mode)
                } else {
                    policy.reset()
                }
                if mode == .boost { boostUntil = now + 120 }
            }
            enhancement = nextEnhancement
            status.selectedMode = mode
            status.enhancement = enhancement
            deadline = min(command.deadline, now + 6)
            try emit()
        case .renew:
            if let requested = command.enhancement {
                guard Enhancement.isValid(requested) else { throw PreconditionRejected("增强档位无效") }
                if requested != enhancement {
                    if hasState("armed") {
                        try restore(resetPolicy: false, preserveMode: true, clearEnhancement: false)
                        policy.resetForResampling(now: now, mode: status.selectedMode)
                    } else {
                        policy.reset()
                    }
                    enhancement = requested
                    status.enhancement = enhancement
                    try emit()
                } else {
                    status.enhancement = enhancement
                }
            }
            deadline = min(command.deadline, now + 6)
        }
        return true
    }

    private func tick() throws {
        let now = ContinuousClock.now
        let gap = now - lastTick
        lastTick = now
        if gap > 4 && hasState("armed") {
            try restore()
            status.message = "采样间隔中断或睡眠唤醒，已交还系统"
        }
        let snapshot = try hardware.sample()
        status.snapshot = snapshot
        let externalManual = !hasState("armed") && snapshot.fans.contains(where: \.manual)
        if hasState("armed") {
            for fan in snapshot.fans {
                guard fan.manual, let expected = expectedTargets[fan.id], abs(fan.targetRPM - expected) <= 3 else { throw HardwareError("检测到风扇模式被外部改变；停止争用") }
            }
            if commissionUntil == nil && now - targetChangedAt >= 8 {
                let responding = snapshot.fans.allSatisfy { fan in fan.actualRPM >= fan.targetRPM - max(700, fan.targetRPM * 0.2) }
                responseFailures = responding ? 0 : responseFailures + 1
                if responseFailures >= 3 { throw HardwareError("风扇实测转速持续未响应目标，已停止接管") }
            }
        } else if externalManual {
            status.phase = .unavailable
            status.message = "其他控制器已接管风扇，请先恢复系统自动"
            status.selectedMode = .system
        } else if status.phase == .unavailable, (try? currentConflict(now: now)) == nil {
            status.phase = .system
            status.message = "系统自动控制"
        }
        if commissionUntil != nil || status.selectedMode != .system {
            guard now < deadline else {
                try restore()
                status.message = "控制许可已过期，已确认恢复系统自动"
                try emit(restored: true)
                return
            }
            if let conflict = try currentConflict(now: now) {
                // Yield cleanly without latching a persistent hardware fault so
                // automatic recovery works once the other fan app is closed.
                if hasState("armed") { try restore() }
                status.selectedMode = .system
                status.phase = .unavailable
                status.message = "检测到 \(conflict)，已暂停自定义控制"
                try emit(restored: true)
                return
            }
        }
        if commissionUntil != nil {
            let elapsed = now - (commissionStartedAt ?? now)
            switch CommissioningCheck.evaluate(fans: snapshot.fans, targets: commissionTargets, elapsed: elapsed) {
            case .passed:
                try restore()
                try putState("commissioned", text: fingerprint(snapshot))
                try removeState("fault")
                status.commissioned = true
                status.phase = .system
                status.message = "安全自检通过：升速与恢复系统自动已验证"
                status.snapshot = try hardware.sample()
                try emit(restored: true, commissioned: true)
            case .waiting:
                try emit()
            case .failed(let reason):
                throw HardwareError(reason)
            }
            return
        }
        guard status.selectedMode != .system else {
            if status.phase != .fault && !externalManual && cachedConflict == nil { status.phase = .system }
            try emit()
            return
        }
        if status.selectedMode == .boost && now >= boostUntil {
            try restore()
            status.message = "强力散热已到期，已交还系统"
            status.snapshot = try hardware.sample()
            try emit(restored: true)
            return
        }
        // Never cap or reduce a system automatic speed that already exceeds our 80% ceiling.
        if !hasState("armed"), snapshot.fans.contains(where: { fan in
            !fan.manual && max(fan.actualRPM, fan.targetRPM) > max(fan.minimumRPM, fan.maximumRPM * Enhancement.maximumManualFraction)
        }) {
            status.phase = .system
            status.commandedRPM = nil
            status.message = "系统自动散热转速已高于 80% 上限，保持系统全速散热"
            try emit()
            return
        }
        let selected = status.selectedMode
        var mutatedHardware = false
        let decision = policy.evaluate(snapshot: snapshot, mode: selected, enhancement: enhancement, now: now, sampleAge: 0)
        switch decision.action {
        case .targets:
            if expectedTargets.isEmpty || decision.targets.contains(where: { $0.value - (expectedTargets[$0.key] ?? 0) > 500 }) {
                targetChangedAt = now
                responseFailures = 0
            }
            try arm(targets: decision.targets)
            try hardware.setTargets(decision.targets, ownedTargets: expectedTargets)
            try commitTargets(decision.targets)
            mutatedHardware = true
            status.phase = selected == .boost ? .boosting : .cooling
            status.message = decision.reason
        case .system:
            if hasState("armed") {
                try restore(resetPolicy: false, clearEnhancement: false)
                mutatedHardware = true
            }
            status.selectedMode = selected
            status.phase = .system
            status.message = decision.reason
            if snapshot.thermalPressure >= 2 || (snapshot.hottest ?? 0) >= 90 {
                throw HardwareError(decision.reason)
            }
        case .hold: status.message = decision.reason
        case .fault: throw HardwareError(decision.reason)
        }
        if let baseline = decision.baselineRPM { status.baselineRPM = baseline }
        if let commanded = decision.commandedRPM, decision.action == .targets { status.commandedRPM = commanded }
        if decision.action == .system { status.commandedRPM = nil }
        status.enhancement = enhancement
        if mutatedHardware {
            status.snapshot = try hardware.sample()
        }
        if selected == .boost { status.boostRemaining = max(0, Int(boostUntil - now)) }
        try emit()
    }

    func run() throws {
        if recoveryOnly {
            try restore()
            status.message = "恢复进程已确认系统自动"
            try emit(restored: true)
            return
        }
        lastTick = ContinuousClock.now
        try emit(restored: automaticConfirmed)
        var running = true
        while running {
            let idle = commissionUntil == nil && status.selectedMode == .system && !hasState("armed")
            let pollTimeoutMs: Int32 = commissionUntil != nil ? 120 : (idle ? 2000 : 250)
            var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN | POLLHUP), revents: 0)
            let result = poll(&descriptor, 1, pollTimeoutMs)
            guard result >= 0 || errno == EINTR else { throw HardwareError("监督通道读取失败") }
            if result > 0 {
                var bytes = [UInt8](repeating: 0, count: 4096)
                let count = read(STDIN_FILENO, &bytes, bytes.count)
                if count <= 0 {
                    // Supervisor EOF happens on normal daemon stop/reboot as well as
                    // daemon death. Handing the fan back and verifying automatic mode
                    // is the complete recovery; only an actual restore failure latches
                    // a persistent hardware fault.
                    do {
                        try restore()
                        try emit(restored: true)
                    } catch {
                        try fail(error)
                    }
                    break
                }
                for line in try input.append(Data(bytes.prefix(count))) {
                    do {
                        let cmd = try JSONDecoder().decode(WorkerCommand.self, from: line)
                        running = try accept(cmd)
                        if (cmd.operation == .sample || (cmd.operation == .select && cmd.mode != .system)) && running {
                            try tick()
                        }
                    } catch let rejected as PreconditionRejected {
                        status.message = rejected.message
                        try emit()
                    } catch {
                        try fail(error)
                    }
                    if !running { break }
                }
            }
            let active = commissionUntil != nil || status.selectedMode != .system || hasState("armed")
            let tickInterval = commissionUntil != nil ? 0.25 : 1.0
            if running && active && ContinuousClock.now - lastTick >= tickInterval {
                do { try tick() }
                catch { try fail(error) }
            }
        }
    }
}
