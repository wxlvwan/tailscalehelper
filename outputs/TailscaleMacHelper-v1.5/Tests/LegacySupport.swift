import Foundation

// v1.2 behavior retained only as a historical regression fixture; not shipped in the app.
enum Decision: Equatable { case success, directSlow, peerRelay, restun, rebind, retry, stop }
func decide(_ observation: Observation, round: Int, restunUsed: Bool, rebindUsed: Bool,
            allowRebind: Bool, cooldownOK: Bool, endpoint: String, consecutiveRelayRounds: Int) -> Decision {
    if observation.stableDirect { return (observation.average ?? 0) >= 100 ? .directSlow : .success }
    if observation.kind == .peerRelay && observation.samples.count == 3 { return .peerRelay }
    if round >= 6 { return .stop }
    // Never reset a partially direct, unknown, or unresponsive path.
    if observation.kind == .derp && observation.samples.count == 3 && cooldownOK {
        if !restunUsed { return .restun }
        if allowRebind && !rebindUsed && consecutiveRelayRounds >= 3 && endpoint.isEmpty { return .rebind }
    }
    return .retry
}

struct SessionResult {
    let title: String
    let detail: String
    let kind: String
    let refreshAttempted: Bool
    let directConfirmed: Bool
}
final class DirectSession {
    let cli: CLIExecuting
    let log: (String) -> Void
    let target = "100.85.183.88"
    init(cli: CLIExecuting, log: @escaping (String) -> Void) { self.cli = cli; self.log = log }
    func run(allowRebind: Bool, cooldownOK: Bool, readOnly: Bool = false) -> SessionResult {
        let started = ProcessInfo.processInfo.systemUptime
        var restunUsed = false, rebindUsed = false, refreshAttempted = false, relayStreak = 0
        func finish(_ title: String, _ detail: String, _ kind: String = "warning", directConfirmed: Bool = false) -> SessionResult {
            log(title + "；" + detail)
            log("修复结果：\(refreshAttempted ? "已尝试" : "未执行")；直连复测：\(directConfirmed ? "通过" : "未通过或未完成")")
            return SessionResult(title: title, detail: detail, kind: kind, refreshAttempted: refreshAttempted, directConfirmed: directConfirmed)
        }
        func execute(_ args: [String], _ limit: TimeInterval) -> CommandResult {
            let remaining = 90 - (ProcessInfo.processInfo.systemUptime - started)
            guard remaining > 0 else {
                return CommandResult(output: "", error: "达到本次运行时限", exitCode: -1, timedOut: true, cancelled: cli.isCancelled)
            }
            return cli.execute(args, timeout: min(limit, remaining))
        }
        func readState() -> PeerState {
            let r = execute(["status", "--json"], 8)
            if r.cancelled { return PeerState(readiness: .invalid, endpoint: "", version: "", fingerprint: "") }
            guard r.succeeded else {
                log("读取状态失败：" + r.combined.prefix(500)); return PeerState(readiness: .invalid, endpoint: "", version: "", fingerprint: "")
            }
            let state = PeerState.parse(Data(r.output.utf8), target: target)
            log("状态：\(state.readiness.rawValue)，Tailscale \(state.version)")
            if state.readiness == .invalid { log(String(r.combined.prefix(500))) }
            return state
        }
        log("目标 WX-JSCN (\(target))；重新绑定\(allowRebind ? "允许" : "关闭")；\(readOnly ? "只读检查" : "有限重试")")
        for round in 1...6 {
            if cli.isCancelled { return finish("已停止", "Tailscale 服务保持原有状态。") }
            if ProcessInfo.processInfo.systemUptime - started > 90 { return finish("本次检查已结束", "达到 90 秒上限，尚未确认直连。") }
            let state = readState()
            if cli.isCancelled { return finish("已停止", "Tailscale 服务保持原有状态。") }
            guard state.readiness == .ready else { return finish("等待连接条件", state.explanation) }
            let ping = execute(["ping", "--c", "3", "--until-direct=false", "--timeout=2s", target], 12)
            if ping.cancelled { return finish("已停止", "Tailscale 服务保持原有状态。") }
            log(String(ping.combined.trimmingCharacters(in: .whitespacesAndNewlines).prefix(3000)))
            let observation = Observation.parse(ping.combined, exitCode: ping.timedOut ? -1 : ping.exitCode)
            let average = observation.average.map { String(format: "%.1f", $0) } ?? "—"
            log("第 \(round)/6 轮：\(observation.kind.rawValue)，回应 \(observation.samples.count)/3，平均 \(average) 毫秒。")
            if ping.timedOut { return finish("探测超时", "已停止后续修复；请查看日志中的执行记录。") }
            if ping.exitCode != 0 { return finish("探测命令未完成", "已停止后续修复；请查看日志中的执行记录。") }
            relayStreak = observation.kind == .derp && observation.samples.count == 3 ? relayStreak + 1 : 0
            let action = decide(observation, round: round, restunUsed: restunUsed, rebindUsed: rebindUsed,
                                allowRebind: allowRebind, cooldownOK: cooldownOK && !readOnly,
                                endpoint: state.endpoint, consecutiveRelayRounds: relayStreak)
            switch action {
            case .success:
                return finish("\(refreshAttempted ? "修复后已直连" : "已直连") · \(average) 毫秒", "本轮三次回应全部直连，保持当前连接。", "success", directConfirmed: true)
            case .directSlow:
                return finish("已直连，延迟仍高", "平均 \(average) 毫秒；当前路径已直连，不再刷新。", directConfirmed: true)
            case .peerRelay: return finish("当前使用专用中继", "没有将专用中继误判为直连；保持现有连接。")
            case .restun, .rebind:
                if action == .rebind {
                    // CurAddr may have changed while pinging: check immediately before rebinding.
                    let latest = readState()
                    if cli.isCancelled { return finish("已停止", "Tailscale 服务保持原有状态。") }
                    guard latest.readiness == .ready else { return finish("等待连接条件", latest.explanation) }
                    if !latest.endpoint.isEmpty {
                        log("检测到新的直连端点，跳过重新绑定。")
                        if !cli.pause(min(3, max(0, 90 - (ProcessInfo.processInfo.systemUptime - started)))) { return finish("已停止", "Tailscale 服务保持原有状态。") }
                        continue
                    }
                }
                if ProcessInfo.processInfo.systemUptime - started > 82 { return finish("本次检查已结束", "达到时限，未再刷新连接。") }
                let command = action == .restun ? "restun" : "rebind"
                if action == .restun { restunUsed = true } else { rebindUsed = true }
                refreshAttempted = true
                log(action == .restun ? "重新探测出口一次。" : "重新绑定一次，连接可能短暂波动。")
                let refresh = execute(["debug", command], 8)
                if refresh.cancelled { return finish("已停止", "Tailscale 服务保持原有状态。") }
                let output = refresh.combined.lowercased()
                if !refresh.succeeded || !refresh.error.isEmpty || output.contains("failed") || output.contains("permission denied") || output.contains("unknown command") {
                    log(String(refresh.combined.prefix(1500)))
                    return finish("刷新未完成", "命令失败、超时或权限不足；已停止，未继续重试。")
                }
                log("刷新命令已返回，继续探测以确认路径。")
            case .stop:
                return finish(refreshAttempted ? "已尝试修复，仍未直连" : "暂未恢复直连", "本次尝试结束；单位网络限制仍可能阻止直连。")
            case .retry: break
            }
            if readOnly { return finish("只读检查完成", "当前 \(observation.kind.rawValue)，平均 \(average) 毫秒；未刷新。") }
            // Unknown/empty output can mean permission or CLI errors; never spin or reset.
            if observation.samples.isEmpty || observation.kind == .unknown {
                return finish("尚未确认连接路径", "未刷新；请查看日志中的命令输出。")
            }
            let remaining = 90 - (ProcessInfo.processInfo.systemUptime - started)
            if remaining <= 0 { return finish("本次检查已结束", "达到 90 秒上限，尚未确认直连。") }
            if !cli.pause(min(5, remaining)) { return finish("已停止", "Tailscale 服务保持原有状态。") }
        }
        return finish("本次检查已结束", "尚未确认直连。")
    }
}
