import Foundation
setbuf(stdout, nil)

var passed = 0
func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    guard condition() else { fputs("FAIL: \(name)\n", stderr); exit(1) }
    passed += 1; print("PASS: \(name)")
}
func reply(_ path: String, count: Int = 3, ms: Int = 9) -> String {
    (0..<count).map { _ in "pong from wx-jscn (100.85.183.88) via \(path) in \(ms)ms" }.joined(separator: "\n")
}
func result(_ text: String, code: Int32 = 0, timedOut: Bool = false, cancelled: Bool = false, error: String = "") -> CommandResult {
    CommandResult(output: text, error: error, exitCode: code, timedOut: timedOut, cancelled: cancelled)
}
func stateJSON(_ online: Bool = true, endpoint: String = "", backend: String = "Running",
               peerAddrs: [String] = [], selfAddrs: [String] = []) -> String {
    let json: [String: Any] = [
        "Version": "test-1.104", "BackendState": backend, "TailscaleIPs": ["100.73.5.118"],
        "Self": ["Addrs": selfAddrs],
        "Peer": ["key": ["TailscaleIPs": ["100.85.183.88"], "Online": online, "CurAddr": endpoint, "Addrs": peerAddrs]]
    ]
    return String(data: try! JSONSerialization.data(withJSONObject: json), encoding: .utf8)!
}
let direct = reply("153.35.182.131:3993"), relay = reply("DERP(sfo)")
let tsmp = result("pong from wx-jscn (100.85.183.88) via TSMP in 8ms\n")
let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

final class VirtualTask: ScheduledTask {
    let deadline: TimeInterval
    let action: () -> Void
    var cancelled = false
    init(_ deadline: TimeInterval, _ action: @escaping () -> Void) { self.deadline = deadline; self.action = action }
    func cancel() { cancelled = true }
}
final class VirtualScheduler: Scheduling {
    private let lock = NSLock()
    private var time: TimeInterval = 0
    var tasks = [VirtualTask]()
    var uptime: TimeInterval { lock.lock(); defer { lock.unlock() }; return time }
    var date: Date { baseDate.addingTimeInterval(uptime) }
    func elapse(_ seconds: TimeInterval) { lock.lock(); time += seconds; lock.unlock() }
    func after(_ seconds: TimeInterval, _ action: @escaping () -> Void) -> ScheduledTask {
        let task = VirtualTask(uptime + max(0.1, seconds), action); tasks.append(task); return task
    }
    func advance(_ seconds: TimeInterval) {
        elapse(seconds)
        let due = tasks.filter { !$0.cancelled && $0.deadline <= uptime }
        for task in due { task.cancelled = true; task.action() }
    }
    var nextDelay: TimeInterval? { tasks.filter { !$0.cancelled }.map { $0.deadline - uptime }.min() }
}
final class ScriptCLI: CLIExecuting {
    var runner: CommandRunner?
    var cancelled = false
    var isCancelled: Bool { cancelled || runner?.isCancelled == true }
    let clock: VirtualScheduler
    var states: [CommandResult]
    var probes: [CommandResult]
    var tunnelResult = tsmp
    var refresh = result("")
    var calls = [[String]]()
    var pauses = [Double]()
    var refreshAt = [Double]()
    var beforeReply: (() -> Void)?
    init(clock: VirtualScheduler, states: [CommandResult] = [result(stateJSON())], probes: [CommandResult] = [result(direct)]) {
        self.clock = clock; self.states = states; self.probes = probes
    }
    func execute(_ args: [String], timeout: TimeInterval) -> CommandResult {
        calls.append(args)
        if isCancelled { return result("", code: -1, cancelled: true) }
        clock.elapse(0.1)
        switch args[0] {
        case "status": return states.count > 1 ? states.removeFirst() : states[0]
        case "debug": refreshAt.append(clock.uptime); return refresh
        case "netcheck": return result(#"{"UDP":true,"MappingVariesByDestIP":true}"#)
        default:
            if args.contains("--tsmp") { return tunnelResult }
            // Single-reply burst probes should be cheap; three-reply groups keep the old cadence.
            if args.contains("--c") && args.contains("1") { clock.elapse(0.4) }
            else { clock.elapse(3.8) }
            return probes.count > 1 ? probes.removeFirst() : probes[0]
        }
    }
    func executeStreaming(_ args: [String], timeout: TimeInterval, onLine: @escaping (String) -> Void) -> CommandResult {
        beforeReply?()
        let r = execute(args, timeout: timeout)
        r.output.split(separator: "\n").forEach { onLine(String($0)) }
        return r
    }
    func pause(_ seconds: TimeInterval) -> Bool { pauses.append(seconds); clock.elapse(seconds); return !isCancelled }
    var debug: [String] { calls.filter { $0.first == "debug" }.map { $0[1] } }
    var probeCount: Int { calls.filter { $0.first == "ping" && !$0.contains("--tsmp") }.count }
}
func run(_ cli: ScriptCLI, book: BudgetBook = BudgetBook(), repair: Bool = true, quick: Bool = true, tunnel: Bool = false, env: String = "A", preferNoRebind: Bool = false) -> ProbeReport {
    FastSession(cli: cli, budgets: book, environment: env, now: { cli.clock.uptime }, date: { cli.clock.date }, log: { _ in }).run(repair: repair, softOpportunity: true, quick: quick, verifyTunnel: tunnel, preferNoRebind: preferNoRebind)
}

var frame = LineFramer()
let utf = Data("第一行\n第二行".utf8)
check(frame.feed(utf.prefix(2)).isEmpty, "split UTF8 waits for full line")
check(frame.feed(utf.dropFirst(2)) == ["第一行"] && frame.finish() == "第二行", "stream framing preserves UTF8 and final tail")
var oversized = LineFramer()
_ = oversized.feed(Data(repeating: 65, count: 20000))
check(oversized.feed(Data("\nok\n".utf8)) == ["ok"] && oversized.overflowed, "oversized line discarded without poisoning next line")

let book = BudgetBook()
check(book.allowed(.restun, environment: "A", now: baseDate, softOpportunity: false, version: "v"), "fresh environment permits soft repair")
book.record(.restun, environment: "A", now: baseDate)
book.failed(environment: "A", now: baseDate)
check(!book.allowed(.restun, environment: "B", now: baseDate.addingTimeInterval(59), softOpportunity: true, version: "v"), "new environment cannot bypass global restun floor")
check(book.allowed(.restun, environment: "A", now: baseDate.addingTimeInterval(60), softOpportunity: true, version: "v"), "online transition permits bounded soft recovery")
check(!book.allowed(.restun, environment: "A", now: baseDate.addingTimeInterval(60), softOpportunity: false, version: "v"), "ordinary repair respects environment cooldown")
book.record(.restun, environment: "B", now: baseDate.addingTimeInterval(60))
book.record(.restun, environment: "C", now: baseDate.addingTimeInterval(120))
check(!book.allowed(.restun, environment: "D", now: baseDate.addingTimeInterval(300), softOpportunity: true, version: "v"), "soft repair limited to three per ten minutes across networks")
book.record(.rebind, environment: "A", now: baseDate)
check(!book.allowed(.rebind, environment: "B", now: baseDate.addingTimeInterval(599), softOpportunity: true, version: "v"), "rebind global floor survives environment switch")
book.record(.rebind, environment: "B", now: baseDate.addingTimeInterval(600))
check(!book.allowed(.rebind, environment: "C", now: baseDate.addingTimeInterval(1800), softOpportunity: false, version: "v"), "rebind capped at twice per hour")
check(!book.allowed(.rebind, environment: "C", now: baseDate.addingTimeInterval(-10000), softOpportunity: false, version: "v"), "clock rollback cannot bypass cooldown")
let restored = BudgetBook(state: try! JSONDecoder().decode(BudgetState.self, from: JSONEncoder().encode(book.state)))
check(!restored.allowed(.rebind, environment: "Z", now: baseDate.addingTimeInterval(1800), softOpportunity: false, version: "v"), "restart retains global limit")
book.stable(environment: "A", now: baseDate.addingTimeInterval(1800))
check(book.state.environments["A"]?.failures == 0 && book.state.rebinds.count == 2, "stable observation clears failures and retains global repair events")
book.disable(version: "old")
check(!book.allowed(.restun, environment: "Z", now: baseDate.addingTimeInterval(10000), softOpportunity: true, version: "old") && book.allowed(.restun, environment: "Z", now: baseDate.addingTimeInterval(10000), softOpportunity: true, version: "new"), "incompatible repair disabled only for affected daemon version")
let namespace = "test.directhelper." + UUID().uuidString
let defaults = UserDefaults(suiteName: namespace)!
defer { defaults.removePersistentDomain(forName: namespace) }
defaults.set(baseDate, forKey: "lastRefresh"); defaults.set(3, forKey: "repairFailures")
let migrated = BudgetBook.load(defaults)
check(!migrated.allowed(.rebind, environment: "new", now: baseDate.addingTimeInterval(700), softOpportunity: false, version: "v"), "legacy failure cooldown preserved on migration")
migrated.record(.restun, environment: "A", now: baseDate)
check(BudgetBook.load(defaults).state.restuns.count == 2, "budget reservation persisted before commands")
let bounded = BudgetBook()
for i in 0..<30 { bounded.record(.restun, environment: "\(i)", now: baseDate.addingTimeInterval(Double(i))) }
check(bounded.state.environments.count <= 20, "network history bounded")

let c1 = ScriptCLI(clock: VirtualScheduler())
check(run(c1).direct && c1.debug.isEmpty, "fast session preserves existing direct path")
let c2 = ScriptCLI(clock: VirtualScheduler(), probes: [result(relay), result(relay), result(direct)])
let r2 = run(c2)
check(r2.direct && c2.debug == ["restun"], "restun recovery verified by subsequent probes")
check(c2.pauses.allSatisfy { $0 < 1 }, "no fixed five-second gap between probe groups")
check((c2.refreshAt.first ?? 0) >= 4, "initial relay given discovery grace before restun")
let c3 = ScriptCLI(clock: VirtualScheduler(), probes: [result(relay)])
let r3 = run(c3)
check(!r3.direct && c3.debug == ["restun", "rebind"], "persistent relay bounded to one restun and one rebind")
check(c3.refreshAt.count == 2 && c3.refreshAt[1] >= 24, "rebind waits for sustained relay instead of early reset")
check(c3.clock.uptime < 96 && c3.probeCount <= 24, "continuous discovery preserves ninety-second budget and command cap")
let mixed = reply("153.35.182.131:3993", count: 1) + "\n" + reply("DERP(sfo)", count: 2)
let cm = ScriptCLI(clock: VirtualScheduler(), probes: [result(mixed)])
_ = run(cm)
check(cm.debug.isEmpty, "mixed route never reset")
let cp = ScriptCLI(clock: VirtualScheduler(), probes: [result(reply("peer-relay(100.70.1.1:4444)"))])
check(!run(cp).direct && cp.debug.isEmpty, "peer relay preserved and never called direct")
let co = ScriptCLI(clock: VirtualScheduler(), states: [result(stateJSON(false))])
check(run(co).readiness == .offline && co.probeCount == 0 && co.debug.isEmpty, "offline skips all network probes and repairs")
let ce = ScriptCLI(clock: VirtualScheduler(), states: [result("The Tailscale GUI failed to start: Tailscale.CLIError error 3")])
check(run(ce).readiness == .cliStartupFailure && ce.debug.isEmpty, "Finder startup regression remains protected")
let timeoutCLI = ScriptCLI(clock: VirtualScheduler(), probes: [result("", code: -1, timedOut: true)])
check(run(timeoutCLI).timedOut && timeoutCLI.debug.isEmpty, "timeout never triggers repair")
let badExit = ScriptCLI(clock: VirtualScheduler(), probes: [result(direct, code: 1)])
let badExitReport = run(badExit)
check(!badExitReport.direct && badExitReport.firstDirectAt == nil, "streamed direct samples not committed after command failure")
let badText = ScriptCLI(clock: VirtualScheduler(), probes: [result(direct + "\nFailed to load preferences.")])
let badTextReport = run(badText)
check(!badTextReport.direct && badTextReport.firstDirectAt == nil && badText.debug.isEmpty, "exit-zero error text invalidates streamed direct evidence")
let partial = ScriptCLI(clock: VirtualScheduler(), probes: [result(reply("DERP(sfo)", count: 2))])
_ = run(partial)
check(partial.debug.isEmpty, "partial relay group cannot justify repair")
let ro = ScriptCLI(clock: VirtualScheduler(), probes: [result(relay)])
_ = run(ro, repair: false, quick: false)
check(ro.debug.isEmpty && ro.probeCount == 1, "read-only check remains one nonmutating group")
let endpoint = ScriptCLI(clock: VirtualScheduler(), states: [result(stateJSON()), result(stateJSON()), result(stateJSON(endpoint: "1.1.1.1:41641"))], probes: [result(relay)])
_ = run(endpoint)
check(endpoint.debug == ["restun"], "fresh endpoint suppresses rebind")
let permissionCLI = ScriptCLI(clock: VirtualScheduler(), probes: [result(relay)])
permissionCLI.refresh = result("permission denied", code: 1)
let denyBook = BudgetBook()
_ = run(permissionCLI, book: denyBook)
check(permissionCLI.debug.count == 1 && denyBook.state.disabledVersion == "test-1.104", "repair failure stops escalation and disables failing version")
let ts = ScriptCLI(clock: VirtualScheduler())
check(run(ts, tunnel: true).tunnel == true, "TSMP tests actual tunnel reply")
let tsBad = ScriptCLI(clock: VirtualScheduler())
tsBad.tunnelResult = result("Failed to load preferences.")
let tsBadReport = run(tsBad, tunnel: true)
check(tsBadReport.direct && tsBadReport.tunnel == false, "failed TSMP neither proves tunnel nor erases direct route evidence")
let transientCLI = ScriptCLI(clock: VirtualScheduler(), probes: [result(relay)])
transientCLI.refresh = result("", code: -1, timedOut: true)
let transientBook = BudgetBook()
_ = run(transientCLI, book: transientBook)
check(transientBook.state.disabledVersion == nil && transientCLI.debug.count == 1, "transient repair timeout does not disable a whole daemon version")

var window = StabilityWindow(began: 10)
window.startTunnel(true)
let directObs = Observation.parse(direct, exitCode: 0)
check(window.next(at: 24.9) == nil && window.next(at: 25) == 15, "stability waits for scheduled fifteen seconds")
window.record(checkpoint: 15, observation: directObs)
window.record(checkpoint: 30, observation: directObs)
check(!window.complete, "two successful checkpoints cannot claim stable")
window.record(checkpoint: 60, observation: directObs, tunnel: true)
check(window.complete, "three checkpoints and both tunnel checks confirm observation")
var degraded = StabilityWindow(began: 0)
degraded.startTunnel(true); degraded.record(checkpoint: 15, observation: Observation.parse(relay, exitCode: 0))
degraded.record(checkpoint: 30, observation: directObs); degraded.record(checkpoint: 60, observation: directObs, tunnel: true)
check(!degraded.complete, "transient fallback cannot later count as uninterrupted stable window")

let temp = FileManager.default.temporaryDirectory.appendingPathComponent("directhelper-tests-" + UUID().uuidString)
try! FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temp) }
let logsRoot = temp.appendingPathComponent("logs")
let logNow = Date()
try! FileManager.default.createDirectory(at: logsRoot, withIntermediateDirectories: true)
func seed(_ name: String, bytes: Int = 20, age: Double = 0) -> URL {
    let file = logsRoot.appendingPathComponent(name)
    try! Data(repeating: 65, count: bytes).write(to: file)
    try! FileManager.default.setAttributes([.modificationDate: logNow.addingTimeInterval(-age)], ofItemAtPath: file.path)
    return file
}
let expired = seed("run_20260101_010000_AAAAAA.log", age: 8 * 86400)
let unrelated = seed("run_my_personal_notes.log", age: 20 * 86400)
let outside = temp.appendingPathComponent("outside.log"); try! Data("keep".utf8).write(to: outside)
let link = logsRoot.appendingPathComponent("run_20260101_010000_BBBBBB.log")
try! FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
let logStore = LogStore(directory: logsRoot, fileLimit: 512, rawLimit: 1500, summaryLimit: 12000, now: { logNow })
logStore.cleanup()
check(!FileManager.default.fileExists(atPath: expired.path), "age-based cleanup removes only expired helper logs")
check(FileManager.default.fileExists(atPath: unrelated.path), "cleanup preserves unrelated similarly named files")
check((try! String(contentsOf: outside, encoding: .utf8)) == "keep" && FileManager.default.fileExists(atPath: link.path), "cleanup never follows symlinks")
for i in 0..<12 { logStore.append("\(i) " + String(repeating: "x", count: 120)) }
logStore.flush(); logStore.cleanup()
let rawFiles = try! FileManager.default.contentsOfDirectory(at: logsRoot, includingPropertiesForKeys: [.fileSizeKey]).filter { $0.lastPathComponent.hasPrefix("daily_") }
check(rawFiles.count > 1 && rawFiles.allSatisfy { (try! $0.resourceValues(forKeys: [.fileSizeKey])).fileSize! <= 512 }, "daily logs rotate at bounded file size")
let totalRaw = rawFiles.reduce(0) { $0 + (try! $1.resourceValues(forKeys: [.fileSizeKey])).fileSize! }
check(totalRaw <= 2012 && FileManager.default.fileExists(atPath: logStore.active!.path), "capacity cleanup protects bounded active file")
var episode = Episode(id: UUID().uuidString, environment: "anon", observedOnline: baseDate)
episode.updateWindows(now: baseDate.addingTimeInterval(60))
check(episode.within30 == false && episode.within60 == false && episode.within120 == nil, "connection windows distinguish elapsed failures and unknown future")
episode.firstDirect = baseDate.addingTimeInterval(42); episode.updateWindows(now: baseDate.addingTimeInterval(61))
check(episode.within30 == false && episode.within60 == true && episode.within120 == true, "first direct time attributed to one online event")
episode.add(directObs)
check(episode.median == 9 && episode.directSamples == 3, "structured statistics preserve observed path and sample median")
logStore.saveEpisode(episode)
check(FileManager.default.fileExists(atPath: logsRoot.appendingPathComponent("episode_\(episode.id).json").path), "episode saved as structured local summary")
let export = temp.appendingPathComponent("export")
try! logStore.export(to: export, since: baseDate.addingTimeInterval(-86400), episode: episode)
check(FileManager.default.fileExists(atPath: export.appendingPathComponent("说明.txt").path) && !FileManager.default.fileExists(atPath: export.appendingPathComponent(link.lastPathComponent).path), "export contains diagnostics and excludes symlinks")
let rootLink = temp.appendingPathComponent("log-link"); try! FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: logsRoot)
var rootError = false
let linkedStore = LogStore(directory: rootLink); linkedStore.onError = { _ in rootError = true }; linkedStore.cleanup()
check(rootError, "symlink log root refused")
let leaseURL = temp.appendingPathComponent("instance.lock")
var lease: InstanceLease? = InstanceLease(url: leaseURL)
check(lease != nil && InstanceLease(url: leaseURL) == nil, "single instance lock rejects second owner")
lease = nil
check(InstanceLease(url: leaseURL) != nil, "single instance lock released after owner ends")
check(NetworkIdentity.key(components: ["b", "a"], salt: "s") == NetworkIdentity.key(components: ["a", "b"], salt: "s") && NetworkIdentity.key(components: ["a"], salt: "s") != NetworkIdentity.key(components: ["a"], salt: "t"), "network identity stable across callback ordering and salted locally")

func spin(until condition: () -> Bool, seconds: Double = 3) {
    let end = Date().addingTimeInterval(seconds)
    while !condition() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    check(condition(), "asynchronous coordinator reaches expected state")
}
let coordinatorClock = VirtualScheduler()
let coordinatorCLI = ScriptCLI(clock: coordinatorClock)
let coordinatorBook = BudgetBook()
coordinatorBook.failed(environment: "network-A", now: baseDate)
let coordinationLogs = LogStore(directory: temp.appendingPathComponent("coordinator"), now: { coordinatorClock.date })
let controller = ConnectionCoordinator(logs: coordinationLogs, defaults: defaults, scheduler: coordinatorClock, budgets: coordinatorBook, locate: { "/fake" }, makeCLI: { runner in coordinatorCLI.runner = runner; return coordinatorCLI })
var titles = [String](), active = false
controller.status = { title, _, _ in titles.append(title) }; controller.activity = { active = $0 }
controller.network(available: true, key: "network-A"); controller.setWatch(true)
spin(until: { !active && titles.last?.contains("已直连，观察中") == true })
check(coordinatorBook.state.environments["network-A"]?.failures == 1, "initial direct does not prematurely reset failure budget")
let originalDelay = coordinatorClock.nextDelay!
controller.manual()
spin(until: { !active && titles.last?.contains("已直连，观察中") == true })
check(coordinatorClock.nextDelay! < originalDelay, "manual check during observation preserves original checkpoint time")
coordinatorClock.advance(coordinatorClock.nextDelay! + 0.01)
spin(until: { !active && titles.last?.contains("已直连，观察中") == true })
coordinatorClock.advance(coordinatorClock.nextDelay! + 0.01)
spin(until: { !active && titles.last?.contains("已直连，观察中") == true })
coordinatorClock.advance(coordinatorClock.nextDelay! + 0.01)
spin(until: { !active && titles.last?.contains("观察期稳定") == true })
check(coordinatorCLI.debug.isEmpty, "stability observation never repairs an already direct path")
controller.sleep()
check(titles.last?.contains("睡眠前状态已过期") == true && coordinatorClock.nextDelay == nil, "sleep invalidates green state and pending timers")
controller.wake(); controller.network(available: true, key: "network-A")
controller.stop(); coordinatorClock.advance(500)
check(titles.last?.contains("已停止") == true && coordinatorClock.nextDelay == nil, "stop cancels wake and all deferred observation work")

let offlineClock = VirtualScheduler(), offlineCLI = ScriptCLI(clock: VirtualScheduler())
let offlineController = ConnectionCoordinator(logs: coordinationLogs, defaults: defaults, scheduler: offlineClock, locate: { "/fake" }, makeCLI: { runner in offlineCLI.runner = runner; return offlineCLI })
offlineCLI.states = [result(stateJSON(false))]
var offlineActive = false
offlineController.activity = { offlineActive = $0 }
offlineController.network(available: true, key: "A"); offlineController.setWatch(true)
spin(until: { !offlineActive && offlineClock.nextDelay != nil })
check(abs(offlineClock.nextDelay! - 10) < 0.1 && offlineCLI.probeCount == 0, "offline uses ten-second local status polling without pings")
offlineController.stop()

// A network change while a child is still finishing must not reset its cancellation
// latch or let the old result replace the new environment's state.
let raceClock = VirtualScheduler(), raceCLI = ScriptCLI(clock: VirtualScheduler())
let raceLogs = LogStore(directory: temp.appendingPathComponent("race"))
let race = ConnectionCoordinator(logs: raceLogs, defaults: defaults, scheduler: raceClock, locate: { "/fake" }, makeCLI: { runner in raceCLI.runner = runner; return raceCLI })
let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
raceCLI.beforeReply = { raceCLI.beforeReply = nil; entered.signal(); _ = release.wait(timeout: .now() + 3) }
var enteredOnce = false, raceActive = false, raceTitles = [String]()
race.status = { title, _, _ in raceTitles.append(title) }; race.activity = { raceActive = $0 }
race.network(available: true, key: "old-network"); race.setWatch(true)
spin(until: { if !enteredOnce { enteredOnce = entered.wait(timeout: .now()) == .success }; return enteredOnce })
race.sleep(); race.wake(); race.network(available: true, key: "new-network")
release.signal()
spin(until: { !raceActive && raceTitles.last?.contains("已直连，观察中") == true })
let raceEntries = try! FileManager.default.contentsOfDirectory(at: temp.appendingPathComponent("race"), includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
let raceObjects = raceEntries.compactMap { try? JSONSerialization.jsonObject(with: Data(contentsOf: $0)) as? [String: Any] }
check(raceObjects.contains { ($0["environment"] as? String) == "old-network" && ($0["censored"] as? Bool) == true }, "network transition censors old episode")
check(raceObjects.contains { ($0["environment"] as? String) == "new-network" && $0["confirmedDirect"] != nil }, "fresh session proceeds after cancelled old child exits")
race.stop()

let restartClock = VirtualScheduler(); restartClock.elapse(700)
let restartCLI = ScriptCLI(clock: restartClock, probes: [result(relay)])
var previousBudget = BudgetState()
previousBudget.environments["same-network"] = EnvironmentBudget(touched: baseDate, failures: 3, lastRestun: baseDate, lastRebind: baseDate)
previousBudget.restuns = [baseDate]; previousBudget.rebinds = [baseDate]
defaults.set("same-network", forKey: "v13.lastEnvironment"); defaults.set(false, forKey: "v13.peerWasOffline")
let restart = ConnectionCoordinator(logs: coordinationLogs, defaults: defaults, scheduler: restartClock, budgets: BudgetBook(state: previousBudget), locate: { "/fake" }, makeCLI: { runner in restartCLI.runner = runner; return restartCLI })
var restartActive = false
restart.activity = { restartActive = $0 }; restart.network(available: true, key: "same-network"); restart.setWatch(true)
spin(until: { !restartActive && restartClock.nextDelay != nil })
check(restartCLI.debug.isEmpty, "app restart on same network does not create a fake soft-recovery opportunity")
check(restartCLI.probeCount == 1, "cooldown periodic check does not repeat a ninety-second fast session")
restart.stop()

let disabledClock = VirtualScheduler(), disabledCLI = ScriptCLI(clock: VirtualScheduler(), probes: [result(relay)])
let disabledBook = BudgetBook(); disabledBook.disable(version: "test-1.104")
defaults.set("same-network", forKey: "v13.lastEnvironment"); defaults.set(false, forKey: "v13.peerWasOffline")
let disabled = ConnectionCoordinator(logs: coordinationLogs, defaults: defaults, scheduler: disabledClock, budgets: disabledBook, locate: { "/fake" }, makeCLI: { runner in disabledCLI.runner = runner; return disabledCLI })
var disabledActive = false
disabled.activity = { disabledActive = $0 }; disabled.network(available: true, key: "same-network"); disabled.setWatch(true)
spin(until: { !disabledActive && disabledClock.nextDelay != nil })
check(disabledCLI.debug.isEmpty && disabledCLI.probeCount == 1, "known incompatible version stays in short checks instead of repeated fast sessions")
disabled.stop()

let onceClock = VirtualScheduler(), onceCLI = ScriptCLI(clock: VirtualScheduler())
let once = ConnectionCoordinator(logs: coordinationLogs, defaults: defaults, scheduler: onceClock, locate: { "/fake" }, makeCLI: { runner in onceCLI.runner = runner; return onceCLI })
var onceActive = false, onceTitle = ""
once.activity = { onceActive = $0 }; once.status = { title, _, _ in onceTitle = title }
once.network(available: true, key: "single"); once.manual()
spin(until: { !onceActive && onceTitle.hasPrefix("已直连 ·") })
check(onceClock.nextDelay == nil, "watch off leaves no hidden stability timers after manual check")
once.stop()

let streamRunner = CommandRunner()
var streamedBeforeExit = false
let streamStart = Date()
let streamResult = streamRunner.run("/bin/sh", ["-c", "printf 'first\\n'; sleep 0.3; printf 'last\\n'"], timeout: 2, onLine: { line in
    if line == "first" { streamedBeforeExit = Date().timeIntervalSince(streamStart) < 0.25 }
})
check(streamResult.succeeded && streamedBeforeExit, "actual child output reaches callback before command exits")
let overflowing = streamRunner.run("/usr/bin/head", ["-c", "3000000", "/dev/zero"], timeout: 2, onLine: { _ in })
check(!overflowing.succeeded && overflowing.output.utf8.count <= 1_048_576 && overflowing.error.contains("超过上限"), "oversized actual command output bounded and failed closed")

let stderrCLI = ScriptCLI(clock: VirtualScheduler(), probes: [result(direct, error: "unexpected warning")])
check(!run(stderrCLI).direct, "stderr on exit-zero command cannot be reported as confirmed direct")
// v1.4 regressions use the production policy, WAN parser, session and coordinator.
check(r3.budgetExhausted && !r3.timedOut && r3.observation?.kind == .derp, "session budget end retains path evidence and is not a command timeout")
check(r3.restunSucceeded == 1 && r3.rebindSucceeded == 1, "action reports separate command successes from reserved attempts")
let relayTunnelCLI = ScriptCLI(clock: VirtualScheduler(), probes: [result(relay)])
let relayTunnelReport = run(relayTunnelCLI, repair: false, quick: false, tunnel: true)
check(!relayTunnelReport.direct && relayTunnelReport.tunnel == true && relayTunnelReport.title.contains("连接可用"), "relayed route can prove tunnel usability without claiming direct")
check(transientCLI.debug.count == 1 && transientBook.state.restuns.count == 1, "failed refresh still consumes a reservation")
let waitBook = BudgetBook()
waitBook.record(.restun, environment: "net", now: baseDate); waitBook.failed(environment: "net", now: baseDate)
check(waitBook.wait(.restun, environment: "net", now: baseDate.addingTimeInterval(30), softOpportunity: true, version: "v") == 30, "soft WAN opportunity still shows global sixty-second floor")
check(waitBook.wait(.restun, environment: "net", now: baseDate.addingTimeInterval(30), softOpportunity: false, version: "v") == 570, "displayed ordinary cooldown matches enforced failure backoff")
waitBook.disable(version: "bad")
check(waitBook.wait(.rebind, environment: "net", now: baseDate, softOpportunity: true, version: "bad") == nil, "disabled action is not represented as a countdown")

let linkRows: [[String: Any]] = [["InterfaceName": "utun9", "Router": "198.18.0.1", "Addresses": ["198.18.0.2"]], ["InterfaceName": "en1", "Router": "192.168.1.1", "Addresses": ["192.168.1.104"]]]
check(RouterLink.from(services: linkRows, primary: "en1") == RouterLink(interface: "en1", local: "192.168.1.104", gateway: "192.168.1.1"), "WAN discovery selects physical service gateway and excludes virtual proxy interfaces")
var wanTracker = WANChangeTracker()
check(!wanTracker.observe("102.21.224.180", now: 0) && wanTracker.baseline == "102.21.224.180", "initial WAN observation establishes baseline without repair")
check(!wanTracker.observe("102.21.224.181", now: 60) && wanTracker.confirming, "single changed WAN sample is insufficient")
check(!wanTracker.observe(nil, now: 70) && !wanTracker.confirming, "router timeout interrupts candidate confirmation and never signals change")
check(!wanTracker.observe("102.21.224.181", now: 80) && !wanTracker.observe("102.21.224.181", now: 85), "two samples too close do not confirm a WAN change")
check(wanTracker.observe("102.21.224.181", now: 90) && !wanTracker.confirming, "two spaced successful observations confirm WAN change once")
check(!wanTracker.observe("102.21.224.181", now: 150), "unchanged WAN never repeatedly grants recovery")
check(!wanTracker.observe("0.0.0.0", now: 200) && !wanTracker.observe("127.0.0.1", now: 210), "invalid disconnected and loopback WAN values cannot trigger repairs")
check(RouterXML.localURL("http://evil.example/device.xml", gateway: "192.168.1.1") == nil && RouterXML.localURL("http://user:pass@192.168.1.1/a", gateway: "192.168.1.1") == nil, "router fetch refuses external hosts and credentials")
check(RouterXML.localURL("/upnp/control/WANIPConn1", gateway: "192.168.1.1", base: URL(string: "http://192.168.1.1:1900/igd.xml")!)?.port == 1900, "relative router control URL preserves discovered port")
check(RouterXML.localURL("https://192.168.1.1/a", gateway: "192.168.1.1") == nil, "unsupported router scheme fails closed")
let descriptor = Data("<root><device><serviceList><service><serviceType>urn:schemas-upnp-org:service:WANPPPConnection:1</serviceType><controlURL>/upnp/wan</controlURL></service></serviceList></device></root>".utf8)
check(RouterXML.parse(descriptor)?.services.first?.0 == "urn:schemas-upnp-org:service:WANPPPConnection:1", "WAN PPP and IP services parsed without router-model hardcoding")
let soap = Data("<s:Envelope xmlns:s='http://schemas.xmlsoap.org/soap/envelope/'><s:Body><u:GetExternalIPAddressResponse xmlns:u='urn:schemas-upnp-org:service:WANIPConnection:1'><NewExternalIPAddress>102.21.224.180</NewExternalIPAddress></u:GetExternalIPAddressResponse></s:Body></s:Envelope>".utf8)
check(RouterXML.parse(soap)?.externalIP == "102.21.224.180", "namespaced SOAP external address read without login")
check(RouterXML.parse(Data("<!DOCTYPE root [<!ENTITY x SYSTEM 'file:///etc/passwd'>]><root>&x;</root>".utf8)) == nil && RouterXML.parse(Data(repeating: 65, count: 131073)) == nil, "router XML rejects entities and oversized bodies")
let diag = NetworkDiagnostic(#"{"UDP":true,"IPv6":false,"MappingVariesByDestIP":true,"GlobalV4Counters":{"122.97.1.1:41641":1,"122.97.1.1:5000":1,"122.97.2.2:5001":2,"invalid":1}}"#)!
check(diag.addresses.count == 2 && diag.endpointCount == 3 && diag.summary.contains("映射随目标变化"), "diagnostic counts valid unique egress IPs separately from ports")
check(NetworkDiagnostic(#"{"UDP":true,"MappingVariesByDestIP":true}"#)!.summary.contains("未返回") && NetworkDiagnostic("bad json") == nil, "missing counters and failed diagnostics never invent egress information")

let wanClock = VirtualScheduler(); wanClock.elapse(700)
let wanCLI = ScriptCLI(clock: wanClock, probes: [result(relay)])
var wanState = BudgetState()
wanState.environments["same-WAN-network"] = EnvironmentBudget(touched: baseDate, failures: 3, lastRestun: baseDate, lastRebind: baseDate)
wanState.restuns = [baseDate]; wanState.rebinds = [baseDate]
let wanBook = BudgetBook(state: wanState)
defaults.set("same-WAN-network", forKey: "v13.lastEnvironment"); defaults.set(false, forKey: "v13.peerWasOffline")
let wanController = ConnectionCoordinator(logs: coordinationLogs, defaults: defaults, scheduler: wanClock, budgets: wanBook, locate: { "/fake" }, makeCLI: { runner in wanCLI.runner = runner; return wanCLI })
var wanActive = false, policyText = ""
wanController.activity = { wanActive = $0 }; wanController.repairStatus = { policyText = $0 }
wanController.network(available: true, key: "same-WAN-network"); wanController.setWatch(true)
spin(until: { !wanActive && wanClock.nextDelay != nil })
check(wanCLI.debug.isEmpty, "ordinary same-network check retains sixty-minute backoff")
wanController.wanChanged()
spin(until: { !wanActive && wanCLI.debug.count == 1 && wanClock.nextDelay != nil })
check(wanCLI.debug == ["restun"] && wanBook.state.environments["same-WAN-network"]?.failures == 3, "confirmed WAN change permits soft restun but preserves environment and rebind backoff")
check(policyText.contains("调用1次、命令成功1次") && policyText.contains("冷却约"), "UI summary exposes real action attempts successes and remaining cooldown")
wanController.stop(); let stoppedCalls = wanCLI.calls.count
wanController.wanChanged(); wanClock.advance(500)
check(wanCLI.calls.count == stoppedCalls, "WAN callbacks after stop cannot restart probing")

let longClock = VirtualScheduler(), longCLI = ScriptCLI(clock: VirtualScheduler())
let longLogs = LogStore(directory: temp.appendingPathComponent("long-observation"))
let longController = ConnectionCoordinator(logs: longLogs, defaults: defaults, scheduler: longClock, locate: { "/fake" }, makeCLI: { runner in longCLI.runner = runner; return longCLI })
var longActive = false, longTitle = "", longGreen = false
longController.activity = { longActive = $0 }; longController.status = { title, _, green in longTitle = title; longGreen = green }
longController.network(available: true, key: "long"); longController.setWatch(true)
spin(until: { !longActive && longClock.nextDelay != nil })
func advanceLong() {
    longClock.advance(max(0.1, longClock.nextDelay ?? 60) + 0.01)
    spin(until: { !longActive && longClock.nextDelay != nil })
}
for _ in 0..<3 { advanceLong() }
check(longGreen && longTitle.contains("观察期稳定"), "long observation reaches stable state only after full first minute")
while longClock.uptime < 300 { advanceLong() }
let longFiles = try! FileManager.default.contentsOfDirectory(at: temp.appendingPathComponent("long-observation"), includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
check(!longFiles.isEmpty, "long observation writes an episode for retention verification")
func longEpisode() -> [String: Any] { try! JSONSerialization.jsonObject(with: Data(contentsOf: longFiles[0])) as! [String: Any] }
check(longEpisode()["atFiveMinutes"] as? String == "direct_and_tunnel", "five-minute check verifies both path and TSMP")
longCLI.tunnelResult = result("timeout", code: 1); advanceLong()
check(!longGreen && longTitle.contains("观察中") && longCLI.debug.isEmpty, "later TSMP failure revokes stable green without rebind on direct path")
longCLI.tunnelResult = tsmp
for _ in 0..<8 { advanceLong() }
while longClock.uptime < 1800 { advanceLong() }
let retentionResults = longEpisode()["retention"] as? [String: String] ?? [:]
check(retentionResults["900"] == "direct_and_tunnel" && retentionResults["1800"] == "direct_and_tunnel", "fifteen and thirty-minute retention checkpoints persisted")
check(longCLI.debug.isEmpty, "all long-term direct observations preserve the existing path")
longController.stop()

// v1.5: soft-window reentry, endpoint churn, restun first-packet burst, hard-mapping rebind deferral.
let fpReady = PeerState.parse(Data(stateJSON(endpoint: "1.2.3.4:41641", peerAddrs: ["9.9.9.9:1"], selfAddrs: ["8.8.8.8:41641"]).utf8), target: "100.85.183.88")
let fpChanged = PeerState.parse(Data(stateJSON(endpoint: "1.2.3.4:41641", peerAddrs: ["9.9.9.9:2"], selfAddrs: ["8.8.8.8:41641"]).utf8), target: "100.85.183.88")
check(!fpReady.fingerprint.isEmpty && fpReady.fingerprint != fpChanged.fingerprint, "endpoint fingerprint changes when peer advertised addresses churn")
check(SoftWindowPolicy.retryDelay == 12 && SoftWindowPolicy.burstLimit == 4, "soft-window timing constants stay explicit")

let burstCLI = ScriptCLI(clock: VirtualScheduler(), probes: [result(relay), result(reply("DERP(sfo)", count: 1)), result(reply("153.35.182.131:3993", count: 1)), result(direct)])
let burstReport = run(burstCLI)
check(burstReport.direct && burstCLI.debug == ["restun"] && burstReport.burstDirectHits == 1, "restun burst captures first direct and confirms with a three-reply group")
check(burstCLI.calls.contains { $0.first == "ping" && $0.contains("--c") && $0.contains("1") }, "burst uses single-reply probes after restun")

let hardCLI = ScriptCLI(clock: VirtualScheduler(), probes: [result(relay)])
let hardReport = run(hardCLI, preferNoRebind: true)
check(!hardReport.direct && hardCLI.debug == ["restun"] && hardReport.rebindsSkippedHardMapping >= 1, "hard mapping skips rebind while still allowing restun")

let softClock = VirtualScheduler(); softClock.elapse(700)
let softCLI = ScriptCLI(clock: softClock, probes: [result(direct)])
var softState = BudgetState()
softState.environments["soft-net"] = EnvironmentBudget(touched: baseDate, failures: 3, lastRestun: baseDate, lastRebind: baseDate)
softState.restuns = [baseDate]; softState.rebinds = [baseDate]
let softBook = BudgetBook(state: softState)
defaults.set("soft-net", forKey: "v13.lastEnvironment"); defaults.set(false, forKey: "v13.peerWasOffline")
let softController = ConnectionCoordinator(logs: coordinationLogs, defaults: defaults, scheduler: softClock, budgets: softBook, locate: { "/fake" }, makeCLI: { runner in softCLI.runner = runner; return softCLI })
var softActive = false
softController.activity = { softActive = $0 }
softController.network(available: true, key: "soft-net"); softController.setWatch(true)
spin(until: { !softActive && softClock.nextDelay != nil })
check(softCLI.debug.isEmpty, "initial direct path does not spend soft-window repairs")
softCLI.probes = [result(relay)]
softController.wanChanged()
spin(until: { !softActive && softCLI.debug.count >= 1 && softClock.nextDelay != nil })
check(abs(softClock.nextDelay! - SoftWindowPolicy.retryDelay) < 0.2, "soft window retries about twelve seconds after a failed fast session")
softController.stop()

let churnClock = VirtualScheduler(); churnClock.elapse(700)
let churnCLI = ScriptCLI(clock: churnClock, states: [
    result(stateJSON(peerAddrs: ["1.1.1.1:1000"], selfAddrs: ["2.2.2.2:41641"])), // status-only baseline
    result(stateJSON(peerAddrs: ["1.1.1.1:1000"], selfAddrs: ["2.2.2.2:41641"])), // first full session
    result(stateJSON(peerAddrs: ["1.1.1.1:2000"], selfAddrs: ["2.2.2.2:41641"]))  // churn appears here
], probes: [result(relay)])
var churnState = BudgetState()
churnState.environments["churn-net"] = EnvironmentBudget(touched: baseDate, failures: 3, lastRestun: baseDate, lastRebind: baseDate)
churnState.restuns = [baseDate]; churnState.rebinds = [baseDate]
let churnBook = BudgetBook(state: churnState)
defaults.set("churn-net", forKey: "v13.lastEnvironment"); defaults.set(false, forKey: "v13.peerWasOffline")
let churnController = ConnectionCoordinator(logs: coordinationLogs, defaults: defaults, scheduler: churnClock, budgets: churnBook, locate: { "/fake" }, makeCLI: { runner in churnCLI.runner = runner; return churnCLI })
var churnActive = false
churnController.activity = { churnActive = $0 }
churnController.network(available: true, key: "churn-net"); churnController.setWatch(true)
spin(until: { !churnActive && churnClock.nextDelay != nil })
check(churnCLI.debug.isEmpty, "first relay sample only establishes endpoint baseline")
churnClock.advance(churnClock.nextDelay! + 0.01)
spin(until: { !churnActive && churnClock.nextDelay != nil })
check(churnCLI.debug.isEmpty, "fingerprint change is observed after the session that first sees the new endpoints")
churnClock.advance(churnClock.nextDelay! + 0.01)
spin(until: { !churnActive && churnCLI.debug.contains("restun") && churnClock.nextDelay != nil })
check(churnCLI.debug.first == "restun" && churnBook.state.environments["churn-net"]?.failures == 3, "endpoint fingerprint churn grants soft restun without clearing failure history")
churnController.stop()

var aligned = Episode(id: "align", environment: "A", observedOnline: baseDate)
check(aligned.helperVersion == "1.5" && aligned.role == "mac" && aligned.pairHint == "mac-v1.5+windows-v1.3", "mac episodes expose dual-end alignment fields")

print("ALL \(passed) UPGRADE CHECKS PASSED")

