import CryptoKit
import Darwin
import Foundation

struct UWGateway: Codable, Hashable {
    let id: String
    let name: String
    let gatewayURL: URL
    let splitRules: Bool?
    var fallbackDNSServers: [String]? = nil
    let healthCheckURL: URL?
    let splitPolicy: String?

    init(id: String, name: String, gatewayURL: URL, splitRules: Bool?, healthCheckURL: URL? = nil, splitPolicy: String? = nil) {
        self.id = id
        self.name = name
        self.gatewayURL = gatewayURL
        self.splitRules = splitRules
        self.healthCheckURL = healthCheckURL
        self.splitPolicy = splitPolicy
    }

    var title: String { "\(name) (\(gatewayHost))" }
    var shortLabel: String { name }
    var publishesSplitRules: Bool { splitRules == true }
    var isUWPreset: Bool { usesUWRoute }
    var usesUWRoute: Bool {
        (id == Self.allInternet.id && gatewayHost == Self.allInternet.gatewayHost) ||
        (id == Self.campusOnly.id && gatewayHost == Self.campusOnly.gatewayHost)
    }
    var gatewayDNSFallback: [String] {
        fallbackDNSServers ?? (usesUWRoute ? UWPresets.dns : [])
    }
    var effectiveHealthCheckURL: URL? {
        healthCheckURL ?? (usesUWRoute ? UWPresets.healthURL : nil)
    }
    var ruleFileStem: String { "uw-\(webStoreUUID.uuidString.lowercased())" }

    var gatewayHost: String {
        gatewayURL.host!.lowercased()
    }

    var sessionAccount: String { "\(id)@\(gatewayHost)" }

    var webStoreUUID: UUID {
        let b = Array(SHA256.hash(data: Data(sessionAccount.utf8)).prefix(16))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}

struct GatewayRoute: Hashable {
    let gateway: UWGateway
    let socksPort: UInt16
    let policyName: String
    let splitPolicyName: String
    let splitPolicy: String?
    var usesCustomFallback: Bool { !gateway.usesUWRoute && splitPolicy == splitPolicyName && gateway.splitPolicy == nil }
    var endpoint: String { policyName }

    init(gateway: UWGateway, port: UInt16? = nil, legacyPolicy: String? = nil, unresolvedPolicy: Bool = false) {
        self.gateway = gateway
        if gateway.usesUWRoute {
            socksPort = UWPresets.port
            policyName = UWPresets.proxy
            splitPolicyName = UWPresets.group
        } else {
            let offset = SHA256.hash(data: Data(gateway.sessionAccount.utf8)).prefix(4)
                .reduce(UInt32(0)) { $0 << 8 | UInt32($1) } % 48000
            socksPort = port ?? UInt16(12000 + offset)
            let suffix = gateway.webStoreUUID.uuidString
            policyName = "UWVPN-\(suffix)"
            splitPolicyName = "\(policyName)-Split"
        }
        if gateway.usesUWRoute {
            splitPolicy = splitPolicyName
        } else {
            splitPolicy = gateway.splitPolicy ?? legacyPolicy ?? (unresolvedPolicy ? nil : policyName)
        }
    }
}

struct GatewayConfiguration: Codable {
    let defaultGateway: String
    let gateways: [UWGateway]
    let directHosts: [String]?

    static let presets = UWPresets.configuration
    static let file = UWConfig.supportDirectory.appendingPathComponent("config.json")

    var defaultSelection: UWGateway { gateways.first { $0.id == defaultGateway }! }
    var bypassHosts: [String] { Array(Set((gateways.map(\.gatewayHost) + (directHosts ?? [])).map { $0.lowercased() })).sorted() }

    static func load(from file: URL = Self.file) throws -> GatewayConfiguration {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return presets
        }
        return try JSONDecoder().decode(Self.self, from: data).validated()
    }

    static func createIfMissing() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: UWConfig.supportDirectory, withIntermediateDirectories: true)
        do {
            try encoder.encode(presets).write(to: file, options: .withoutOverwriting)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {}
    }

    func validated() throws -> Self {
        var ids = Set<String>()
        var dnsPolicies: [String: [String]] = [:]
        for gateway in gateways {
            let url = gateway.gatewayURL
            guard gateway.id.range(of: "^[a-zA-Z0-9_-]{1,48}$", options: .regularExpression) != nil,
                  ids.insert(gateway.id).inserted, !gateway.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  gateway.name.rangeOfCharacter(from: .controlCharacters) == nil,
                  url.scheme?.lowercased() == "https", url.user == nil,
                  URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPassword == nil,
                  url.port == nil || url.port == 443, url.query == nil, url.fragment == nil,
                  url.path.isEmpty || url.path == "/",
                  let host = url.host, Self.isHostname(host) else {
                throw ConfigurationError("Invalid gateway \(gateway.id). Use a unique ID, a display name, and a root HTTPS URL on port 443.")
            }
            let servers = gateway.gatewayDNSFallback
            guard servers.allSatisfy({ text in
                var ipv4 = in_addr()
                var ipv6 = in6_addr()
                return !text.utf8.contains(0) && (inet_pton(AF_INET, text, &ipv4) == 1 || inet_pton(AF_INET6, text, &ipv6) == 1)
            }) else { throw ConfigurationError("fallbackDNSServers must contain IP addresses.") }
            if let existing = dnsPolicies.updateValue(servers, forKey: gateway.gatewayHost), existing != servers {
                throw ConfigurationError("Gateways on the same host must use the same fallbackDNSServers.")
            }
            if let healthURL = gateway.healthCheckURL {
                guard healthURL.scheme?.lowercased() == "https", healthURL.user == nil,
                      URLComponents(url: healthURL, resolvingAgainstBaseURL: false)?.percentEncodedPassword == nil,
                      healthURL.fragment == nil,
                      let healthHost = healthURL.host, Self.isHostname(healthHost) else {
                    throw ConfigurationError("Invalid healthCheckURL for \(gateway.id). Use an HTTPS URL without credentials or a fragment.")
                }
            }
            if let policy = gateway.splitPolicy, !Self.isPolicyName(policy) {
                throw ConfigurationError("Invalid splitPolicy for \(gateway.id). Use one Surge policy name.")
            }
        }
        guard ids.contains(defaultGateway) else { throw ConfigurationError("defaultGateway must match a gateway ID.") }
        let routes = gateways.map { GatewayRoute(gateway: $0) }
        for (index, route) in routes.enumerated() {
            for other in routes.dropFirst(index + 1) {
                let canonicalUWPair = route.gateway.usesUWRoute && other.gateway.usesUWRoute
                guard route.policyName != other.policyName || canonicalUWPair,
                      route.splitPolicyName != other.splitPolicyName || canonicalUWPair,
                      route.policyName != other.splitPolicyName, route.splitPolicyName != other.policyName else {
                    throw ConfigurationError("Gateways \(route.gateway.id) and \(other.gateway.id) have a Surge policy collision. Change one gateway ID.")
                }
            }
        }
        guard (directHosts ?? []).allSatisfy(Self.isHostname) else {
            throw ConfigurationError("directHosts must contain plain hostnames.")
        }
        return self
    }

    static func isPolicyName(_ value: String) -> Bool {
        !value.isEmpty && value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !value.contains(",") && value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil &&
        !value.contains("#!")
    }

    private static func isHostname(_ host: String) -> Bool {
        !host.isEmpty && host.utf8.count <= 253 && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            $0.range(of: "^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$", options: .regularExpression) != nil
        }
    }
}

struct ConfigurationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
