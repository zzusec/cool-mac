/// What the durable state left behind by the previous control session means for
/// the next one.
///
/// The ownership journal is rewritten on every control step, so it outlives any
/// termination that skips the shutdown handshake: a system shutdown, an OS
/// upgrade, a power loss or a SIGKILL. A leftover journal is therefore not
/// evidence of a control failure. Releasing the fans and verifying the readback
/// is the whole recovery, so only a fault the failing session actually recorded
/// keeps the takeover lock.
public enum StartupJournal {
    public enum Condition: Equatable, Sendable {
        /// Nothing durable was left behind.
        case clean
        /// Ownership was left behind without a recorded fault.
        case interrupted
        /// A previous session recorded a control fault.
        case faulted
    }

    public static func condition(hasOwnershipJournal: Bool, hasRecordedFault: Bool) -> Condition {
        if hasRecordedFault { return .faulted }
        return hasOwnershipJournal ? .interrupted : .clean
    }

    public static func phaseAfterRestore(hasRecordedFault: Bool) -> ControlPhase {
        hasRecordedFault ? .fault : .system
    }

    /// Reported once an interrupted session's ownership has been released.
    public static let interruptedMessage = "上次控制被系统中断，已恢复系统自动"

    /// A latched fault keeps the reason its session recorded, so the operator
    /// can tell a real control failure from a handshake that was cut short.
    public static func faultMessage(recorded: String?) -> String {
        let fallback = "上次控制发生故障；已停止接管，请先恢复再重新安全自检"
        guard let recorded else { return fallback }
        let reason = recorded
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !reason.isEmpty else { return fallback }
        return "上次控制发生故障：\(reason.prefix(160))；请先恢复再重新安全自检"
    }
}

/// Hardware environment identity for the one-time fan write/restore check.
///
/// Decoupled from `Product.version` so routine UI or updater releases do not
/// force a fresh spin-up after every automatic update, while macOS upgrades,
/// model/fan range changes, or explicit `Product.commissionSchema` bumps still
/// require re-verification.
public enum CommissioningFingerprint {
    public static func current(
        schema: Int = Product.commissionSchema,
        model: String,
        osVersion: String,
        fans: [FanReading]
    ) -> String {
        "smc-v\(schema)|" + environmentSuffix(model: model, osVersion: osVersion, fans: fans)
    }

    public static func matches(
        stored: String?,
        schema: Int = Product.commissionSchema,
        model: String,
        osVersion: String,
        fans: [FanReading]
    ) -> Bool {
        guard let stored = stored?.trimmingCharacters(in: .whitespacesAndNewlines), !stored.isEmpty else {
            return false
        }
        let expectedSuffix = environmentSuffix(model: model, osVersion: osVersion, fans: fans)
        if stored == "smc-v\(schema)|" + expectedSuffix {
            return true
        }
        // Migrate pre-schema 1.x.y fingerprints written on the exact same machine,
        // macOS build and fan bounds when schema is still v1.
        guard schema == 1, let pipe = stored.firstIndex(of: "|") else { return false }
        let prefix = stored[..<pipe]
        let rest = String(stored[stored.index(after: pipe)...])
        guard rest == expectedSuffix else { return false }
        let segments = prefix.split(separator: ".", omittingEmptySubsequences: false)
        return segments.count == 3 && segments.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    private static func environmentSuffix(model: String, osVersion: String, fans: [FanReading]) -> String {
        "\(model)|\(osVersion)|" + fans.map { "\($0.id):\($0.minimumRPM):\($0.maximumRPM)" }.joined(separator: ",")
    }
}

/// Bounded early-exit commissioning evaluation.
///
/// Instead of unconditionally spinning the fan for 6 full seconds, finish as
/// soon as the motor has run for a minimum dwell window and reached the target
/// band, while keeping the 6-second ceiling for slower-ramping fans.
public enum CommissioningCheck {
    public static let minimumDuration: Double = 1.2
    public static let maximumDuration: Double = 6.0

    public enum Outcome: Equatable, Sendable {
        case waiting
        case passed
        case failed(String)
    }

    public static func targetRPM(for fan: FanReading) -> Double {
        let ceiling = max(fan.minimumRPM, fan.maximumRPM * Enhancement.maximumManualFraction)
        return min(ceiling, max(fan.minimumRPM + 600, fan.actualRPM + 250, fan.targetRPM))
    }

    public static func evaluate(
        fans: [FanReading],
        targets: [Int: Double],
        elapsed: Double
    ) -> Outcome {
        guard !fans.isEmpty else { return .failed("自检时未读取到风扇状态") }
        if elapsed >= minimumDuration {
            let earlyReady = fans.allSatisfy { fan in
                guard let target = targets[fan.id] else { return false }
                return fan.actualRPM >= max(900, target - 500)
            }
            if earlyReady { return .passed }
        }
        guard elapsed >= maximumDuration else { return .waiting }
        let settledReady = fans.allSatisfy { fan in
            guard let target = targets[fan.id] else { return false }
            return fan.actualRPM >= max(900, target - 700)
        }
        return settledReady ? .passed : .failed("自检时风扇实测 RPM 未响应目标")
    }
}
