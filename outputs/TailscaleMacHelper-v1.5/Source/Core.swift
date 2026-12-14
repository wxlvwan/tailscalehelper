import Foundation
import Darwin

enum PathKind: String { case direct, derp, peerRelay, mixed, unknown, unreachable }
struct Sample {
    let kind: PathKind
    let path: String
    let milliseconds: Double
}
struct Observation {
    let samples: [Sample]
    let kind: PathKind
    let stableDirect: Bool
    var average: Double? {
        samples.isEmpty ? nil : samples.map(\.milliseconds).reduce(0, +) / Double(samples.count)
    }
    static func parse(_ text: String, exitCode: Int32) -> Observation {
        let regex = try! NSRegularExpression(pattern: #"^pong from .+ via (.+) in ([0-9]+(?:\.[0-9]+)?)(ms|s)\s*$"#)
        var samples = [Sample]()
        for line in text.components(separatedBy: .newlines) {
            let ns = line as NSString
            guard let m = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                  let value = Double(ns.substring(with: m.range(at: 2))) else { continue }
            let path = ns.substring(with: m.range(at: 1))
            let kind: PathKind
            if path.hasPrefix("DERP("), path.hasSuffix(")") { kind = .derp }
            else if path.hasPrefix("peer-relay("), path.hasSuffix(")") { kind = .peerRelay }
            else if isEndpoint(path) { kind = .direct }
            else { kind = .unknown }
            samples.append(Sample(kind: kind, path: path, milliseconds: value * (ns.substring(with: m.range(at: 3)) == "s" ? 1000 : 1)))
        }
        let kinds = Set(samples.map { $0.kind.rawValue })
        let kind: PathKind = samples.isEmpty ? .unreachable : (kinds.count == 1 ? samples[0].kind : .mixed)
        let lower = text.lowercased()
        let errors = ["timed out", "no reply", "the tailscale gui failed to start", "tailscale.clierror", "failed to load preferences", "permission denied", "unknown command"]
        let stable = exitCode == 0 && samples.count == 3 && kind == .direct && !errors.contains(where: lower.contains)
        return Observation(samples: samples, kind: kind, stableDirect: stable)
    }
}

func isEndpoint(_ text: String) -> Bool {
    let host: String
    let portText: String
    if text.hasPrefix("["), let split = text.range(of: "]:") {
        host = String(text[text.index(after: text.startIndex)..<split.lowerBound])
        portText = String(text[split.upperBound...])
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return false }
    } else {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        host = String(parts[0]); portText = String(parts[1])
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return false }
    }
    guard let port = Int(portText), (1...65535).contains(port) else { return false }
    return true
}

enum Readiness: String { case ready, offline, missingPeer, selfTarget, loginRequired, disconnected, starting, invalid, cliStartupFailure, cliPermissionFailure }
struct PeerState {
    let readiness: Readiness
    let endpoint: String
    let version: String
    /// Stable view of self/peer advertised addresses used only to detect churn, never as a reachability proof.
    let fingerprint: String
    static func parse(_ data: Data, target: String) -> PeerState {
        let text = String(data: data, encoding: .utf8) ?? ""
        if text.contains("The Tailscale GUI failed to start") || text.contains("Tailscale.CLIError error 3") {
            return PeerState(readiness: .cliStartupFailure, endpoint: "", version: "", fingerprint: "")
        }
        if text.contains("Failed to load preferences") {
            return PeerState(readiness: .cliPermissionFailure, endpoint: "", version: "", fingerprint: "")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return PeerState(readiness: .invalid, endpoint: "", version: "", fingerprint: "")
        }
        let version = json["Version"] as? String ?? "未知"
        let selfAddrs = ((json["Self"] as? [String: Any])?["Addrs"] as? [String] ?? []).filter(isEndpoint).sorted()
        func result(_ readiness: Readiness, _ endpoint: String = "", peerAddrs: [String] = []) -> PeerState {
            let fingerprint = endpointSignature(endpoint: endpoint, peerAddrs: peerAddrs, selfAddrs: selfAddrs)
            return PeerState(readiness: readiness, endpoint: endpoint, version: version, fingerprint: fingerprint)
        }
        let backend = json["BackendState"] as? String ?? ""
        if backend == "NeedsLogin" || backend == "NeedsMachineAuth" { return result(.loginRequired) }
        if backend == "Stopped" { return result(.disconnected) }
        guard backend == "Running" else { return result(.starting) }
        if (json["TailscaleIPs"] as? [String] ?? []).contains(target) { return result(.selfTarget) }
        guard let peers = json["Peer"] as? [String: Any],
              let peer = peers.values.compactMap({ $0 as? [String: Any] }).first(where: {
                  ($0["TailscaleIPs"] as? [String] ?? []).contains(target)
              }) else { return result(.missingPeer) }
        guard let online = peer["Online"] as? Bool else { return result(.starting) }
        if !online { return result(.offline) }
        let endpoint = peer["CurAddr"] as? String ?? ""
        let peerAddrs = (peer["Addrs"] as? [String] ?? []).filter(isEndpoint).sorted()
        return result(.ready, endpoint, peerAddrs: peerAddrs)
    }
    static func endpointSignature(endpoint: String, peerAddrs: [String], selfAddrs: [String]) -> String {
        let parts = ["cur=" + endpoint, "peer=" + peerAddrs.joined(separator: ","), "self=" + selfAddrs.joined(separator: ",")]
        return parts.joined(separator: "|")
    }
    var explanation: String {
        switch readiness {
        case .ready: return "WX-JSCN 在线"
        case .offline: return "WX-JSCN 离线，等待它上线后再检查。"
        case .missingPeer: return "当前账号中没有找到 WX-JSCN，请检查 Tailscale 登录账号。"
        case .selfTarget: return "目标地址是本机，已停止。"
        case .loginRequired: return "请先在 Tailscale 中完成登录或设备审批。"
        case .disconnected: return "本机 Tailscale 未连接，请先连接。"
        case .starting: return "Tailscale 正在准备，稍后再试。"
        case .invalid: return "无法读取 Tailscale 状态；可能是命令权限或输出格式问题，未刷新连接。"
        case .cliStartupFailure: return "检测命令未能启动；这是本机命令调用问题，尚未检查网络，也未修复连接。请确认正在使用 1.2 或更新版本。"
        case .cliPermissionFailure: return "检测命令无法读取 Tailscale 设置；这是本机访问问题，尚未检查网络。请保留日志，不要反复刷新连接。"
        }
    }
}

struct RepairPolicy {
    static func automaticRepairEnabled(saved: Bool?) -> Bool { saved ?? true }
    static func cooldown(failures: Int) -> TimeInterval {
        failures < 2 ? 600 : (failures == 2 ? 1800 : 3600)
    }
    static func nextFailureCount(previous: Int, attempted: Bool, directConfirmed: Bool) -> Int {
        if directConfirmed { return 0 }
        return attempted ? min(max(previous, 0) + 1, 3) : previous
    }
}

/// Dense discovery after WAN/peer/endpoint events. Does not relax global repair caps.
enum SoftWindowPolicy {
    static let duration: TimeInterval = 120
    static let retryDelay: TimeInterval = 12
    static let burstLimit = 4
    static let pairHint = "mac-v1.5+windows-v1.3"
}

struct CommandResult {
    let output: String
    let error: String
    let exitCode: Int32
    let timedOut: Bool
    let cancelled: Bool
    var combined: String { output + (error.isEmpty ? "" : "\n" + error) }
    var succeeded: Bool { exitCode == 0 && !timedOut && !cancelled }
}

// Output goes to temporary files, avoiding pipe-buffer deadlocks. A watchdog
// bounds every child; cancellation affects only this helper's CLI process.
final class CommandRunner {
    private let lock = NSLock()
    private var active: Process?
    private var stopped = false
    func reset() { lock.lock(); stopped = false; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func cancel() {
        lock.lock(); stopped = true; let process = active; lock.unlock()
        if let process { terminate(process) }
    }
    private func terminate(_ process: Process) {
        if process.isRunning { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
    }
    func run(_ executable: String, _ args: [String], timeout: TimeInterval, environment: [String: String]? = nil,
             onLine: ((String) -> Void)? = nil) -> CommandResult {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TailscaleDirectHelper-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let out = root.appendingPathComponent("stdout"), err = root.appendingPathComponent("stderr")
            FileManager.default.createFile(atPath: out.path, contents: nil)
            FileManager.default.createFile(atPath: err.path, contents: nil)
            let outHandle = try FileHandle(forWritingTo: out), errHandle = try FileHandle(forWritingTo: err)
            defer { try? outHandle.close(); try? errHandle.close() }
            let reader = try FileHandle(forReadingFrom: out)
            defer { try? reader.close() }
            var framer = LineFramer()
            var streamedBytes = 0
            func drain() {
                guard let onLine else { return }
                while let data = try? reader.read(upToCount: 65536), !data.isEmpty {
                    streamedBytes += data.count
                    guard streamedBytes <= 1_048_576 else { return }
                    for line in framer.feed(data) { onLine(line) }
                }
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable); process.arguments = args
            process.environment = environment
            process.standardOutput = outHandle; process.standardError = errHandle
            process.standardInput = FileHandle.nullDevice
            lock.lock()
            if stopped { lock.unlock(); return CommandResult(output: "", error: "", exitCode: -1, timedOut: false, cancelled: true) }
            do { try process.run(); active = process; lock.unlock() }
            catch { lock.unlock(); throw error }
            let start = ProcessInfo.processInfo.systemUptime
            var timedOut = false
            var outputOverflow = false
            while process.isRunning {
                drain()
                let outSize = (try? out.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let errSize = (try? err.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if outSize > 1_048_576 || errSize > 1_048_576 || framer.overflowed {
                    outputOverflow = true; terminate(process); break
                }
                if isCancelled { terminate(process); break }
                if ProcessInfo.processInfo.systemUptime - start >= timeout {
                    timedOut = true; terminate(process); break
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            process.waitUntilExit()
            drain()
            if let onLine, let line = framer.finish() { onLine(line) }
            lock.lock(); active = nil; let cancelled = stopped; lock.unlock()
            let outputData = try Data(contentsOf: out), errorData = try Data(contentsOf: err)
            let overflow = outputOverflow || outputData.count > 1_048_576 || errorData.count > 1_048_576 || framer.overflowed
            return CommandResult(output: String(decoding: outputData.prefix(1_048_576), as: UTF8.self),
                                 error: String(decoding: errorData.prefix(1_048_576), as: UTF8.self) + (overflow ? "\n命令输出超过上限" : ""),
                                 exitCode: overflow ? -1 : process.terminationStatus, timedOut: timedOut, cancelled: cancelled)
        } catch {
            return CommandResult(output: "", error: error.localizedDescription, exitCode: -1, timedOut: false, cancelled: isCancelled)
        }
    }
    func pause(_ seconds: TimeInterval) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < end {
            if isCancelled { return false }; Thread.sleep(forTimeInterval: 0.1)
        }
        return !isCancelled
    }
}

protocol CLIExecuting: AnyObject {
    var isCancelled: Bool { get }
    func execute(_ args: [String], timeout: TimeInterval) -> CommandResult
    func pause(_ seconds: TimeInterval) -> Bool
    func executeStreaming(_ args: [String], timeout: TimeInterval, onLine: @escaping (String) -> Void) -> CommandResult
}
extension CLIExecuting {
    func executeStreaming(_ args: [String], timeout: TimeInterval, onLine: @escaping (String) -> Void) -> CommandResult {
        let result = execute(args, timeout: timeout)
        result.output.components(separatedBy: .newlines).filter { !$0.isEmpty }.forEach(onLine)
        return result
    }
}
final class TailscaleCLI: CLIExecuting {
    let runner: CommandRunner
    let executable: String
    init(executable: String, runner: CommandRunner) { self.executable = executable; self.runner = runner }
    var isCancelled: Bool { runner.isCancelled }
    static func commandEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = base
        // The macOS app binary otherwise guesses GUI/CLI mode from terminal variables.
        environment["TAILSCALE_BE_CLI"] = "1"
        return environment
    }
    func execute(_ args: [String], timeout: TimeInterval) -> CommandResult {
        runner.run(executable, args, timeout: timeout, environment: Self.commandEnvironment())
    }
    func executeStreaming(_ args: [String], timeout: TimeInterval, onLine: @escaping (String) -> Void) -> CommandResult {
        runner.run(executable, args, timeout: timeout, environment: Self.commandEnvironment(), onLine: onLine)
    }
    func pause(_ seconds: TimeInterval) -> Bool { runner.pause(seconds) }
    static func locate() -> String? {
        ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

