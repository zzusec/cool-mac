import Foundation
import CoolMacCore

/// A visible menu is a running controller, never a read-only fallback. Physical
/// automatic mode is valid when our cooling policy has handed the fan back.
struct ControlSessionGate {
    enum Decision: Equatable {
        case preparing
        case running
        case stop(String)
    }

    private(set) var hasStarted = false
    private var stopped: String?
    private var deadline: Double
    private var reconfirming = false
    private var minimumSampleTime: Double = 0

    init(now: Double = ProcessInfo.processInfo.systemUptime) {
        deadline = now + 20
    }

    mutating func allowSafetyCheck(now: Double = ProcessInfo.processInfo.systemUptime) {
        deadline = now + 20
    }

    mutating func beginReconfirmation(now: Double = ProcessInfo.processInfo.systemUptime,
                                     wallTime: Double = Date().timeIntervalSince1970) {
        deadline = now + 20
        reconfirming = true
        minimumSampleTime = wallTime
    }

    /// Clears a latched pause once the external conflict or transient backend
    /// outage is gone, starting a fresh bounded confirmation window.
    mutating func recoverAfterPause(now: Double = ProcessInfo.processInfo.systemUptime,
                                    wallTime: Double = Date().timeIntervalSince1970) {
        stopped = nil
        hasStarted = false
        reconfirming = false
        deadline = now + 20
        minimumSampleTime = wallTime
    }

    var isStopped: Bool { stopped != nil }

    func hasDeadlineExpired(now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        now >= deadline
    }

    mutating func checkConflict(_ conflict: String?) -> String? {
        if let stopped { return stopped }
        guard let conflict else { return nil }
        let reason = "检测到 \(conflict) 正在运行。请先退出该风扇管理软件，再打开清凉风扇。"
        stopped = reason
        return reason
    }

    mutating func evaluate(
        status: ServiceStatus,
        conflict: String?,
        controlling: Bool,
        commissioning: Bool,
        preferredMode: CoolingMode,
        transitioning: Bool = false,
        failure: String? = nil,
        now: Double = ProcessInfo.processInfo.systemUptime,
        wallTime: Double = Date().timeIntervalSince1970
    ) -> Decision {
        if let reason = checkConflict(conflict) { return .stop(reason) }
        if let failure { return stop(failure) }
        guard status.available else { return stop(status.message) }
        // .unavailable also used to mean foreign manual ownership, even with a
        // healthy IPC connection. Preserve that cause instead of claiming a disconnect.
        guard status.phase != .unavailable, status.phase != .fault else { return stop(status.message) }
        if let snapshot = status.snapshot, !snapshot.supported {
            return stop("当前硬件无法安全控制：" + snapshot.issues.joined(separator: "；"))
        }
        if !transitioning, status.phase == .system,
           let snapshot = status.snapshot, snapshot.sampledAt >= minimumSampleTime,
           snapshot.fans.contains(where: \.manual) {
            return stop("风扇仍处于手动模式，无法确认系统自动控制，拒绝启动或继续管理。")
        }
        let fresh = status.snapshot.map {
            !$0.fans.isEmpty && $0.sampledAt >= minimumSampleTime && abs(wallTime - $0.sampledAt) <= 5
        } ?? false
        let physicalModeConfirmed = status.phase != .system || status.snapshot?.fans.allSatisfy({ !$0.manual }) == true
        let confirmed = status.commissioned && fresh && physicalModeConfirmed && !commissioning &&
            status.phase != .monitoring && status.phase != .restoring &&
            (preferredMode == .system
                ? status.selectedMode == .system
                : controlling && status.selectedMode != .system)
        if confirmed {
            hasStarted = true
            reconfirming = false
            return .running
        }
        if (!hasStarted || reconfirming) && now >= deadline {
            return stop("启动前的风扇安全自检或控制模式未在规定时间内获得确认。")
        }
        if hasStarted && !reconfirming && !fresh { return stop("风扇控制读数已过期，无法继续确认控制状态。") }
        if hasStarted && !reconfirming && !commissioning && !transitioning {
            return stop("风扇管理模式或控制许可已失效，已停止运行。")
        }
        return .preparing
    }

    private mutating func stop(_ reason: String) -> Decision {
        stopped = reason
        return .stop(reason)
    }
}
