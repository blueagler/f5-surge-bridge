import AppKit
import Darwin
import Foundation
import OSLog

private final class LogoutOperation {
    var webKitPending = true
    var serverPending = true
    var failures: [String] = []
    var completions: [(Result<Void, NSError>) -> Void] = []
}

private final class GatewayRequestDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if task.originalRequest?.url?.path == "/vdesk/hangup.php3" ||
            request.url?.scheme != "https" || request.url?.host != task.originalRequest?.url?.host {
            completionHandler(nil)
        } else {
            completionHandler(request)
        }
    }
}

final class TunnelRunner {
    private static let logger = Logger(subsystem: "com.blueagle.uwvpn", category: "Tunnel")

    private enum StopIntent {
        case none
        case detach
    }

    private var relay: GatewayRelay
    private var configuration: GatewayConfiguration
    private var endpoints: EndpointTable
    private let tunnelProbe: (UWGateway, UInt16, @escaping (TunnelProbeResult) -> Void) -> Void
    private let onStateChange: () -> Void

    var selectedRoute: GatewayRoute? { endpoints.route(for: selectedGateway) }
    var selectionIssue: String? { endpoints.issues[selectedGateway.id] }
    var wantsConnection: Bool { desiredConnected }
    var currentRuleRun: RuleRun? {
        guard desiredConnected, selectedGateway.publishesSplitRules, stopIntent == .none, processGateway == selectedGateway,
              let child, child.process.isRunning else { return nil }
        return RuleRun(id: child.id, process: child.process)
    }

    func reconfigure(relay: GatewayRelay, configuration: GatewayConfiguration, endpoints: EndpointTable) {
        precondition(child == nil && logoutOperations.isEmpty)
        urlSession?.invalidateAndCancel()
        urlSession = nil
        self.relay = relay
        self.configuration = configuration
        self.endpoints = endpoints
        let accounts = Set(configuration.gateways.map(\.sessionAccount))
        cachedSessions = cachedSessions.filter { accounts.contains($0.key) }
        logoutErrors = logoutErrors.filter { accounts.contains($0.key) }
        for gateway in configuration.gateways { reloadKeychainCache(for: gateway) }
        state = .disconnected
    }

    private(set) var state: TunnelState = .disconnected {
        didSet { onStateChange() }
    }

    private var generation: UInt64 = 0
    private var child: OpenConnectProcess?
    private var process: Process? { child?.process }
    private var processGateway: UWGateway?
    private var stopIntent: StopIntent = .none
    private var stopKillTimer: DispatchWorkItem?
    private var stopWaiters: [() -> Void] = []
    private var readinessTimer: DispatchWorkItem?
    private var socksHealthTimer: Timer?
    private var socksHealthProbe: UUID?
    private var socksHealthTimeout: DispatchWorkItem?
    private var socksHealthFailures = 0
    private var nextUpstreamProbe = Date.distantPast
    private var refreshSessionAfterProbe = false
    private var reconnectWorkItem: DispatchWorkItem?
    private var keepaliveTimer: Timer?
    private var keepaliveTask: URLSessionDataTask?
    private var keepaliveRequest: UUID?
    private var activeLogin: WebLoginController?
    private var logoutOperations: [String: LogoutOperation] = [:]
    private var logoutErrors: [String: String] = [:]
    private var cachedSessions: [String: StoredSession] = [:]
    private let serverLogouts = DispatchGroup()
    private var urlSession: URLSession?
    private let clearWebsiteData: (UWGateway, @escaping (Result<Void, NSError>) -> Void) -> Void
    private let configureSession: (URLSessionConfiguration) -> Void

    private var desiredConnected = false
    private var networkOnline = true
    private var lastPhysicalInterface: String?
    private var reconnectAttempts = 0

    private let defaults: UserDefaults
    private let selectedGatewayKey = "selectedGateway"
    private let autoConnectKey = "autoConnect"

    var selectedGateway: UWGateway {
        get {
            if let raw = defaults.string(forKey: selectedGatewayKey),
               let gw = configuration.gateways.first(where: { $0.id == raw }) {
                return gw
            }
            return configuration.defaultSelection
        }
        set {
            guard newValue != selectedGateway else { return }
            let wasUp = desiredConnected || state.isBusyOrUp
            if wasUp {
                disconnect(logoutOnServer: false)
            }
            defaults.set(newValue.id, forKey: selectedGatewayKey)
            onStateChange()
            if wasUp {
                connect(forceLogin: false)
            }
        }
    }

    var autoConnectEnabled: Bool {
        get { defaults.bool(forKey: autoConnectKey) }
        set {
            defaults.set(newValue, forKey: autoConnectKey)
            onStateChange()
        }
    }

    init(relay: GatewayRelay, configuration: GatewayConfiguration, endpoints: EndpointTable,
         clearWebsiteData: @escaping (UWGateway, @escaping (Result<Void, NSError>) -> Void) -> Void = WebLoginController.clearWebsiteData,
         tunnelProbe: ((UWGateway, UInt16, @escaping (TunnelProbeResult) -> Void) -> Void)? = nil,
         configureSession: @escaping (URLSessionConfiguration) -> Void = { _ in },
         defaults: UserDefaults = .standard,
         onStateChange: @escaping () -> Void) {
        self.relay = relay
        self.configuration = configuration
        self.endpoints = endpoints
        self.clearWebsiteData = clearWebsiteData
        self.configureSession = configureSession
        self.defaults = defaults
        self.tunnelProbe = tunnelProbe ?? { gateway, socksPort, completion in
            DispatchQueue.global(qos: .utility).async {
                guard Self.probeSocks5Handshake(port: socksPort) else {
                    completion(.localUnavailable)
                    return
                }
                guard let url = gateway.effectiveHealthCheckURL else {
                    completion(.upstream(.unverified))
                    return
                }
                let probe = Process()
                probe.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                let uwResult = gateway.usesUWRoute && url == UWPresets.healthURL ? Pipe() : nil
                var arguments = ["--disable", "--noproxy", "", "--proxy", "socks5h://\(UWConfig.loopbackHost):\(socksPort)",
                                 "--fail", "--max-time", "4"]
                if uwResult != nil { arguments += ["--max-filesize", "65536"] }
                probe.arguments = arguments + ["--", url.absoluteString]
                probe.standardOutput = uwResult?.fileHandleForWriting ?? FileHandle.nullDevice
                probe.standardError = FileHandle.nullDevice
                do {
                    try probe.run()
                    uwResult?.fileHandleForWriting.closeFile()
                    let confirmed = uwResult.map { UWPresets.confirmsVPN($0.fileHandleForReading.readDataToEndOfFile()) } ?? true
                    probe.waitUntilExit()
                    completion(.upstream(probe.terminationStatus == 0 && confirmed ? .upstreamAvailable : .degraded))
                } catch {
                    completion(.upstream(.degraded))
                }
            }
        }
        self.onStateChange = onStateChange
        for gw in configuration.gateways {
            reloadKeychainCache(for: gw)
        }
    }

    func logoutError(for gateway: UWGateway? = nil) -> String? {
        logoutErrors[(gateway ?? selectedGateway).sessionAccount]
    }

    var isSigningOut: Bool { logoutOperations[selectedGateway.sessionAccount] != nil }

    func inMemoryCachedSession(for gateway: UWGateway? = nil) -> StoredSession? {
        let gw = gateway ?? selectedGateway
        guard let session = cachedSessions[gw.sessionAccount], session.isValidNow else {
            return nil
        }
        return session
    }

    func connect(forceLogin: Bool = false) {
        guard selectedRoute != nil else {
            state = .error(selectionIssue ?? "No verified SOCKS binding for this gateway.")
            return
        }
        generation &+= 1
        let gen = generation
        desiredConnected = true
        reconnectAttempts = 0
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        keepaliveRequest = nil
        readinessTimer?.cancel()
        readinessTimer = nil

        let gw = selectedGateway
        if let operation = logoutOperations[gw.sessionAccount] {
            state = .connecting
            operation.completions.append { [weak self] _ in
                guard let self, self.generation == gen, self.desiredConnected else { return }
                self.connect(forceLogin: forceLogin)
            }
            return
        }

        if !forceLogin, let session = inMemoryCachedSession(for: gw) {
            startWhenProcessStopped(generation: gen) { [weak self] in
                self?.startOpenConnect(with: session, gateway: gw, expectedGeneration: gen)
            }
            return
        }

        activeLogin?.closeSilently()
        activeLogin = nil
        startWhenProcessStopped(generation: gen, intent: .detach) { [weak self] in
            self?.openLoginWindow(for: gw, expectedGeneration: gen)
        }
    }

    func disconnect(logoutOnServer: Bool = false, completion: ((Result<Void, NSError>) -> Void)? = nil) {
        generation &+= 1
        let gen = generation
        desiredConnected = false
        reconnectAttempts = 0
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        readinessTimer?.cancel()
        readinessTimer = nil
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        activeLogin?.closeSilently()
        activeLogin = nil

        let gw = selectedGateway
        guard logoutOnServer else {
            stopCurrentProcess(intent: .detach) { [weak self] in
                guard let self, self.generation == gen else { return }
                self.state = .disconnected
                completion?(.success(()))
            }
            return
        }

        if let existing = logoutOperations[gw.sessionAccount] {
            if let completion { existing.completions.append(completion) }
            return
        }
        let operation = LogoutOperation()
        if let completion { operation.completions.append(completion) }
        logoutOperations[gw.sessionAccount] = operation
        logoutErrors.removeValue(forKey: gw.sessionAccount)
        state = .signingOut
        serverLogouts.enter()
        let session = cachedSessions[gw.sessionAccount]
        cachedSessions.removeValue(forKey: gw.sessionAccount)
        defaults.set(true, forKey: sessionRevocationKey(gw))
        if case .failure(let error) = KeychainStore.clear(gateway: gw) {
            operation.failures.append("The saved session could not be deleted from Keychain (\(error.code)).")
        } else {
            defaults.removeObject(forKey: sessionRevocationKey(gw))
        }

        let finishWebCleanup: (Result<Void, NSError>) -> Void = { [weak self, weak operation] result in
            DispatchQueue.main.async {
                guard let self, let operation, operation.webKitPending, self.logoutOperations[gw.sessionAccount] === operation else { return }
                operation.webKitPending = false
                if case .failure(let error) = result {
                    operation.failures.append("Browser sign-in data could not be cleared (\(error.code)).")
                }
                self.finishLogoutIfReady(gateway: gw, operation: operation)
            }
        }
        clearWebsiteData(gw, finishWebCleanup)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            finishWebCleanup(.failure(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
        }

        // Detach leaves the session available for the explicit, observable F5 hangup.
        stopCurrentProcess(intent: .detach) { [weak self, weak operation] in
            guard let self, let operation, self.logoutOperations[gw.sessionAccount] === operation else { return }
            guard let session else {
                operation.serverPending = false
                self.finishLogoutIfReady(gateway: gw, operation: operation)
                return
            }
            self.sendServerHangup(session: session, gateway: gw) { [weak self, weak operation] result in
                guard let self, let operation, self.logoutOperations[gw.sessionAccount] === operation else { return }
                operation.serverPending = false
                if case .failure(let error) = result {
                    operation.failures.append(error.localizedDescription)
                }
                self.finishLogoutIfReady(gateway: gw, operation: operation)
            }
        }
    }

    private func finishLogoutIfReady(gateway: UWGateway, operation: LogoutOperation) {
        guard logoutOperations[gateway.sessionAccount] === operation, !operation.webKitPending, !operation.serverPending,
              processGateway != gateway || process == nil else { return }
        logoutOperations.removeValue(forKey: gateway.sessionAccount)
        let result: Result<Void, NSError>
        if operation.failures.isEmpty {
            logoutErrors.removeValue(forKey: gateway.sessionAccount)
            if selectedGateway == gateway && state == .signingOut { state = .disconnected }
            result = .success(())
        } else {
            let message = operation.failures.joined(separator: " ")
            logoutErrors[gateway.sessionAccount] = message
            if selectedGateway == gateway && state == .signingOut { state = .error(message) }
            result = .failure(NSError(domain: "com.blueagle.uwvpn.logout", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: message]))
        }
        for completion in operation.completions { completion(result) }
        serverLogouts.leave()
    }

    func quitAsync(completion: @escaping () -> Void) {
        generation &+= 1
        desiredConnected = false
        reconnectWorkItem?.cancel()
        readinessTimer?.cancel()
        keepaliveTimer?.invalidate()
        keepaliveTask?.cancel()
        activeLogin?.closeSilently()
        activeLogin = nil

        let pending = serverLogouts
        stopCurrentProcess(intent: .detach) {
            pending.notify(queue: .main, execute: completion)
        }
    }

    func handleNetworkStatus(online: Bool) {
        let wasOnline = networkOnline
        networkOnline = online
        relay.invalidateNetworkCache()

        guard desiredConnected, activeLogin == nil else { return }
        if !online {
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            if process != nil, stopIntent == .none { retryAfterStopping(expectedGeneration: generation) }
            return
        }

        let currentIface = relay.currentPhysicalInterfaceName()
        let ifaceChanged = (lastPhysicalInterface != nil && currentIface != nil && currentIface != lastPhysicalInterface)
        if ifaceChanged {
            lastPhysicalInterface = currentIface
        }

        if process == nil || !(process?.isRunning ?? false) {
            if reconnectWorkItem == nil && (!wasOnline || state != .connecting) {
                scheduleReconnect(delay: 1.0)
            }
            return
        }

        if ifaceChanged, stopIntent == .none, let proc = process, proc.isRunning {
            // A fresh connection binds to the new interface and proves an upstream path.
            retryAfterStopping(expectedGeneration: generation)
        } else if !wasOnline {
            checkSocksHealth(refreshSession: true)
        }
    }

    func handleSystemWake() {
        relay.invalidateNetworkCache()
        guard desiredConnected, activeLogin == nil, networkOnline else { return }
        if process == nil || !(process?.isRunning ?? false) {
            scheduleReconnect(delay: 1.5)
            return
        }
        if stopIntent == .none {
            // A successful local SOCKS5 greeting cannot validate a resumed VPN path.
            retryAfterStopping(expectedGeneration: generation)
        }
    }

    private func startSocksHealthMonitoring() {
        stopSocksHealthMonitoring()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.checkSocksHealth()
        }
        timer.tolerance = 0.25
        socksHealthTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopSocksHealthMonitoring() {
        socksHealthTimer?.invalidate()
        socksHealthTimer = nil
        socksHealthProbe = nil
        socksHealthTimeout?.cancel()
        socksHealthTimeout = nil
        socksHealthFailures = 0
        nextUpstreamProbe = .distantPast
        refreshSessionAfterProbe = false
    }

    private func checkSocksHealth(refreshSession: Bool = false) {
        guard state.isConnected, desiredConnected, stopIntent == .none,
              let proc = process, proc.isRunning else { return }
        refreshSessionAfterProbe = refreshSessionAfterProbe || refreshSession
        guard socksHealthProbe == nil else { return }
        let gen = generation
        let probe = UUID()
        let gw = selectedGateway
        socksHealthProbe = probe
        let nowNeedsUpstreamProbe = gw.effectiveHealthCheckURL != nil && Date() >= nextUpstreamProbe
        let timeoutResult: TunnelProbeResult = nowNeedsUpstreamProbe ? .upstream(.degraded) : .localUnavailable
        let timeout = DispatchWorkItem { [weak self] in
            self?.finishSocksHealthProbe(probe: probe, result: timeoutResult,
                                         expectedGeneration: gen, process: proc, gateway: gw)
        }
        socksHealthTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: timeout)
        let complete: (TunnelProbeResult) -> Void = { [weak self] result in
            DispatchQueue.main.async {
                self?.finishSocksHealthProbe(probe: probe, result: result,
                                             expectedGeneration: gen, process: proc, gateway: gw)
            }
        }
        guard let port = selectedRoute?.socksPort else { return }
        if nowNeedsUpstreamProbe {
            nextUpstreamProbe = Date().addingTimeInterval(30)
            tunnelProbe(gw, port, complete)
        } else if gw.effectiveHealthCheckURL == nil {
            tunnelProbe(gw, port, complete)
        } else {
            DispatchQueue.global(qos: .utility).async {
                complete(Self.probeSocks5Handshake(port: port) ? .upstream(.localReady) : .localUnavailable)
            }
        }
    }

    private func finishSocksHealthProbe(probe: UUID, result: TunnelProbeResult,
                                        expectedGeneration gen: UInt64, process proc: Process, gateway: UWGateway) {
        guard socksHealthProbe == probe else { return }
        socksHealthProbe = nil
        socksHealthTimeout?.cancel()
        socksHealthTimeout = nil
        guard generation == gen, process === proc, proc.isRunning,
              desiredConnected, state.isConnected, stopIntent == .none, selectedGateway == gateway else { return }
        if case .upstream(let health) = result {
            socksHealthFailures = 0
            if case .connected(let since, let previous) = state, health != .localReady {
                if previous != health { state = .connected(since: since, health: health) }
                if health == .upstreamAvailable && Date().timeIntervalSince(since) >= 60 {
                    reconnectAttempts = 0
                }
            }
            if health != .degraded, refreshSessionAfterProbe {
                refreshSessionAfterProbe = false
                keepaliveTask?.cancel()
                keepaliveTask = nil
                keepaliveRequest = nil
                performKeepalive(expectedGeneration: gen)
            }
            return
        }

        socksHealthFailures += 1
        guard socksHealthFailures >= 2 else { return }
        Self.logger.error("SOCKS5 stopped responding while OpenConnect was running. Reconnecting with the saved session.")
        retryAfterStopping(expectedGeneration: gen)
    }

    private func retryAfterStopping(expectedGeneration gen: UInt64) {
        reconnectAttempts += 1
        state = .reconnecting(attempt: reconnectAttempts)
        stopCurrentProcess(intent: .detach) { [weak self] in
            guard let self, self.generation == gen, self.desiredConnected else { return }
            self.scheduleReconnect(delay: self.retryDelay)
        }
    }

    private var retryDelay: TimeInterval {
        min(UWConfig.maxReconnectBackoffSec, pow(2.0, Double(max(0, min(reconnectAttempts - 1, 5)))))
    }

    private func reloadKeychainCache(for gateway: UWGateway) {
        guard !defaults.bool(forKey: sessionRevocationKey(gateway)) else { return }
        switch KeychainStore.load(gateway: gateway) {
        case .success(let session):
            if let session, session.isValidNow {
                cachedSessions[gateway.sessionAccount] = session
            } else {
                cachedSessions.removeValue(forKey: gateway.sessionAccount)
            }
        case .failure:
            cachedSessions.removeValue(forKey: gateway.sessionAccount)
        }
    }

    private func sessionRevocationKey(_ gateway: UWGateway) -> String { "signedOut.\(gateway.sessionAccount)" }

    private func startWhenProcessStopped(generation gen: UInt64, intent: StopIntent = .detach, then action: @escaping () -> Void) {
        guard process != nil else {
            action()
            return
        }
        stopCurrentProcess(intent: intent) { [weak self] in
            guard let self, self.generation == gen, self.desiredConnected else { return }
            action()
        }
    }

    private func openLoginWindow(for gateway: UWGateway, expectedGeneration gen: UInt64) {
        guard generation == gen, desiredConnected, activeLogin == nil else { return }
        state = .authenticating
        let controller = WebLoginController(
            gateway: gateway,
            relayPort: relay.port,
            onComplete: { [weak self] session in
                guard let self, self.generation == gen else { return }
                self.activeLogin = nil
                self.cachedSessions[gateway.sessionAccount] = session
                self.logoutErrors.removeValue(forKey: gateway.sessionAccount)
                if case .success = KeychainStore.save(session: session, gateway: gateway) {
                    self.defaults.removeObject(forKey: self.sessionRevocationKey(gateway))
                }
                self.reconnectAttempts = 0
                if self.desiredConnected && self.selectedGateway == gateway {
                    self.startOpenConnect(with: session, gateway: gateway, expectedGeneration: gen)
                } else {
                    self.state = .disconnected
                }
            },
            onCancel: { [weak self] in
                guard let self, self.generation == gen else { return }
                self.activeLogin = nil
                self.desiredConnected = false
                self.state = .disconnected
            }
        )
        activeLogin = controller
        controller.show()
    }

    private func startOpenConnect(with session: StoredSession, gateway: UWGateway, expectedGeneration gen: UInt64) {
        guard generation == gen, desiredConnected else { return }
        guard networkOnline else {
            scheduleReconnect(delay: retryDelay)
            return
        }

        guard selectedGateway == gateway, let route = selectedRoute else {
            desiredConnected = false
            state = .error(selectionIssue ?? "No verified SOCKS binding for this gateway.")
            return
        }
        guard portIsAvailable(route.socksPort) else {
            reconnectAttempts += 1
            scheduleReconnect(delay: retryDelay, occupiedPort: route.socksPort)
            return
        }
        guard let resources = Bundle.main.resourcePath else {
            desiredConnected = false
            state = .error("Missing app resources")
            return
        }

        stopIntent = .none
        lastPhysicalInterface = relay.currentPhysicalInterfaceName()
        let run: OpenConnectProcess
        do {
            run = try OpenConnectProcess(gateway: gateway, port: route.socksPort, relayPort: relay.port,
                                         resourceDirectory: resources, onErrno: { [weak self] process, runID, code in
                Self.logger.error("tun-socks terminated with errno \(code, privacy: .public).")
                guard code == EADDRINUSE, let self, self.process === process, self.child?.id == runID,
                      self.generation == gen, self.stopIntent == .none, self.desiredConnected,
                      self.selectedGateway == gateway else { return }
                self.reconnectAttempts += 1
                self.state = .portOccupied(route.socksPort)
                self.stopCurrentProcess(intent: .detach) { [weak self] in
                    guard let self, self.generation == gen, self.desiredConnected else { return }
                    self.scheduleReconnect(delay: self.retryDelay, occupiedPort: route.socksPort)
                }
            }, onExit: { [weak self] process, runID, exitCode in
                self?.handleProcessExit(process: process, runID: runID, exitCode: exitCode, procGeneration: gen, gateway: gateway)
            })
            try run.start()
        } catch {
            desiredConnected = false
            state = .error(error is ConfigurationError ? error.localizedDescription : "Failed to launch OpenConnect")
            return
        }
        child = run
        processGateway = gateway
        state = .connecting
        do { try run.send(session) }
        catch {
            stopCurrentProcess(intent: .detach) { [weak self] in
                guard let self, self.generation == gen else { return }
                self.reconnectAttempts += 1
                self.scheduleReconnect(delay: self.retryDelay)
            }
            return
        }

        let deadline = DispatchTime.now() + .seconds(30)
        pollForSocksReadiness(expectedGeneration: gen, gateway: gateway, deadline: deadline)
    }

    private func pollForSocksReadiness(expectedGeneration gen: UInt64, gateway: UWGateway, deadline: DispatchTime) {
        guard generation == gen, desiredConnected, stopIntent == .none, let proc = process, proc.isRunning else { return }
        guard let port = selectedRoute?.socksPort else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ready = Self.probeSocks5Handshake(port: port)
            DispatchQueue.main.async {
                guard let self, self.generation == gen, self.desiredConnected, self.stopIntent == .none,
                      let currentProc = self.process, currentProc === proc, currentProc.isRunning else {
                    return
                }
                if ready {
                    self.state = .connected(since: Date(), health: gateway.effectiveHealthCheckURL == nil ? .unverified : .localReady)
                    self.startSocksHealthMonitoring()
                    self.startKeepaliveTimer(expectedGeneration: gen)
                    return
                }
                if DispatchTime.now() >= deadline {
                    Self.logger.error("SOCKS5 startup timed out. Retrying with the saved session.")
                    self.retryAfterStopping(expectedGeneration: gen)
                    return
                }
                let item = DispatchWorkItem { [weak self] in
                    self?.pollForSocksReadiness(expectedGeneration: gen, gateway: gateway, deadline: deadline)
                }
                self.readinessTimer = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
            }
        }
    }

    private func handleProcessExit(process terminated: Process, runID: String, exitCode: Int32, procGeneration: UInt64, gateway: UWGateway) {
        guard self.process === terminated, child?.id == runID else { return }
        child = nil
        self.processGateway = nil
        stopSocksHealthMonitoring()
        stopKillTimer?.cancel()
        stopKillTimer = nil
        readinessTimer?.cancel()
        readinessTimer = nil
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        keepaliveRequest = nil

        let waiters = stopWaiters
        stopWaiters.removeAll()
        let activeStopIntent = stopIntent
        stopIntent = .none
        onStateChange()
        for waiter in waiters { waiter() }

        if activeStopIntent != .none || generation != procGeneration || !desiredConnected || selectedGateway != gateway {
            if !desiredConnected && waiters.isEmpty && logoutOperations.isEmpty {
                state = .disconnected
            }
            return
        }

        // OpenConnect exits with code 2 on rejected/expired cookie.
        if exitCode == 2 {
            cachedSessions.removeValue(forKey: gateway.sessionAccount)
            _ = KeychainStore.clear(gateway: gateway)
            openLoginWindow(for: gateway, expectedGeneration: procGeneration)
            return
        }

        if !networkOnline {
            state = .reconnecting(attempt: reconnectAttempts)
            return
        }

        if let session = inMemoryCachedSession(for: gateway), session.isValidNow {
            reconnectAttempts += 1
            scheduleReconnect(delay: retryDelay)
        } else {
            cachedSessions.removeValue(forKey: gateway.sessionAccount)
            _ = KeychainStore.clear(gateway: gateway)
            openLoginWindow(for: gateway, expectedGeneration: procGeneration)
        }
    }

    private func scheduleReconnect(delay: TimeInterval, occupiedPort: UInt16? = nil) {
        let gen = generation
        reconnectWorkItem?.cancel()
        let reconnecting = occupiedPort.map { TunnelState.portOccupied($0) } ?? .reconnecting(attempt: reconnectAttempts)
        if state != reconnecting { state = reconnecting }
        guard networkOnline else {
            reconnectWorkItem = nil
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen, self.desiredConnected, self.networkOnline else { return }
            self.reconnectWorkItem = nil
            let gw = self.selectedGateway
            if let session = self.inMemoryCachedSession(for: gw) {
                self.startWhenProcessStopped(generation: gen) { [weak self] in
                    self?.startOpenConnect(with: session, gateway: gw, expectedGeneration: gen)
                }
            } else {
                self.openLoginWindow(for: gw, expectedGeneration: gen)
            }
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func stopCurrentProcess(intent: StopIntent, completion: @escaping () -> Void) {
        stopSocksHealthMonitoring()
        readinessTimer?.cancel()
        readinessTimer = nil
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        keepaliveRequest = nil
        guard let child else {
            completion()
            return
        }
        stopWaiters.append(completion)
        if stopIntent == .none {
            stopIntent = intent
            onStateChange()
            guard child.process.isRunning else { return }
            child.terminate()

            let killItem = DispatchWorkItem { [weak self] in
                guard self?.child === child else { return }
                child.terminate(force: true)
            }
            stopKillTimer?.cancel()
            stopKillTimer = killItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: killItem)
        }
    }

    private func managedURLSession() -> URLSession {
        if let urlSession { return urlSession }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: UWConfig.loopbackHost,
            kCFNetworkProxiesHTTPPort as String: Int(relay.port),
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: UWConfig.loopbackHost,
            kCFNetworkProxiesHTTPSPort as String: Int(relay.port)
        ]
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 12
        config.httpShouldSetCookies = false
        configureSession(config)
        let s = URLSession(configuration: config, delegate: GatewayRequestDelegate(), delegateQueue: nil)
        urlSession = s
        return s
    }

    private func startKeepaliveTimer(expectedGeneration gen: UInt64) {
        keepaliveTimer?.invalidate()
        keepaliveTimer = Timer.scheduledTimer(withTimeInterval: UWConfig.keepaliveInterval, repeats: true) { [weak self] _ in
            self?.performKeepalive(expectedGeneration: gen)
        }
    }

    private func performKeepalive(expectedGeneration gen: UInt64) {
        guard generation == gen, desiredConnected, state.isConnected, stopIntent == .none else { return }
        let gw = selectedGateway
        guard let session = cachedSessions[gw.sessionAccount], keepaliveTask == nil else { return }

        let url = gw.gatewayURL.appendingPathComponent("vdesk/timeoutagent-i.php")
        var req = URLRequest(url: url)
        req.setValue(UWConfig.linuxUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(session.cookieHeader, forHTTPHeaderField: "Cookie")

        let requestID = UUID()
        keepaliveRequest = requestID
        let task = managedURLSession().dataTask(with: req) { [weak self] _, response, error in
            DispatchQueue.main.async {
                guard let self, self.keepaliveRequest == requestID else { return }
                self.keepaliveTask = nil
                self.keepaliveRequest = nil
                guard self.generation == gen, self.desiredConnected, self.selectedGateway == gw else { return }
                if error != nil { return }
                guard let http = response as? HTTPURLResponse else { return }
                guard http.url?.host?.lowercased() == gw.gatewayHost else { return }

                let headerFields = http.allHeaderFields as? [String: String] ?? [:]
                let cookies = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: url)
                let deleted = cookies.contains { $0.name == "MRHSession" && $0.value == "deleted" }
                let path = http.url?.path.lowercased() ?? ""
                if deleted || path.contains("hangup") || path.contains("my.policy") || http.statusCode == 401 || http.statusCode == 403 {
                    self.cachedSessions.removeValue(forKey: gw.sessionAccount)
                    _ = KeychainStore.clear(gateway: gw)
                    self.stopCurrentProcess(intent: .detach) { [weak self] in
                        guard let self, self.generation == gen, self.desiredConnected else { return }
                        self.openLoginWindow(for: gw, expectedGeneration: gen)
                    }
                    return
                }

                guard (200...399).contains(http.statusCode) else { return }
                var updated = session
                if let mrh = cookies.first(where: { $0.name == "MRHSession" && StoredSession.isValidToken($0.value) }) {
                    updated.sessionID = mrh.value
                }
                if let f5st = cookies.first(where: { $0.name == "F5_ST" && StoredSession.isValidToken($0.value) }) {
                    updated.f5ST = f5st.value
                    updated.expiresAt = StoredSession.parseF5STExpiration(f5st.value) ?? updated.expiresAt
                }
                updated.savedAt = Date().timeIntervalSince1970
                if updated != session {
                    self.cachedSessions[gw.sessionAccount] = updated
                    _ = KeychainStore.save(session: updated, gateway: gw)
                    self.onStateChange()
                }
            }
        }
        keepaliveTask = task
        task.resume()
    }

    private func sendServerHangup(session: StoredSession, gateway: UWGateway,
                                  completion: @escaping (Result<Void, NSError>) -> Void) {
        let url = gateway.gatewayURL.appendingPathComponent("vdesk/hangup.php3")
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "hangup_error", value: "1")]
        guard let hangupURL = comps?.url else {
            completion(.failure(NSError(domain: "com.blueagle.uwvpn.logout", code: 1)))
            return
        }
        var req = URLRequest(url: hangupURL)
        req.setValue(UWConfig.linuxUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(session.cookieHeader, forHTTPHeaderField: "Cookie")
        managedURLSession().dataTask(with: req) { _, response, error in
            let http = response as? HTTPURLResponse
            let fields = http?.allHeaderFields as? [String: String] ?? [:]
            let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: hangupURL)
            let deleted = cookies.contains {
                $0.name == "MRHSession" && ($0.value == "deleted" || ($0.expiresDate.map { $0 <= Date() } ?? false))
            }
            let confirmed = error == nil && http?.url == hangupURL &&
                (200..<400).contains(http?.statusCode ?? 0) && deleted
            DispatchQueue.main.async {
                if confirmed {
                    completion(.success(()))
                } else {
                    Self.logger.error("F5 server logout was not confirmed by explicit session-cookie deletion.")
                    completion(.failure(NSError(domain: "com.blueagle.uwvpn.logout", code: 2,
                                                userInfo: [NSLocalizedDescriptionKey: "F5 server sign-out could not be confirmed."])))
                }
            }
        }.resume()
    }

    func testConnection(completion: @escaping (String) -> Void) {
        let gw = selectedGateway
        guard let port = selectedRoute?.socksPort else {
            completion(selectionIssue ?? "No verified SOCKS binding for this gateway.")
            return
        }
        tunnelProbe(gw, port) { result in
            let health: String
            switch result {
            case .localUnavailable:
                health = "Local SOCKS5 proxy did not respond"
            case .upstream(.unverified):
                health = "Upstream health test: Unverified (no healthCheckURL configured)"
            case .upstream(.degraded):
                health = "Upstream health test (\(gw.effectiveHealthCheckURL?.host ?? gw.gatewayHost)): Failed"
            case .upstream(.upstreamAvailable):
                health = "Upstream health test (\(gw.effectiveHealthCheckURL?.host ?? gw.gatewayHost)): Available"
            case .upstream(.localReady):
                health = "Upstream health test: Local proxy ready"
            }
            DispatchQueue.main.async { completion("Gateway: \(gw.title)\n\(health)") }
        }
    }

    private static func probeSocks5Handshake(port: UInt16) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr(UWConfig.loopbackHost))
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connected else { return false }

        let greeting: [UInt8] = [0x05, 0x01, 0x00]
        let sent = greeting.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, greeting.count, 0) }
        guard sent == greeting.count else { return false }

        var reply = [UInt8](repeating: 0, count: 2)
        let n = Darwin.recv(fd, &reply, reply.count, MSG_WAITALL)
        return n == 2 && reply[0] == 0x05 && reply[1] == 0x00
    }

}
