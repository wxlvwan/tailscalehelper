import Foundation

var passed = 0
func check(_ value: @autoclosure () -> Bool, _ name: String) {
    if !value() { fputs("FAIL: \(name)\n", stderr); exit(1) }
    passed += 1; print("PASS: \(name)")
}
func pings(_ paths: [String], _ durations: [String] = ["7ms", "6ms", "81ms"]) -> String {
    zip(paths, durations).map { "pong from wx-jscn (100.85.183.88) via \($0.0) in \($0.1)" }.joined(separator: "\n")
}
let directText = pings(Array(repeating: "153.35.182.131:3993", count: 3))
let relayText = pings(Array(repeating: "DERP(hkg)", count: 3), ["335ms", "332ms", "1.411s"])
let direct = Observation.parse(directText, exitCode: 0)
let derp = Observation.parse(relayText, exitCode: 0)
check(direct.stableDirect && direct.kind == .direct, "three valid direct samples")
check(abs((direct.average ?? 0) - 31.333) < 0.01, "latency average")
check(derp.kind == .derp && abs((derp.average ?? 0) - 692.666) < 0.01, "relay and seconds conversion")
check(!Observation.parse(directText, exitCode: 1).stableDirect, "nonzero exit never direct success")
check(!Observation.parse(directText + "\ntimed out", exitCode: 0).stableDirect, "timeout text never direct success")
check(!Observation.parse(pings(["1.2.3.4:1"]), exitCode: 0).stableDirect, "partial sample not success")
check(Observation.parse(pings(["1.2.3.4:1", "DERP(hkg)", "1.2.3.4:1"]), exitCode: 0).kind == .mixed, "mixed route")
check(Observation.parse("Failed to load preferences.", exitCode: 0).kind == .unreachable, "exit zero preferences error")
check(isEndpoint("[fd00::1]:41641") && !isEndpoint("[not-ip]:41641"), "IPv6 endpoint validation")
check(!isEndpoint("999.1.1.1:3") && !isEndpoint("1.1.1.1:99999") && !isEndpoint("example.com:443"), "reject non-IP/invalid port")
let peerRelay = Observation.parse(pings(Array(repeating: "peer-relay(100.70.1.1:4444)", count: 3)), exitCode: 0)
check(peerRelay.kind == .peerRelay && !peerRelay.stableDirect, "peer relay distinct")
func decision(_ obs: Observation, round: Int = 1, restun: Bool = false, rebind: Bool = false, allow: Bool = false, cooldown: Bool = true, endpoint: String = "", streak: Int? = nil) -> Decision {
    decide(obs, round: round, restunUsed: restun, rebindUsed: rebind, allowRebind: allow, cooldownOK: cooldown, endpoint: endpoint, consecutiveRelayRounds: streak ?? round)
}
check(decision(direct) == .success, "direct never refreshed")
check(decision(derp) == .restun, "relay allows one restun")
check(decision(derp, round: 3, restun: true) == .retry, "rebind off by default")
check(decision(derp, round: 2, restun: true, allow: true) == .retry, "rebind waits for three rounds")
check(decision(derp, round: 3, restun: true, allow: true) == .rebind, "explicit rebind after three rounds")
check(decision(derp, round: 4, restun: true, allow: true, streak: 1) == .retry, "rebind requires consecutive relay rounds")
check(decision(derp, round: 3, restun: true, allow: true, endpoint: "1.2.3.4:1") == .retry, "endpoint suppresses rebind")
check(decision(derp, cooldown: false) == .retry, "cooldown suppresses refresh")
check(decision(derp, round: 6, allow: true) == .stop, "six rounds bounded")
check(decision(peerRelay) == .peerRelay, "no reset on peer relay")
let slow = Observation.parse(pings(Array(repeating: "1.2.3.4:1", count: 3), ["150ms", "200ms", "250ms"]), exitCode: 0)
check(decision(slow) == .directSlow, "slow direct not reset")

func status(_ online: Bool = true, endpoint: String = "", backend: String = "Running", own: [String] = ["100.73.5.118"]) -> String {
    let json: [String: Any] = ["Version": "test", "BackendState": backend, "TailscaleIPs": own,
        "Peer": ["key": ["TailscaleIPs": ["100.85.183.88"], "Online": online, "CurAddr": endpoint]]]
    return String(data: try! JSONSerialization.data(withJSONObject: json), encoding: .utf8)!
}
func state(_ text: String) -> PeerState { PeerState.parse(Data(text.utf8), target: "100.85.183.88") }
check(state(status()).readiness == .ready, "online readiness")
check(state(status(false)).readiness == .offline, "offline readiness")
check(state(status(backend: "NeedsLogin")).readiness == .loginRequired, "login required")
check(state(status(backend: "Stopped")).readiness == .disconnected, "disconnected")
check(state(status(own: ["100.85.183.88"])).readiness == .selfTarget, "self-target prevented")
check(state("not JSON").readiness == .invalid, "bad JSON safe stop")
check(state("Failed to load preferences.").readiness == .cliPermissionFailure, "preferences failure distinct from network error")
let reportedFailure = "The Tailscale GUI failed to start: The operation couldn’t be completed. (Tailscale.CLIError error 3.)"
check(state(reportedFailure).readiness == .cliStartupFailure, "reported GUI startup error classified accurately")
check(state(#"{"BackendState":"Running","Peer":{}}"#).readiness == .missingPeer, "missing peer")

func result(_ text: String, code: Int32 = 0, err: String = "", timedOut: Bool = false) -> CommandResult {
    CommandResult(output: text, error: err, exitCode: code, timedOut: timedOut, cancelled: false)
}
final class MockCLI: CLIExecuting {
    var isCancelled = false
    var calls = [[String]]()
    var statuses: [CommandResult]
    var probes: [CommandResult]
    var refresh = result("")
    init(statuses: [CommandResult] = [result(status())], probes: [CommandResult]) { self.statuses = statuses; self.probes = probes }
    func execute(_ args: [String], timeout: TimeInterval) -> CommandResult {
        calls.append(args)
        if args[0] == "status" { return statuses.count > 1 ? statuses.removeFirst() : statuses[0] }
        if args[0] == "ping" { return probes.count > 1 ? probes.removeFirst() : probes[0] }
        return refresh
    }
    func pause(_ seconds: TimeInterval) -> Bool { !isCancelled }
    var debugCalls: [String] { calls.filter { $0.first == "debug" }.map { $0[1] } }
}
func run(_ mock: MockCLI, allow: Bool = false, cooldown: Bool = true, readOnly: Bool = false) -> SessionResult {
    DirectSession(cli: mock, log: { _ in }).run(allowRebind: allow, cooldownOK: cooldown, readOnly: readOnly)
}
let liveDirect = MockCLI(probes: [result(directText)])
check(run(liveDirect).kind == "success" && liveDirect.debugCalls.isEmpty, "session direct makes no mutation")
let offline = MockCLI(statuses: [result(status(false))], probes: [result(relayText)])
_ = run(offline, allow: true)
check(offline.calls.count == 1 && offline.debugCalls.isEmpty, "offline skips probing and refresh")
let prefs = MockCLI(statuses: [result("Failed to load preferences.")], probes: [result(relayText)])
_ = run(prefs, allow: true)
check(prefs.calls.count == 1, "exit-zero preferences failure stops session")
let guiFailure = MockCLI(statuses: [result(reportedFailure)], probes: [result(relayText)])
let guiFailureResult = run(guiFailure, allow: true)
check(guiFailure.calls.count == 1 && !guiFailureResult.refreshAttempted && guiFailureResult.detail.contains("尚未检查网络"), "reported log never mistaken for NAT repair failure")
let persistentRelay = MockCLI(probes: [result(relayText)])
let persistentResult = run(persistentRelay, allow: true)
check(persistentRelay.debugCalls == ["restun", "rebind"], "relay at most one restun and rebind")
check(persistentRelay.calls.filter { $0[0] == "ping" }.count == 6 && persistentResult.kind != "success", "refresh success not direct success")
let defaultRelay = MockCLI(probes: [result(relayText)])
_ = run(defaultRelay)
check(defaultRelay.debugCalls == ["restun"], "default session only restun")
let recovered = MockCLI(probes: [result(relayText), result(directText)])
let recoveredResult = run(recovered)
check(recoveredResult.kind == "success" && recovered.debugCalls == ["restun"] && recoveredResult.directConfirmed, "recovery rechecked after refresh")
check(recoveredResult.title.contains("修复后已直连"), "repaired result distinguished from existing direct")
let readOnly = MockCLI(probes: [result(relayText)])
_ = run(readOnly, allow: true, readOnly: true)
check(readOnly.debugCalls.isEmpty && readOnly.calls.filter { $0[0] == "ping" }.count == 1, "check-only never mutates")
let cooldown = MockCLI(probes: [result(relayText)])
_ = run(cooldown, allow: true, cooldown: false)
check(cooldown.debugCalls.isEmpty, "cooldown session never mutates")
let newEndpoint = MockCLI(statuses: [result(status()), result(status()), result(status()), result(status(endpoint: "1.2.3.4:1"))], probes: [result(relayText)])
_ = run(newEndpoint, allow: true)
check(newEndpoint.debugCalls == ["restun"], "fresh status before rebind protects new endpoint")
let permission = MockCLI(probes: [result(relayText)])
permission.refresh = result("Failed to load preferences.")
check(run(permission, allow: true).title == "刷新未完成" && permission.debugCalls.count == 1, "refresh permission error halts")
let badPing = MockCLI(probes: [result(relayText, code: 1)])
_ = run(badPing, allow: true)
check(badPing.debugCalls.isEmpty, "nonzero ping exit suppresses refresh")
let timeout = MockCLI(probes: [result("", timedOut: true)])
_ = run(timeout, allow: true)
check(timeout.debugCalls.isEmpty, "timeout suppresses refresh")

check(RepairPolicy.automaticRepairEnabled(saved: nil), "automatic repair enabled by default")
check(!RepairPolicy.automaticRepairEnabled(saved: false), "explicit repair opt-out persists")
check(RepairPolicy.cooldown(failures: 0) == 600 && RepairPolicy.cooldown(failures: 1) == 600, "initial repair interval ten minutes")
check(RepairPolicy.cooldown(failures: 2) == 1800 && RepairPolicy.cooldown(failures: 3) == 3600, "repeat failures back off to thirty and sixty minutes")
check(RepairPolicy.nextFailureCount(previous: 3, attempted: false, directConfirmed: true) == 0, "confirmed direct resets failure backoff")
check(RepairPolicy.nextFailureCount(previous: 2, attempted: false, directConfirmed: false) == 2, "read-only check does not inflate failure count")
check(RepairPolicy.nextFailureCount(previous: 3, attempted: true, directConfirmed: false) == 3, "failure backoff capped")
let rebindRecovery = MockCLI(probes: [result(relayText), result(relayText), result(relayText), result(directText)])
let afterRebind = run(rebindRecovery, allow: true)
check(afterRebind.directConfirmed && rebindRecovery.debugCalls == ["restun", "rebind"], "automatic repair escalates and verifies direct")
let slowRecovery = MockCLI(probes: [result(relayText), result(pings(Array(repeating: "1.2.3.4:1", count: 3), ["150ms", "200ms", "250ms"]))])
check(run(slowRecovery, allow: true).directConfirmed, "slow direct counts as direct for backoff reset")
let mixedText = pings(["1.2.3.4:1", "DERP(hkg)", "1.2.3.4:1"])
let interruptedStreak = MockCLI(probes: [result(relayText), result(relayText), result(mixedText), result(relayText), result(relayText), result(relayText)])
_ = run(interruptedStreak, allow: true)
check(interruptedStreak.debugCalls == ["restun"], "mixed route interrupts relay streak and suppresses rebind")
check(!persistentResult.directConfirmed && persistentResult.title.contains("仍未直连"), "unsuccessful automatic repair reported honestly")

let runner = CommandRunner()
let guiEnvironment = TailscaleCLI.commandEnvironment(base: ["HOME": "/test-home", "PATH": "/usr/bin:/bin"])
check(guiEnvironment["TAILSCALE_BE_CLI"] == "1" && guiEnvironment["TERM"] == nil && guiEnvironment["SHLVL"] == nil, "Finder-like environment forces CLI without terminal variables")
check(guiEnvironment["HOME"] == "/test-home" && guiEnvironment["PATH"] == "/usr/bin:/bin", "preserve environment values needed for current account")
check(TailscaleCLI.commandEnvironment(base: ["TAILSCALE_BE_CLI": "0"])["TAILSCALE_BE_CLI"] == "1", "override inherited GUI-mode setting")
let actualEnvironment = runner.run("/usr/bin/printenv", ["TAILSCALE_BE_CLI"], timeout: 2, environment: guiEnvironment)
check(actualEnvironment.succeeded && actualEnvironment.output.trimmingCharacters(in: .whitespacesAndNewlines) == "1", "subprocess actually receives forced CLI environment")
let fakeRoot = FileManager.default.temporaryDirectory.appendingPathComponent("TailscaleCLI-test-" + UUID().uuidString)
try! FileManager.default.createDirectory(at: fakeRoot, withIntermediateDirectories: true)
let fakeCLI = fakeRoot.appendingPathComponent("fake-tailscale")
try! "#!/bin/sh\n/usr/bin/printenv TAILSCALE_BE_CLI\n/bin/echo \"$1\"\n".write(to: fakeCLI, atomically: true, encoding: .utf8)
try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
let wrappedCLI = TailscaleCLI(executable: fakeCLI.path, runner: runner)
check(wrappedCLI.execute(["status", "--json"], timeout: 2).output.hasPrefix("1\nstatus"), "Tailscale wrapper forwards forced CLI mode for status")
check(wrappedCLI.execute(["debug", "restun"], timeout: 2).output.hasPrefix("1\ndebug"), "repair commands also force CLI mode")
try! FileManager.default.removeItem(at: fakeRoot)
let realOutput = runner.run("/bin/echo", ["真实子进程测试"], timeout: 2)
check(realOutput.succeeded && realOutput.output.contains("真实子进程测试"), "actual subprocess stdout")
let timerStart = Date()
let realTimeout = runner.run("/bin/sleep", ["10"], timeout: 0.2)
check(realTimeout.timedOut && Date().timeIntervalSince(timerStart) < 2, "actual child timeout bounded")
runner.reset()
DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { runner.cancel() }
let cancelled = runner.run("/bin/sleep", ["10"], timeout: 4)
check(cancelled.cancelled, "actual subprocess cancellation")
runner.reset()
check(runner.run("/bin/echo", ["again"], timeout: 2).succeeded, "runner can restart after cancellation")
let large = runner.run("/usr/bin/head", ["-c", "200000", "/dev/zero"], timeout: 3)
check(large.succeeded && large.output.utf8.count == 200000, "large output no pipe deadlock")
print("ALL \(passed) CHECKS PASSED")
