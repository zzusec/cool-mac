import Foundation
import Darwin
import SystemConfiguration
import IOKit.pwr_mgt
import OSLog
import CoolMacCore
import CoolMacHardware
import CIPC
import CSMC

private func handleClientJSON(_ json: UnsafePointer<CChar>?, _ uid: UInt32, _ pid: Int32, _ context: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let json, let context else { return nil }
    let guardian = Unmanaged<Guardian>.fromOpaque(context).takeUnretainedValue()
    return strdup(guardian.handle(String(cString: json), uid: uid, pid: pid))
}

// All mutable state is confined to queue; C callbacks enter through handle().
final class Guardian: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.hx10.coolmac.guardian")
    var signalQueue: DispatchQueue { queue }
    private var status = ServiceStatus(available: true, phase: .monitoring, message: "后台已启动，正在只读自检")
    private var worker: Process?
    private var input: Pipe?
    private var output: Pipe?
    private var lineBuffer = LineBuffer()
    private var timer: DispatchSourceTimer?
    private var lastProgress = AwakeClock.now
    private var lastAppCheck = AwakeClock.now
    private var lastClientActivity = AwakeClock.now
    private var lastWorkerRelaunch = 0.0
    private var cachedConsoleUID: uid_t?
    private var cachedConsoleUIDAt = -10.0
    /// The bundle this daemon serves; deleting it is the uninstall signal.
    static let appBundlePath = "/Applications/\(Product.name).app"
    private var lastRenew = 0.0
    private var leaseUntil = 0.0
    private var ownerSession: String?
    private var ownerPID: Int32?
    private var requestedMode: CoolingMode = .system
    private var requestedEnhancement: Int?
    private var recoveryAttempts = 0
    private var stopping = false
    private var forceRecovery = false
    private var recoveryConfirmed = false
    private var waitingForExit = false
    private var shutdownRequested = false
    private var uninstallProcess: DispatchSourceProcess?
    private var installerProcess: DispatchSourceProcess?
    private var pendingSleepAck: (() -> Void)?
    private var power = PowerObserver()

    func start() throws {
        try verifyInstalledHelper()
        try createStateDirectory()
        status.guardianPID = getpid()
        let result = Product.service.withCString { service in
            Product.manifestPath.withCString { manifest in
                cm_server_start(service, manifest, handleClientJSON, Unmanaged.passUnretained(self).toOpaque())
            }
        }
        guard result == 0 else { throw HardwareError("无法注册可信本地 IPC 服务（\(result)）") }
        try power.start(willSleep: { [weak self] allowSleep in
            guard let self else { allowSleep(); return }
            self.queue.async { [weak self] in
                guard let self else { allowSleep(); return }
                let needsRestore = self.requestedMode != .system || self.ownerSession != nil || hasState("armed")
                self.requestedMode = .system
                self.leaseUntil = 0
                self.ownerSession = nil
                self.ownerPID = nil
                self.lastProgress = AwakeClock.now
                self.status.message = "睡眠前已撤销控制许可并恢复系统自动"
                guard needsRestore, self.worker?.isRunning == true else {
                    allowSleep()
                    return
                }
                self.pendingSleepAck?()
                self.pendingSleepAck = allowSleep
                self.send(WorkerCommand(operation: .restore))
                // Bounded 2.5s safety fallback so system sleep is never blocked indefinitely.
                self.queue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    if let ack = self?.pendingSleepAck {
                        self?.pendingSleepAck = nil
                        ack()
                    }
                }
            }
        }, didWake: { [weak self] in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.requestedMode = .system
                self.leaseUntil = 0
                self.ownerSession = nil
                self.ownerPID = nil
                self.lastProgress = AwakeClock.now
                self.lastClientActivity = AwakeClock.now
                self.send(WorkerCommand(operation: .restore))
                self.status.message = "睡眠/唤醒后已撤销旧控制许可"
            }
        })
        queue.async { self.launchWorker(recovery: false) }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.supervise() }
        timer.resume()
        self.timer = timer
    }

    private func consoleUID() -> uid_t? {
        let now = AwakeClock.now
        if now - cachedConsoleUIDAt < 2.0 {
            return cachedConsoleUID
        }
        var uid: uid_t = 0
        var gid: gid_t = 0
        let resolved: uid_t?
        if let name = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid), name as String != "loginwindow", uid >= 500 {
            resolved = uid
        } else {
            resolved = nil
        }
        cachedConsoleUID = resolved
        cachedConsoleUIDAt = now
        return resolved
    }

    func handle(_ json: String, uid: UInt32, pid: Int32) -> String {
        queue.sync {
            do {
                guard !shutdownRequested else { throw HardwareError("后台正在退出") }
                guard consoleUID() == uid else { throw HardwareError("只允许当前登录桌面的用户控制") }
                lastClientActivity = AwakeClock.now
                let request = try JSONDecoder().decode(ServiceRequest.self, from: Data(json.utf8))
                try ProtocolValidation.validate(request)
                switch request.operation {
                case .status:
                    if let snapshot = status.snapshot {
                        if abs(Date().timeIntervalSince1970 - snapshot.sampledAt) > 1.5 {
                            send(WorkerCommand(operation: .sample))
                        }
                    } else {
                        send(WorkerCommand(operation: .sample))
                    }
                case .restore:
                    requestedMode = .system
                    leaseUntil = 0
                    ownerSession = nil
                    ownerPID = nil
                    send(WorkerCommand(operation: .restore))
                    status.phase = .restoring
                    status.message = "正在交还系统；等待硬件回读确认"
                case .select, .commission:
                    guard !waitingForExit, worker?.isRunning == true else { throw HardwareError("硬件进程未就绪") }
                    let now = ContinuousClock.now
                    if let ownerSession, leaseUntil > now, ownerSession != request.session || ownerPID != pid {
                        throw HardwareError("已有另一个清凉风扇会话控制，请先恢复系统自动")
                    }
                    if request.operation == .select, request.mode != .system {
                        guard status.commissioned, status.phase != .fault else { throw HardwareError("请先完成风扇安全自检") }
                    }
                    ownerSession = request.session
                    ownerPID = pid
                    leaseUntil = now + (request.operation == .commission ? 10 : 5)
                    requestedMode = request.mode ?? .system
                    requestedEnhancement = request.enhancement
                    if request.operation == .commission {
                        status.commissioned = false
                        status.phase = .monitoring
                    }
                    send(WorkerCommand(operation: request.operation == .commission ? .commission : .select, mode: request.mode, enhancement: request.enhancement, deadline: leaseUntil))
                    status.message = request.operation == .commission ? "正在启动短时风扇安全自检" : "模式切换已请求，等待硬件确认"
                case .renew:
                    guard ownerSession == request.session, ownerPID == pid, ContinuousClock.now < leaseUntil else { throw HardwareError("控制会话已过期，请重新选择模式") }
                    leaseUntil = ContinuousClock.now + 5
                    if let enhancement = request.enhancement { requestedEnhancement = enhancement }
                    send(WorkerCommand(operation: .renew, enhancement: request.enhancement, deadline: min(leaseUntil, ContinuousClock.now + 3)))
                case .installUpdate:
                    // The already-privileged daemon applies the update, so the
                    // user is not asked for a password on every release. Nothing
                    // is trusted from the caller: only a canonical UUID crosses
                    // this boundary, and the install tool re-verifies the signed
                    // manifest, the digest and the version before touching /.
                    guard installerProcess == nil else {
                        throw HardwareError("后台正在执行另一项更新安装")
                    }
                    guard let identifier = request.updateID else { throw HardwareError("缺少更新标识") }
                    guard ownerSession == nil, requestedMode == .system, leaseUntil <= ContinuousClock.now, !hasState("armed") else {
                        throw HardwareError("风扇仍在接管中，先交还系统自动再安装更新")
                    }
                    // Allow `.fault` and `.unavailable` when we hold no override so a
                    // broken or latched build can still apply a signed recovery update.
                    guard status.phase == .system || status.phase == .monitoring || status.phase == .fault || status.phase == .unavailable else {
                        throw HardwareError("当前状态不允许安装更新：\(status.phase.rawValue)")
                    }
                    try launchInstaller(identifier: identifier)
                    status.message = "后台已开始安装更新；界面会等待新版本出现"
                }
                return response(ok: true)
            } catch { return response(ok: false, error: error.localizedDescription) }
        }
    }

    private func response(ok: Bool, error: String? = nil) -> String {
        let response = ServiceResponse(ok: ok, error: error, status: status)
        do { return String(decoding: try JSONEncoder().encode(response), as: UTF8.self) }
        catch { return "{\"ok\":false,\"error\":\"后台状态编码失败\"}" }
    }

    private func launchWorker(recovery: Bool) {
        guard worker == nil, !shutdownRequested else { return }
        recoveryConfirmed = false
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: Product.helperPath)
        process.arguments = [recovery ? "--recover-worker" : "--worker"]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/var/root", "LANG": "en_US.UTF-8"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        let buffer = LineBuffer()
        self.lineBuffer = buffer
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                // Prevent 100% CPU EOF busy-spin before terminationHandler fires.
                handle.readabilityHandler = nil
                return
            }
            self?.queue.async { [weak self] in self?.receive(data, processID: process.processIdentifier) }
        }
        process.terminationHandler = { [weak self] process in
            self?.queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.workerExited(processID: process.processIdentifier, code: process.terminationStatus, wasRecovery: recovery) }
        }
        do {
            let descriptor = input.fileHandleForWriting.fileDescriptor
            let flags = fcntl(descriptor, F_GETFL)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { throw HardwareError("无法建立非阻塞监督通道") }
            try process.run()
            worker = process
            self.input = input
            self.output = output
            status.workerPID = process.processIdentifier
            lastProgress = AwakeClock.now
            waitingForExit = false
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            status.phase = .fault
            status.message = "无法启动硬件进程：\(error.localizedDescription)"
            status.commissioned = false
        }
    }

    private func receive(_ data: Data, processID: Int32) {
        guard worker?.processIdentifier == processID, !data.isEmpty else { return }
        do {
            for line in try lineBuffer.append(data) {
                let event = try JSONDecoder().decode(WorkerEvent.self, from: line)
                guard event.progress.isFinite, event.progress <= AwakeClock.now + 1 else { throw HardwareError("硬件进度时间无效") }
                lastProgress = event.progress
                if event.restored {
                    recoveryConfirmed = true
                    if let ack = pendingSleepAck {
                        pendingSleepAck = nil
                        ack()
                    }
                }
                let guardianPID = status.guardianPID
                let previousError = forceRecovery ? status.message : nil
                status = event.status
                status.guardianPID = guardianPID
                status.workerPID = processID
                if let previousError {
                    status.phase = .fault
                    status.message = event.restored ? "已恢复系统自动；\(previousError)" : "\(previousError)；恢复未确认"
                    status.commissioned = false
                }
                (requestedMode, leaseUntil, ownerSession) = LeaseHandoff.receive(
                    phase: status.phase, commissioningCompleted: event.commissioningCompleted,
                    current: (requestedMode, leaseUntil, ownerSession))
            }
        } catch { interruptWorker("硬件进程响应无效：\(error.localizedDescription)") }
    }

    private func send(_ command: WorkerCommand) {
        guard let input, worker?.isRunning == true, !waitingForExit else { return }
        do {
            let data = try encodeLine(command)
            guard data.count <= 512 else { throw HardwareError("监督消息超过原子写入上限") }
            let count = data.withUnsafeBytes { bytes in
                write(input.fileHandleForWriting.fileDescriptor, bytes.baseAddress, bytes.count)
            }
            guard count == data.count else { throw HardwareError("非阻塞监督通道已满或断开（errno \(errno)）") }
        } catch { interruptWorker("监督通道写入失败：\(error.localizedDescription)") }
    }

    private func interruptWorker(_ reason: String) {
        guard !waitingForExit else { return }
        forceRecovery = true
        requestedMode = .system
        leaseUntil = 0
        ownerSession = nil
        status.phase = .fault
        status.commissioned = false
        status.message = reason
        do { try putState("fault", text: reason) }
        catch { status.message += "；故障状态保存失败：\(error.localizedDescription)" }
        if let process = worker, process.isRunning {
            waitingForExit = true
            kill(process.processIdentifier, SIGKILL)
        }
    }

    private func workerExited(processID: Int32, code: Int32, wasRecovery: Bool) {
        guard worker?.processIdentifier == processID else { return }
        output?.fileHandleForReading.readabilityHandler = nil
        try? input?.fileHandleForWriting.close()
        input = nil
        output = nil
        worker = nil
        status.workerPID = nil
        waitingForExit = false
        if shutdownRequested { exit(hasState("armed") ? 1 : 0) }
        if wasRecovery {
            if code != 0 || !recoveryConfirmed || hasState("armed") {
                status.phase = .fault
                status.message += "；自动恢复未确认（退出码 \(code)）"
                if recoveryAttempts < 2 {
                    recoveryAttempts += 1
                    queue.asyncAfter(deadline: .now() + 1) { self.launchWorker(recovery: true) }
                }
            } else {
                forceRecovery = false
                status.phase = .fault
                status.message = "系统自动已恢复；为安全起见暂停接管，请重新安全自检"
                launchWorker(recovery: false)
            }
        } else {
            forceRecovery = true
            status.phase = .fault
            status.commissioned = false
            status.message = "硬件进程意外退出（\(code)），正在恢复系统自动"
            requestedMode = .system
            leaseUntil = 0
            ownerSession = nil
            recoveryAttempts = 1
            do { try putState("fault", text: status.message) }
            catch { status.message += "；状态保存失败：\(error.localizedDescription)" }
            queue.asyncAfter(deadline: .now() + 0.5) { self.launchWorker(recovery: true) }
        }
    }

    private func supervise() {
        // Shutdown only waits for the worker's own release handshake, which
        // shutdown() already drives. The liveness watchdog must stay out of the
        // way here: a worker that is slow to exit would be killed mid-release
        // and would persist a fault claiming the hardware stalled.
        guard !shutdownRequested else { return }
        // Two clocks on purpose: liveness must ignore sleep (a sleeping Mac is
        // not a stalled worker), while a control lease must expire across sleep
        // so no takeover silently resumes after wake.
        let awake = AwakeClock.now
        // Removing the app is how this software is uninstalled. A root daemon
        // with KeepAlive would otherwise outlive it and start at every boot, so
        // it removes itself once the app it belongs to is gone.
        if awake - lastAppCheck >= 30 {
            lastAppCheck = awake
            if !FileManager.default.fileExists(atPath: Self.appBundlePath) {
                removeSelfOnAppRemoval()
                return
            }
        }
        guard worker != nil else {
            if !waitingForExit, !forceRecovery, awake - lastWorkerRelaunch >= 5.0 {
                lastWorkerRelaunch = awake
                launchWorker(recovery: hasState("armed"))
            }
            return
        }
        let idleWithoutClients = leaseUntil <= ContinuousClock.now &&
            requestedMode == .system && ownerSession == nil &&
            status.phase != .cooling && status.phase != .boosting &&
            status.phase != .restoring &&
            awake - lastClientActivity > 5.0
        if idleWithoutClients {
            // Do not poll AppleSMC every second when no UI/CLI client is active
            // and no fan override is held; keep liveness anchored for when a client returns.
            lastProgress = awake
            return
        }
        if !waitingForExit, awake - lastProgress > 4 {
            interruptWorker("硬件采样卡住或数据过期，已撤销控制许可")
            return
        }
        if awake - lastRenew >= 1, !waitingForExit {
            lastRenew = awake
            let now = ContinuousClock.now
            if leaseUntil > now {
                send(WorkerCommand(operation: .renew, enhancement: requestedEnhancement, deadline: min(leaseUntil, now + 3)))
            } else if requestedMode != .system || ownerSession != nil {
                requestedMode = .system
                ownerSession = nil
                ownerPID = nil
                send(WorkerCommand(operation: .restore))
                status.phase = .restoring
                status.message = "界面失联或许可过期，正在恢复系统自动"
            } else {
                send(WorkerCommand(operation: .sample))
            }
        }
    }

    /// A separate session can boot out this daemon and wait for its worker to
    /// exit before recovery and cleanup. Never delete an active ownership journal.
    private func removeSelfOnAppRemoval() {
        guard uninstallProcess == nil else { return }
        requestedMode = .system
        leaseUntil = 0
        ownerSession = nil
        send(WorkerCommand(operation: .restore))
        do {
            try assertRootPath(Product.helperPath, executable: true)
            var attributes: posix_spawnattr_t?
            let initialized = posix_spawnattr_init(&attributes)
            guard initialized == 0 else { throw HardwareError("无法初始化卸载进程（errno \(initialized)）") }
            defer { posix_spawnattr_destroy(&attributes) }
            let flags = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
            guard flags == 0 else { throw HardwareError("无法隔离卸载进程（errno \(flags)）") }
            var pid: pid_t = 0
            let result = Product.helperPath.withCString { path in
                "--uninstall-after-app-removal".withCString { option in
                    var argv: [UnsafeMutablePointer<CChar>?] = [
                        UnsafeMutablePointer(mutating: path),
                        UnsafeMutablePointer(mutating: option),
                        nil,
                    ]
                    return posix_spawn(&pid, path, nil, &attributes, &argv, environ)
                }
            }
            guard result == 0 else { throw HardwareError("无法启动独立卸载进程（errno \(result)）") }
            let uninstallPID = pid
            let source = DispatchSource.makeProcessSource(identifier: uninstallPID, eventMask: .exit, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                var code: Int32 = 0
                let reaped = waitpid(uninstallPID, &code, 0)
                self.uninstallProcess?.cancel()
                self.uninstallProcess = nil
                if reaped != uninstallPID || code != 0 {
                    self.status.phase = .fault
                    self.status.commissioned = false
                    self.status.message = "独立卸载未完成；请查看系统日志 CoolMac lifecycle（状态 \(code)）"
                    Logger(subsystem: Product.bundleID, category: "lifecycle").error("\(self.status.message, privacy: .public)")
                }
            }
            uninstallProcess = source
            source.resume()
            status.message = "应用已移除，正在安全恢复并卸载后台"
        } catch {
            status.phase = .fault
            status.commissioned = false
            status.message = "后台自动卸载未启动：\(error.localizedDescription)"
            Logger(subsystem: Product.bundleID, category: "lifecycle").error("\(self.status.message, privacy: .public)")
            do { try putState("fault", text: status.message) }
            catch { Logger(subsystem: Product.bundleID, category: "lifecycle").error("卸载错误日志保存失败：\(error.localizedDescription, privacy: .public)") }
        }
    }

    /// Runs the fixed, root-owned install tool in its own session so it survives
    /// this daemon being booted out by the package's own preinstall step.
    private func launchInstaller(identifier: String) throws {
        let tool = Product.installToolPath
        try assertRootPath(tool, executable: true)
        let logFD = try openSafeInstallLog(identifier: identifier)
        defer { close(logFD) }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw HardwareError("无法初始化安装文件动作")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, logFD, 1) == 0,
              posix_spawn_file_actions_adddup2(&actions, logFD, 2) == 0 else {
            throw HardwareError("无法绑定更新安装日志描述符")
        }

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw HardwareError("无法初始化安装进程属性")
        }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID)) == 0 else {
            throw HardwareError("无法设置安装会话隔离属性")
        }

        // Every argument must come from withCString: a pointer obtained by
        // implicitly bridging a Swift String is only valid for that one call and
        // would reach posix_spawn dangling.
        var pid: pid_t = 0
        let spawnStatus = identifier.withCString { argument in
            tool.withCString { path in
                "CoolMacInstallTool".withCString { name in
                    "--install".withCString { option in
                        var argv: [UnsafeMutablePointer<CChar>?] = [
                            UnsafeMutablePointer(mutating: name),
                            UnsafeMutablePointer(mutating: option),
                            UnsafeMutablePointer(mutating: argument),
                            nil,
                        ]
                        return posix_spawn(&pid, path, &actions, &attributes, &argv, environ)
                    }
                }
            }
        }
        guard spawnStatus == 0 else {
            let note = Data("后台无法启动更新安装工具：posix_spawn errno \(spawnStatus)\n".utf8)
            _ = note.withUnsafeBytes { write(logFD, $0.baseAddress, $0.count) }
            throw HardwareError("无法启动更新安装工具（errno \(spawnStatus)）")
        }
        let childPID = pid
        let source = DispatchSource.makeProcessSource(identifier: childPID, eventMask: .exit, queue: queue)
        source.setEventHandler { [weak self] in
            var code: Int32 = 0
            _ = waitpid(childPID, &code, 0)
            self?.installerProcess?.cancel()
            self?.installerProcess = nil
        }
        installerProcess = source
        source.resume()
    }

    func shutdownFromSignalQueue() {
        guard !shutdownRequested else { return }
        shutdownRequested = true
        requestedMode = .system
        leaseUntil = 0
        if let ack = pendingSleepAck {
            pendingSleepAck = nil
            ack()
        }
        if worker == nil {
            if hasState("armed") {
                try? Worker(recoveryOnly: true).run()
            }
            exit(hasState("armed") ? 1 : 0)
        }
        send(WorkerCommand(operation: .shutdown))
        queue.asyncAfter(deadline: .now() + 4) {
            if let worker = self.worker, worker.isRunning { kill(worker.processIdentifier, SIGKILL) }
            exit(hasState("armed") ? 1 : 0)
        }
    }

    func shutdown() {
        queue.async { self.shutdownFromSignalQueue() }
    }
}

// Power notifications are handled on the daemon run loop, never by SMC I/O.
final class PowerObserver: @unchecked Sendable {
    private var connection: io_connect_t = 0
    private var notifier: io_object_t = 0
    private var port: IONotificationPortRef?
    private var willSleepHandler: (@Sendable (@escaping @Sendable () -> Void) -> Void)?
    private var didWakeHandler: (@Sendable () -> Void)?

    func start(
        willSleep: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void,
        didWake: @escaping @Sendable () -> Void
    ) throws {
        self.willSleepHandler = willSleep
        self.didWakeHandler = didWake
        connection = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(), &port, { context, _, message, argument in
            guard let context else { return }
            let observer = Unmanaged<PowerObserver>.fromOpaque(context).takeUnretainedValue()
            let conn = observer.connection
            let notificationID = Int(bitPattern: argument)
            if message == cm_power_will_sleep() {
                if let handler = observer.willSleepHandler {
                    handler { IOAllowPowerChange(conn, notificationID) }
                } else {
                    IOAllowPowerChange(conn, notificationID)
                }
            } else if message == cm_power_did_wake() {
                observer.didWakeHandler?()
            } else if message == cm_power_can_sleep() {
                IOAllowPowerChange(conn, notificationID)
            }
        }, &notifier)
        guard connection != 0, let port, let source = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() else { throw HardwareError("无法注册睡眠/唤醒安全通知") }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    deinit {
        if notifier != 0 { IODeregisterForSystemPower(&notifier) }
        if connection != 0 { IOServiceClose(connection) }
        if let port { IONotificationPortDestroy(port) }
    }
}
