import Foundation

struct RuleRun: Equatable {
    let id: String
    let process: Process

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.process === rhs.process }
}

final class RulePublication {
    private struct Intent: Equatable {
        let id: UUID
        let selection: UUID
        let route: GatewayRoute?
        let hosts: [String]
        let run: RuleRun?
    }

    private struct Index: Codable {
        var version = 1
        var cache: [String: RuleBatch] = [:]
        var modules: [String: ModuleJournal] = [:]
    }

    private let queue = DispatchQueue(label: "UWVPN.RulePublication", qos: .utility)
    private let intentLock = NSLock()
    private var intent: Intent?
    private var stopping = false
    private var timer: DispatchSourceTimer?
    private var index: Index?
    private var cleared: [String: UUID] = [:]
    private var campusConfirmed: [String: UUID] = [:]
    private var lastStatus: String?
    private var lastStatusIntent: UUID?
    private let indexURL: URL
    private let batches: RuleBatches
    private let command: ([String]) throws -> String
    private let onStatus: (String) -> Void
    private let retry: DispatchTimeInterval
    private let beforeExchange: (URL) -> Void
    private let afterExchange: (URL) -> Void

    init(support: URL = UWConfig.supportDirectory, retry: DispatchTimeInterval = .seconds(4),
         command: @escaping ([String]) throws -> String = { try SurgeModule.command($0) },
         beforeExchange: @escaping (URL) -> Void = { _ in }, afterExchange: @escaping (URL) -> Void = { _ in },
         onStatus: @escaping (String) -> Void) {
        indexURL = support.appendingPathComponent("rule-publication.json")
        batches = RuleBatches(root: support.appendingPathComponent("rules", isDirectory: true))
        self.command = command
        self.retry = retry
        self.beforeExchange = beforeExchange
        self.afterExchange = afterExchange
        self.onStatus = onStatus
    }

    func update(route: GatewayRoute?, hosts: [String], run: RuleRun?) {
        intentLock.lock()
        let sameSelection = intent?.route?.endpoint == route?.endpoint &&
            !(intent?.route?.gateway.publishesSplitRules == true && route?.gateway.publishesSplitRules == false && route?.gateway.usesUWRoute != true)
        if let old = intent, old.route == route, old.hosts == hosts, old.run == run {
            intentLock.unlock()
            return
        }
        intent = Intent(id: UUID(), selection: sameSelection ? intent?.selection ?? UUID() : UUID(), route: route, hosts: hosts, run: run)
        intentLock.unlock()
        queue.async { [self] in
            guard self.snapshot() != nil else { return }
            if self.timer == nil {
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + self.retry, repeating: self.retry, leeway: .milliseconds(100))
                timer.setEventHandler { [weak self] in self?.reconcile() }
                self.timer = timer
                timer.resume()
            }
            self.reconcile()
        }
    }

    func install(completion: @escaping (Result<String, Error>) -> Void) {
        queue.async {
            let intent = self.snapshot()
            let result = Result { try self.apply(manual: true, intent: intent) }
            if case .failure(let error) = result { self.report(error.localizedDescription, for: intent) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func close(completion: @escaping () -> Void) {
        intentLock.lock()
        stopping = true
        intentLock.unlock()
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            DispatchQueue.main.async(execute: completion)
        }
    }

    private func snapshot() -> Intent? {
        intentLock.lock()
        defer { intentLock.unlock() }
        return stopping ? nil : intent
    }

    private func report(_ message: String, for intent: Intent?) {
        guard snapshot() == intent, message != lastStatus || lastStatusIntent != intent?.id else { return }
        lastStatus = message
        lastStatusIntent = intent?.id
        DispatchQueue.main.async {
            if self.snapshot() == intent { self.onStatus(message) }
        }
    }

    private func reconcile() {
        guard let intent = snapshot() else { return }
        do { _ = try apply(manual: false, intent: intent) }
        catch { report(error.localizedDescription, for: intent) }
    }

    private func load() throws -> Index {
        if let index { return index }
        var loaded = Index()
        if let data = try readRegularFile(indexURL) { loaded = try JSONDecoder().decode(Index.self, from: data) }
        guard loaded.version == 1, loaded.cache.values.allSatisfy(\.valid),
              loaded.modules.allSatisfy({ $0.key.hasPrefix("/") && URL(fileURLWithPath: $0.key).lastPathComponent == SurgeModule.filename && $0.value.confirmed?.batch?.valid != false }) else {
            throw ConfigurationError("Invalid rule-publication.json. Existing module files were preserved.")
        }
        index = loaded
        return loaded
    }

    private func save(_ value: Index) throws {
        try FileManager.default.createDirectory(at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do { try writeAtomic(encoder.encode(value), to: indexURL) }
        catch { index = nil; throw error }
        index = value
    }

    private func current(_ intent: Intent, requiring helper: RuleBatch? = nil) throws {
        guard snapshot() == intent else { throw ConfigurationError("Rules pending for the new gateway selection.") }
        if let helper {
            guard let run = intent.run, run.id == helper.run, run.process.isRunning,
                  try batches.active(run: helper.run) == helper else {
                throw ConfigurationError("Rules pending for the current tunnel helper.")
            }
        }
    }

    private func observe(_ target: ModuleTarget, at module: URL) throws -> Bool {
        guard try SurgeModule.profile(command) == target.profile,
              let before = try SurgeModule.installed(command), before.url == module, before.enabled else { return false }
        let dump = try command(["dump", "rule"])
        guard try SurgeModule.profile(command) == target.profile,
              let after = try SurgeModule.installed(command), after.url == module, after.enabled else { return false }
        return SurgeModule.matches(dump, rules: target.rules)
    }

    private func context(_ profile: SurgeModule.Profile, module: URL, manual: Bool) throws {
        guard try SurgeModule.profile(command) == profile else { throw ConfigurationError("Surge Profile changed. Rules pending confirmation.") }
        if let installed = try SurgeModule.installed(command) {
            guard installed.url == module, installed.enabled || manual else {
                throw ConfigurationError("Rules paused because the Surge module path or enabled state changed.")
            }
        } else if !manual {
            throw ConfigurationError("Install the Surge module to apply automatic rules.")
        }
    }

    private func knownLegacy(_ bytes: Data, hosts: [String]) -> Bool {
        guard let text = String(data: bytes, encoding: .utf8) else { return false }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count >= 5, lines[0] == "#!name=\(SurgeModule.name)",
              ["#!desc=Route VPN split rules and send configured login hosts direct",
               "#!desc=Route each VPN through its own gateway and send configured login hosts direct"].contains(lines[1]),
              lines[2] == "#!system=mac", lines[3] == "[Rule]" else { return false }
        let legacy = indexURL.deletingLastPathComponent().path
        let rules = Array(lines.dropFirst(4))
        let bypass = rules.prefix(while: { $0.hasPrefix("DOMAIN,") })
        guard !bypass.isEmpty, Set(bypass).count == bypass.count, bypass.allSatisfy({ line in
            line.range(of: #"^DOMAIN,[A-Za-z0-9.-]+,DIRECT$"#, options: .regularExpression) != nil
        }), !hosts.isEmpty else { return false }
        let files = Array(rules.dropFirst(bypass.count))
        guard files.count % 2 == 0 else { return false }
        for i in stride(from: 0, to: files.count, by: 2) {
            let prefix = "RULE-SET,\(legacy)/uw-"
            let ex = files[i]
            let suffix = "-exclude.list,DIRECT"
            guard ex.hasPrefix(prefix), ex.hasSuffix(suffix) else { return false }
            let id = String(ex.dropFirst(prefix.count).dropLast(suffix.count))
            let splitPrefix = "\(prefix)\(id)-split.list,"
            guard RuleBatch.isID(id), files[i + 1].hasPrefix(splitPrefix),
                  GatewayConfiguration.isPolicyName(String(files[i + 1].dropFirst(splitPrefix.count))) else { return false }
        }
        return true
    }

    private func apply(manual: Bool, intent: Intent?) throws -> String {
        guard let intent, !intent.hosts.isEmpty else { throw ConfigurationError("Load a valid gateway configuration first.") }
        var index = try load()
        // Read and cache the complete pair even if Surge is absent or disabled.
        var ready: (lease: RuleBatch, batch: RuleBatch, empty: Bool)?
        if let route = intent.route, route.gateway.publishesSplitRules, let run = intent.run, run.process.isRunning,
           let lease = try batches.active(run: run.id), let pair = try batches.contents(lease) {
            try current(intent, requiring: lease)
            let cached = index.cache[route.endpoint]
            let batch: RuleBatch
            if let cached, try batches.contents(cached) == pair { batch = cached }
            else { batch = lease }
            if cached != batch {
                index.cache[route.endpoint] = batch
                try save(index)
            }
            let empty = pair.allSatisfy { $0.filter { $0 == 0x0a }.count == 1 }
            ready = (lease, batch, empty)
        }

        let profile = try SurgeModule.profile(command)
        let installed = try SurgeModule.installed(command)
        let module = installed?.url ?? URL(fileURLWithPath: profile.path).deletingLastPathComponent().appendingPathComponent(SurgeModule.filename)
        let key = module.path
        if !manual, index.modules[key] == nil, index.modules.contains(where: { path, journal in
            path != key && (journal.confirmed?.profile == profile || journal.pending?.target.profile == profile)
        }) {
            throw ConfigurationError("Rules paused because the local Surge module path changed to \(key).")
        }
        let barrier = "\(profile.path)\n\(key)"
        var journal = index.modules[key] ?? ModuleJournal()
        let last = journal.confirmed?.label.map { " Last confirmed: \($0)." } ?? ""
        if !manual && installed?.enabled != true {
            report((installed == nil ? "Rules paused • Surge module is not installed." : "Rules paused • Surge module is disabled.") + last, for: intent)
            return module.path
        }
        let disk = try readRegularFile(module)
        var stage: URL?
        var conflict: Error?
        if let pending = journal.pending {
            stage = try journal.stageURL(pending, module: module)
            do { _ = try journal.inspect(pending, module: module) }
            catch { conflict = error }
        } else if let confirmed = journal.confirmed, disk != confirmed.bytes {
            conflict = ConfigurationError("Surge module changed outside UWVPN at \(key).")
        } else if let disk, journal.confirmed == nil, !knownLegacy(disk, hosts: intent.hosts) {
            conflict = ConfigurationError("Surge module has unrecognized content at \(key).")
        }
        var preserved: String?
        if let conflict {
            guard manual else { throw ConfigurationError("Rules paused.\(last) \(conflict.localizedDescription)") }
            if let disk {
                try current(intent)
                let backup = module.deletingLastPathComponent().appendingPathComponent(".uwvpn-external-\(UUID().uuidString)")
                try writeAtomic(disk, to: backup)
                preserved = backup.path
            }
            if let stage { preserved = [preserved, stage.path].compactMap { $0 }.joined(separator: " and ") }
            stage = nil
        }

        let bypass = intent.hosts.map { "DOMAIN,\($0),DIRECT" }
        let neutral = ModuleTarget(profile: profile, endpoint: nil, label: nil, batch: nil, rules: bypass)
        var target = neutral
        var lease: RuleBatch?
        if cleared[barrier] == intent.selection, conflict == nil, let route = intent.route, let policy = route.splitPolicy {
            if let ready, !ready.empty {
                let directory = batches.directory(ready.batch)
                guard directory.path.rangeOfCharacter(from: .newlines) == nil, !directory.path.contains(","), !directory.path.contains("\"") else {
                    throw ConfigurationError("The split rules directory has a path Surge cannot use.")
                }
                lease = ready.lease
                target = ModuleTarget(profile: profile, endpoint: route.endpoint, label: route.gateway.name, batch: ready.batch,
                                      rules: bypass + ["RULE-SET,\(directory.path)/exclude.list,DIRECT", "RULE-SET,\(directory.path)/split.list,\(policy)"])
            } else if let ready {
                lease = ready.lease
                target = ModuleTarget(profile: profile, endpoint: route.endpoint, label: "\(route.gateway.name) (empty)", batch: ready.batch, rules: bypass)
            } else if let confirmed = journal.confirmed, confirmed.profile == profile, confirmed.endpoint == route.endpoint,
                      confirmed.rules.prefix(bypass.count).elementsEqual(bypass),
                       confirmed.rules.count == bypass.count || confirmed.rules.last?.hasSuffix(",\(policy)") == true,
                      route.gateway.publishesSplitRules || (route.gateway.usesUWRoute && campusConfirmed[barrier] == intent.selection) {
                target = confirmed
            }
        }
        // An invalidated dynamic submission must be withdrawn before the next batch is loaded.
        if let pending = journal.pending, pending.target != target, pending.target.batch != nil {
            target = neutral
            lease = nil
        }
        // An unfinished withdrawal also blocks a ready next helper.
        if let pending = journal.pending, pending.target.batch == nil, target.batch != nil {
            target = neutral
            lease = nil
        }

        let confirmed: Bool
        do {
            confirmed = try commit(target, lease: lease, intent: intent, manual: manual, conflict: conflict != nil,
                                   disk: disk, module: module, stage: stage, journal: &journal, index: &index)
        } catch {
            throw ConfigurationError("Rules pending confirmation.\(last) \(error.localizedDescription)")
        }
        if confirmed {
            let firstNeutral = target == neutral && cleared[barrier] != intent.selection
            if target == neutral { cleared[barrier] = intent.selection }
            if target.endpoint == UWPresets.proxy, intent.route?.gateway.publishesSplitRules == true, lease != nil {
                campusConfirmed[barrier] = intent.selection
            }
            if let route = intent.route, route.gateway.publishesSplitRules, route.splitPolicy == nil {
                report("Login exemptions applied • Set splitPolicy for \(route.gateway.name) in config.json to enable automatic rules.", for: intent)
            } else if let label = target.label { report("Rules applied • \(label)", for: intent) }
            else { report("Login exemptions applied • Waiting for VPN rules", for: intent) }
            try? collect(index)
            if firstNeutral && intent.run != nil && ready != nil { queue.async { self.reconcile() } }
        } else {
            report("Rules pending confirmation.\(last)", for: intent)
        }
        let installedMessage = confirmed ? "\(key)\nSurge confirmed the effective rules." : "\(key)\nWaiting for Surge to confirm the effective rules."
        return preserved.map { installedMessage + "\nPrevious contents preserved at \($0)." } ?? installedMessage
    }

    private func commit(_ target: ModuleTarget, lease: RuleBatch?, intent: Intent, manual: Bool, conflict: Bool,
                        disk: Data?, module: URL, stage: URL?, journal: inout ModuleJournal, index: inout Index) throws -> Bool {
        try current(intent, requiring: lease)
        let bytes = target.bytes
        let oldPending = journal.pending
        if !conflict, let oldPending, oldPending.target == target,
           try journal.inspect(oldPending, module: module) == .swapped,
           try observe(target, at: module) {
            try current(intent, requiring: lease)
            guard try journal.inspect(oldPending, module: module) == .swapped else { return false }
            try finish(target, stage: stage, module: module, journal: &journal, index: &index)
            return true
        }
        if !conflict, oldPending == nil, disk == bytes, try observe(target, at: module) {
            try current(intent, requiring: lease)
            guard try readRegularFile(module) == bytes else { return false }
            if journal.confirmed != target { try finish(target, stage: nil, module: module, journal: &journal, index: &index) }
            return true
        }
        if let batch = target.batch, target.rules.contains(where: { $0.hasPrefix("RULE-SET,") }) {
            guard try batches.contents(batch) != nil else { throw ConfigurationError("The target split lists are incomplete.") }
            let policy = String(target.rules.last!.split(separator: ",").last!)
            let policies = try command(["dump", "policy"]).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            guard policies.contains(policy) else { throw ConfigurationError("Add the Surge policy \(policy) to the active Profile.") }
        }

        try context(target.profile, module: module, manual: manual)
        try current(intent, requiring: lease)
        let pending: ModuleJournal.Pending
        let candidate: URL
        if !conflict, let oldPending, oldPending.target == target {
            pending = oldPending
            candidate = try journal.stageURL(pending, module: module)
        } else {
            guard try readRegularFile(module) == disk else { throw ConfigurationError("Surge module changed before staging at \(module.path).") }
            let parent = module.deletingLastPathComponent()
            let name = ".uwvpn-stage-\(UUID().uuidString.lowercased())"
            candidate = parent.appendingPathComponent(name)
            try bytes.write(to: candidate, options: .withoutOverwriting)
            try syncFile(candidate)
            try syncFile(parent)
            var retained = oldPending?.retained ?? []
            if let batch = oldPending?.target.batch { retained.insert(batch) }
            var retainedContents = oldPending?.retainedContents ?? []
            if let old = oldPending?.old { retainedContents.insert(old) }
            if let oldTarget = oldPending?.target.bytes { retainedContents.insert(oldTarget) }
            if conflict, let oldStage = oldPending.flatMap({ try? journal.stageURL($0, module: module) }),
               let external = try readRegularFile(oldStage) { retainedContents.insert(external) }
            pending = ModuleJournal.Pending(intent: intent.id, target: target, old: disk,
                                            oldSHA256: ModuleJournal.digest(disk), targetSHA256: ModuleJournal.digest(bytes)!,
                                            stage: name, retained: retained, retainedContents: retainedContents)
            journal.pending = pending
            index.modules[module.path] = journal
            try save(index)
            if let stage { try? removeStage(stage, expecting: oldPending) }
        }

        try context(target.profile, module: module, manual: manual)
        try current(intent, requiring: lease)
        try journal.exchange(pending, module: module, afterPreflight: beforeExchange, afterExchange: afterExchange)
        try context(target.profile, module: module, manual: manual)
        try current(intent, requiring: lease)
        guard try journal.inspect(pending, module: module) == .swapped else { return false }
        _ = try command(["reload"])
        try context(target.profile, module: module, manual: manual)
        try current(intent, requiring: lease)
        guard try journal.inspect(pending, module: module) == .swapped else { return false }
        if manual, let installed = try SurgeModule.installed(command), installed.url == module, !installed.enabled {
            try current(intent, requiring: lease)
            _ = try command(["module", "enable", SurgeModule.name])
        }
        guard try observe(target, at: module) else { return false }
        try current(intent, requiring: lease)
        guard try journal.inspect(pending, module: module) == .swapped else { return false }
        try finish(target, stage: candidate, module: module, journal: &journal, index: &index)
        return true
    }

    private func finish(_ target: ModuleTarget, stage: URL?, module: URL, journal: inout ModuleJournal, index: inout Index) throws {
        let completed = journal.pending
        journal.confirmed = target
        journal.pending = nil
        index.modules[module.path] = journal
        try save(index)
        if let stage { try? removeStage(stage, expecting: completed) }
    }

    private func removeStage(_ stage: URL, expecting pending: ModuleJournal.Pending?) throws {
        guard let pending, let data = try readRegularFile(stage),
              [pending.oldSHA256, pending.targetSHA256].contains(ModuleJournal.digest(data)) else { return }
        try FileManager.default.removeItem(at: stage)
    }

    func retainConfiguredEndpoints(_ endpoints: Set<String>) {
        queue.async {
            do {
                var index = try self.load()
                let filtered = index.cache.filter { endpoints.contains($0.key) }
                guard filtered != index.cache else { return }
                index.cache = filtered
                try self.save(index)
                try self.collect(index)
            } catch { self.report(error.localizedDescription, for: self.snapshot()) }
        }
    }

    private func collect(_ index: Index) throws {
        var keep = Set(index.cache.values)
        var modules: [Data] = []
        for (path, journal) in index.modules {
            let module = URL(fileURLWithPath: path)
            if let data = try readRegularFile(module) { modules.append(data) }
            if let batch = journal.confirmed?.batch { keep.insert(batch) }
            if let pending = journal.pending {
                if let batch = pending.target.batch { keep.insert(batch) }
                keep.formUnion(pending.retained)
                if let old = pending.old { modules.append(old) }
                modules.append(contentsOf: pending.retainedContents)
                if let data = try readRegularFile(journal.stageURL(pending, module: module)) { modules.append(data) }
            }
        }
        try batches.collect(retaining: keep, referencedBy: modules)
    }
}
