import Foundation
import CoolMacCore
import CoolMacHardware

enum ModeSelection {
    @MainActor
    static func confirm(
        _ mode: CoolingMode,
        initial: ServiceStatus,
        sampledAfter: Double = 0,
        sample: () async throws -> ServiceStatus,
        pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(200)) }
    ) async throws -> ServiceStatus {
        var status = initial
        for attempt in 0..<15 {
            if !status.available || status.phase == .unavailable || (mode != .system && status.phase == .fault) {
                throw HardwareError(status.message)
            }
            if status.selectedMode == mode && status.phase != .restoring && status.phase != .monitoring {
                if mode != .system { return status }
                if systemRestored(status, sampledAfter: sampledAfter) { return status }
            }
            if attempt < 14 {
                try await pause()
                status = try await sample()
            }
        }
        throw HardwareError("\(mode.title)切换未获得后台确认")
    }

    static func systemRestored(_ status: ServiceStatus, sampledAfter: Double,
                               now: Double = Date().timeIntervalSince1970) -> Bool {
        guard status.available, status.phase == .system || status.phase == .fault,
              let snapshot = status.snapshot, !snapshot.fans.isEmpty,
              snapshot.sampledAt >= sampledAfter, abs(now - snapshot.sampledAt) <= 5 else { return false }
        return snapshot.fans.allSatisfy { !$0.manual }
    }
}
