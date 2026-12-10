import Foundation
import CoolMacCore
import CoolMacHardware
import CoolMacClient
import Darwin

@main
struct CoolMacCLI {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            let command = args.first ?? "diagnose"
            let tail = Array(args.dropFirst())
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let usage = "用法：coolmacctl diagnose|keys|status|restore|commission|cool|boost|system [--seconds 1…120] [--enhancement 0…80]"
            if command == "diagnose" {
                guard tail.isEmpty else { throw HardwareError(usage) }
                let snapshot = try FanHardware().sample()
                print(String(decoding: try encoder.encode(snapshot), as: UTF8.self))
                return
            }
            if command == "keys" {
                guard tail.isEmpty else { throw HardwareError(usage) }
                let smc = try SMC()
                for key in try smc.keys() where key.hasPrefix("T") || key.hasPrefix("F") {
                    do {
                        let value = try smc.read(key)
                        print("\(key)\t\(value.type)\t\(value.size)\t\(value.number.map { String(format: "%.3f", $0) } ?? "not numeric")")
                    } catch { fputs("\(error.localizedDescription)\n", stderr) }
                }
                return
            }
            let client = ServiceClient()
            let session = UUID().uuidString
            if command == "install" {
                guard tail.count == 1, let value = tail.first else {
                    throw HardwareError("用法：coolmacctl install <已暂存的更新 UUID>")
                }
                guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else {
                    throw HardwareError("必须是规范小写 UUID")
                }
                let response = try await client.request(ServiceRequest(operation: .installUpdate, session: session, updateID: value))
                print(String(decoding: try encoder.encode(response), as: UTF8.self))
                return
            }

            // Parse and validate every CLI option BEFORE sending any hardware command.
            let operation: RequestOperation
            var mode: CoolingMode?
            switch command {
            case "status": operation = .status
            case "restore": operation = .restore
            case "commission": operation = .commission
            case "cool", "boost", "system": operation = .select; mode = CoolingMode(rawValue: command)
            default: throw HardwareError(usage)
            }

            var enhancement: Int?
            var duration = 10
            var durationSpecified = false
            var index = 0
            while index < tail.count {
                switch tail[index] {
                case "--enhancement":
                    guard mode == .cool || mode == .boost else {
                        throw HardwareError("--enhancement 仅适用于 cool 或 boost 模式")
                    }
                    guard index + 1 < tail.count, let value = Int(tail[index + 1]), Enhancement.isValid(value) else {
                        throw HardwareError("--enhancement 只接受关闭（0）或 10…80 的 10 的倍数")
                    }
                    enhancement = value
                    index += 2
                case "--seconds":
                    guard mode == .cool || mode == .boost else {
                        throw HardwareError("--seconds 仅适用于 cool 或 boost 模式")
                    }
                    guard index + 1 < tail.count, let value = Int(tail[index + 1]), (1...120).contains(value) else {
                        throw HardwareError("--seconds 必须是 1–120 之间的整数")
                    }
                    duration = value
                    durationSpecified = true
                    index += 2
                default:
                    throw HardwareError("未知参数 \(tail[index])；\(usage)")
                }
            }
            _ = durationSpecified

            var response = try await client.request(ServiceRequest(operation: operation, session: session, mode: mode, enhancement: mode == .system ? nil : enhancement))
            print(String(decoding: try encoder.encode(response), as: UTF8.self))
            if command == "commission" {
                for _ in 0..<25 {
                    try await Task.sleep(for: .milliseconds(500))
                    response = try await client.request(ServiceRequest(operation: .status, session: session))
                    if response.status.commissioned || response.status.phase == .fault { break }
                }
                print(String(decoding: try encoder.encode(response), as: UTF8.self))
                guard response.status.commissioned else { throw HardwareError(response.status.message) }
            } else if mode == .cool || mode == .boost {
                signal(SIGINT, SIG_IGN)
                signal(SIGTERM, SIG_IGN)
                final class InterruptFlag: @unchecked Sendable { var triggered = false }
                let interrupted = InterruptFlag()
                let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
                let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                sigint.setEventHandler { interrupted.triggered = true }
                sigterm.setEventHandler { interrupted.triggered = true }
                sigint.resume()
                sigterm.resume()
                defer {
                    sigint.cancel()
                    sigterm.cancel()
                }
                for _ in 0..<duration {
                    if interrupted.triggered { break }
                    for _ in 0..<5 {
                        if interrupted.triggered { break }
                        try await Task.sleep(for: .milliseconds(200))
                    }
                    if interrupted.triggered { break }
                    response = try await client.request(ServiceRequest(operation: .renew, session: session, enhancement: enhancement))
                }
                response = try await client.request(ServiceRequest(operation: .restore, session: session))
                for _ in 0..<10 {
                    if response.status.phase != .restoring,
                       response.status.snapshot?.fans.allSatisfy({ !$0.manual }) == true {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(250))
                    response = try await client.request(ServiceRequest(operation: .status, session: session))
                }
                print(String(decoding: try encoder.encode(response), as: UTF8.self))
            }
        } catch {
            FileHandle.standardError.write(Data(("错误：\(error.localizedDescription)\n").utf8))
            exit(1)
        }
    }
}
