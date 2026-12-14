import AppKit

let helperVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.5"
func startupDescription(_ executable: String) -> String {
    "助手版本 \(helperVersion)；程序路径 \(Bundle.main.bundleURL.path)；命令路径 \(executable)；TAILSCALE_BE_CLI=1"
}
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var titleLabel: NSTextField!
    var detailLabel: NSTextField!
    var logView: NSTextView!
    var startButton: NSButton!
    var stopButton: NSButton!
    var watchButton: NSButton!
    var repairButton: NSButton!
    var wanButton: NSButton!
    var repairLabel: NSTextField!
    var wanLabel: NSTextField!
    var wan: RouterWANMonitor?
    var networkLive = false
    var networkKey = "physical-unknown"
    var awake = true
    var statusItem: NSStatusItem!
    var instanceLease: InstanceLease?
    var network: PhysicalNetworkMonitor?
    var running = false
    var initialCheckPending = true
    let logs = LogStore()
    lazy var coordinator = ConnectionCoordinator(logs: logs, defaults: .standard)
    var isUIFixture: Bool { CommandLine.arguments.contains("--preview") }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if !isUIFixture {
            let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/TailscaleDirectHelper/instance.lock")
            instanceLease = InstanceLease(url: support)
            guard instanceLease != nil else {
                let alert = NSAlert(); alert.messageText = "直连助手已经运行"; alert.informativeText = "请从菜单栏打开现有助手。"; alert.runModal()
                NSApplication.shared.terminate(nil); return
            }
        }
        buildUI()
        NSApplication.shared.activate(ignoringOtherApps: true)
        if isUIFixture {
            titleLabel.stringValue = "已直连，观察中 · 9.0 毫秒（界面演示）"
            detailLabel.stringValue = "接下来15、30、60秒复测；演示没有运行网络检查。"
            append("界面演示模式：未调用 Tailscale，也未清理日志。")
            return
        }
        logs.onError = { [weak self] text in DispatchQueue.main.async { self?.append(text) } }
        logs.cleanup()
        let description = startupDescription(TailscaleCLI.locate() ?? "未找到")
        logs.append(description); append(description)
        coordinator.status = { [weak self] title, detail, success in
            guard let self else { return }
            self.titleLabel.stringValue = title; self.detailLabel.stringValue = detail
            self.titleLabel.textColor = success ? .systemGreen : .systemOrange
            self.statusItem.button?.title = success ? "直连 ✓" : "直连助手"
        }
        coordinator.repairStatus = { [weak self] text in self?.repairLabel.stringValue = "最近检查：" + text }
        let wanMonitor = RouterWANMonitor()
        wanMonitor.changed = { [weak self] in self?.coordinator.wanChanged() }
        wanMonitor.line = { [weak self] text in self?.logs.append(text); self?.append(text) }
        wanMonitor.summary = { [weak self] text in self?.wanLabel.stringValue = text }
        wan = wanMonitor
        coordinator.line = { [weak self] text in self?.append(text) }
        coordinator.activity = { [weak self] active in
            guard let self else { return }
            self.running = active; self.startButton.isEnabled = !active; self.repairButton.isEnabled = !active
            self.stopButton.isEnabled = active || self.watchButton.state == .on
        }
        coordinator.repairEnabled = repairButton.state == .on
        let monitor = PhysicalNetworkMonitor(defaults: .standard)
        monitor.changed = { [weak self] available, key in
            guard let self else { return }
            self.networkLive = available; self.networkKey = key
            self.coordinator.network(available: available, key: key); self.updateWAN()
        }
        network = monitor; monitor.start()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
        watchButton.state = UserDefaults.standard.bool(forKey: "watchEnabled") ? .on : .off
        if watchButton.state == .on { initialCheckPending = false; coordinator.setWatch(true) }
        if watchButton.state == .off {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                guard let self, self.initialCheckPending else { return }
                self.initialCheckPending = false; self.startCheck()
            }
        }
    }
    func buildUI() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 665), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Tailscale 直连助手 \(helperVersion) · Mac mini"
        window.delegate = self; window.center()
        let root = window.contentView!
        func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ size: CGFloat, _ bold: Bool = false) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: text)
            l.frame = NSRect(x: x, y: y, width: w, height: h)
            l.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
            root.addSubview(l); return l
        }
        _ = label("检查连接，自动尝试修复", 26, 612, 668, 28, 23, true)
        _ = label("Mac mini → WX-JSCN  ·  100.85.183.88", 27, 578, 665, 24, 13)
        titleLabel = label("准备检查…", 27, 534, 665, 29, 19, true)
        detailLabel = label("出口/端点变化后短窗密集探测；恢复后继续观察60秒。", 27, 485, 665, 43, 13)
        watchButton = NSButton(checkboxWithTitle: "持续守护：离线每10秒检查，直连后验证稳定性", target: self, action: #selector(toggleWatch))
        watchButton.frame = NSRect(x: 25, y: 451, width: 665, height: 25); root.addSubview(watchButton)
        repairButton = NSButton(checkboxWithTitle: "自动修复：优先出口重探测；困难映射下暂缓重绑", target: self, action: #selector(toggleRepair))
        repairButton.state = RepairPolicy.automaticRepairEnabled(saved: UserDefaults.standard.object(forKey: "automaticRepairEnabled") as? Bool) ? .on : .off
        repairButton.frame = NSRect(x: 25, y: 421, width: 665, height: 25); root.addSubview(repairButton)
        wanButton = NSButton(checkboxWithTitle: "监测路由器出口变化：只读查询，确认变化后重新评估", target: self, action: #selector(toggleWAN))
        wanButton.state = (UserDefaults.standard.object(forKey: "v14.wanEnabled") as? Bool ?? true) ? .on : .off
        wanButton.frame = NSRect(x: 25, y: 391, width: 665, height: 25); root.addSubview(wanButton)
        wanLabel = label("出口监测等待持续守护及网络就绪。", 27, 359, 665, 26, 12)
        repairLabel = label("最近检查：尚未执行；短窗密集与修复仍受冷却和全局限额。", 27, 307, 665, 47, 12)
        let scroll = NSScrollView(frame: NSRect(x: 26, y: 111, width: 668, height: 184))
        scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        logView = NSTextView(frame: scroll.bounds)
        logView.isEditable = false; logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.isVerticallyResizable = true; logView.isHorizontallyResizable = false
        logView.autoresizingMask = .width; logView.textContainer?.widthTracksTextView = true
        scroll.documentView = logView; root.addSubview(scroll)
        func button(_ text: String, _ x: CGFloat, _ width: CGFloat, _ action: Selector) -> NSButton {
            let b = NSButton(title: text, target: self, action: action)
            b.frame = NSRect(x: x, y: 63, width: width, height: 34); b.bezelStyle = .rounded; root.addSubview(b); return b
        }
        startButton = button("立即检查与修复", 22, 171, #selector(startCheck))
        stopButton = button("停止", 199, 82, #selector(stopAll)); stopButton.isEnabled = false
        _ = button("日志", 289, 70, #selector(openLogs))
        _ = button("导出异常", 361, 100, #selector(exportAnomaly))
        _ = button("导出24小时", 463, 110, #selector(exportDay))
        _ = button("退出助手", 575, 123, #selector(quit))
        let foot = label("配合 Windows 1.2 双端探测；15/30/60秒及5/15/30分钟复测。关闭窗口可继续守护。", 27, 15, 665, 36, 11)
        foot.textColor = .secondaryLabelColor
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "直连助手"
        let menu = NSMenu()
        for (title, action) in [("打开助手", #selector(showWindow)), ("立即检查", #selector(startCheck)), ("停止检查与守护", #selector(stopAll)), ("退出", #selector(quit))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; menu.addItem(item)
        }
        statusItem.menu = menu
        window.makeKeyAndOrderFront(nil)
    }
    func append(_ text: String) {
        let line = "[\(DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium))] \(text)\n"
        logView.textStorage?.append(NSAttributedString(string: line))
        if logView.string.count > 60000 { logView.string = String(logView.string.suffix(35000)) }
        logView.scrollToEndOfDocument(nil)
    }
    @objc func startCheck() {
        guard !isUIFixture else { append("界面演示模式：未运行网络检查。"); return }
        initialCheckPending = false; coordinator.manual()
    }
    @objc func toggleRepair() {
        guard !isUIFixture else { return }
        UserDefaults.standard.set(repairButton.state == .on, forKey: "automaticRepairEnabled")
        coordinator.repairEnabled = repairButton.state == .on
        append(repairButton.state == .on ? "自动修复已开启，仍受分级冷却限制。" : "自动修复已关闭，仅探测和验证。")
    }
    @objc func toggleWatch() {
        guard !isUIFixture else { return }
        initialCheckPending = false
        UserDefaults.standard.set(watchButton.state == .on, forKey: "watchEnabled")
        coordinator.setWatch(watchButton.state == .on)
        updateWAN()
        stopButton.isEnabled = running || watchButton.state == .on
    }
    @objc func stopAll() {
        guard !isUIFixture else { return }
        initialCheckPending = false; watchButton.state = .off
        UserDefaults.standard.set(false, forKey: "watchEnabled")
        coordinator.stop(); wan?.stop(); wanLabel.stringValue = "已停止出口监测。"; stopButton.isEnabled = false
    }
    @objc func toggleWAN() {
        guard !isUIFixture else { return }
        UserDefaults.standard.set(wanButton.state == .on, forKey: "v14.wanEnabled"); updateWAN()
    }
    func updateWAN() {
        let enabled = wanButton.state == .on && watchButton.state == .on && networkLive && awake && networkKey != "physical-unknown"
        wan?.configure(enabled: enabled, environment: networkKey)
        if !enabled { wanLabel.stringValue = "出口监测未运行；需要开启持续守护、出口监测，并保持网络就绪。" }
    }
    @objc func sleeping() { initialCheckPending = false; awake = false; wan?.stop(); coordinator.sleep() }
    @objc func woke() { awake = true; coordinator.wake(); network?.refresh() }
    @objc func showWindow() { window.makeKeyAndOrderFront(nil); NSApplication.shared.activate(ignoringOtherApps: true) }
    @objc func openLogs() { NSWorkspace.shared.open(LogStore.directory) }
    @objc func exportAnomaly() {
        guard let value = coordinator.anomaly else {
            let alert = NSAlert(); alert.messageText = "尚无异常事件"; alert.informativeText = "可选择导出最近24小时。"; alert.runModal(); return
        }
        exportLogs(since: value.observedOnline, episode: value, label: "最近异常")
    }
    @objc func exportDay() { exportLogs(since: Date().addingTimeInterval(-86400), episode: nil, label: "最近24小时") }
    private func exportLogs(since: Date, episode: Episode?, label: String) {
        guard !isUIFixture else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = true; panel.prompt = "保存到此文件夹"; panel.message = "选择诊断资料的保存位置"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let destination = folder.appendingPathComponent("Tailscale诊断_\(label)_\(UUID().uuidString.prefix(6))")
        do { try logs.export(to: destination, since: since, episode: episode); NSWorkspace.shared.open(destination) }
        catch { append("导出失败：" + error.localizedDescription) }
    }
    @objc func quit() { NSApplication.shared.terminate(nil) }
    func windowShouldClose(_ sender: NSWindow) -> Bool { window.orderOut(nil); return false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(); return true }
    func applicationWillTerminate(_ notification: Notification) {
        if !isUIFixture { coordinator.stop(); network?.stop(); wan?.stop(); logs.flush() }
    }
}
if CommandLine.arguments.contains("--wan-check-only") {
    guard let link = RouterLink.current() else { print("WAN_LINK_UNAVAILABLE（不会触发修复）"); exit(2) }
    let reader = RouterWANReader()
    guard let value = reader.read(link) else {
        print("WAN_READ_UNAVAILABLE: \(reader.lastFailure)；\(link.interface) \(link.gateway)（不会触发修复）"); exit(2)
    }
    print("WAN_READ_OK: \(link.interface) \(link.gateway) → \(value)；仅GetExternalIPAddress，未修改路由器。")
    exit(0)
}
if CommandLine.arguments.contains("--check-only") {
    guard let executable = TailscaleCLI.locate() else { fputs("没有找到 Tailscale\n", stderr); exit(1) }
    print(startupDescription(executable))
    let session = FastSession(cli: TailscaleCLI(executable: executable, runner: CommandRunner()), budgets: BudgetBook(), environment: "readonly", log: { print($0) })
    let report = session.run(repair: false, softOpportunity: false, quick: false, verifyTunnel: true)
    print("RESULT: \(report.title) | \(report.detail) | TSMP=\(String(describing: report.tunnel))")
    exit(report.direct ? 0 : 2)
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
