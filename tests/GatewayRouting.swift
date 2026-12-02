import Darwin
import Foundation

enum KeychainStore {
    static func load(gateway: UWGateway) -> Result<StoredSession?, NSError> { .success(nil) }
    static func save(session: StoredSession, gateway: UWGateway) -> Result<Void, NSError> { .success(()) }
    static func clear(gateway: UWGateway) -> Result<Void, NSError> { .success(()) }
}

private let external = Data([0xff, 0x0a, 0x00, 0x23, 0x21, 0x0d, 0x0a])
private let hosts = ["a.example.test", "b.example.test", "login.example.test"]

private func gateway(_ id: String, health: Bool = false, split: Bool = true, policy: String? = nil) -> UWGateway {
    UWGateway(id: id, name: id, gatewayURL: URL(string: "https://\(id.lowercased()).example.test/")!, splitRules: split,
              healthCheckURL: health ? URL(string: "https://health.example.test/check") : nil, splitPolicy: policy)
}

private func config(_ gateways: UWGateway...) -> GatewayConfiguration {
    GatewayConfiguration(defaultGateway: gateways[0].id, gateways: gateways, directHosts: nil)
}

private func wait(file: StaticString = #file, line: UInt = #line, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(6)
    while !condition() {
        precondition(Date() < deadline, "Timed out waiting for fixture state", file: file, line: line)
        RunLoop.main.run(until: Date().addingTimeInterval(0.025))
    }
}

private func put(_ text: String, _ file: URL) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
}

@main
struct GatewayRoutingTests {
    static func main() throws {
        signal(SIGPIPE, SIG_IGN)
        let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        if CommandLine.arguments.count > 2 {
            switch CommandLine.arguments[2] {
            case "hold":
                let lock = try FileLock(work.appendingPathComponent("instance.lock"), nonblocking: true)!
                try put("held", work.appendingPathComponent("held"))
                withExtendedLifetime(lock) { while true { pause() } }
            case "crash", "staged", "created", "race-create", "loaded":
                try crash(work, mode: CommandLine.arguments[2])
            default: preconditionFailure("Unknown fixture mode")
            }
            return
        }
        defer { try? FileManager.default.removeItem(at: work) }
        try bindings(work.appendingPathComponent("bindings"))
        try publisher(work.appendingPathComponent("publisher"))
        try withdrawalWithoutTunnel(work.appendingPathComponent("withdrawal"))
        try uwSwitch(work.appendingPathComponent("uw-switch"))
        try journalRecovery(work.appendingPathComponent("journal"))
        try instanceLock(work.appendingPathComponent("instance"))
    }

    private static func bindings(_ work: URL) throws {
        let profiles = work.appendingPathComponent("profiles")
        let support = work.appendingPathComponent("support")
        let root = profiles.appendingPathComponent("active.conf")
        let shared = profiles.appendingPathComponent("shared.dconf")
        let a = gateway("gateway-269")
        var candidates: [UInt16: UWGateway] = [GatewayRoute(gateway: a).socksPort: a]
        var collision: (UWGateway, UWGateway)?
        for index in 0..<1000 {
            let candidate = gateway("collision-\(index)")
            let port = GatewayRoute(gateway: candidate).socksPort
            if let other = candidates.updateValue(candidate, forKey: port) { collision = (other, candidate); break }
        }
        let (old, new) = collision!
        let oldRoute = GatewayRoute(gateway: old)
        let newRoute = GatewayRoute(gateway: new)
        precondition(oldRoute.socksPort == newRoute.socksPort)
        _ = try config(old, new).validated()
        let strictWithProbe = gateway("Strict", health: true)
        let fallbackWithoutProbe = gateway("Fallback")
        let strict = GatewayRoute(gateway: strictWithProbe)
        let fallback = GatewayRoute(gateway: fallbackWithoutProbe)
        precondition(GatewayRoute(gateway: .allInternet).socksPort == GatewayRoute(gateway: .campusOnly).socksPort)
        precondition(UWGateway.campusOnly.sessionAccount != UWGateway.allInternet.sessionAccount)
        precondition(UWGateway.campusOnly.webStoreUUID != UWGateway.allInternet.webStoreUUID)
        let current = config(new, .allInternet, .campusOnly, strictWithProbe, fallbackWithoutProbe)

        try put("[Proxy]\n#!include shared.dconf\n[Rule]\n#!include https://example.test/rules\n", root)
        var store = EndpointBindings(support: support, profileRoots: [profiles], activeProfile: root)
        store.available = { _ in true }
        let provisional = try store.resolve(current, legacyConfiguration: true)
        precondition(provisional.routes.isEmpty && provisional.issues[new.id]!.contains("shared.dconf"))
        let relay = GatewayRelay(gateways: current.gateways)
        let defaults = UserDefaults(suiteName: "uwvpn.fixture.\(UUID().uuidString)")!
        let runner = TunnelRunner(relay: relay, configuration: current, endpoints: provisional, defaults: defaults) {}
        runner.connect()
        precondition(runner.state == .error(provisional.issues[new.id]!))
        precondition(try! store.resolve(current, legacyConfiguration: true).routes.isEmpty)

        try put("""
        \(oldRoute.policyName) = socks5, 127.0.0.1, \(oldRoute.socksPort)
        Alien = socks5, 127.0.0.1, 11080
        #!REQUIREMENT SYSTEM='macOS' UW-VPN = socks5, 127.0.0.1, 11080
        #!include active.conf
        """, shared)
        let module = profiles.appendingPathComponent(SurgeModule.filename)
        try put("""
        #!name=\(SurgeModule.name)
        [Rule]
        RULE-SET,/test/\(new.ruleFileStem)-split.list,\(newRoute.policyName)
        RULE-SET,/test/\(strictWithProbe.ruleFileStem)-split.list,\(strict.policyName)
        RULE-SET,/test/\(fallbackWithoutProbe.ruleFileStem)-split.list,\(fallback.splitPolicyName)
        """, module)
        let migrated = try store.resolve(current, legacyConfiguration: true)
        precondition(migrated.routes[UWGateway.allInternet.id] == nil && migrated.issues[UWGateway.campusOnly.id]!.contains(shared.path))
        precondition(migrated.routes[new.id]!.socksPort != oldRoute.socksPort && !migrated.warnings.isEmpty)
        precondition(migrated.routes[strictWithProbe.id]?.splitPolicy == strict.policyName)
        precondition(migrated.routes[fallbackWithoutProbe.id]?.splitPolicy == fallback.splitPolicyName)
        precondition(SurgeModule.profileDefinitions(routes: Array(migrated.routes.values)).contains("\(fallback.splitPolicyName) = fallback, \(fallback.policyName), DIRECT"))

        try put("#!REQUIREMENT SYSTEM='macOS' UW-VPN = socks5, 127.0.0.1, 11080\n", shared)
        let changed = try store.resolve(config(old, .campusOnly, gateway("Strict"), gateway("Fallback", health: true)), legacyConfiguration: true)
        precondition(changed.routes[old.id]!.socksPort != oldRoute.socksPort)
        precondition(changed.routes[UWGateway.campusOnly.id]?.socksPort == 11080)
        precondition(changed.routes[strictWithProbe.id]?.splitPolicy == strict.policyName)
        precondition(changed.routes[fallbackWithoutProbe.id]?.splitPolicy == fallback.splitPolicyName)
        store.available = { _ in false }
        let redo = try store.resolve(current, legacyConfiguration: true)
        precondition(redo.routes[new.id]?.socksPort == migrated.routes[new.id]?.socksPort)
        precondition(try! store.resolve(config(gateway("exhausted"), new), legacyConfiguration: false).routes.count == 1)

        let fresh = store.support.deletingLastPathComponent().appendingPathComponent("fresh")
        let left = EndpointBindings(support: fresh, profileRoots: [], available: { _ in true })
        DispatchQueue.concurrentPerform(iterations: 12) { index in
            let choice = index.isMultiple(of: 2) ? old : new
            precondition((try! left.resolve(config(choice), legacyConfiguration: false)).routes[choice.id] != nil)
        }
        let both = try left.resolve(config(old, new, gateway("Fresh", health: true)), legacyConfiguration: false)
        precondition(both.routes[old.id]?.socksPort != both.routes[new.id]?.socksPort)
        precondition(both.routes["Fresh"]?.usesCustomFallback == false)
        let renamed = UWGateway(id: old.id, name: "Renamed", gatewayURL: old.gatewayURL, splitRules: true)
        let changedHost = UWGateway(id: new.id, name: new.name, gatewayURL: URL(string: "https://different.example.test/")!, splitRules: true)
        let replaced = try left.resolve(config(renamed, changedHost), legacyConfiguration: false)
        precondition(replaced.routes[old.id]?.socksPort == both.routes[old.id]?.socksPort)
        precondition(replaced.routes[new.id]?.socksPort != both.routes[new.id]?.socksPort)
        precondition(replaced.routes[new.id]?.endpoint != both.routes[new.id]?.endpoint)

        let legacy = EndpointBindings(support: work.appendingPathComponent("legacy-without-module"), profileRoots: [], available: { _ in true })
        let defaultFallback = gateway("Prior", health: true)
        let imported = try legacy.resolve(config(defaultFallback), legacyConfiguration: true)
        let withoutProbe = try legacy.resolve(config(gateway("Prior")), legacyConfiguration: true)
        precondition(imported.routes[defaultFallback.id]?.usesCustomFallback == true)
        precondition(withoutProbe.routes[defaultFallback.id]?.splitPolicy == imported.routes[defaultFallback.id]?.splitPolicy)
        let ambiguous = EndpointBindings(support: work.appendingPathComponent("ambiguous"), profileRoots: [], legacyModules: [module], available: { _ in true })
        let unresolved = try ambiguous.resolve(config(defaultFallback), legacyConfiguration: true)
        let unresolvedRoute = unresolved.routes[defaultFallback.id]!
        precondition(unresolvedRoute.splitPolicy == nil && unresolved.issues[defaultFallback.id] == nil)
        precondition(SurgeModule.profileDefinitions(routes: [unresolvedRoute]).contains("127.0.0.1, \(unresolvedRoute.socksPort),"))
        let resolved = try ambiguous.resolve(config(gateway("Prior", policy: "My Existing Group")), legacyConfiguration: true)
        precondition(resolved.routes[defaultFallback.id]?.splitPolicy == "My Existing Group")

        let ledger = support.appendingPathComponent("endpoint-bindings.json")
        for invalid in ["{", "{\"version\":99}"] {
            try put(invalid, ledger)
            do { _ = try store.resolve(current, legacyConfiguration: true); preconditionFailure("Corrupt ledger was accepted") }
            catch { precondition(try! String(contentsOf: ledger, encoding: .utf8) == invalid) }
        }
        for invalid in ["direct,proxy", "a\nb", "a\u{1}"] {
            do { _ = try config(gateway("invalid", policy: invalid)).validated(); preconditionFailure("Invalid policy accepted") }
            catch {}
        }
        print("PASS persistent bindings, concurrent allocation, provisional restart, disputed ports, and legacy policy semantics")
    }

    private static func publisher(_ work: URL) throws {
        let surge = try SurgeFixture(work)
        let process = try sleepingProcess()
        defer { process.terminate(); process.waitUntilExit() }
        let a = GatewayRoute(gateway: gateway("A", policy: "Policy A"))
        let b = GatewayRoute(gateway: gateway("B", policy: "Policy B"))
        try surge.setPolicies(["Policy A"])
        let runA = RuleRun(id: id(), process: process)
        let runB = RuleRun(id: id(), process: process)
        var status = ""
        let publication = surge.publisher { status = $0 }
        publication.update(route: a, hosts: hosts, run: nil)
        wait { status.contains("not installed") }
        precondition(surge.revisions.isEmpty)
        var installed = false
        publication.install { result in _ = try! result.get(); installed = true }
        wait { installed }
        precondition(surge.rules.last == "DOMAIN,login.example.test,DIRECT")
        let a1 = try Helper(surge, run: runA, split: "", exclude: "IP-CIDR,10.0.0.0/8,no-resolve\n")
        try surge.setMode("fail")
        publication.update(route: a, hosts: hosts, run: runA)
        wait { surge.revisions.last?.contains("Policy A") == true && status.contains("pending") }
        let b1 = try Helper(surge, run: runB, split: "IP-CIDR,10.0.0.0/8,no-resolve\n", exclude: "")
        let beforeSwitch = surge.revisions.count
        // Block neutral readback before switching, even if the test thread is delayed.
        try surge.setMode("ambiguous")
        publication.update(route: b, hosts: hosts, run: runB)
        wait { surge.revisions.dropFirst(beforeSwitch).contains { !$0.contains("RULE-SET") } }
        let boundary = surge.revisions[beforeSwitch...].firstIndex { !$0.contains("RULE-SET") }!
        wait { surge.revisions.count > boundary + 1 }
        precondition(surge.revisions.dropFirst(boundary).allSatisfy { !$0.contains("RULE-SET") })
        try surge.setMode("truncated")
        let truncatedAt = surge.revisions.count
        wait { surge.revisions.count > truncatedAt }
        precondition(surge.revisions.dropFirst(boundary).allSatisfy { !$0.contains("RULE-SET") })
        try surge.setMode("ok")
        wait { status.contains("Add the Surge policy Policy B") }
        precondition(surge.rules.count == hosts.count)
        try surge.setPolicies(["Policy A", "Policy B"])
        wait { status == "Rules applied • B" }
        let bRules = surge.rules
        precondition(bRules.suffix(2).first?.contains("/\(b1.id)/exclude.list,DIRECT") == true)
        precondition(bRules.last?.contains("/\(b1.id)/split.list,Policy B") == true)

        try surge.setMode("different-profile")
        wait { status.contains("Profile changed") || status.contains("pending") }
        try surge.setMode("ok")
        try surge.setEnabled(false)
        b1.release()
        let b2 = try Helper(surge, run: runB, split: "", exclude: "")
        wait { status.contains("disabled") }
        let disabledAt = surge.revisions.count
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        precondition(surge.revisions.count == disabledAt)
        try surge.setEnabled(true)
        wait { status == "Rules applied • B (empty)" }
        precondition(surge.rules.count == hosts.count)
        a1.release()
        let a2 = try Helper(surge, run: runA, split: "", exclude: "IP-CIDR,10.0.0.0/8,no-resolve\n")
        publication.update(route: a, hosts: hosts, run: runA)
        wait { status == "Rules applied • A" }
        precondition(surge.rules.last?.contains("/\(a1.id)/split.list,Policy A") == true)
        let a3 = try Helper(surge, run: runA, split: "IP-CIDR,10.10.0.0/16,no-resolve\n", exclude: "")
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        precondition(surge.rules.last?.contains(a1.id) == true)
        a2.release()
        wait { surge.rules.last?.contains(a3.id) == true }
        publication.update(route: GatewayRoute(gateway: gateway("A"), unresolvedPolicy: true), hosts: hosts, run: runA)
        wait { status.contains("Set splitPolicy for A") }
        precondition(surge.rules.count == hosts.count)
        publication.update(route: GatewayRoute(gateway: gateway("A", split: false)), hosts: hosts, run: nil)
        wait { status.hasPrefix("Login exemptions applied") }
        precondition(surge.rules.count == hosts.count)
        b2.release()
        a3.release()
        close(publication)
        print("PASS Surge readback, neutral barrier, stale retry, missing policy, disable, helper replacement, cache reuse, and empty rules")
    }

    private static func withdrawalWithoutTunnel(_ work: URL) throws {
        let surge = try SurgeFixture(work)
        let process = try sleepingProcess()
        defer { process.terminate(); process.waitUntilExit() }
        let a = GatewayRoute(gateway: gateway("A", policy: "A exists"))
        let b = GatewayRoute(gateway: gateway("B", policy: "B missing"))
        let run = RuleRun(id: id(), process: process)
        let helper = try Helper(surge, run: run, split: "", exclude: "IP-CIDR,10.0.0.0/8,no-resolve\n")
        defer { helper.release() }
        try surge.setPolicies(["A exists"])
        var status = ""
        let original = surge.publisher { status = $0 }
        original.update(route: a, hosts: hosts, run: run)
        original.install { _ = try! $0.get() }
        wait { status == "Rules applied • A" }
        close(original)

        let boundary = surge.revisions.count
        try surge.setMode("fail")
        let restarted = surge.publisher { status = $0 }
        restarted.update(route: b, hosts: hosts, run: nil)
        wait { status.contains("Last confirmed: A") && surge.revisions.count > boundary }
        precondition(surge.rules.last?.hasSuffix(",A exists") == true)
        try surge.setMode("ok")
        wait { status.hasPrefix("Login exemptions applied") }
        precondition(surge.rules.count == hosts.count)
        precondition(surge.revisions.dropFirst(boundary).allSatisfy { !$0.contains("RULE-SET") })
        close(restarted)
        print("PASS startup withdrawal with auto-connect off, a failed reload, and no next policy or helper")
    }

    private static func uwSwitch(_ work: URL) throws {
        let surge = try SurgeFixture(work)
        let process = try sleepingProcess()
        defer { process.terminate(); process.waitUntilExit() }
        let run = RuleRun(id: id(), process: process)
        let helper = try Helper(surge, run: run, split: "IP-CIDR,10.20.0.0/16,no-resolve\n", exclude: "")
        defer { helper.release() }
        var status = ""
        let publication = surge.publisher { status = $0 }
        try surge.setPolicies([UWPresets.group])
        let campus = GatewayRoute(gateway: .campusOnly)
        let all = GatewayRoute(gateway: .allInternet)
        publication.update(route: campus, hosts: hosts, run: run)
        var installed = false
        publication.install { result in _ = try! result.get(); installed = true }
        wait { installed && status == "Rules applied • Campus Only" }
        let campusRules = surge.rules
        publication.update(route: all, hosts: hosts, run: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        precondition(surge.rules == campusRules)
        close(publication)
        let restarted = surge.publisher { status = $0 }
        restarted.update(route: all, hosts: hosts, run: nil)
        wait { status.hasPrefix("Login exemptions applied") }
        precondition(surge.rules.count == hosts.count)
        restarted.update(route: campus, hosts: hosts, run: run)
        wait { status == "Rules applied • Campus Only" }
        restarted.update(route: GatewayRoute(gateway: gateway("Other")), hosts: hosts, run: nil)
        wait { status.hasPrefix("Login exemptions applied") }
        restarted.update(route: all, hosts: hosts, run: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        precondition(surge.rules.count == hosts.count)
        close(restarted)
        print("PASS current UW round, restart withdrawal, and cross-campus All Internet behavior")
    }

    private static func journalRecovery(_ work: URL) throws {
        for mode in ["crash", "staged", "created", "race-create", "loaded"] {
            let surge = try SurgeFixture(work.appendingPathComponent(mode))
            if mode == "crash" || mode == "staged" {
                try put("""
                #!name=\(SurgeModule.name)
                #!desc=Route VPN split rules and send configured login hosts direct
                #!system=mac
                [Rule]
                DOMAIN,old.example.test,DIRECT
                """, surge.module)
                try surge.setEnabled(true)
            }
            let child = try spawn(surge.root, mode)
            child.waitUntilExit()
            precondition(child.terminationStatus == 71)
            precondition(surge.revisions.count == (mode == "loaded" ? 1 : 0))
            let files = try FileManager.default.contentsOfDirectory(at: surge.root, includingPropertiesForKeys: nil)
            let stage = files.first { $0.lastPathComponent.hasPrefix(".uwvpn-stage-") }
            let bytes = try stage.map { try Data(contentsOf: $0) }
            if mode == "crash" { precondition(bytes == external) }
            if mode == "race-create" { precondition(try! Data(contentsOf: surge.module) == external) }

            var status = ""
            var commandsFinished = false
            let restarted = surge.publisher { status = $0 }
            restarted.update(route: GatewayRoute(gateway: gateway("A")), hosts: hosts, run: nil)
            if ["created", "race-create", "loaded"].contains(mode) { try surge.setEnabled(true) }
            if mode == "crash" || mode == "race-create" {
                wait { status.contains("outside UWVPN") }
                precondition(surge.revisions.isEmpty)
                if mode == "crash" { precondition(try! Data(contentsOf: stage!) == external) }
                else { precondition(try! Data(contentsOf: surge.module) == external) }
                var resolved = false
                restarted.install { result in
                    precondition(try! result.get().contains("Previous contents preserved"))
                    resolved = true
                }
                wait { resolved }
                precondition(surge.revisions.count == 1)
                if mode == "crash" { precondition(try! Data(contentsOf: stage!) == external) }
                else {
                    let backup = try FileManager.default.contentsOfDirectory(at: surge.root, includingPropertiesForKeys: nil)
                        .first { $0.lastPathComponent.hasPrefix(".uwvpn-external-") }
                    precondition(try! backup.map { try Data(contentsOf: $0) } == external)
                }
            } else {
                try surge.setMode("ok")
                restarted.install { result in _ = try! result.get(); commandsFinished = true }
                wait { commandsFinished && status.hasPrefix("Login exemptions applied") }
                precondition(surge.revisions.count == 1)
            }
            close(restarted)
        }
        print("PASS crash at staged and exchanged boundaries, exact intervening bytes retained, no conflict reload, exclusive first creation")
    }

    private static func crash(_ work: URL, mode: String) throws {
        let surge = try SurgeFixture(work)
        if mode == "loaded" { try surge.setMode("exit-after-reload") }
        let publication = surge.publisher(beforeExchange: { module in
            if mode == "staged" { _exit(71) }
            if mode == "crash" || mode == "race-create" { try! external.write(to: module, options: .atomic) }
        }, afterExchange: { _ in if mode != "loaded" { _exit(71) } }, status: { _ in })
        publication.update(route: GatewayRoute(gateway: gateway("A")), hosts: hosts, run: nil)
        publication.install { _ in _exit(71) }
        RunLoop.main.run()
    }

    private static func instanceLock(_ work: URL) throws {
        let child = try spawn(work, "hold")
        wait { FileManager.default.fileExists(atPath: work.appendingPathComponent("held").path) }
        let file = work.appendingPathComponent("instance.lock")
        precondition(try! FileLock(file, nonblocking: true) == nil)
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
        precondition(try! FileLock(file, nonblocking: true) != nil)
        print("PASS second process exclusion and crash takeover")
    }

    private static func spawn(_ work: URL, _ mode: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = [work.path, mode]
        try process.run()
        return process
    }

    private static func sleepingProcess() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["90"]
        try process.run()
        return process
    }

    private static func close(_ publication: RulePublication) {
        var stopped = false
        publication.close { stopped = true }
        wait { stopped }
    }
}

private func id() -> String { UUID().uuidString.lowercased() }

private final class Helper {
    let id = UUID().uuidString.lowercased()
    var lock: FileLock?

    init(_ surge: SurgeFixture, run: RuleRun, split: String, exclude: String) throws {
        let live = surge.support.appendingPathComponent("rules/live/\(run.id)")
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        lock = try FileLock(live.appendingPathComponent(id))
        let directory = surge.support.appendingPathComponent("rules/incoming/\(run.id)/\(id)")
        try put("# Derived from F5 BIG-IP protocol options\n" + split, directory.appendingPathComponent("split.list"))
        try put("# Derived from F5 BIG-IP split-exclude options\n" + exclude, directory.appendingPathComponent("exclude.list"))
    }

    func release() { lock = nil }
}

private struct SurgeFixture {
    let root: URL
    var module: URL { root.appendingPathComponent(SurgeModule.filename) }
    var support: URL { root.appendingPathComponent("support") }
    var revisions: [String] { read("reloads").components(separatedBy: "\u{1e}").filter { !$0.isEmpty } }
    var rules: [String] { read("effective").split(whereSeparator: \.isNewline).map(String.init) }

    init(_ root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func setMode(_ value: String) throws { try write(value, "mode") }
    func setEnabled(_ value: Bool) throws { try write(value ? "yes" : "no", "enabled") }
    func setPolicies(_ names: [String]) throws { try write(names.joined(separator: "\n"), "policies") }
    func read(_ name: String) -> String { (try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)) ?? "" }
    func write(_ contents: String, _ name: String) throws { try writeAtomic(Data(contents.utf8), to: root.appendingPathComponent(name)) }

    func publisher(beforeExchange: @escaping (URL) -> Void = { _ in }, afterExchange: @escaping (URL) -> Void = { _ in },
                   status: @escaping (String) -> Void) -> RulePublication {
        RulePublication(support: support, retry: .milliseconds(70), command: command,
                        beforeExchange: beforeExchange, afterExchange: afterExchange, onStatus: status)
    }

    private func command(_ args: [String]) throws -> String {
        let mode = read("mode")
        switch args {
        case ["profile", "current"]: return "Current Profile: Fixture"
        case ["profile", "section", "list"]:
            return "Profile \(mode == "different-profile" ? "Intervening" : "Fixture") (\(root.path)/profile.conf)"
        case ["module", "show", SurgeModule.name]:
            guard FileManager.default.fileExists(atPath: module.path), !read("enabled").isEmpty else { throw ConfigurationError("Missing module") }
            return "Type: local\nPath: \(module.path)\nEnabled: \(read("enabled"))\n"
        case ["module", "list"]: return read("enabled").isEmpty ? "Modules:" : SurgeModule.name
        case ["module", "enable", SurgeModule.name]: try setEnabled(true); return ""
        case ["dump", "policy"]: return read("policies")
        case ["dump", "rule"]:
            let lines = rules.enumerated().map { i, rule in
                var fields = rule.components(separatedBy: ",")
                if fields[0] == "RULE-SET" { fields[1] = "\"\(fields[1])\"" }
                return "#\(13 + i) \(fields.joined(separator: ",")) #!FROM-MODULE:\(SurgeModule.name)"
            }
            let preamble = (0..<13).map { "#\($0) # Profile rule comment" }
            let tail = mode == "truncated" ? [] : ["#\(13 + lines.count) FINAL,DIRECT"]
            return (preamble + lines + (mode == "ambiguous" ? Array(lines.prefix(1)) : []) + tail).joined(separator: "\n")
        case ["reload"]:
            let text = (try? String(contentsOf: module, encoding: .utf8)) ?? ""
            try write(read("reloads") + text + "\u{1e}", "reloads")
            if mode == "fail" { throw ConfigurationError("Fixture reload timed out") }
            if read("enabled").isEmpty { try setEnabled(false) }
            try write(text.components(separatedBy: "[Rule]\n").last ?? "", "effective")
            if mode == "exit-after-reload" { _exit(71) }
            return ""
        default: throw ConfigurationError("Unexpected fixture command \(args)")
        }
    }
}
