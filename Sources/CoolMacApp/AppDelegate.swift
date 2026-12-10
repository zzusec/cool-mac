import AppKit
import ServiceManagement
import CoolMacCore
import CoolMacHardware
import CoolMacClient
import CoolMacUpdates
import CIPC

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let conflictingControllerNames = ["Macs Fan Control", "Stats", "TG Pro", "smcFanControl"]

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let client = ServiceClient()
    private let session = UUID().uuidString
    private var selectionID = UUID()
    private var status = ServiceStatus()
    private var timer: Timer?
    private var pollingInterval: TimeInterval = 0
    private var polling = false
    private var controlling = false
    private var selecting = false
    private var sleeping = false
    private var screensSleeping = false
    private var commissioning = false
    private var commissioningMode: CoolingMode = .cool
    private var expectedMode: CoolingMode = .cool
    private var controlStartup = ControlStartup()
    private var sessionGate = ControlSessionGate()
    private var leaseRequested = false
    private var cachedConflict: String?
    private var activeConflict: String?
    private var pausedReason: String?
    private var pausedForExternalOrOffline = false
    private var quitting = false
    private var uiError: String?
    private var controlError: String?
    private var enhancement = 0
    private let enhancementPanel = EnhancementPanelController()
    private let updateCoordinator = UpdateCoordinator()
    private let updateWindow = UpdateWindowController()
    private var updating = false
    private var runningCDHash = ""
    private var lastReplacementCheckAt: Double = 0
    private var loginItemEnabled = false
    private var lastButtonTitle: String?
    private var lastAccessibilityLabel: String?
    private var lastToolTip: String?
    private var modeItems: [CoolingMode: NSMenuItem] = [:]
    private let summaryView = CompactSummaryView()
    private let noticeItem = NSMenuItem()
    private let enhancementItem = NSMenuItem()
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

    static func detectConflictingApp(_ apps: [NSRunningApplication] = NSWorkspace.shared.runningApplications) -> String? {
        let myPID = ProcessInfo.processInfo.processIdentifier
        for app in apps where !app.isTerminated && app.processIdentifier != myPID {
            if let executablePath = app.executableURL?.path, executablePath.contains(".app/Contents/MacOS/") {
                let executableName = (executablePath as NSString).lastPathComponent
                if let match = conflictingControllerNames.first(where: { $0 == executableName }) {
                    return match
                }
            }
            if let bundleName = app.bundleURL?.deletingPathExtension().lastPathComponent,
               let match = conflictingControllerNames.first(where: { $0 == bundleName }) {
                return match
            }
        }
        return nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let layoutCheckOnly = CommandLine.arguments.contains("--check-menu-layout")
        // Capture before Installer can replace the bundle on disk.
        runningCDHash = bundleCDHash
        if !layoutCheckOnly {
            if !UserDefaults.standard.bool(forKey: "loginItemInitialized") {
                UserDefaults.standard.set(true, forKey: "loginItemInitialized")
                if SMAppService.mainApp.status == .notRegistered {
                    try? SMAppService.mainApp.register()
                }
            }
            loginItemEnabled = SMAppService.mainApp.status == .enabled
            cachedConflict = Self.detectConflictingApp()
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
        updateWindow.onCheck = { [weak self] in self?.updateCoordinator.check(autoInstall: false) }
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
        if layoutCheckOnly {
            checkMenuLayout()
            return
        }
        startPolling(interval: 0.25)
        Task { await poll() }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(screensDidSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(screensDidWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(runningApplicationsChanged), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(runningApplicationsChanged), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        if CommandLine.arguments.contains("--show-menu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.item.button?.performClick(nil) }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === self.menu {
            loginItemEnabled = SMAppService.mainApp.status == .enabled
            loginItem.state = loginItemEnabled ? .on : .off
        }
    }

    private func startPolling(interval: TimeInterval = 1.0) {
        guard timer?.isValid != true || pollingInterval != interval else { return }
        timer?.invalidate()
        timer = nil
        pollingInterval = interval
        let nextTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.poll() }
        }
        nextTimer.tolerance = min(0.5, interval * 0.2)
        // Include .modalPanel so NSAlert sheets/dialogs never starve lease renewal.
        RunLoop.main.add(nextTimer, forMode: .common)
        RunLoop.main.add(nextTimer, forMode: .modalPanel)
        timer = nextTimer
    }

    private func adjustPollingRate() {
        guard !quitting, !sleeping else { return }
        let fast = commissioning || selecting || (!sessionGate.hasStarted && !sessionGate.isStopped)
        if fast {
            startPolling(interval: 0.25)
        } else if screensSleeping && !controlling && !leaseRequested {
            startPolling(interval: 2.0)
        } else {
            startPolling(interval: 1.0)
        }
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
        enhancementItem.title = "增强转速…"
        enhancementItem.action = #selector(showEnhancement)
        enhancementItem.target = self
        enhancementItem.toolTip = "在系统当前转速上增加"
        settings.addItem(enhancementItem)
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

    private func currentEnhancementBlockState(blockedByConflict: Bool, paused: Bool) -> (blocked: Bool, reason: String?) {
        let supported = status.snapshot?.supported
        if blockedByConflict {
            return (true, "检测到其他风扇控制软件冲突，暂不可调整。")
        }
        if updating {
            return (true, "正在安装更新，风扇已交还系统自动控制。")
        }
        if !status.available {
            return (true, "后台服务未连接，风扇由系统自动控制。")
        }
        if supported == false {
            return (true, "当前硬件不支持风扇手动控制。")
        }
        if status.phase == .fault {
            return (true, "风扇处于故障锁定，请先完成「安全自检…」。")
        }
        if commissioning {
            return (true, "正在执行安全自检，请稍候…")
        }
        if paused {
            return (true, uiError ?? pausedReason ?? "当前状态暂不可调整增强转速。")
        }
        return (false, nil)
    }

    private func refresh() {
        if !quitting && !item.isVisible { item.isVisible = true }
        let snapshot = status.snapshot
        let fresh = snapshot.map { abs(Date().timeIntervalSince1970 - $0.sampledAt) <= 5 } ?? false
        let hottest = fresh ? snapshot?.hottest : nil
        let buttonTitle = hottest.map { String(format: " %.0f°", $0) } ?? " —"
        if lastButtonTitle != buttonTitle {
            lastButtonTitle = buttonTitle
            item.button?.title = buttonTitle
        }
        let accessibilityLabel = hottest.map { String(format: "清凉风扇，芯片最高温度 %.0f 摄氏度", $0) } ?? "清凉风扇，温度暂无有效读数"
        if lastAccessibilityLabel != accessibilityLabel {
            lastAccessibilityLabel = accessibilityLabel
            item.button?.setAccessibilityLabel(accessibilityLabel)
        }
        let fanRPM = fresh ? snapshot?.fans.map(\.actualRPM).max() : nil
        summaryView.update(temperature: hottest, rpm: fanRPM, enhancement: enhancement)
        let blockedByConflict = activeConflict != nil
        let paused = sessionGate.isStopped || pausedReason != nil
        if enhancementPanel.window?.isVisible == true {
            let ceiling = snapshot?.fans.map { $0.maximumRPM * Enhancement.maximumManualFraction }.max()
            let blockState = currentEnhancementBlockState(blockedByConflict: blockedByConflict, paused: paused)
            enhancementPanel.refresh(
                mode: status.selectedMode,
                baseline: status.baselineRPM,
                commanded: status.commandedRPM,
                ceiling: ceiling,
                blocked: blockState.blocked,
                blockedReason: blockState.reason
            )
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
        enhancementItem.isEnabled = !updating && status.available && !commissioning && !blockedByConflict && snapshot?.supported != false
        commissionItem.isEnabled = !updating && status.available && fresh && snapshot?.supported == true && !commissioning && !controlling && !blockedByConflict
        commissionItem.title = commissioning ? "正在自检…" : "安全自检…"
        automaticUpdateItem.state = updateCoordinator.automaticEnabled ? .on : .off
        automaticUpdateItem.isEnabled = !updating
        updateItem.isEnabled = !updating
        loginItem.state = loginItemEnabled ? .on : .off
        let toolTip = status.selectedMode.title
        if lastToolTip != toolTip {
            lastToolTip = toolTip
            item.button?.toolTip = toolTip
        }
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
            // Event-driven conflict cache kept warm via NSWorkspace notifications;
            // the privileged worker enforces the full process scan at the write boundary.
            let conflict = cachedConflict
            activeConflict = conflict
            if let reason = sessionGate.checkConflict(conflict) {
                if conflict != nil { pausedForExternalOrOffline = true }
                await pauseForControlIssue(reason)
                return
            }

            // Combine status fetch + lease renewal into a single IPC round-trip
            // whenever we actively hold a control or commissioning lease.
            var renewRejection: String?
            if (controlling || commissioning) && leaseRequested {
                do {
                    let renew = try await client.request(ServiceRequest(operation: .renew, session: session, enhancement: enhancement))
                    guard !quitting, !sleeping else { return }
                    status = renew.status
                } catch let ServiceClientError.rejected(detail, latestStatus) {
                    guard !quitting, !sleeping else { return }
                    status = latestStatus
                    renewRejection = detail
                }
            } else {
                let response = try await client.request(ServiceRequest(operation: .status, session: session))
                guard !quitting, !sleeping else { return }
                status = response.status
            }
            guard !updating else { return }

            if status.available && status.phase == .unavailable {
                pausedForExternalOrOffline = true
            }

            // Resume automatically once a prior external conflict or transient backend
            // outage clears and the fan is back in healthy automatic control.
            if sessionGate.isStopped, pausedForExternalOrOffline, conflict == nil, status.available,
               status.phase == .system, status.snapshot?.supported == true,
               status.snapshot?.fans.allSatisfy({ !$0.manual }) == true {
                pausedForExternalOrOffline = false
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
                pausedForExternalOrOffline = false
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
                // Guardian intentionally clears the commissioning lease on completion,
                // so any concurrent `.renew` rejection here is expected.
                renewRejection = nil
                commissioning = false
                controlling = false
                leaseRequested = false
                controlStartup.didCompleteCommissioning()
                await choose(commissioningMode)
            } else if status.phase == .fault {
                renewRejection = nil
                commissioning = false
                controlling = false
                leaseRequested = false
            } else if controlling && status.selectedMode == .system && status.phase != .restoring {
                renewRejection = nil
                controlling = false
                leaseRequested = false
                // Boost has deliberately ended. Revoke its remaining guardian
                // lease instead of waiting for another timed restore later.
                if expectedMode == .boost { await choose(.system, persist: false) }
            }
            if let renewRejection {
                controlling = false
                commissioning = false
                leaseRequested = false
                uiError = renewRejection
                controlError = renewRejection
            } else if !commissioning && !controlling && uiError == nil && controlStartup.shouldStart(status: status) {
                await beginCommissioning(mode: preferredMode)
            } else if !commissioning && !controlling {
                if let mode = controlStartup.modeToApply(status: status, preferredMode: preferredMode) {
                    await choose(mode)
                }
            }
            guard !quitting, !sleeping else { return }
            switch sessionGate.evaluate(status: status, conflict: nil, controlling: controlling,
                                        commissioning: commissioning, preferredMode: expectedMode,
                                        transitioning: selecting, failure: controlError) {
            case .running:
                pausedReason = nil
                pausedForExternalOrOffline = false
                updateCoordinator.checkIfDue()
            case .preparing: break
            case .stop(let reason): await pauseForControlIssue(reason)
            }
        } catch {
            // The installer replaces this bundle underneath a running copy. The
            // new manifest only authorizes the new build, so this process stays
            // refused forever; relaunching is the only way back. Only a real
            // replacement counts — a daemon restart must not restart the app.
            if !updating && !updateCoordinator.requiresInstallConfirmation && shouldRelaunchForReplacedBundle() {
                relaunch()
                return
            }
            guard !updating, !quitting, !sleeping else { return }
            if case let ServiceClientError.rejected(detail, latestStatus) = error {
                status = latestStatus
                uiError = detail
                controlError = detail
                await pauseForControlIssue(detail)
                return
            }
            let unauthorized = (error as? ServiceClientError)?.isUnauthorized == true
            let message = error.localizedDescription
            status.available = false
            status.phase = .unavailable
            status.message = "后台未连接：\(message)"
            pausedForExternalOrOffline = !unauthorized
            // During early login/wake, launchd may still be starting the daemon.
            // Keep retrying silently within the 20s gate window unless unauthorized or uninstalled.
            let missingInstall = AppInstallation.shouldOfferInstaller(backgroundAvailable: false)
            if !sessionGate.hasStarted, !sessionGate.isStopped, !missingInstall, !unauthorized {
                if sessionGate.hasDeadlineExpired() {
                    let reason = "启动前的风扇安全自检或控制模式未在规定时间内获得确认。"
                    _ = sessionGate.evaluate(
                        status: status, conflict: nil, controlling: false,
                        commissioning: false, preferredMode: expectedMode,
                        transitioning: false, failure: reason)
                    await pauseForControlIssue(reason)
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

    private func shouldRelaunchForReplacedBundle() -> Bool {
        let now = AwakeClock.now
        guard now - lastReplacementCheckAt >= 3.0 else { return false }
        lastReplacementCheckAt = now
        return replacedOnDisk
    }

    /// True when the bundle on disk is no longer the build this process runs
    /// and a valid helper manifest remains installed (never relaunch mid-uninstall).
    private var replacedOnDisk: Bool {
        guard FileManager.default.fileExists(atPath: Product.manifestPath) else { return false }
        if AppInstallation.wasReplaced(at: Bundle.main.bundleURL) { return true }
        guard !runningCDHash.isEmpty,
              let executablePath = Bundle.main.executableURL?.path else { return false }
        var buffer = [CChar](repeating: 0, count: Int(CM_CODE_HASH_CAPACITY))
        guard cm_code_hash(executablePath, &buffer, buffer.count) == 0 else { return false }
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
    /// Positional arguments (`$1` = PID, `$2` = app path) avoid any shell
    /// quoting hazards, and the wait loop is bounded to 10 seconds.
    private func relaunch(installedToApplications: Bool = false) {
        guard !quitting else { return }
        quitting = true
        timer?.invalidate()
        timer = nil
        Task {
            _ = try? await client.request(ServiceRequest(operation: .restore, session: session))
            let installedPath = "/Applications/\(Product.name).app"
            let targetPath = (installedToApplications && FileManager.default.fileExists(atPath: installedPath))
                ? installedPath
                : Bundle.main.bundleURL.path
            let pid = String(ProcessInfo.processInfo.processIdentifier)
            let script = """
            i=0
            while kill -0 "$1" 2>/dev/null && [ "$i" -lt 50 ]; do
                sleep 0.2
                i=$((i + 1))
            done
            if ! kill -0 "$1" 2>/dev/null; then
                exec /usr/bin/open "$2"
            fi
            """
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script, "coolmac-relaunch", pid, targetPath]
            try? process.run()
            NSApp.terminate(nil)
        }
    }

    private func choose(_ mode: CoolingMode, persist: Bool = true) async {
        guard !updating, !quitting else { return }
        if mode != .system {
            guard activeConflict == nil, !commissioning else { return }
        } else {
            controlStartup.cancel()
        }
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
            if case let ServiceClientError.rejected(_, latestStatus) = error {
                status = latestStatus
            }
            let reason = error.localizedDescription
            controlling = false
            uiError = reason
            if accepted && mode != .system {
                do {
                    let restored = try await client.request(ServiceRequest(operation: .restore, session: session))
                    guard !updating, !quitting, selectionID == selection else { return }
                    status = restored.status
                    leaseRequested = false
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
        guard !updating, !quitting else { return }
        guard Enhancement.isValid(step) else { uiError = "增强档位无效"; refresh(); return }
        enhancement = step
        UserDefaults.standard.set(step, forKey: "enhancement")
        guard status.available, activeConflict == nil, !commissioning else { refresh(); return }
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
        let paused = sessionGate.isStopped || pausedReason != nil
        if !status.available && AppInstallation.shouldOfferInstaller(backgroundAvailable: false) {
            presentInstaller()
        } else if activeConflict != nil {
            showHelp()
        } else if status.phase == .fault {
            commission()
        } else if status.phase == .unavailable || status.phase == .restoring {
            showHelp()
        } else if updateCoordinator.needsAttention {
            showUpdate()
        } else if commissioning {
            return
        } else if paused || uiError != nil || status.snapshot?.supported == false {
            showHelp()
        } else if status.available && !status.commissioned {
            commission()
        } else {
            showHelp()
        }
    }

    @objc private func showUpdate() {
        updateCoordinator.presentsWindow = true
        updateWindow.present(state: updateCoordinator.state, automatic: updateCoordinator.automaticEnabled, relativeTo: item.button)
        if case .idle = updateCoordinator.state { updateCoordinator.check(autoInstall: false) }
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
                let requestedAt = Date().timeIntervalSince1970
                let restored = try await self.client.request(ServiceRequest(operation: .restore, session: self.session))
                self.leaseRequested = false
                if ModeSelection.systemRestored(restored.status, sampledAfter: requestedAt) {
                    self.status = restored.status
                    return
                }
                for _ in 0..<8 {
                    try await Task.sleep(for: .milliseconds(600))
                    let response = try await self.client.request(ServiceRequest(operation: .status, session: self.session))
                    if ModeSelection.systemRestored(response.status, sampledAfter: requestedAt) {
                        self.status = response.status
                        return
                    }
                }
                throw HardwareError("系统自动模式尚未确认，已中止安装")
            }, apply: { identifier in
                _ = try await self.client.request(ServiceRequest(
                    operation: .installUpdate, session: self.session,
                    updateID: identifier.uuidString.lowercased()))
            })
            if case .installed = updateCoordinator.state {
                relaunch(installedToApplications: true)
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
        let blockedByConflict = activeConflict != nil
        let paused = sessionGate.isStopped || pausedReason != nil
        let blockState = currentEnhancementBlockState(blockedByConflict: blockedByConflict, paused: paused)
        enhancementPanel.present(
            enhancement: enhancement,
            mode: status.selectedMode,
            baseline: status.baselineRPM,
            commanded: status.commandedRPM,
            ceiling: ceiling,
            blocked: blockState.blocked,
            blockedReason: blockState.reason,
            relativeTo: item.button
        )
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = CoolingMode(rawValue: raw) else { return }
        if mode == .system && activeConflict == nil && status.phase != .fault {
            pausedForExternalOrOffline = false
            pausedReason = nil
            uiError = nil
            controlError = nil
            if sessionGate.isStopped { sessionGate.recoverAfterPause() }
        }
        Task { await choose(mode) }
    }

    @objc private func commission() {
        guard confirmCommissioning() else { return }
        pausedForExternalOrOffline = false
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
        guard !updating, !quitting, !commissioning, activeConflict == nil else { return }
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
            leaseRequested = true
            status = response.status
        } catch {
            guard !sleeping, selectionID == selection else { return }
            if case let ServiceClientError.rejected(_, latestStatus) = error {
                status = latestStatus
            }
            commissioning = false
            uiError = error.localizedDescription
            controlError = uiError
        }
        refresh()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
            let currentStatus = SMAppService.mainApp.status
            loginItemEnabled = currentStatus == .enabled
            uiError = currentStatus == .requiresApproval ? "请在系统设置 → 通用 → 登录项中允许清凉风扇" : nil
        } catch {
            loginItemEnabled = SMAppService.mainApp.status == .enabled
            uiError = "登录启动设置失败：\(error.localizedDescription)"
        }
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

    @objc private func runningApplicationsChanged() {
        let detected = Self.detectConflictingApp()
        guard detected != cachedConflict else { return }
        cachedConflict = detected
        Task { await poll() }
    }

    @objc private func screensDidSleep() {
        screensSleeping = true
        adjustPollingRate()
    }

    @objc private func screensDidWake() {
        screensSleeping = false
        adjustPollingRate()
    }

    @objc private func willSleep() {
        sleeping = true
        selectionID = UUID()
        selecting = false
        controlling = false
        commissioning = false
        leaseRequested = false
        Task { _ = try? await client.request(ServiceRequest(operation: .restore, session: session)) }
    }

    @objc private func didWake() {
        sleeping = false
        screensSleeping = false
        controlling = false
        expectedMode = preferredMode
        pausedForExternalOrOffline = false
        pausedReason = nil
        uiError = nil
        controlError = nil
        cachedConflict = Self.detectConflictingApp()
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
        let wasControlling = controlling
        let wasCommissioning = commissioning
        let heldLease = leaseRequested
        timer?.invalidate()
        timer = nil
        controlling = false
        commissioning = false
        let needsRestoreConfirmation = status.available && (heldLease || wasControlling || wasCommissioning || status.selectedMode != .system)
        Task {
            if needsRestoreConfirmation {
                do {
                    let requestedAt = Date().timeIntervalSince1970
                    let restored = try await client.request(ServiceRequest(operation: .restore, session: session))
                    leaseRequested = false
                    if ModeSelection.systemRestored(restored.status, sampledAfter: requestedAt) {
                        NSApp.terminate(nil)
                        return
                    }
                    for _ in 0..<5 {
                        try await Task.sleep(for: .milliseconds(400))
                        let response = try await client.request(ServiceRequest(operation: .status, session: session))
                        if ModeSelection.systemRestored(response.status, sampledAfter: requestedAt) {
                            NSApp.terminate(nil)
                            return
                        }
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
                    adjustPollingRate()
                    return
                }
            }
            NSApp.terminate(nil)
        }
    }
}
