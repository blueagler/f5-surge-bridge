import Darwin
import Foundation

struct EndpointTable {
    let routes: [String: GatewayRoute]
    let issues: [String: String]
    let warnings: [String]

    func route(for gateway: UWGateway) -> GatewayRoute? { routes[gateway.id] }
}

final class FileLock {
    private let fd: Int32

    init?(_ url: URL, nonblocking: Bool = false) throws {
        let fd = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw storageError("Open lock", url) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw ConfigurationError("Expected a regular lock file at \(url.path).")
        }
        while flock(fd, LOCK_EX | (nonblocking ? LOCK_NB : 0)) != 0 {
            if errno == EINTR { continue }
            let busy = errno == EWOULDBLOCK
            let error = storageError("Lock", url)
            close(fd)
            if nonblocking && busy { return nil }
            throw error
        }
        self.fd = fd
    }

    deinit { close(fd) }
}

func storageError(_ action: String, _ url: URL) -> ConfigurationError {
    ConfigurationError("\(action) \(url.path) failed (errno \(errno)).")
}

func syncFile(_ url: URL) throws {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw storageError("Open", url) }
    defer { close(fd) }
    guard fsync(fd) == 0 else { throw storageError("Sync", url) }
}

func writeAtomic(_ data: Data, to url: URL) throws {
    let parent = url.deletingLastPathComponent()
    let stage = parent.appendingPathComponent(".uwvpn-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: stage) }
    try data.write(to: stage, options: .withoutOverwriting)
    try syncFile(stage)
    guard rename(stage.path, url.path) == 0 else { throw storageError("Replace", url) }
    try syncFile(parent)
}

func portIsAvailable(_ port: UInt16) -> Bool {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr(UWConfig.loopbackHost))
    return withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

struct EndpointBindings {
    private struct Ledger: Codable {
        var version = 1
        var migrated = false
        var ports: [String: UInt16] = [:]
        var reserved: Set<UInt16> = []
        var disputedOwners: [String: Set<UInt16>] = [:]
        var legacyPolicies: [String: String] = [:]
        var unresolvedPolicies: Set<String> = []
        var uwConflict: [String] = []
        var provisional: [String] = []
        var provisionalClaims: [UInt16: Set<String>] = [:]

        func validate() throws {
            guard version == 1, Set(ports.values).count == ports.count,
                  ports.allSatisfy({ EndpointBindings.customName($0.key) && (12000...59999).contains($0.value) && !reserved.contains($0.value) }),
                  legacyPolicies.allSatisfy({ EndpointBindings.customName($0.key) && GatewayConfiguration.isPolicyName($0.value) }),
                  disputedOwners.allSatisfy({ EndpointBindings.customName($0.key) && $0.value.isSubset(of: reserved) }),
                  !reserved.contains(UWPresets.port),
                  unresolvedPolicies.allSatisfy(EndpointBindings.customName),
                  migrated || (ports.isEmpty && reserved.isEmpty && legacyPolicies.isEmpty && unresolvedPolicies.isEmpty) else {
                throw ConfigurationError("Invalid or unsupported endpoint-bindings.json.")
            }
        }
    }

    let support: URL
    var profileRoots: [URL] = Self.surgeProfileRoots
    var activeProfile: URL?
    var legacyModules: [URL] = []
    var sourceIssues: [String] = []
    var discoverSources: (() -> (profile: URL?, modules: [URL], issues: [String], uncertainModule: Bool))?
    var available: (UInt16) -> Bool = portIsAvailable

    static var surgeProfileRoots: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["Library/Application Support/Surge/Profiles", "Library/Mobile Documents/iCloud~com~nssurge~inc/Documents"].map {
            home.appendingPathComponent($0, isDirectory: true)
        }
    }

    func resolve(_ configuration: GatewayConfiguration, legacyConfiguration: Bool) throws -> EndpointTable {
        let config = try configuration.validated()
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = try FileLock(support.appendingPathComponent("endpoint-bindings.lock"))!
        return try withExtendedLifetime(lock) {
            let url = support.appendingPathComponent("endpoint-bindings.json")
            var ledger: Ledger
            do {
                ledger = try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: url))
                try ledger.validate()
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                ledger = Ledger()
            }
            if !ledger.migrated || !ledger.uwConflict.isEmpty {
                let (discoveredProfile, discoveredModules, discoveredIssues, uncertainModule) = discoverSources?() ?? (nil, [], [], false)
                let active = activeProfile ?? discoveredProfile
                let scan = scanProfiles(activeProfile: active)
                ledger.provisional = (sourceIssues + discoveredIssues + scan.issues).sorted()
                if !scan.uwConflict.isEmpty || ledger.provisional.isEmpty { ledger.uwConflict = scan.uwConflict.sorted() }
                var claims = ledger.migrated ? scan.claims : ledger.provisionalClaims
                for (port, owners) in scan.claims { claims[port, default: []].formUnion(owners) }
                for gateway in config.gateways where legacyConfiguration && !gateway.usesUWRoute {
                    let route = GatewayRoute(gateway: gateway)
                    claims[route.socksPort, default: []].insert(route.endpoint)
                }
                ledger.provisionalClaims = ledger.provisional.isEmpty ? [:] : claims
                if !ledger.migrated && ledger.provisional.isEmpty {
                    var byOwner: [String: Set<UInt16>] = [:]
                    for (port, owners) in claims {
                        for owner in owners where !owner.isEmpty { byOwner[owner, default: []].insert(port) }
                    }
                    for (port, owners) in claims {
                        guard let owner = owners.first, owners.count == 1, !owner.isEmpty, byOwner[owner]?.count == 1,
                              (12000...59999).contains(port) else {
                            ledger.reserved.insert(port)
                            for owner in owners where !owner.isEmpty { ledger.disputedOwners[owner, default: []].insert(port) }
                            continue
                        }
                        ledger.ports[owner] = port
                    }
                    if legacyConfiguration {
                        let modules = Set(legacyModules + discoveredModules + scan.modules + (active.map { [$0.deletingLastPathComponent().appendingPathComponent(SurgeModule.filename)] } ?? []))
                        for gateway in config.gateways where !gateway.usesUWRoute && gateway.splitPolicy == nil {
                            let route = GatewayRoute(gateway: gateway)
                            if !uncertainModule, let policy = legacyPolicy(for: route, modules: modules) {
                                ledger.legacyPolicies[route.endpoint] = policy
                            } else {
                                ledger.unresolvedPolicies.insert(route.endpoint)
                            }
                        }
                    }
                    ledger.migrated = true
                }
            }

            var routes: [String: GatewayRoute] = [:]
            var issues: [String: String] = [:]
            var warnings: [String] = []
            var unavailable = ledger.reserved.union(ledger.ports.values)
            for gateway in config.gateways {
                let route = GatewayRoute(gateway: gateway)
                if let ports = ledger.disputedOwners[route.endpoint], !ports.isEmpty {
                    warnings.append("\(gateway.name) has reserved legacy ports \(ports.sorted().map(String.init).joined(separator: ", ")). Update its Surge policy.")
                }
                if !ledger.migrated {
                    issues[gateway.id] = "Endpoint migration is incomplete. \(ledger.provisional.joined(separator: "; "))"
                } else if gateway.usesUWRoute {
                    if ledger.uwConflict.isEmpty { routes[gateway.id] = route }
                    else { issues[gateway.id] = "Port 11080 conflicts with \(ledger.uwConflict.joined(separator: ", ")). Correct the Surge definitions and retry." }
                } else {
                    if let policy = gateway.splitPolicy, ledger.unresolvedPolicies.remove(route.endpoint) != nil {
                        ledger.legacyPolicies[route.endpoint] = policy
                    }
                    if ledger.ports[route.endpoint] == nil {
                        let start = Int(route.socksPort) - 12000
                        let port = (0..<48000).lazy.map { UInt16(12000 + (start + $0) % 48000) }
                            .first { !unavailable.contains($0) && available($0) }
                        if let port {
                            ledger.ports[route.endpoint] = port
                            unavailable.insert(port)
                        }
                    }
                    if let port = ledger.ports[route.endpoint] {
                        routes[gateway.id] = GatewayRoute(gateway: gateway, port: port, legacyPolicy: ledger.legacyPolicies[route.endpoint],
                                                         unresolvedPolicy: ledger.unresolvedPolicies.contains(route.endpoint))
                    } else {
                        issues[gateway.id] = "All custom SOCKS ports are reserved or in use."
                    }
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try writeAtomic(encoder.encode(ledger), to: url)
            return EndpointTable(routes: routes, issues: issues, warnings: warnings.sorted())
        }
    }

    private static func customName(_ name: String) -> Bool {
        let suffix = String(name.dropFirst(6))
        return name.hasPrefix("UWVPN-") && name.count == 42 && UUID(uuidString: suffix)?.uuidString == suffix
    }

    private func legacyPolicy(for route: GatewayRoute, modules: Set<URL>) -> String? {
        var policies = Set<String>()
        var found = false
        for module in Set(modules.map { $0.resolvingSymlinksInPath() }) {
            let text: String
            do { text = try String(contentsOf: module, encoding: .utf8) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { continue }
            catch { return nil }
            found = true
            guard text.split(whereSeparator: \.isNewline).first == "#!name=\(SurgeModule.name)" else { return nil }
            for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("RULE-SET,") {
                let fields = line.split(separator: ",", omittingEmptySubsequences: false)
                guard fields.count == 3 else { return nil }
                let path = fields[1].trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"")))
                if URL(fileURLWithPath: path).lastPathComponent == "\(route.gateway.ruleFileStem)-split.list" {
                    let policy = String(fields[2]).trimmingCharacters(in: .whitespaces)
                    guard GatewayConfiguration.isPolicyName(policy) else { return nil }
                    policies.insert(policy)
                }
            }
        }
        if found { return policies.count == 1 ? policies.first : nil }
        return route.gateway.publishesSplitRules && route.gateway.healthCheckURL != nil ? route.splitPolicyName : route.policyName
    }

    private struct Scan {
        var claims: [UInt16: Set<String>] = [:]
        var issues: [String] = []
        var uwConflict: Set<String> = []
        var modules: [URL] = []
    }

    private func scanProfiles(activeProfile: URL?) -> Scan {
        var result = Scan()
        var visited: Set<String> = []
        func scan(_ file: URL, section inherited: String = "") {
            let url = file.standardizedFileURL.resolvingSymlinksInPath()
            guard visited.insert(url.path + "\n" + inherited).inserted else { return }
            let contents: String
            do { contents = try String(contentsOf: url, encoding: .utf8) }
            catch {
                result.issues.append("Cannot read \(url.path)")
                return
            }
            var section = inherited
            for raw in contents.split(whereSeparator: \.isNewline) {
                var line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("["), let end = line.firstIndex(of: "]") {
                    section = line[line.index(after: line.startIndex)..<end].lowercased()
                } else if line.lowercased().hasPrefix("#!include"), section.isEmpty || section == "proxy" {
                    let path = line.dropFirst(9).trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "=\"'")))
                    if path.isEmpty || path.contains("://") || path.contains("${") || path.hasPrefix("~") {
                        result.issues.append("Unresolved proxy include in \(url.path): \(path)")
                    } else {
                        scan(URL(fileURLWithPath: path, relativeTo: url.deletingLastPathComponent()).absoluteURL, section: section)
                    }
                } else if section == "proxy" {
                    if line.lowercased().hasPrefix("#!requirement") {
                        if let match = line.range(of: #"^#!REQUIREMENT\s+SYSTEM=['\"](iOS|tvOS)['\"]\s+"#, options: [.regularExpression, .caseInsensitive]) {
                            line.removeSubrange(match)
                            continue
                        }
                        if let match = line.range(of: #"^#!REQUIREMENT\s+SYSTEM=['\"]macOS['\"]\s+"#, options: [.regularExpression, .caseInsensitive]) {
                            line.removeSubrange(match)
                        }
                    } else if line.hasPrefix("#") || line.hasPrefix(";") { continue }
                    let fields = line.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                    guard fields.count >= 3, let equal = fields[0].lastIndex(of: "="),
                          ["127.0.0.1", "localhost", "::1", "[::1]", "::ffff:127.0.0.1", "[::ffff:127.0.0.1]"].contains(fields[1].lowercased()),
                          let port = UInt16(fields[2]), port != 0 else { continue }
                    let name = fields[0][..<equal].trimmingCharacters(in: .whitespaces)
                    let socks = ["socks5", "socks5-tls"].contains(fields[0][fields[0].index(after: equal)...].trimmingCharacters(in: .whitespaces).lowercased())
                    if port == UWPresets.port {
                        if name != UWPresets.proxy || !socks { result.uwConflict.insert(url.path) }
                    } else if (12000...59999).contains(port) || (socks && Self.customName(name)) {
                        result.claims[port, default: []].insert(socks && Self.customName(name) ? name : "")
                    }
                }
            }
        }
        for root in profileRoots {
            do { _ = try root.resourceValues(forKeys: [.isDirectoryKey]) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { continue }
            catch { result.issues.append("Cannot read \(root.path)"); continue }
            guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], errorHandler: { url, _ in
                result.issues.append("Cannot read \(url.path)")
                return true
            }) else { result.issues.append("Cannot enumerate \(root.path)"); continue }
            for case let file as URL in files {
                if file.pathExtension.lowercased() == "conf" { scan(file) }
                if file.lastPathComponent == SurgeModule.filename { result.modules.append(file) }
            }
        }
        if let activeProfile { scan(activeProfile) }
        return result
    }
}
