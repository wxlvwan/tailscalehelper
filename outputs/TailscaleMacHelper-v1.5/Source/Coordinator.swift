import Foundation

// All coordinator state lives on the main thread; commands/budgets live on one worker.
final class ConnectionCoordinator {
    private let worker = DispatchQueue(label: "local.jonebin.directhelper.commands", qos: .utility)
    private let runner = CommandRunner()
    private let budgets: BudgetBook
    private let scheduler: Scheduling
    private let makeCLI: (CommandRunner) -> CLIExecuting
    private let locate: () -> String?
    private let logs: LogStore
    private let defaults: UserDefaults
    private var timer: ScheduledTask?
    private var generation = 0
    private var running = false
    private var pending = false
    private var networkAvailable = false
    private var sleeping = false
    private var environment = "physical-unknown"
    private var softOpportunityUntil: TimeInterval?
    private var softWindowUntil: TimeInterval?
    private var needsFastPass = false
    private var lastReadiness: Readiness?
    private var daemonVersion = ""
    private var lastEndpointFingerprint: String?
    private var hardMappingKnown = false
    private var observation: StabilityWindow?
    private var stable = false
    private var checkingFive = false
    private var fiveDue: TimeInterval?
    private var retentionDue = [Int: TimeInterval]()
    private var checkingRetention: Int?
    private var checkpoint: Int?
    private var preparationStarted: TimeInterval?
    private var preparationAttempt = 0
    private var episode: Episode?
    private var lastAnomaly: Episode?
    private var displayedDirect = false
    private var netcheckDates = [String: Date]() // bounded diagnostic cache, never on the fast path
    private(set) var watchEnabled = false
    var repairEnabled = true
    var status: ((String, String, Bool) -> Void)?
    var line: ((String) -> Void)?
    var activity: ((Bool) -> Void)?
    var repairStatus: ((String) -> Void)?
    init(logs: LogStore, defaults: UserDefaults, scheduler: Scheduling = LiveScheduler(),
         budgets: BudgetBook? = nil, locate: @escaping () -> String? = TailscaleCLI.locate,
         makeCLI: ((CommandRunner) -> CLIExecuting)? = nil) {
        self.logs = logs; self.defaults = defaults; self.budgets = budgets ?? BudgetBook.load(defaults); self.scheduler = scheduler; self.locate = locate
        self.makeCLI = makeCLI ?? { TailscaleCLI(executable: TailscaleCLI.locate() ?? "", runner: $0) }
    }
    var anomaly: Episode? { lastAnomaly }
    private var uptime: TimeInterval { scheduler.uptime }
    private var softWindowActive: Bool { softWindowUntil.map { uptime < $0 } ?? false }
    private func emit(_ message: String) { logs.append(message); line?(message) }
    private func openSoftWindow(reason: String, grantRestunOpportunity: Bool) {
        softWindowUntil = uptime + SoftWindowPolicy.duration
        needsFastPass = true
        if grantRestunOpportunity { softOpportunityUntil = uptime + SoftWindowPolicy.duration }
        if episode?.triggerReason == nil { episode?.triggerReason = reason }
        emit("开启\(Int(SoftWindowPolicy.duration))秒短窗密集探测（\(reason)）；全局限额保留。")
    }
    func setWatch(_ enabled: Bool) {
        watchEnabled = enabled
        if enabled { request(manual: false) }
        else { stop() }
    }
    func manual() { request(manual: true) }
    func network(available: Bool, key: String) {
        let changed = key != environment && key != "physical-unknown"
        let cameBack = available && !networkAvailable
        networkAvailable = available
        if !available {
            invalidate(reason: "网络已断开", endEpisode: true)
            status?("等待本机网络", "网络恢复后自动重新确认路径。", false)
            return
        }
        if changed {
            invalidate(reason: "物理网络变化", endEpisode: true)
            environment = key
            hardMappingKnown = false
            lastEndpointFingerprint = nil
            if defaults.string(forKey: "v13.lastEnvironment") != key {
                openSoftWindow(reason: "physical", grantRestunOpportunity: true)
            }
            defaults.set(key, forKey: "v13.lastEnvironment")
            lastReadiness = nil
            emit("确认物理网络环境变化，重新评估软恢复；全局重绑限额保留。")
        } else if environment == "physical-unknown" { environment = key }
        if (changed || cameBack) && watchEnabled && !sleeping { request(manual: false) }
    }
    func wanChanged() {
        guard watchEnabled, networkAvailable, !sleeping else { return }
        // A changed WAN grants only a bounded restun opportunity in the SAME physical
        // environment. Failure history, rebind cooldowns and global limits all survive.
        invalidate(reason: "路由器WAN地址确认变化", endEpisode: true)
        lastReadiness = nil
        lastEndpointFingerprint = nil
        netcheckDates.removeValue(forKey: environment)
        openSoftWindow(reason: "wan", grantRestunOpportunity: true)
        emit("确认路由器出口变化，开始重新评估；仅允许受全局限额约束的出口重探测，保留重绑冷却。")
        request(manual: false)
    }
    func sleep() {
        sleeping = true; invalidate(reason: "Mac 进入睡眠", endEpisode: true)
        status?("睡眠前状态已过期", "唤醒后重新确认。", false)
    }
    func wake() {
        sleeping = false; stable = false
        status?("待重新确认", "等待网络就绪后检查。", false)
        if watchEnabled { schedule(after: 2) }
    }
    func stop() {
        watchEnabled = false; pending = false
        invalidate(reason: "用户停止", endEpisode: true)
        status?("已停止检查与守护", "Tailscale 继续保持原有连接。", false)
    }
    private func invalidate(reason: String, endEpisode: Bool) {
        generation += 1; pending = false
        timer?.cancel(); timer = nil; runner.cancel()
        observation = nil; stable = false; checkpoint = nil; fiveDue = nil; checkingFive = false
        retentionDue.removeAll(); checkingRetention = nil
        preparationStarted = nil; preparationAttempt = 0; displayedDirect = false
        softOpportunityUntil = nil; softWindowUntil = nil; needsFastPass = false
        if endEpisode { finishEpisode(reason: reason, censored: true) }
    }
    private func finishEpisode(reason: String, censored: Bool) {
        guard var value = episode else { return }
        value.updateWindows(now: scheduler.date); value.finishedReason = reason
        value.censored = censored && value.atFiveMinutes == nil
        logs.saveEpisode(value)
        if value.fallbackAt != nil || value.stableAt == nil { lastAnomaly = value }
        episode = nil
    }
    private func schedule(after seconds: TimeInterval) {
        timer?.cancel(); timer = nil
        guard watchEnabled, networkAvailable, !sleeping else { return }
        let token = generation
        timer = scheduler.after(seconds) { [weak self] in
            guard let self, token == self.generation else { return }
            self.tick()
        }
    }
    private func tick() {
        if let window = observation, let due = window.next(at: uptime) {
            checkpoint = due; request(manual: false, checkOnly: true); return
        }
        if let due = fiveDue, uptime >= due {
            checkingFive = true; request(manual: false, checkOnly: true); return
        }
        if let next = retentionDue.filter({ uptime >= $0.value }).keys.sorted().first {
            checkingRetention = next; request(manual: false, checkOnly: true); return
        }
        request(manual: false)
    }
    private func request(manual: Bool, checkOnly: Bool = false) {
        guard !sleeping else { return }
        if running { pending = true; return }
        if !networkAvailable && !manual { return }
        timer?.cancel(); timer = nil
        guard locate() != nil else {
            status?("没有找到 Tailscale", "请安装并登录后重试。", false); schedule(after: 60); return
        }
        // Manual clicks during an observation do not restart its clock or add repairs.
        let isObservation = observation != nil || checkingFive || checkingRetention != nil
        let statusOnly = !manual && lastReadiness != .ready && !isObservation
        let quickEligible = !checkOnly && !isObservation && (manual || (!stable && lastReadiness == .ready))
        let requestedFast = manual || needsFastPass || softWindowActive
        let allow = repairEnabled
        let opportunity = softOpportunityUntil.map { uptime < $0 } ?? false
        let preferNoRebind = hardMappingKnown
        let env = environment
        let knownVersion = daemonVersion
        let token = generation
        let requestedCheckpoint = checkpoint
        let five = checkingFive
        let retention = checkingRetention
        let firstTunnel = !isObservation || five || retention != nil
        running = true; runner.reset(); activity?(true)
        if !isObservation { status?(statusOnly ? "正在确认对端状态…" : "正在检查连接…", "已直连时保持连接；修复后继续观察。", false) }
        worker.async {
            let cli = self.makeCLI(self.runner)
            let session = FastSession(cli: cli, budgets: self.budgets, environment: env, now: { self.scheduler.uptime }, date: { self.scheduler.date }, log: { text in
                self.logs.append(text)
                DispatchQueue.main.async { if token == self.generation { self.line?(text) } }
            }, sample: { sample in
                DispatchQueue.main.async {
                    guard token == self.generation else { return }
                    if sample.kind == .direct && !self.displayedDirect {
                        self.displayedDirect = true
                        self.status?("发现直连，正在确认", "已收到直连回应，等待三次完整验证。", false)
                    }
                }
            }, observed: { value in
                DispatchQueue.main.async {
                    guard token == self.generation else { return }
                    self.episode?.add(value)
                }
            }, ready: { state in
                let readyAt = self.scheduler.date
                DispatchQueue.main.async {
                    guard token == self.generation else { return }
                    if self.episode == nil { self.beginEpisode(version: state.version, at: readyAt) }
                    if self.episode?.firstProbe == nil { self.episode?.firstProbe = readyAt }
                }
            })
            var report: ProbeReport
            if statusOnly {
                let state = session.state()
                report = ProbeReport(title: "等待连接条件", detail: state.explanation, readiness: state.readiness, version: state.version,
                                     cancelled: cli.isCancelled, peerFingerprint: state.fingerprint)
            } else {
                let repairDue = allow && self.budgets.allowed(.restun, environment: env, now: self.scheduler.date, softOpportunity: opportunity, version: knownVersion)
                let quick = quickEligible && (requestedFast || repairDue)
                report = session.run(repair: allow && quick, softOpportunity: opportunity, quick: quick,
                                     verifyTunnel: firstTunnel || requestedCheckpoint == 60, preferNoRebind: preferNoRebind)
                if report.restuns + report.rebinds > 0 {
                    // Count this as a provisional failure until the 60-second observation passes.
                    self.budgets.failed(environment: env, now: self.scheduler.date)
                }
            }
            let actionSummary = "本轮出口重探测调用\(report.restuns)次、命令成功\(report.restunSucceeded)次；重绑调用\(report.rebinds)次、命令成功\(report.rebindSucceeded)次。"
            report.policySummary = actionSummary + (allow ? self.budgets.summary(environment: env, now: self.scheduler.date, softOpportunity: opportunity && report.restuns == 0, version: report.version) : "自动修复已关闭，仅探测。")
            DispatchQueue.main.async {
                self.running = false; self.activity?(false)
                guard token == self.generation, !report.cancelled else {
                    if self.pending && self.watchEnabled && !self.sleeping && self.networkAvailable { self.pending = false; self.request(manual: false) }
                    return
                }
                self.complete(report, statusOnly: statusOnly, checkpoint: requestedCheckpoint, five: five, retention: retention)
                if self.pending && self.watchEnabled { self.pending = false; self.schedule(after: 0.1) }
            }
        }
    }
    private func beginEpisode(version: String, at: Date? = nil) {
        episode = Episode(id: UUID().uuidString, environment: environment, observedOnline: at ?? scheduler.date, tailscaleVersion: version)
        displayedDirect = false
        emit("上线观察事件 \(episode!.id)；起点是本机观察到在线，并非 Windows 开机；双端对齐提示 \(SoftWindowPolicy.pairHint)。")
    }
    private func noteEndpointFingerprint(_ fingerprint: String, relayed: Bool) {
        guard !fingerprint.isEmpty else { return }
        if lastEndpointFingerprint == nil {
            lastEndpointFingerprint = fingerprint
            return
        }
        guard fingerprint != lastEndpointFingerprint else { return }
        lastEndpointFingerprint = fingerprint
        // Churn during an already-direct observation is expected; only reopen discovery when still relayed.
        guard relayed || (!stable && observation == nil) else { return }
        if var current = episode {
            current.endpointTriggers += 1
            episode = current
        }
        openSoftWindow(reason: "endpoint", grantRestunOpportunity: true)
        // Soft opportunity applies to the next session; keep the short-window cadence.
        if watchEnabled && !sleeping && networkAvailable && !running {
            schedule(after: SoftWindowPolicy.retryDelay)
        }
    }
    private func complete(_ report: ProbeReport, statusOnly: Bool, checkpoint: Int?, five: Bool, retention: Int?) {
        repairStatus?(report.policySummary)
        emit(report.policySummary)
        if !report.version.isEmpty { daemonVersion = report.version }
        let previous = lastReadiness
        lastReadiness = report.readiness
        if statusOnly {
            // Establish the baseline during readiness polling so the first full session can detect churn.
            if !report.peerFingerprint.isEmpty, lastEndpointFingerprint == nil {
                lastEndpointFingerprint = report.peerFingerprint
            }
        } else if !report.direct && report.readiness == .ready {
            noteEndpointFingerprint(report.peerFingerprint, relayed: report.observation?.kind == .derp || report.observation?.kind == .mixed)
        }
        if statusOnly && report.readiness == .ready {
            if previous != .ready {
                if previous == .offline || defaults.bool(forKey: "v13.peerWasOffline") {
                    openSoftWindow(reason: "peerOnline", grantRestunOpportunity: true)
                }
                defaults.set(false, forKey: "v13.peerWasOffline")
                beginEpisode(version: report.version)
                preparationStarted = nil; preparationAttempt = 0
            }
            request(manual: false); return
        }
        if report.readiness != .ready {
            if report.readiness == .offline { defaults.set(true, forKey: "v13.peerWasOffline") }
            observation = nil; stable = false; fiveDue = nil; retentionDue.removeAll(); checkingRetention = nil; checkingFive = false
            status?(report.title, report.detail, false)
            if episode != nil { finishEpisode(reason: "对端或连接条件改变", censored: true) }
            if report.readiness == .starting {
                if preparationStarted == nil { preparationStarted = uptime }
                if uptime - (preparationStarted ?? uptime) < 30 {
                    let waits: [TimeInterval] = [2, 4, 8]; schedule(after: waits[min(preparationAttempt, 2)]); preparationAttempt += 1; return
                }
            }
            schedule(after: report.readiness == .offline ? 10 : 30); return
        }
        episode?.tailscaleVersion = report.version
        needsFastPass = false
        if episode?.firstDirect == nil { episode?.firstDirect = report.firstDirectAt }
        episode?.restuns += report.restuns; episode?.rebinds += report.rebinds
        episode?.restunSucceeded += report.restunSucceeded; episode?.rebindSucceeded += report.rebindSucceeded
        episode?.burstDirectHits += report.burstDirectHits
        episode?.rebindsSkippedHardMapping += report.rebindsSkippedHardMapping
        if report.restuns > 0 { softOpportunityUntil = nil }
        if report.timedOut { episode?.timeouts += 1 }
        if report.budgetExhausted { episode?.budgetEnds += 1 }
        episode?.updateWindows(now: scheduler.date)
        if five || retention != nil {
            let seconds = five ? 300 : retention!
            checkingFive = false; checkingRetention = nil
            if five { fiveDue = nil } else { retentionDue.removeValue(forKey: seconds) }
            let result = report.direct && report.tunnel == true ? "direct_and_tunnel" : (report.direct ? "direct_tunnel_unconfirmed" : "not_direct")
            if five { episode?.atFiveMinutes = result }
            episode?.retention[String(seconds)] = result
            emit("第\(seconds / 60)分钟复测：\(result)；这是采样验证，不代表期间无中断。")
        }
        if !watchEnabled {
            observation = nil; stable = false; fiveDue = nil; retentionDue.removeAll(); checkingRetention = nil
            status?(report.direct ? "已直连 · " + latency(report) : report.title,
                    report.direct ? "本次三次均直连；开启持续守护可验证恢复稳定性。" : report.detail, false)
            persist(); finishEpisode(reason: "单次检查完成，未开启持续观察", censored: true)
            return
        }
        if let checkpoint, var window = observation {
            if let value = report.observation { window.record(checkpoint: checkpoint, observation: value, tunnel: report.tunnel) }
            else { window.record(checkpoint: checkpoint, observation: Observation.parse("", exitCode: -1)) }
            self.checkpoint = nil
            if window.pathFailed {
                observation = nil; stable = false
                episode?.fallbackAt = scheduler.date
                if let value = episode { lastAnomaly = value }
                status?("观察期间路径退化或未确认", "保留现有连接，重新检查；不会因一次超时重绑。", false)
                persist(); schedule(after: softWindowActive ? SoftWindowPolicy.retryDelay : 10); return
            }
            observation = window
            if window.pathsComplete {
                observation = nil
                if window.complete {
                    stable = true; episode?.stableAt = scheduler.date
                    softWindowUntil = nil; softOpportunityUntil = nil
                    let env = environment; worker.async { self.budgets.stable(environment: env, now: self.scheduler.date) }
                    let slow = (report.observation?.average ?? 0) >= 100
                    status?("观察期稳定\(slow ? "，延迟偏高" : "") · " + latency(report), "15、30、60秒均确认直连，TSMP验证通过；继续守护。", !slow)
                    emit("60秒观察通过；失败退避清零，全局修复时间保留。")
                } else {
                    stable = false
                    status?("直连路径通过，隧道验证未完成", "TSMP未全部通过，尚不清除失败退避。", false)
                    // Retry a new complete observation on the next check, without repairs on direct.
                }
                persist(); schedule(after: nextRegularDelay()); return
            }
            status?("已直连，观察中 · " + latency(report), "已通过\(checkpoint)秒检查，继续观察。", false)
            persist(); scheduleObservation(); return
        }
        if report.direct {
            if observation != nil {
                status?("已直连，观察中 · " + latency(report), "追加检查通过，继续原定观察。", false)
                persist(); scheduleObservation(); return
            }
            if stable && report.tunnel == true {
                let slow = (report.observation?.average ?? 0) >= 100
                status?("已直连\(slow ? "，延迟偏高" : "") · " + latency(report), "本次三次均直连；保持现有连接。", !slow)
                persist(); schedule(after: nextRegularDelay()); return
            }
            if stable && report.tunnel != true {
                stable = false
                emit("直连路径仍在，但本次TSMP未通过，撤销稳定标记并重新观察。")
            }
            if episode?.confirmedDirect == nil { episode?.confirmedDirect = scheduler.date }
            var window = StabilityWindow(began: uptime)
            window.startTunnel(report.tunnel == true)
            observation = window
            if fiveDue == nil && episode?.atFiveMinutes == nil { fiveDue = uptime + 300 }
            if retentionDue.isEmpty && episode?.retention.isEmpty == true {
                retentionDue = [900: uptime + 900, 1800: uptime + 1800]
            }
            status?("已直连，观察中 · " + latency(report), "接下来15、30、60秒复测；可开始使用远控。", false)
            persist(); scheduleObservation(); return
        }
        if stable || observation != nil { episode?.fallbackAt = scheduler.date }
        observation = nil; stable = false
        if let value = episode { lastAnomaly = value }
        if report.tunnel == true {
            status?("连接可用，尚未确认直连", report.detail + " 可先经中继使用；短窗内继续打洞。", false)
        } else {
            status?(report.title, report.detail, false)
        }
        persist()
        // Inspect health after a failed fast session without delaying first connection discovery.
        if report.observation?.kind == .derp { queueNetcheck(version: report.version) }
        schedule(after: nextFailureDelay())
    }
    private func nextFailureDelay() -> TimeInterval {
        if softWindowActive {
            needsFastPass = true
            if var current = episode {
                current.softReentries += 1
                episode = current
            }
            return SoftWindowPolicy.retryDelay
        }
        return 60
    }
    private func latency(_ report: ProbeReport) -> String { report.observation?.average.map { String(format: "%.1f 毫秒", $0) } ?? "—" }
    private func persist() {
        guard var value = episode else { return }
        value.updateWindows(now: scheduler.date); episode = value; logs.saveEpisode(value)
    }
    private func scheduleObservation() {
        guard let window = observation, let next = StabilityWindow.checkpoints.first(where: { !window.passed.contains($0) }) else { return }
        schedule(after: max(0.1, window.began + Double(next) - uptime))
    }
    private func nextRegularDelay() -> TimeInterval {
        let deadlines = Array(retentionDue.values) + (fiveDue.map { [$0] } ?? [])
        return max(0.1, min(60, deadlines.map { $0 - uptime }.min() ?? 60))
    }
    private func queueNetcheck(version: String) {
        let env = environment
        if let last = netcheckDates[env], scheduler.date.timeIntervalSince(last) < 1800 { return }
        netcheckDates[env] = scheduler.date
        if netcheckDates.count > 20 { netcheckDates.removeValue(forKey: netcheckDates.min(by: { $0.value < $1.value })!.key) }
        // The same queue and runner are used; never overlap diagnostics with a path check.
        let token = generation
        running = true; activity?(true)
        worker.async {
            guard self.locate() != nil, !self.runner.isCancelled else {
                DispatchQueue.main.async { self.finishDiagnostic(token: token) }; return
            }
            let r = self.makeCLI(self.runner).execute(["netcheck", "--format=json"], timeout: 8)
            let diagnostic = r.succeeded ? NetworkDiagnostic(r.output) : nil
            DispatchQueue.main.async {
                if token == self.generation {
                    let summary = diagnostic?.summary ?? "网络诊断未完成；未阻止路径检查。"
                    self.emit(summary); self.episode?.networkDiagnostic = summary; self.persist()
                    if diagnostic?.varies == true {
                        self.hardMappingKnown = true
                        self.emit("已确认目标相关映射：短窗内优先出口重探测与探测，暂缓重新绑定。")
                    }
                }
                self.finishDiagnostic(token: token)
            }
        }
    }
    private func finishDiagnostic(token: Int) {
        running = false; activity?(false)
        if pending && watchEnabled && !sleeping && networkAvailable { pending = false; request(manual: false) }
        else if watchEnabled && !sleeping && networkAvailable && softWindowActive && timer == nil && !running {
            schedule(after: SoftWindowPolicy.retryDelay)
        }
    }
}
