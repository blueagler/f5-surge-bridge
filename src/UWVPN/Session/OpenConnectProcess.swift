import Darwin
import Foundation

final class OpenConnectProcess {
    let id = UUID().uuidString.lowercased()
    let process = Process()
    private let input = Pipe()
    private let diagnostics = Pipe()

    init(gateway: UWGateway, port: UInt16, relayPort: UInt16, resourceDirectory: String,
         onErrno: @escaping (Process, String, Int32) -> Void, onExit: @escaping (Process, String, Int32) -> Void) throws {
        let openconnect = "\(resourceDirectory)/bin/openconnect"
        let bridge = "\(resourceDirectory)/bin/tun-bridge.sh"
        guard [openconnect, bridge, "\(resourceDirectory)/bin/tun-socks"].allSatisfy({ FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw ConfigurationError("Missing bundled VPN helpers")
        }
        let arguments = [bridge, gateway.id, String(port)] + (gateway.publishesSplitRules ? [id] : [])
        let script = "exec " + arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        process.executableURL = URL(fileURLWithPath: openconnect)
        process.arguments = [
            "--protocol=f5", "--cookie-on-stdin", "--no-dtls", "--cafile=/etc/ssl/cert.pem",
            "--reconnect-timeout=\(UWConfig.openconnectReconnectTimeoutSec)", "--useragent=\(UWConfig.linuxUserAgent)",
            "--proxy=http://\(UWConfig.loopbackHost):\(relayPort)", "--script-tun", "--script=\(script)", gateway.gatewayURL.absoluteString
        ]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = diagnostics
        let runID = id
        diagnostics.fileHandleForReading.readabilityHandler = { [weak process = self.process] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                let text = String(decoding: data, as: UTF8.self)
                if let marker = text.range(of: "tun-socks: fatal errno="),
                   let code = Int32(text[marker.upperBound...].prefix(while: { $0.isASCII && $0.isNumber })), let process {
                    DispatchQueue.main.async { onErrno(process, runID, code) }
                }
            }
        }
        process.terminationHandler = { terminated in
            let status = terminated.terminationStatus
            DispatchQueue.main.async { onExit(terminated, runID, status) }
        }
    }

    func start() throws {
        do { try process.run() }
        catch {
            diagnostics.fileHandleForReading.readabilityHandler = nil
            try? input.fileHandleForWriting.close()
            try? input.fileHandleForReading.close()
            try? diagnostics.fileHandleForReading.close()
            throw error
        }
    }

    func send(_ session: StoredSession) throws {
        defer { try? input.fileHandleForWriting.close() }
        try input.fileHandleForWriting.write(contentsOf: Data((session.cookieHeader + "\n").utf8))
    }

    func terminate(force: Bool = false) {
        if process.isRunning { _ = kill(process.processIdentifier, force ? SIGKILL : SIGHUP) }
    }
}
