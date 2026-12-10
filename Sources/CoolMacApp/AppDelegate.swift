import AppKit
import ServiceManagement
import CoolMacCore
import CoolMacHardware
import CoolMacClient
import CoolMacUpdates
import CIPC

private actor ControllerMonitor {
    func conflict() throws -> String? { try FanHardware.conflictingController() }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let client = ServiceClient()
    private let monitor = ControllerMonitor()
    private let session = UUID().uuidString
    private var selectionID = UUID()
    private var status = ServiceStatus()
    private var timer: Timer?
    private var pollingInterval: TimeInterval = 0
    private var polling = false
    private var controlling = false
    private var selecting = false
    private var sleeping = false
    private var commissioning = false
    private var commissioningMode: CoolingMode = .cool
    private var expectedMode: CoolingMode = .cool
    private var controlStartup = ControlStartup()
    private var sessionGate = ControlSessionGate()
    private var leaseRequested = false
    private var activeConflict: String?
    private var pausedReason: String?
    private var quitting = false
    private var uiError: String?
    private var controlError: String?
    private var enhancement = 0
    private let enhancementPanel = EnhancementPanelController()
    private let updateCoordinator = UpdateCoordinator()
    private let updateWindow = UpdateWindowController()
    private var updating = false
    private var runningCDHash = ""
    private var modeItems: [CoolingMode: NSMenuItem] = [:]
    private let summaryView = CompactSummaryView()
    private let noticeItem = NSMenuItem()
    private let commissionItem = NSMenuItem()
    private let loginItem = NSMenuItem()
    private let updateItem = NSMenuItem()
    private let automaticUpdateItem = NSMenuItem()

    static func configureStatusItemVisibility(
        _ item: NSStatusItem,
        autosaveName: String = "CoolMacStatusItem",
        defaults: UserDefaults = .standard
    ) {
        // Assign autosaveName BEFORE forcing isVisible = true. AppKit restores
        // any persisted `NSStatusItem VisibleCC <name> = 0` when autosaveName
        // is set, which would otherwise silently hide the menu bar icon.
        item.autosaveName = autosaveName
        defaults.removeObject(forKey: "NSStatusItem VisibleCC Item-0")
        defaults.set(true, forKey: "NSStatusItem VisibleCC \(autosaveName)")
        item.isVisible = true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Capture before Installer can replace the bundle on disk.
        runningCDHash = bundleCDHash
        if !UserDefaults.standard.bool(forKey: "loginItemInitialized") {
            UserDefaults.standard.set(true, forKey: "loginItemInitialized")
            if SMAppService.mainApp.status == .notRegistered {
                try? SMAppService.mainApp.register()
            }
        }
        enhancement = UserDefaults.standard.object(forKey: "enhancement") as? Int ?? 0
        expectedMode = preferredMode
        if !Enhancement.isValid(enhancement) { enhancement = 0 }
        enhancementPanel.onChange = { [weak self] step in
            Task { @MainActor in await self?.applyEnhancement(step) }
        }
        updateCoordinator.onChange = { [weak self] state in
            guard let self else { return }
            // A background check only updates the menu notice; the window opens
            // only when the user asked for it.
            if self.updateCoordinator.presentsWindow {
                self.updateWindow.render(state: state, automatic: self.updateCoordinator.automaticEnabled)
            }
            self.refresh()
        }
        updateWindow.onCheck = { [weak self] in self?.updateCoordinator.check(autoInstall: true) }
        updateWindow.onToggleAutomatic = { [weak self] enabled in
            self?.updateCoordinator.automaticEnabled = enabled
            self?.refresh()
        }
        updateWindow.onClose = { [weak self] in self?.updateCoordinator.presentsWindow = false }
        updateWindow.onInstall = { [weak self] manifest in self?.installUpdate(manifest) }
        updateCoordinator.onVerifiedUpdate = { [weak self] manifest, automatic in self?.installUpdate(manifest, automatic: automatic) }
        Self.configureStatusItemVisibility(item)
        item.button?.image = NSImage(systemSymbolName: "fanblades", accessibilityDescription: "清凉风扇")
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        item.menu = menu
        menu.delegate = self
        buildMenu()
        refresh()
        if CommandLine.arguments.contains("--check-menu-layout") {
            checkMenuLayout()
            return
        }
        startPolling(interval: 0.25)
        Task { await poll() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        if CommandLine.arguments.contains("--show-menu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.item.button?.performClick(nil) }
        }
    }

    private func startPolling(interval: TimeInterval = 1.0) {
        guard timer == nil || pollingInterval != interval else { return }
        timer?.invalidate()
        pollingInterval = interval
        timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.poll() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    private func adjustPollingRate() {
        guard !quitting else { return }
        let fast = commissioning || selecting || (!sessionGate.hasStarted && !sessionGate.isStopped)
        startPolling(interval: fast ? 0.25 : 1.0)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !item.isVisible { item.isVisible = true }
        item.button?.performClick(nil)
        return true
    }

    private func add(_ title: String, action: Selector? = nil, key: String = "", to destination: NSMenu? = nil) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
        entry.target = self
        (destination ?? menu).addItem(entry)
        return entry
    }

    private func buildMenu() {
        menu.autoenablesItems = false
        menu.minimumWidth = CompactSummaryView.width
        let summary = NSMenuItem()
        summary.view = summaryView
        menu.addItem(summary)
        noticeItem.action = #selector(noticeClicked)
        noticeItem.target = self
        noticeItem.isHidden = true
        menu.addItem(noticeItem)
        menu.addItem(.separator())
        let titles: [CoolingMode: String] = [.system: "系统自动", .cool: "凉爽自动", .boost: "强力散热（2 分钟）"]
        for (index, mode) in CoolingMode.allCases.enumerated() {
            let entry = add(titles[mode]!, action: #selector(selectMode(_:)), key: String(index))
            entry.representedObject = mode.rawValue
            modeItems[mode] = entry
        }
        menu.addItem(.separator())
        let settings = NSMenu(title: "设置")
        settings.autoenablesItems = false
        settings.minimumWidth = CompactSummaryView.width
        let settingsItem = add("设置")
        settingsItem.submenu = settings
        let enhancementItem = add("增强转速…", action: #selector(showEnhancement), to: settings)
        enhancementItem.toolTip = "在系统当前转速上增加"
        loginItem.title = "登录时启动"
        loginItem.action = #selector(toggleLogin)
        loginItem.target = self
        settings.addItem(loginItem)
        commissionItem.title = "安全自检…"
        commissionItem.action = #selector(commission)
        commissionItem.target = self
        settings.addItem(commissionItem)
        settings.addItem(.separator())
        let versionItem = add("版本 \(Product.version)", to: settings)
        versionItem.isEnabled = false
        versionItem.toolTip = "构建 \(Product.build)"
        automaticUpdateItem.title = "自动更新"
        automaticUpdateItem.action = #selector(toggleAutomaticUpdates)
        automaticUpdateItem.target = self
        automaticUpdateItem.toolTip = "启动后及每 6 小时检查，验证后自动安装并重启"
        settings.addItem(automaticUpdateItem)
        updateItem.title = "检查更新…"
        updateItem.action = #selector(showUpdate)
        updateItem.target = self
        settings.addItem(updateItem)
        settings.addItem(.separator())
        _ = add("退出", action: #selector(quit), key: "q")
    }

    private func refresh() {
        if !quitting && !item.isVisible { item.isVisible = true }
        let snapshot = status.snapshot
        let fresh = snapshot.map { abs(Date().timeIntervalSince1970 - $0.sampledAt) <= 5 } ?? false
        let hottest = fresh ? snapshot?.hottest : nil
        item.button?.title = hottest.map { String(format: " %.0f°", $0) } ?? " —"
        item.button?.setAccessibilityLabel(hottest.map { String(format: "清凉风扇，芯片最高温度 %.0f 摄氏度", $0) } ?? "清凉风扇，温度暂无有效读数")
        let fanRPM = fresh ? snapshot?.fans.map(\.actualRPM).max() : nil
        summaryView.update(temperature: hottest, rpm: fanRPM, enhancement: enhancement)
        let ceiling = snapshot?.fans.map { $0.maximumRPM * Enhancement.maximumManualFraction }.max()
        let blockedByConflict = activeConflict != nil
        let paused = sessionGate.isStopped || pausedReason != nil
        enhancementPanel.refresh(baseline: status.baselineRPM, commanded: status.commandedRPM, ceiling: ceiling, blocked: status.phase == .fault || blockedByConflict || paused)
        if status.enhancement != enhancement {
            enhancement = status.enhancement
            UserDefaults.standard.set(enhancement, forKey: "enhancement")
        }
        let needsAttention = blockedByConflict || paused || uiError != nil || status.phase == .fault || status.phase == .unavailable || (status.available && !status.commissioned)
        let hasUpdate = updateCoordinator.needsAttention
        noticeItem.isHidden = !needsAttention && !hasUpdate && !commissioning && status.phase != .restoring
        if blockedByConflict {
            noticeItem.title = "控制权冲突…"
        } else {
            switch status.phase {
            case .fault: noticeItem.title = "需要处理…"
            case .unavailable: noticeItem.title = status.available ? "控制权冲突…" : "控制已停止…"
            case .restoring: noticeItem.title = "正在恢复…"
            default:
                if hasUpdate {
                    if case .failed = updateCoordinator.state { noticeItem.title = "更新未完成…" }
                    else { noticeItem.title = "有可用更新…" }
                }
                else if commissioning { noticeItem.title = "正在自检…" }
                else if paused || uiError != nil { noticeItem.title = "需要处理…" }
                else if snapshot?.supported == false { noticeItem.title = "当前硬件不支持控制…" }
                else { noticeItem.title = controlStartup.attempted ? "控制尚未就绪…" : "正在准备风扇控制…" }
            }
        }
        for (mode, entry) in modeItems {
            entry.state = (!blockedByConflict && status.selectedMode == mode) ? .on : .off
            entry.isEnabled = !updating && status.available && !commissioning && !blockedByConflict &&
                (mode == .system || (!paused && status.commissioned && status.phase != .fault && fresh))
        }
        commissionItem.isEnabled = !updating && status.available && fresh && snapshot?.supported == true && !commissioning && !controlling && !blockedByConflict
        commissionItem.title = commissioning ? "正在自检…" : "安全自检…"
        automaticUpdateItem.state = updateCoordinator.automaticEnabled ? .on : .off
        automaticUpdateItem.isEnabled = !updating
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        item.button?.toolTip = status.selectedMode.title
    }

    private func checkMenuLayout() {
        let phases: [ControlPhase] = [.monitoring, .system, .cooling, .boosting, .restoring, .fault, .unavailable]
        let notices = ["", "需要处理…", "控制权冲突…", "控制已停止…", "正在恢复…", "正在自检…", "正在准备风扇控制…", "控制尚未就绪…", "当前硬件不支持控制…", "有可用更新…", "更新未完成…"]
        var widths: [String: CGFloat] = [:]
        for phase in phases {
            for step in Enhancement.steps {
                enhancement = step
                status = ServiceStatus(
                    available: phase != .unavailable,
                    commissioned: true,
                    selectedMode: phase == .boosting ? .boost : .cool,
                    phase: phase,
                    message: String(repeating: "这是一段不应该撑宽菜单的底层状态与错误说明", count: 100),
                    snapshot: HardwareSnapshot(
                        sampledAt: Date().timeIntervalSince1970,
                        model: "Mac14,7",
                        temperatures: [TemperatureReading(key: "test", name: "布局测试值", celsius: 99, group: "cpu")],
                        fans: [FanReading(id: 0, actualRPM: 7199, minimumRPM: 1199, maximumRPM: 7199, targetRPM: 7199, manual: false)],
                        thermalPressure: 0,
                        supported: true,
                        issues: []
                    ),
                    enhancement: step,
                    baselineRPM: 7199,
                    commandedRPM: 7199
                )
                uiError = phase == .fault ? status.message : nil
                commissioning = phase == .monitoring
                refresh()
                menu.update()
                widths["\(phase.rawValue)-\(step)"] = menu.size.width
                widths["\(phase.rawValue)-\(step)-settings"] = menu.items.first(where: { $0.submenu != nil })!.submenu!.size.width
                // Every notice wording must fit the same fixed width too.
                for notice in notices {
                    noticeItem.isHidden = notice.isEmpty
                    noticeItem.title = notice
                    menu.update()
                    widths["\(phase.rawValue)-\(step)-notice-\(notice)"] = menu.size.width
                }
                noticeItem.isHidden = false
            }
        }
        let measured = Array(widths.values)
        guard let first = measured.first, first <= CompactSummaryView.width + 24,
              measured.allSatisfy({ $0 == first }) else {
            FileHandle.standardError.write(Data("菜单宽度回归失败：\(widths)\n".utf8))
            exit(1)
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(widths))
            FileHandle.standardOutput.write(Data("\n菜单宽度回归通过；未连接后台、未访问硬件。\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("布局结果编码失败：\(error)\n".utf8))
            exit(1)
        }
        NSApp.terminate(nil)
    }

    private func poll() async {
        guard !polling, !quitting, !sleeping else { return }
        polling = true
        defer {
            polling = false
            adjustPollingRate()
            refresh()
        }
        do {
            // Check before every control request, including a saved system mode.
            // The worker repeats the check at the privileged write boundary.
            let conflict = try await monitor.conflict()
            guard !quitting, !sleeping else { return }
            activeConflict = conflict
            if let reason = sessionGate.checkConflict(conflict) {
                await pauseForControlIssue(reason)
                return
            }
            let response = try await client.request(ServiceRequest(operation: .status, session: session))
            guard !quitting, !sleeping else { return }
            guard response.ok else { throw HardwareError(response.error ?? response.status.message) }
            status = response.status
            guard !updating else { return }
            // Resume automatically once a prior conflict or transient disconnect clears
            // and the fan is back in healthy automatic control without a latched fault.
            if sessionGate.isStopped, conflict == nil, status.available,
               status.phase == .system, status.snapshot?.supported == true,
               status.snapshot?.fans.allSatisfy({ !$0.manual }) == true {
                pausedReason = nil
                uiError = nil
                controlError = nil
                expectedMode = preferredMode
                sessionGate.recoverAfterPause()
                controlStartup.didWake()
            }
            // Silently re-verify once at startup when a previous session left a fault
            // marker behind while the hardware is already back in automatic mode —
            // never interrupt boot/login with a modal prompt.
            if !sessionGate.hasStarted, !commissioning,
               controlStartup.shouldRecoverFaultAtStartup(status: status) {
                pausedReason = nil
                uiError = nil
                controlError = nil
                sessionGate.recoverAfterPause()
                sessionGate.allowSafetyCheck()
                await beginCommissioning(mode: preferredMode)
                return
            }
            if case .stop(let reason) = sessionGate.evaluate(
                status: status, conflict: nil, controlling: controlling,
                commissioning: commissioning, preferredMode: expectedMode,
                transitioning: true, failure: controlError) {
                await pauseForControlIssue(reason)
                return
            }
            if commissioning && status.commissioned {
                commissioning = false
                controlling = false
                controlStartup.didCompleteCommissioning()
                await choose(commissioningMode)
            } else if status.phase == .fault {
                commissioning = false
                controlling = false
            } else if controlling && status.selectedMode == .system && status.phase != .restoring {
                controlling = false
                // Boost has deliberately ended. Revoke its remaining guardian
                // lease instead of waiting for another timed restore later.
                if expectedMode == .boost { await choose(.system, persist: false) }
            }
            if !commissioning && !controlling && uiError == nil && controlStartup.shouldStart(status: status) {
                await beginCommissioning(mode: preferredMode)
            }
            if controlling || commissioning {
                let renew = try await client.request(ServiceRequest(operation: .renew, session: session, enhancement: enhancement))
                if !renew.ok {
                    controlling = false
                    commissioning = false
                    uiError = renew.error
                    controlError = renew.error
                }
            } else {
                if let mode = controlStartup.modeToApply(status: status, preferredMode: preferredMode) { await choose(mode) }
            }
            guard !quitting, !sleeping else { return }
            switch sessionGate.evaluate(status: status, conflict: nil, controlling: controlling,
                                        commissioning: commissioning, preferredMode: expectedMode,
                                        transitioning: selecting, failure: controlError) {
            case .running:
                pausedReason = nil
                updateCoordinator.checkIfDue()
            case .preparing: break
            case .stop(let reason): await pauseForControlIssue(reason)
            }
        } catch {
            // The installer replaces this bundle underneath a running copy. The
            // new manifest only authorizes the new build, so this process stays
            // refused forever; relaunching is the only way back. Only a real
            // replacement counts — a daemon restart must not restart the app.
            if !updating && !updateCoordinator.requiresInstallConfirmation && replacedOnDisk { relaunch() ; return }
            guard !updating, !quitting, !sleeping else { return }
            let message = error.localizedDescription
            status.available = false
            status.phase = .unavailable
            status.message = "后台未连接：\(message)"
            // During early login/wake, launchd may still be starting the daemon.
            // Keep retrying silently within the gate window unless unauthorized or uninstalled.
            let missingInstall = AppInstallation.shouldOfferInstaller(backgroundAvailable: false)
            if !sessionGate.hasStarted, !sessionGate.isStopped, !missingInstall, !message.hasPrefix("unauthorized:") {
                if case .stop(let reason) = sessionGate.evaluate(
                    status: status, conflict: nil, controlling: false,
                    commissioning: false, preferredMode: expectedMode,
                    transitioning: true, failure: nil) {
                    if !status.available {
                        // Ignore immediate !status.available stop until the startup window expires;
                        // check deadline via a synthetic available placeholder.
                        var probe = status
                        probe.available = true
                        probe.phase = .monitoring
                        if case .stop = sessionGate.evaluate(
                            status: probe, conflict: nil, controlling: false,
                            commissioning: false, preferredMode: expectedMode,
                            transitioning: true, failure: nil) {
                            await pauseForControlIssue(reason)
                        } else {
                            // Clear the latched stop from the unavailable check so the next tick retries.
                            sessionGate.recoverAfterPause()
                        }
                    }
                }
                return
            }
            _ = sessionGate.evaluate(
                status: status, conflict: nil, controlling: false,
                commissioning: false, preferredMode: expectedMode,
                transitioning: false, failure: message)
            await pauseForControlIssue(message)
        }
    }

    private var preferredMode: CoolingMode {
        UserDefaults.standard.string(forKey: "preferredMode") == CoolingMode.system.rawValue ? .system : .cool
    }

    /// Releases any active fan ownership immediately and surfaces the issue in
    /// the menu bar without popping an intrusive modal dialog or force-quitting.
    private func pauseForControlIssue(_ reason: String) async {
        guard !quitting else { return }
        if pausedReason == reason && !controlling && !commissioning && !leaseRequested { return }
        selectionID = UUID()
        selecting = false
        controlling = false
        commissioning = false
        enhancementPanel.close()
        pausedReason = reason
        uiError = reason
        if leaseRequested {
            leaseRequested = false
            _ = try? await client.request(ServiceRequest(operation: .restore, session: session))
        }
    }

    /// True when the bundle on disk is no longer the build this process runs.
    /// Authorization is by cdhash, so a reinstall makes the running copy a
    /// stranger to the daemon: every request is refused until it restarts.
    private var replacedOnDisk: Bool {
        if AppInstallation.wasReplaced(at: Bundle.main.bundleURL) { return true }
        let path = Bundle.main.bundleURL.path
        guard !runningCDHash.isEmpty else { return false }
        var buffer = [CChar](repeating: 0, count: Int(CM_CODE_HASH_CAPACITY))
        guard cm_code_hash(path, &buffer, buffer.count) == 0 else { return false }
        let onDisk = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return !onDisk.isEmpty && onDisk != runningCDHash
    }

    private var bundleCDHash: String {
        var buffer = [CChar](repeating: 0, count: Int(CM_CODE_HASH_CAPACITY))
        guard let path = Bundle.main.executableURL?.path,
              cm_code_hash(path, &buffer, buffer.count) == 0 else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Replaces this process with the build now on disk, keeping the fan handed
    /// back first so a restart never leaves the previous build controlling it.
    ///
    /// The relaunch must happen *after* this process is gone. `open -a` while
    /// this copy is still running is a no-op ("already running"), and the exit
    /// that follows then leaves no instance at all. A detached helper waits for
    /// our PID to disappear and only then launches the new build.
    private func relaunch() {
        guard !quitting else { return }
        quitting = true
        timer?.invalidate()
        Task {
            _ = try? await client.request(ServiceRequest(operation: .restore, session: session))
            let path = Bundle.main.bundleURL.path
            let pid = ProcessInfo.processInfo.processIdentifier
            let script = "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \(shellQuoted(path))"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            // Detach so the waiting shell outlives this process.
            try? process.run()
            NSApp.terminate(nil)
        }
    }

    private func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func choose(_ mode: CoolingMode, persist: Bool = true) async {
        guard !updating, !quitting else { return }
        if mode == .system { controlStartup.cancel() }
        let selection = UUID()
        selectionID = selection
        selecting = true
        defer { if selectionID == selection { selecting = false } }
        var accepted = false
        do {
            let requestedAt = Date().timeIntervalSince1970
            let request = mode == .system
                ? ServiceRequest(operation: .restore, session: session)
                : ServiceRequest(operation: .select, session: session, mode: mode, enhancement: enhancement)
            let response = try await client.request(request)
            guard !updating, !quitting, selectionID == selection else { return }
            guard response.ok else { throw HardwareError(response.error ?? response.status.message) }
            accepted = true
            if mode != .system { leaseRequested = true }
            let confirmed = try await ModeSelection.confirm(mode, initial: response.status, sampledAfter: requestedAt, sample: {
                guard !self.updating, !self.quitting, self.selectionID == selection else { throw CancellationError() }
                return try await self.client.request(ServiceRequest(operation: .status, session: self.session)).status
            })
            guard !updating, !quitting, selectionID == selection else { return }
            status = confirmed
            controlling = mode != .system
            expectedMode = mode
            if mode == .system { leaseRequested = false }
            uiError = nil
            controlError = nil
            if persist && mode != .boost { UserDefaults.standard.set(mode.rawValue, forKey: "preferredMode") }
        } catch {
            guard !updating, !quitting, selectionID == selection else { return }
            let reason = error.localizedDescription
            controlling = false
            uiError = reason
            if accepted && mode != .system {
                do {
                    let restored = try await client.request(ServiceRequest(operation: .restore, session: session))
                    guard !updating, !quitting, selectionID == selection else { return }
                    status = restored.status
                } catch {
                    guard !updating, !quitting, selectionID == selection else { return }
                    uiError = "\(reason)；恢复请求未确认：\(error.localizedDescription)"
                }
            }
            controlError = uiError
        }
        refresh()
    }

    private func applyEnhancement(_ step: Int) async {
        guard !updating else { return }
        guard Enhancement.isValid(step) else { uiError = "增强档位无效"; refresh(); return }
        enhancement = step
        UserDefaults.standard.set(step, forKey: "enhancement")
        guard status.available else { refresh(); return }
        // A latched fault blocks every takeover; the safety check must pass again
        // first. Keep the chosen step for when it does.
        guard status.phase != .fault else {
            uiError = "风扇处于故障锁定，请先完成「安全自检…」"
            refresh()
            return
        }
        // Enhancement only takes effect while this app controls the fan, so a
        // non-zero step moves a purely automatic selection to 凉爽自动.
        let mode: CoolingMode = step > 0 ? (status.selectedMode == .system ? .cool : status.selectedMode) : status.selectedMode
        guard mode != .system else { refresh(); return }
        await choose(mode)
    }

    @objc private func noticeClicked() {
        if !status.available && AppInstallation.shouldOfferInstaller(backgroundAvailable: false) {
            presentInstaller()
        } else if activeConflict != nil {
            showHelp()
        } else if status.phase == .fault {
            // A fault latches until the fan is verified again; offer that check
            // when the user explicitly clicks the menu notice.
            commission()
        } else if status.available, !status.commissioned, uiError == nil {
            commission()
        } else if updateCoordinator.needsAttention, uiError == nil {
            showUpdate()
        } else {
            showHelp()
        }
    }

    @objc private func showUpdate() {
        updateCoordinator.presentsWindow = true
        updateWindow.present(state: updateCoordinator.state, automatic: updateCoordinator.automaticEnabled, relativeTo: item.button)
        if case .idle = updateCoordinator.state { updateCoordinator.check(autoInstall: true) }
    }

    /// Hold the control lock across restore, staging, installation and confirmation.
    private func installUpdate(_ manifest: UpdateManifest, automatic: Bool = false) {
        guard !updating, !quitting, !automatic || updateCoordinator.automaticEnabled else { return }
        updating = true
        controlling = false
        commissioning = false
        refresh()
        Task {
            defer { updating = false; refresh() }
            await updateCoordinator.install(manifest, automatic: automatic, prepare: {
                let restored = try await self.client.request(ServiceRequest(operation: .restore, session: self.session))
                guard restored.ok else { throw HardwareError(restored.error ?? restored.status.message) }
                for _ in 0..<8 {
                    try await Task.sleep(for: .milliseconds(600))
                    let response = try await self.client.request(ServiceRequest(operation: .status, session: self.session))
                    if response.ok, response.status.phase == .system,
                       response.status.snapshot?.fans.allSatisfy({ !$0.manual }) == true {
                        self.status = response.status
                        return
                    }
                }
                throw HardwareError("系统自动模式尚未确认，已中止安装")
            }, apply: { identifier in
                let response = try await self.client.request(ServiceRequest(
                    operation: .installUpdate, session: self.session,
                    updateID: identifier.uuidString.lowercased()))
                guard response.ok else { throw HardwareError(response.error ?? response.status.message) }
            })
            if case .installed = updateCoordinator.state {
                relaunch()
            } else if !replacedOnDisk {
                // A cancelled or failed update has already released control.
                // Reconfirm the saved mode before returning to normal polling.
                updating = false
                sessionGate.beginReconfirmation()
                controlStartup.didWake()
                await choose(preferredMode)
            }
        }
    }

    @objc private func toggleAutomaticUpdates() {
        guard !updating else { return }
        updateCoordinator.automaticEnabled.toggle()
        updateWindow.render(state: updateCoordinator.state, automatic: updateCoordinator.automaticEnabled)
        refresh()
    }

    @objc private func showEnhancement() {
        let ceiling = status.snapshot?.fans.map { $0.maximumRPM * Enhancement.maximumManualFraction }.max()
        enhancementPanel.present(enhancement: enhancement, baseline: status.baselineRPM, commanded: status.commandedRPM, ceiling: ceiling, relativeTo: item.button)
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = CoolingMode(rawValue: raw) else { return }
        if mode == .system && activeConflict == nil && status.phase != .fault {
            pausedReason = nil
            uiError = nil
            controlError = nil
            if sessionGate.isStopped { sessionGate.recoverAfterPause() }
        }
        Task { await choose(mode) }
    }

    @objc private func commission() {
        guard confirmCommissioning() else { return }
        pausedReason = nil
        uiError = nil
        controlError = nil
        sessionGate.recoverAfterPause()
        sessionGate.allowSafetyCheck()
        Task { await beginCommissioning(mode: preferredMode) }
    }

    private func confirmCommissioning() -> Bool {
        guard !updating, !quitting, !commissioning else { return false }
        controlStartup.cancel()
        let alert = NSAlert()
        alert.messageText = "验证风扇升速与自动恢复"
        let steps = "风扇将短时微升速约 2–6 秒（转速达标即提前完成），然后检查是否恢复系统自动。\n\n自检通过后将恢复所选散热模式。更早散热会增加风扇声音和耗电，无法保证持续高负载时机身不热。"
        // A latched fault is only actionable if the dialog says what latched it.
        alert.informativeText = status.phase == .fault ? "\(status.message)\n\n\(steps)" : steps
        alert.addButton(withTitle: "开始安全自检")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn && !updating && !quitting
    }

    private func beginCommissioning(mode: CoolingMode = .cool) async {
        guard !updating, !quitting, !commissioning else { return }
        controlStartup.cancel()
        commissioning = true
        commissioningMode = mode
        uiError = nil
        controlError = nil
        refresh()
        let selection = selectionID
        do {
            let response = try await client.request(ServiceRequest(operation: .commission, session: session))
            guard !updating, !quitting, !sleeping, selectionID == selection else { return }
            guard response.ok else { throw HardwareError(response.error ?? response.status.message) }
            leaseRequested = true
            status = response.status
        } catch {
            guard !sleeping, selectionID == selection else { return }
            commissioning = false; uiError = error.localizedDescription; controlError = uiError
        }
        refresh()
    }

    @objc private func restore() {
        controlling = false
        commissioning = false
        UserDefaults.standard.set(CoolingMode.system.rawValue, forKey: "preferredMode")
        Task {
            do {
                let response = try await client.request(ServiceRequest(operation: .restore, session: session))
                guard response.ok else { throw HardwareError(response.error ?? response.status.message) }
                status = response.status
                uiError = nil
            } catch { uiError = "恢复请求未确认：\(error.localizedDescription)" }
            refresh()
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
            uiError = SMAppService.mainApp.status == .requiresApproval ? "请在系统设置 → 通用 → 登录项中允许清凉风扇" : nil
        } catch { uiError = "登录启动设置失败：\(error.localizedDescription)" }
        refresh()
    }

    private func presentInstaller() {
        let alert = NSAlert()
        let package = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("安装清凉风扇.pkg")
        let hasPackage = FileManager.default.fileExists(atPath: package.path)
        alert.messageText = "请完成安装"
        alert.informativeText = "双击 DMG 中的「安装清凉风扇.pkg」，一次装好应用和后台。仅拖拽应用不能完成安装。\n\n如果刚刚开始安装，请等待安装器完成后再打开应用。"
        alert.addButton(withTitle: hasPackage ? "打开安装包" : "下载安装包")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { [weak self] in
            guard let self, alert.runModal() == .alertFirstButtonReturn else { return }
            let destination = hasPackage ? package : URL(string: "https://github.com/zzusec/cool-mac/releases/latest")!
            if !NSWorkspace.shared.open(destination) {
                self.uiError = "无法打开安装包，请从 GitHub Releases 下载后双击安装。"
                self.refresh()
            }
        }
    }

    @objc private func showHelp() {
        let alert = NSAlert()
        alert.messageText = "清凉风扇 \(Product.version)"
        alert.informativeText = "原生菜单栏工具，不占 Dock。\n\n凉爽自动：50°C 以上接管风扇持续散热，降到 42°C 才交还系统自动；发生异常、失联或严重热压力时立即交还。手动期间不主动降速。\n\n强力散热：最多 2 分钟，可能明显增加噪声和耗电。\n\n显示的是芯片传感器温度，不是机身表面温度。不要与其他风扇工具同时控制。\n\n\(uiError ?? status.message)\n\n诊断工具：应用包 Contents/Helpers/coolmacctl"
        alert.addButton(withTitle: "知道了")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func willSleep() {
        sleeping = true
        selectionID = UUID()
        selecting = false
        controlling = false
        commissioning = false
        Task { _ = try? await client.request(ServiceRequest(operation: .restore, session: session)) }
    }
    @objc private func didWake() {
        sleeping = false
        controlling = false
        expectedMode = preferredMode
        pausedReason = nil
        controlError = nil
        if sessionGate.isStopped {
            sessionGate.recoverAfterPause()
        } else {
            sessionGate.beginReconfirmation()
        }
        controlStartup.didWake()
        startPolling(interval: 0.25)
        Task { await poll() }
    }

    @objc private func quit() {
        guard !quitting else { return }
        quitting = true
        timer?.invalidate()
        controlling = false
        Task {
            if status.available {
                do {
                    _ = try await client.request(ServiceRequest(operation: .restore, session: session))
                    for _ in 0..<5 {
                        try await Task.sleep(for: .milliseconds(500))
                        let response = try await client.request(ServiceRequest(operation: .status, session: session))
                        if response.status.phase == .system, response.status.snapshot?.fans.allSatisfy({ !$0.manual }) == true { NSApp.terminate(nil); return }
                    }
                    throw HardwareError("硬件自动模式尚未确认")
                } catch {
                    let alert = NSAlert()
                    alert.messageText = "自动恢复尚未确认"
                    alert.informativeText = "\(error.localizedDescription)\n\n建议保持程序并重试恢复。强行退出后后台会撤销许可并尝试恢复，但当前不能显示为已完成。"
                    alert.addButton(withTitle: "保持运行")
                    alert.addButton(withTitle: "仍然退出")
                    if alert.runModal() == .alertSecondButtonReturn { NSApp.terminate(nil); return }
                    quitting = false
                    startPolling()
                    return
                }
            }
            NSApp.terminate(nil)
        }
    }
}
