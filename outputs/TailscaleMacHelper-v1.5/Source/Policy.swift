import Foundation
import Darwin

// Bound each line independently while keeping split UTF-8 sequences intact.
struct LineFramer {
    private var pending = Data()
    private var discarding = false
    private(set) var overflowed = false
    mutating func feed(_ data: Data) -> [String] {
        var lines = [String]()
        for byte in data {
            if byte == 10 {
                if !discarding { lines.append(String(decoding: pending, as: UTF8.self).trimmingCharacters(in: .newlines)) }
                pending.removeAll(keepingCapacity: true); discarding = false
            } else if !discarding {
                if pending.count < 16384 { pending.append(byte) }
                else { pending.removeAll(keepingCapacity: true); discarding = true; overflowed = true }
            }
        }
        return lines
    }
    mutating func finish() -> String? {
        defer { pending.removeAll(); discarding = false }
        return pending.isEmpty || discarding ? nil : String(decoding: pending, as: UTF8.self)
    }
}

enum RepairAction: String, Codable { case restun, rebind }
struct EnvironmentBudget: Codable {
    var touched: Date
    var failures = 0
    var lastRestun: Date?
    var lastRebind: Date?
}
struct BudgetState: Codable {
    var environments = [String: EnvironmentBudget]()
    var restuns = [Date]()
    var rebinds = [Date]()
    var disabledVersion: String?
}

final class BudgetBook {
    private(set) var state: BudgetState
    private let save: (BudgetState) -> Void
    init(state: BudgetState = BudgetState(), save: @escaping (BudgetState) -> Void = { _ in }) {
        self.state = state; self.save = save
    }
    static func load(_ defaults: UserDefaults) -> BudgetBook {
        let stored = defaults.data(forKey: "v13.budgets").flatMap { try? JSONDecoder().decode(BudgetState.self, from: $0) }
        var state = stored ?? BudgetState()
        if stored == nil, let legacy = defaults.object(forKey: "lastRefresh") as? Date {
            state.restuns = [legacy]; state.rebinds = [legacy]
            state.environments["legacy"] = EnvironmentBudget(touched: legacy, failures: defaults.integer(forKey: "repairFailures"), lastRestun: legacy, lastRebind: legacy)
        }
        return BudgetBook(state: state) { state in
            if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: "v13.budgets") }
        }
    }
    private func age(_ date: Date, now: Date) -> TimeInterval { now.timeIntervalSince(date) }
    func wait(_ action: RepairAction, environment: String, now: Date, softOpportunity: Bool, version: String) -> TimeInterval? {
        guard state.disabledVersion != version else { return nil }
        let item = state.environments[environment] ?? state.environments["legacy"]
        let events = action == .restun ? state.restuns : state.rebinds
        let floor: TimeInterval = action == .restun ? 60 : 600
        let window: TimeInterval = action == .restun ? 600 : 3600
        let cap = action == .restun ? 3 : 2
        var delay: TimeInterval = 0
        if let latest = events.max() { delay = max(delay, floor - age(latest, now: now)) }
        let recent = events.filter { age($0, now: now) < window }.sorted()
        if recent.count >= cap { delay = max(delay, window - age(recent[recent.count - cap], now: now)) }
        if !(action == .restun && softOpportunity), let item {
            let last = action == .restun ? item.lastRestun : item.lastRebind
            if let last { delay = max(delay, RepairPolicy.cooldown(failures: item.failures) - age(last, now: now)) }
        }
        return max(0, delay)
    }
    func allowed(_ action: RepairAction, environment: String, now: Date, softOpportunity: Bool, version: String) -> Bool {
        wait(action, environment: environment, now: now, softOpportunity: softOpportunity, version: version) == 0
    }
    func summary(environment: String, now: Date, softOpportunity: Bool, version: String) -> String {
        func describe(_ action: RepairAction) -> String {
            let label = action == .restun ? "出口重探测" : "重新绑定"
            guard let delay = wait(action, environment: environment, now: now, softOpportunity: softOpportunity, version: version) else { return label + "：本版本已暂停" }
            if delay == 0 { return label + "：条件满足时可用" }
            return label + "：冷却约" + String(Int(ceil(delay / 60))) + "分钟"
        }
        return describe(.restun) + "；" + describe(.rebind)
    }
    func record(_ action: RepairAction, environment: String, now: Date) {
        prune(now: now)
        var item = state.environments[environment] ?? EnvironmentBudget(touched: now)
        item.touched = now
        if action == .restun { item.lastRestun = now; state.restuns.append(now) }
        else { item.lastRebind = now; state.rebinds.append(now) }
        state.environments[environment] = item
        save(state) // Reserve before invoking a command, including failed or cancelled commands.
    }
    func failed(environment: String, now: Date) {
        var item = state.environments[environment] ?? EnvironmentBudget(touched: now)
        item.touched = now; item.failures = min(3, item.failures + 1)
        state.environments[environment] = item; prune(now: now); save(state)
    }
    func stable(environment: String, now: Date) {
        var item = state.environments[environment] ?? EnvironmentBudget(touched: now)
        item.touched = now; item.failures = 0
        state.environments[environment] = item; state.environments.removeValue(forKey: "legacy")
        prune(now: now); save(state)
    }
    func disable(version: String) { state.disabledVersion = version; save(state) }
    private func prune(now: Date) {
        state.restuns = state.restuns.filter { age($0, now: now) < 600 }
        state.rebinds = state.rebinds.filter { age($0, now: now) < 3600 }
        state.environments = state.environments.filter { age($0.value.touched, now: now) < 7 * 86400 }
        for key in state.environments.sorted(by: { $0.value.touched > $1.value.touched }).dropFirst(19).map(\.key) {
            state.environments.removeValue(forKey: key)
        }
    }
}

// Wall-clock adjustments cannot shorten a running process's cooldowns.
final class AnchoredClock {
    private let wall = Date()
    private let start = ProcessInfo.processInfo.systemUptime
    var date: Date { wall.addingTimeInterval(ProcessInfo.processInfo.systemUptime - start) }
}

protocol ScheduledTask: AnyObject { func cancel() }
protocol Scheduling: AnyObject {
    var uptime: TimeInterval { get }
    var date: Date { get }
    func after(_ seconds: TimeInterval, _ action: @escaping () -> Void) -> ScheduledTask
}
private final class TimerTask: ScheduledTask {
    var timer: Timer?
    func cancel() { timer?.invalidate(); timer = nil }
    deinit { cancel() }
}
final class LiveScheduler: Scheduling {
    private let clock = AnchoredClock()
    var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var date: Date { clock.date }
    func after(_ seconds: TimeInterval, _ action: @escaping () -> Void) -> ScheduledTask {
        let task = TimerTask()
        task.timer = Timer.scheduledTimer(withTimeInterval: max(0.1, seconds), repeats: false) { _ in action() }
        return task
    }
}

struct StabilityWindow {
    let began: TimeInterval
    private(set) var passed = Set<Int>()
    private(set) var pathFailed = false
    private(set) var tunnelStart = false
    private(set) var tunnelEnd = false
    static let checkpoints = [15, 30, 60]
    var complete: Bool { !pathFailed && passed.count == 3 && tunnelStart && tunnelEnd }
    var pathsComplete: Bool { !pathFailed && passed.count == 3 }
    mutating func record(checkpoint: Int, observation: Observation, tunnel: Bool? = nil) {
        guard Self.checkpoints.contains(checkpoint) else { return }
        if !observation.stableDirect { pathFailed = true }
        if observation.stableDirect { passed.insert(checkpoint) }
        if checkpoint == 60 { tunnelEnd = tunnel == true }
    }
    mutating func startTunnel(_ success: Bool) { tunnelStart = success }
    func next(at now: TimeInterval) -> Int? {
        Self.checkpoints.first { !passed.contains($0) && now >= began + Double($0) }
    }
}

struct Episode: Codable {
    let id: String
    let environment: String
    let observedOnline: Date
    var helperVersion = "1.5"
    var role = "mac"
    var pairHint = SoftWindowPolicy.pairHint
    var tailscaleVersion = ""
    var firstProbe: Date?
    var firstDirect: Date?
    var confirmedDirect: Date?
    var stableAt: Date?
    var fallbackAt: Date?
    var atFiveMinutes: String?
    var restuns = 0
    var rebinds = 0
    var restunSucceeded = 0
    var rebindSucceeded = 0
    var softReentries = 0
    var endpointTriggers = 0
    var burstDirectHits = 0
    var rebindsSkippedHardMapping = 0
    var triggerReason: String?
    var samples = 0
    var directSamples = 0
    var timeouts = 0
    var budgetEnds = 0
    var retention = [String: String]()
    var networkDiagnostic: String?
    var latencySum: Double = 0
    var latencyMax: Double = 0
    var latencies = [Double]()
    var finishedReason: String?
    var censored = false
    var within30: Bool? = nil
    var within60: Bool? = nil
    var within120: Bool? = nil
    mutating func add(_ observation: Observation) {
        for sample in observation.samples {
            samples += 1; if sample.kind == .direct { directSamples += 1 }
            latencySum += sample.milliseconds; latencyMax = max(latencyMax, sample.milliseconds)
            if latencies.count < 512 { latencies.append(sample.milliseconds) }
        }
    }
    mutating func updateWindows(now: Date) {
        let elapsed = now.timeIntervalSince(observedOnline)
        for seconds in [30, 60, 120] {
            let result: Bool?
            if let firstDirect { result = firstDirect.timeIntervalSince(observedOnline) <= Double(seconds) }
            else { result = elapsed >= Double(seconds) ? false : nil }
            switch seconds { case 30: within30 = result; case 60: within60 = result; default: within120 = result }
        }
    }
    var median: Double? {
        guard !latencies.isEmpty else { return nil }
        let values = latencies.sorted(), m = values.count / 2
        return values.count % 2 == 1 ? values[m] : (values[m - 1] + values[m]) / 2
    }
}

// Used across every app copy of v1.3 and later; ownership is released by the kernel on exit.
final class InstanceLease {
    private var descriptor: Int32 = -1
    init?(url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        descriptor = Darwin.open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            if descriptor >= 0 { Darwin.close(descriptor) }; return nil
        }
    }
    deinit { if descriptor >= 0 { flock(descriptor, LOCK_UN); Darwin.close(descriptor) } }
}

struct NetworkDiagnostic {
    let varies: Bool?
    let ipv6: Bool?
    let udp: Bool?
    let addresses: [String]
    let endpointCount: Int
    init?(_ output: String) {
        guard let json = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any], json["UDP"] is Bool else { return nil }
        varies = json["MappingVariesByDestIP"] as? Bool; ipv6 = json["IPv6"] as? Bool; udp = json["UDP"] as? Bool
        let counters = json["GlobalV4Counters"] as? [String: Any] ?? [:]
        let endpoints = counters.keys.filter { isEndpoint($0) }
        addresses = Array(Set(endpoints.compactMap { $0.split(separator: ":").first.map(String.init) })).sorted()
        endpointCount = endpoints.count
    }
    var summary: String {
        let count = addresses.isEmpty ? "本轮未返回出口地址计数" : "本轮出口IPv4 \(addresses.count)个、端点\(endpointCount)个"
        let mapping = varies == true ? "映射随目标变化，直连可能反复；优先检查公网可达性/IPv6" : (varies == false ? "本轮未发现目标相关映射" : "映射特征未知")
        return "UDP=\(udp == true ? "可用" : "未确认")；IPv6=\(ipv6 == true ? "可用" : "未确认")；" + count + "；" + mapping + "（不等于入站端口已验证可达）"
    }
}
