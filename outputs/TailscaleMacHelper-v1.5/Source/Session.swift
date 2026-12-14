import Foundation

struct ProbeReport {
    var title: String
    var detail: String
    var readiness: Readiness
    var observation: Observation?
    var version: String
    var restuns = 0
    var rebinds = 0
    var tunnel: Bool? = nil
    var timedOut = false
    var budgetExhausted = false
    var restunSucceeded = 0
    var rebindSucceeded = 0
    var burstDirectHits = 0
    var rebindsSkippedHardMapping = 0
    var policySummary = ""
    var cancelled = false
    var firstDirectAt: Date?
    var peerFingerprint = ""
    var direct: Bool { observation?.stableDirect == true && !cancelled }
}

final class FastSession {
    let cli: CLIExecuting
    let budgets: BudgetBook
    let environment: String
    let now: () -> TimeInterval
    let date: () -> Date
    let log: (String) -> Void
    let sample: (Sample) -> Void
    let observed: (Observation) -> Void
    let ready: (PeerState) -> Void
    let target = "100.85.183.88"
    init(cli: CLIExecuting, budgets: BudgetBook, environment: String,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         date: @escaping () -> Date = { Date() }, log: @escaping (String) -> Void,
         sample: @escaping (Sample) -> Void = { _ in }, observed: @escaping (Observation) -> Void = { _ in },
         ready: @escaping (PeerState) -> Void = { _ in }) {
        self.cli = cli; self.budgets = budgets; self.environment = environment
        self.now = now; self.date = date; self.log = log; self.sample = sample; self.observed = observed; self.ready = ready
    }
    func state(timeout: TimeInterval = 8) -> PeerState {
        let r = cli.execute(["status", "--json"], timeout: timeout)
        guard r.succeeded else {
            log("读取状态失败：" + r.combined.prefix(500))
            return PeerState(readiness: .invalid, endpoint: "", version: "", fingerprint: "")
        }
        let parsed = PeerState.parse(Data(r.output.utf8), target: target)
        if parsed.readiness != .ready { log(parsed.explanation) }
        return parsed
    }
    func tunnel(timeout: TimeInterval = 5) -> Bool {
        let r = cli.execute(["ping", "--tsmp", "--c", "1", "--timeout=2s", target], timeout: timeout)
        // TSMP never proves the direct route. Require an actual TSMP reply, not just exit 0.
        let regex = try! NSRegularExpression(pattern: #"^pong from .+ via TSMP in [0-9]+(?:\.[0-9]+)?(?:ms|s)\s*$"#, options: .anchorsMatchLines)
        let replied = regex.firstMatch(in: r.output, range: NSRange(r.output.startIndex..., in: r.output)) != nil
        let lower = r.combined.lowercased()
        let good = r.succeeded && replied && r.error.isEmpty && !["timed out", "failed", "no reply", "permission denied", "clierror"].contains(where: lower.contains)
        log(good ? "TSMP 隧道探测通过（不代表直连路径）。" : "TSMP 隧道验证未完成；不据此判定 NAT 失败。")
        return good
    }
    func run(repair: Bool, softOpportunity: Bool, quick: Bool, verifyTunnel: Bool = false, preferNoRebind: Bool = false) -> ProbeReport {
        let began = now()
        var restuns = 0, rebinds = 0, relayGroups = 0
        var relaySince: TimeInterval?
        var lastObservation: Observation?
        var restunSucceeded = 0, rebindSucceeded = 0
        var burstDirectHits = 0, rebindsSkippedHardMapping = 0
        var firstDirectAt: Date?
        var current = state()
        func finish(_ title: String, _ detail: String, _ observation: Observation? = nil,
                    timedOut: Bool = false, budgetExhausted: Bool = false) -> ProbeReport {
            let value = observation ?? lastObservation
            log(title + "；" + detail)
            var report = ProbeReport(title: title, detail: detail, readiness: current.readiness,
                               observation: value, version: current.version, restuns: restuns, rebinds: rebinds,
                               timedOut: timedOut, budgetExhausted: budgetExhausted,
                               restunSucceeded: restunSucceeded, rebindSucceeded: rebindSucceeded,
                               burstDirectHits: burstDirectHits, rebindsSkippedHardMapping: rebindsSkippedHardMapping,
                               cancelled: cli.isCancelled, firstDirectAt: firstDirectAt,
                               peerFingerprint: current.fingerprint)
            if current.readiness == .ready && verifyTunnel && !cli.isCancelled && value?.stableDirect != true && now() - began <= 87 {
                report.tunnel = tunnel(timeout: min(3, 90 - (now() - began)))
                report.cancelled = cli.isCancelled
                if report.tunnel == true { report.title = "连接可用，尚未确认直连"; report.detail += " 隧道有回应，可经当前路径通信。" }
            }
            return report
        }
        guard !cli.isCancelled else { return finish("已停止", "本次检查已取消。") }
        guard current.readiness == .ready else { return finish("等待连接条件", current.explanation) }
        ready(current)
        log("开始\(quick ? "连续" : "单组")探测；Tailscale \(current.version)；\(repair ? "允许有限修复" : "仅检查")\(preferNoRebind ? "；困难映射下暂缓重绑" : "")。")
        for group in 1...(quick ? 24 : 1) {
            let remaining = 90 - (now() - began)
            guard !cli.isCancelled else { return finish("已停止", "本次检查已取消。") }
            // Do not start a full three-reply group when its command window cannot fit.
            guard remaining >= 12 else { return finish("本轮探测预算已用完", "90秒预算内未确认直连；守护会继续复查，并非命令故障。", budgetExhausted: true) }
            var candidate: Date?
            let r = cli.executeStreaming(["ping", "--c", "3", "--until-direct=false", "--timeout=2s", target],
                                         timeout: min(12, remaining)) { line in
                self.log(String(line.prefix(2000)))
                for value in Observation.parse(line, exitCode: 0).samples {
                    if value.kind == .direct && candidate == nil { candidate = self.date() }
                    self.sample(value)
                }
            }
            let obs = Observation.parse(r.combined, exitCode: r.succeeded ? 0 : -1)
            observed(obs)
            lastObservation = obs
            let avg = obs.average.map { String(format: "%.1f", $0) } ?? "—"
            log("第 \(group) 组：\(obs.kind.rawValue)，回应 \(obs.samples.count)/3，平均 \(avg) 毫秒。")
            if r.cancelled { return finish("已停止", "本次检查已取消。") }
            let lower = r.combined.lowercased()
            let fatal = ["the tailscale gui failed to start", "tailscale.clierror", "failed to load preferences", "permission denied", "unknown command"].contains(where: lower.contains)
            if !r.succeeded || !r.error.isEmpty || fatal {
                return finish("探测未完成", "命令错误或超时；本次不再修复。" + String(r.error.prefix(300)), Observation.parse(r.combined, exitCode: -1), timedOut: r.timedOut || r.combined.lowercased().contains("timed out"))
            }
            if firstDirectAt == nil { firstDirectAt = candidate }
            if obs.stableDirect {
                var report = finish("已直连，观察中 · \(avg) 毫秒", "三次回应均直连，继续验证恢复后的稳定性。", obs)
                if verifyTunnel && now() - began < 84 { report.tunnel = tunnel(timeout: min(5, 90 - (now() - began))) }
                report.cancelled = cli.isCancelled
                return report
            }
            if obs.kind == .peerRelay && obs.samples.count == 3 {
                return finish("当前使用专用中继", "保持现有路径。", obs)
            }
            if obs.kind == .unknown || obs.samples.isEmpty {
                return finish("路径未确认", "没有足够可识别的回应，本次不再修复。", obs)
            }
            let allRelay = obs.kind == .derp && obs.samples.count == 3 && !r.combined.lowercased().contains("timed out")
            if allRelay {
                relayGroups += 1
                if relaySince == nil { relaySince = now() - began }
            } else { relayGroups = 0; relaySince = nil }
            if !quick { return finish("检查完成", "当前 \(obs.kind.rawValue)，平均 \(avg) 毫秒；未修复。", obs) }
            if repair && allRelay && now() - began < 78 {
                var action: RepairAction?
                if restuns == 0 && now() - began >= 4 && budgets.allowed(.restun, environment: environment, now: date(), softOpportunity: softOpportunity, version: current.version) {
                    action = .restun
                } else if restuns > 0 && rebinds == 0 && relayGroups >= 3 && (now() - began - (relaySince ?? 0)) >= 20 && budgets.allowed(.rebind, environment: environment, now: date(), softOpportunity: false, version: current.version) {
                    if preferNoRebind {
                        rebindsSkippedHardMapping += 1
                        if rebindsSkippedHardMapping == 1 {
                            log("已确认困难映射：本轮跳过重新绑定，继续短时探测并保持可用中继。")
                        }
                    } else {
                        action = .rebind
                    }
                }
                if let action {
                    current = state(timeout: min(8, max(0.1, 90 - (now() - began))))
                    guard !cli.isCancelled else { return finish("已停止", "本次检查已取消。") }
                    guard current.readiness == .ready else { return finish("等待连接条件", current.explanation) }
                    if action == .rebind && !current.endpoint.isEmpty {
                        log("发现已有直连端点，跳过重新绑定。")
                    } else if now() - began < 82 {
                        // State may carry a new daemon version: re-evaluate before reserving.
                        guard budgets.allowed(action, environment: environment, now: date(), softOpportunity: action == .restun && softOpportunity, version: current.version) else { continue }
                        budgets.record(action, environment: environment, now: date())
                        if action == .restun { restuns += 1 } else { rebinds += 1 }
                        log(action == .restun ? "重新探测出口一次。" : "重新绑定一次，可能短暂影响本机其他连接。")
                        let refresh = cli.execute(["debug", action.rawValue], timeout: min(8, 90 - (now() - began)))
                        if refresh.cancelled { return finish("已停止", "修复命令已取消。", obs) }
                        let lower = refresh.combined.lowercased()
                        guard refresh.succeeded, refresh.error.isEmpty, !lower.contains("failed"), !lower.contains("permission denied"), !lower.contains("unknown command") else {
                            let incompatible = lower.contains("permission denied") || lower.contains("unknown command") || lower.contains("failed to load preferences")
                            if incompatible { budgets.disable(version: current.version) }
                            log(String(refresh.combined.prefix(1000)))
                            return finish("刷新未完成", incompatible ? "本版本的自动修复已暂停，继续检查；升级 Tailscale 后重新评估。" : "本次不继续修复，按冷却策略保留后续检查。", obs)
                        }
                        if action == .restun { restunSucceeded += 1 } else { rebindSucceeded += 1 }
                        if action == .restun {
                            if let hit = captureFirstDirect(began: began, firstDirectAt: &firstDirectAt) {
                                burstDirectHits += 1
                                lastObservation = hit
                                if hit.stableDirect {
                                    let avg = hit.average.map { String(format: "%.1f", $0) } ?? "—"
                                    var report = finish("已直连，观察中 · \(avg) 毫秒", "出口重探测后首包捕捉确认直连。", hit)
                                    if verifyTunnel && now() - began < 84 { report.tunnel = tunnel(timeout: min(5, 90 - (now() - began))) }
                                    report.cancelled = cli.isCancelled
                                    return report
                                }
                            }
                        } else {
                            log("修复命令返回，立即继续探测以确认路径。")
                        }
                    }
                }
            }
            // The CLI already spaces individual replies. No additional fixed 5-second sleep.
            if !cli.pause(0.05) { return finish("已停止", "本次检查已取消。") }
        }
        return finish(restuns + rebinds > 0 ? "已尝试修复，仍未确认直连" : "暂未确认直连", "本次连续探测已结束；守护开启时继续检查。", budgetExhausted: quick)
    }
    /// After restun, spend a short burst catching the first direct reply before the next three-reply group.
    private func captureFirstDirect(began: TimeInterval, firstDirectAt: inout Date?) -> Observation? {
        log("出口重探测完成，开始首包捕捉探测。")
        var last: Observation?
        for index in 1...SoftWindowPolicy.burstLimit {
            let remaining = 90 - (now() - began)
            guard remaining >= 3, !cli.isCancelled else { break }
            var candidate: Date?
            let r = cli.executeStreaming(["ping", "--c", "1", "--until-direct=false", "--timeout=1s", target],
                                         timeout: min(3, remaining)) { line in
                self.log(String(line.prefix(2000)))
                for value in Observation.parse(line, exitCode: 0).samples {
                    if value.kind == .direct && candidate == nil { candidate = self.date() }
                    self.sample(value)
                }
            }
            if r.cancelled { break }
            let obs = Observation.parse(r.combined, exitCode: r.succeeded ? 0 : -1)
            observed(obs)
            last = obs
            log("首包捕捉 \(index)/\(SoftWindowPolicy.burstLimit)：\(obs.kind.rawValue)，回应 \(obs.samples.count)。")
            if !r.succeeded || !r.error.isEmpty { break }
            if let candidate, firstDirectAt == nil { firstDirectAt = candidate }
            if obs.samples.contains(where: { $0.kind == .direct }) {
                log("首包捕捉到直连回应，立即做三次确认。")
                let confirmRemaining = 90 - (now() - began)
                guard confirmRemaining >= 12 else { return last }
                var confirmCandidate: Date?
                let confirm = cli.executeStreaming(["ping", "--c", "3", "--until-direct=false", "--timeout=2s", target],
                                                   timeout: min(12, confirmRemaining)) { line in
                    self.log(String(line.prefix(2000)))
                    for value in Observation.parse(line, exitCode: 0).samples {
                        if value.kind == .direct && confirmCandidate == nil { confirmCandidate = self.date() }
                        self.sample(value)
                    }
                }
                if confirm.cancelled { return last }
                let confirmed = Observation.parse(confirm.combined, exitCode: confirm.succeeded ? 0 : -1)
                observed(confirmed)
                if confirmCandidate != nil, firstDirectAt == nil { firstDirectAt = confirmCandidate }
                return confirmed
            }
            if !cli.pause(0.05) { break }
        }
        log("首包捕捉未确认直连，继续分组探测。")
        return last
    }
}
