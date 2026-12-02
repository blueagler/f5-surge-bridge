import Foundation
import Darwin

enum SurgeModule {
    static let name = "UW Husky OnNet"
    static let filename = "uw-vpn.sgmodule"

    struct Profile: Codable, Equatable {
        let name: String
        let path: String
    }

    struct Installed {
        let url: URL
        let enabled: Bool
    }

    static func profile(_ command: ([String]) throws -> String) throws -> Profile {
        let current = try command(["profile", "current"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let sections = try command(["profile", "section", "list"])
        guard current.hasPrefix("Current Profile: "),
              let line = sections.split(whereSeparator: \.isNewline).first,
              line.hasPrefix("Profile "), line.hasSuffix(")"),
              let start = line.range(of: " (/", options: .backwards) else {
            throw ConfigurationError("Could not identify the active Surge Profile.")
        }
        let name = String(line[..<start.lowerBound].dropFirst("Profile ".count))
        guard current == "Current Profile: \(name)" else { throw ConfigurationError("Surge Profile changed during readback.") }
        let url = URL(fileURLWithPath: "/" + line[start.upperBound...].dropLast()).resolvingSymlinksInPath()
        return Profile(name: name, path: url.path)
    }

    static func installed(_ command: ([String]) throws -> String) throws -> Installed? {
        let output: String
        do { output = try command(["module", "show", name]) }
        catch {
            let list = try command(["module", "list"])
            guard !list.contains(name) else { throw error }
            return nil
        }
        let header = output.split(whereSeparator: \.isNewline).prefix(while: { !$0.hasPrefix("Header:") })
        let types = header.filter { $0.hasPrefix("Type:") }
        let paths = header.filter { $0.hasPrefix("Path:") }
        let states = header.filter { $0.hasPrefix("Enabled:") }
        guard types == ["Type: local"], paths.count == 1, let path = paths.first, path.hasPrefix("Path: /"),
              states == ["Enabled: yes"] || states == ["Enabled: no"] else {
            throw ConfigurationError("Surge has an unrecognized module named \(name).")
        }
        let url = URL(fileURLWithPath: String(path.dropFirst(6))).standardizedFileURL
        guard url.lastPathComponent == filename else { throw ConfigurationError("Surge module path is \(url.path).") }
        return Installed(url: url, enabled: states == ["Enabled: yes"])
    }

    static func contents(rules: [String]) -> Data {
        Data("""
        #!name=\(name)
        #!desc=Route the active VPN and send configured login hosts direct
        #!system=mac

        [Rule]
        \(rules.joined(separator: "\n"))

        """.utf8)
    }

    static func matches(_ dump: String, rules: [String]) -> Bool {
        let marker = "#!FROM-MODULE:\(name)"
        var actual: [String] = []
        var sawFinal = false
        for (number, line) in dump.split(whereSeparator: \.isNewline).enumerated() {
            let prefix = "#\(number) "
            guard line.hasPrefix(prefix) else { return false }
            let rule = line.dropFirst(prefix.count)
            if rule.hasPrefix("#") && !rule.hasSuffix(marker) { continue }
            guard !sawFinal else { return false }
            if rule.hasPrefix("FINAL,") { sawFinal = true }
            guard rule.hasSuffix(marker) else { continue }
            guard rule.hasSuffix(" " + marker) else { return false }
            let text = String(rule.dropLast(marker.count + 1))
            let fields = text.components(separatedBy: ",")
            guard fields.count == 3 else { return false }
            if fields[0] == "RULE-SET", fields[1].first == "\"", fields[1].last == "\"" {
                actual.append([fields[0], String(fields[1].dropFirst().dropLast()), fields[2]].joined(separator: ","))
            } else {
                actual.append(text)
            }
        }
        return sawFinal && !actual.isEmpty && actual == rules
    }

    static func profileDefinitions(routes: [GatewayRoute]) -> String {
        let proxies = routes.filter { !$0.gateway.usesUWRoute }.map { route in
            let testURL = route.gateway.effectiveHealthCheckURL.map {
                ", test-url=\($0.absoluteString.replacingOccurrences(of: ",", with: "%2C"))"
            } ?? ""
            return "\(route.policyName) = socks5, \(UWConfig.loopbackHost), \(route.socksPort), udp-relay=true\(testURL)"
        }
        let groups = routes.filter { $0.usesCustomFallback }.map {
            "\($0.splitPolicyName) = fallback, \($0.policyName), DIRECT, interval=60, evaluate-before-use=true"
        }
        return "[Proxy]\n\(proxies.joined(separator: "\n"))\n\n[Proxy Group]\n\(groups.joined(separator: "\n"))\n"
    }

    static func command(_ arguments: [String], executable: String = UWConfig.surgeCLIPath, timeout: TimeInterval = 12) throws -> String {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw ConfigurationError("Install Surge for Mac in /Applications first.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = directory.appendingPathComponent("output")
        try Data().write(to: outputURL)
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        let process = Process()
        let exited = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            throw ConfigurationError("Surge timed out while running \(arguments.joined(separator: " ")).")
        }
        let text = String(decoding: try Data(contentsOf: outputURL), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw ConfigurationError("Surge could not \(arguments.joined(separator: " ")). \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return text
    }
}
