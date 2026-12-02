import AppKit
import Darwin
import Network
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var relay: GatewayRelay?
    private var configuration = GatewayConfiguration.presets
    private var configurationValid = true
    private var installingModule = false
    private var instanceLock: FileLock?
    private var publication: RulePublication?
    private var endpoints = EndpointTable(routes: [:], issues: [:], warnings: [])
    private var ruleStatus = "Waiting for Surge readback"
    private var lastRuleEndpoint: String?
    private var reloading = false
    private var quitting = false
    private var runner: TunnelRunner?
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let pathMonitor = NWPathMonitor()
    private var networkDebounce: DispatchWorkItem?
    private var lastPathSatisfied: Bool?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        do {
            let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
            var path = [CChar](repeating: 0, count: size)
            guard size > 0, confstr(_CS_DARWIN_USER_TEMP_DIR, &path, size) == size else {
                throw ConfigurationError("Could not find the per-user macOS temporary directory.")
            }
            let lockURL = URL(fileURLWithPath: String(cString: path), isDirectory: true).appendingPathComponent("com.blueagle.uwvpn.instance.lock")
            guard let lock = try FileLock(lockURL, nonblocking: true) else { NSApp.terminate(nil); return }
            instanceLock = lock
        } catch {
            showAlert("Could not acquire the UWVPN instance lock", error.localizedDescription)
            NSApp.terminate(nil)
            return
        }
        publication = RulePublication { [weak self] status in
            self?.ruleStatus = status
            self?.rebuildMenu()
        }
        readConfiguration()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.menu = menu
        configureRunner()
        guard runner != nil else { return }
        refreshRuleIntent()

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil
        )

        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = (path.status == .satisfied)
            DispatchQueue.main.async {
                guard let self, !self.quitting else { return }
                if self.lastPathSatisfied == nil {
                    self.lastPathSatisfied = online
                    guard let runner = self.runner, !self.reloading else { return }
                    runner.handleNetworkStatus(online: online)
                    if runner.autoConnectEnabled && runner.inMemoryCachedSession() != nil { runner.connect() }
                    return
                }
                self.lastPathSatisfied = online
                self.networkDebounce?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.reloading, !self.quitting else { return }
                    self.runner?.handleNetworkStatus(online: online)
                }
                self.networkDebounce = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
            }
        }
        pathMonitor.start(queue: DispatchQueue.global(qos: .utility))
    }

    private func readConfiguration() {
        do {
            configuration = try GatewayConfiguration.load()
            configurationValid = true
            var binding = EndpointBindings(support: UWConfig.supportDirectory)
            binding.discoverSources = {
                guard FileManager.default.isExecutableFile(atPath: UWConfig.surgeCLIPath) else { return (nil, [], [], false) }
                let command = { try SurgeModule.command($0) }
                do {
                    let profile = try SurgeModule.profile(command)
                    let active = URL(fileURLWithPath: profile.path)
                    do {
                        let module = try SurgeModule.installed(command)
                        return (active, module.map { [$0.url] } ?? [], [], false)
                    } catch {
                        return (active, [], [], true)
                    }
                } catch {
                    return (nil, [], ["Cannot identify the active Surge Profile: \(error.localizedDescription)"], false)
                }
            }
            endpoints = try binding.resolve(configuration, legacyConfiguration: FileManager.default.fileExists(atPath: GatewayConfiguration.file.path))
        } catch {
            configurationValid = false
            endpoints = EndpointTable(routes: [:], issues: Dictionary(uniqueKeysWithValues: configuration.gateways.map { ($0.id, error.localizedDescription) }), warnings: [])
            showAlert("Could not load gateway bindings", "\(error.localizedDescription)\n\nCorrect the configuration and reload it from the Gateway menu.")
        }
        if configurationValid {
            publication?.retainConfiguredEndpoints(Set(configuration.gateways.map { GatewayRoute(gateway: $0).endpoint }))
        }
    }

    private func configureRunner() {
        let relay = GatewayRelay(gateways: configuration.gateways)
        do {
            try relay.start()
        } catch {
            let alert = NSAlert()
            alert.messageText = "UWVPN failed to start local gateway relay"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        self.relay = relay

        if let runner {
            runner.reconfigure(relay: relay, configuration: configuration, endpoints: endpoints)
        } else {
            runner = TunnelRunner(relay: relay, configuration: configuration, endpoints: endpoints) { [weak self] in
                self?.refreshRuleIntent()
                self?.rebuildMenu()
                self?.updateStatusIcon()
            }
        }

        updateStatusIcon()
        rebuildMenu()
    }

    private func refreshRuleIntent() {
        guard !reloading, !quitting, let runner else { return }
        updateRuleIntent(route: runner.selectedRoute, run: runner.currentRuleRun)
    }

    private func updateRuleIntent(route: GatewayRoute?, run: RuleRun?) {
        if lastRuleEndpoint != route?.endpoint {
            if lastRuleEndpoint != nil { ruleStatus = "Rules pending • Previous gateway rules may still be in use" }
            lastRuleEndpoint = route?.endpoint
        }
        publication?.update(route: route, hosts: configuration.bypassHosts, run: run)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard publication != nil else { return .terminateNow }
        if quitting { return .terminateLater }
        quitting = true
        pathMonitor.cancel()
        networkDebounce?.cancel()
        let done = DispatchGroup()
        if let runner { done.enter(); runner.quitAsync { done.leave() } }
        if let publication { done.enter(); publication.close { done.leave() } }
        done.notify(queue: .main) { [self] in
            relay?.stop()
            instanceLock = nil
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc private func systemDidWake() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, !self.reloading, !self.quitting else { return }
            self.runner?.handleSystemWake()
        }
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button, let runner else { return }
        let symbolName: String
        switch runner.state {
        case .connected(_, .upstreamAvailable):
            symbolName = "lock.shield.fill"
        case .connected(_, .degraded):
            symbolName = "exclamationmark.shield"
        case .connected:
            symbolName = "lock.shield"
        case .authenticating, .connecting, .signingOut, .reconnecting, .portOccupied:
            symbolName = "arrow.triangle.2.circlepath"
        case .disconnected, .error:
            symbolName = "lock.shield"
        }
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "UWVPN") {
            image.isTemplate = true
            button.image = image
        }
        button.title = runner.state.isConnected ? " UW" : ""
    }

    private func rebuildMenu() {
        guard let runner else { return }
        menu.removeAllItems()

        let binding = runner.selectedRoute.map { "\($0.policyName)  •  socks5://\(UWConfig.loopbackHost):\($0.socksPort)" }
        let header = NSMenuItem(title: binding ?? "SOCKS binding unavailable", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let gw = runner.selectedGateway
        let cached = runner.inMemoryCachedSession()
        let expiryLabel = cached?.remainingDescription.map { "\($0) left" } ?? "active"
        let statusText: String
        if runner.isSigningOut {
            statusText = "Signing out and clearing browser data…"
        } else if let logoutError = runner.logoutError() {
            statusText = "Sign-out incomplete: \(logoutError)"
        } else if let issue = runner.selectionIssue {
            statusText = issue
        } else { switch runner.state {
        case .disconnected:
            if let cached {
                statusText = cached.remainingDescription.map { "Disconnected • Cached Session (\($0) left)" } ?? "Disconnected • Cached Session"
            } else {
                statusText = "Disconnected • Login required"
            }
        case .authenticating:
            statusText = gw.isUWPreset ? "Waiting for UW NetID / Duo…" : "Waiting for web login…"
        case .connecting:
            statusText = "Connecting to \(gw.shortLabel)…"
        case .connected(_, let health):
            switch health {
            case .localReady: statusText = "Local proxy ready • Checking upstream"
            case .upstreamAvailable: statusText = "Connected (\(gw.shortLabel)) • \(expiryLabel)"
            case .degraded: statusText = "Local proxy ready • Upstream health check failed"
            case .unverified: statusText = "Local proxy ready • Upstream unverified"
            }
        case .signingOut:
            statusText = "Signing out and clearing browser data…"
        case .reconnecting(let attempt):
            statusText = "Reconnecting (attempt \(attempt))…"
        case .portOccupied(let port):
            statusText = "SOCKS port \(port) in use • Waiting for it to become available"
        case .error(let msg):
            statusText = "Error: \(msg)"
        } }
        let statusRow = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        statusRow.isEnabled = false
        menu.addItem(statusRow)
        menu.addItem(NSMenuItem(title: ruleStatus, action: nil, keyEquivalent: ""))
        for warning in endpoints.warnings { menu.addItem(NSMenuItem(title: warning, action: nil, keyEquivalent: "")) }

        menu.addItem(.separator())

        if runner.isSigningOut {
            let signingOut = NSMenuItem(title: "Signing Out…", action: nil, keyEquivalent: "")
            signingOut.isEnabled = false
            menu.addItem(signingOut)
        } else if runner.state.isBusyOrUp {
            let disc = NSMenuItem(title: "Disconnect (Keep Session)", action: #selector(disconnectAction), keyEquivalent: "")
            disc.target = self
            menu.addItem(disc)
        } else {
            let title = cached != nil ? "Connect (Use Saved Session)" : "Connect (Web Login)…"
            let conn = NSMenuItem(title: title, action: #selector(connectAction), keyEquivalent: "")
            conn.target = self
            menu.addItem(conn)
        }

        let reauth = NSMenuItem(title: "Re-authenticate via Browser…", action: #selector(reauthAction), keyEquivalent: "")
        reauth.target = self
        menu.addItem(reauth)

        let signOut = NSMenuItem(title: "Sign Out & Clear Saved Session", action: #selector(signOutAction), keyEquivalent: "")
        signOut.target = self
        menu.addItem(signOut)

        menu.addItem(.separator())

        let gatewayMenu = NSMenu()
        for option in configuration.gateways {
            let item = NSMenuItem(title: option.title, action: #selector(selectGateway(_:)), keyEquivalent: "")
            item.representedObject = option.id
            item.state = (option == runner.selectedGateway) ? .on : .off
            item.target = self
            gatewayMenu.addItem(item)
        }
        gatewayMenu.addItem(.separator())
        let edit = NSMenuItem(title: "Edit Gateway Configuration…", action: #selector(editGatewayConfiguration), keyEquivalent: "")
        edit.target = self
        gatewayMenu.addItem(edit)
        let reload = NSMenuItem(title: "Reload Gateway Configuration", action: #selector(reloadGatewayConfiguration), keyEquivalent: "")
        reload.target = self
        gatewayMenu.addItem(reload)
        let gatewayRoot = NSMenuItem(title: "Gateway: \(gw.shortLabel)", action: nil, keyEquivalent: "")
        gatewayRoot.submenu = gatewayMenu
        menu.addItem(gatewayRoot)

        let testItem = NSMenuItem(title: "Test VPN Connectivity", action: #selector(testAction), keyEquivalent: "")
        testItem.target = self
        menu.addItem(testItem)

        let openRules = NSMenuItem(title: "Open Split Rules Folder", action: #selector(openSupportFolder), keyEquivalent: "")
        openRules.target = self
        menu.addItem(openRules)

        let install = NSMenuItem(title: installingModule ? "Updating Surge Module…" : "Install / Update Surge Module…", action: #selector(installSurgeModule), keyEquivalent: "")
        install.target = self
        install.isEnabled = !installingModule
        menu.addItem(install)
        if configuration.gateways.contains(where: { !$0.usesUWRoute }) {
            let copyPolicies = NSMenuItem(title: "Copy Custom Surge Policies", action: #selector(copyCustomSurgePolicies), keyEquivalent: "")
            copyPolicies.target = self
            menu.addItem(copyPolicies)
        }

        menu.addItem(.separator())

        let autoItem = NSMenuItem(title: "Auto-Connect on Launch (if cached)", action: #selector(toggleAutoConnect), keyEquivalent: "")
        autoItem.state = runner.autoConnectEnabled ? .on : .off
        autoItem.target = self
        menu.addItem(autoItem)

        let loginItem = NSMenuItem(title: "Launch UWVPN at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        loginItem.target = self
        menu.addItem(loginItem)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit UWVPN (Keep Session Cached)", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func connectAction() {
        guard !reloading else { return }
        runner?.connect(forceLogin: false)
    }

    @objc private func reauthAction() {
        guard !reloading else { return }
        runner?.connect(forceLogin: true)
    }

    @objc private func disconnectAction() {
        guard !reloading else { return }
        runner?.disconnect(logoutOnServer: false)
    }

    @objc private func signOutAction() {
        guard !reloading else { return }
        runner?.disconnect(logoutOnServer: true) { [weak self] result in
            if case .failure(let error) = result {
                self?.showAlert("Sign-out incomplete", error.localizedDescription)
            }
        }
        rebuildMenu()
    }

    @objc private func selectGateway(_ sender: NSMenuItem) {
        guard !reloading else { return }
        guard let raw = sender.representedObject as? String,
              let gw = configuration.gateways.first(where: { $0.id == raw }) else { return }
        runner?.selectedGateway = gw
    }

    @objc private func editGatewayConfiguration() {
        do {
            try GatewayConfiguration.createIfMissing()
            guard NSWorkspace.shared.open(GatewayConfiguration.file) else {
                throw ConfigurationError("Open \(GatewayConfiguration.file.path) in a text editor, then reload gateway configuration.")
            }
        } catch {
            showAlert("Could not open gateway configuration", error.localizedDescription)
        }
    }

    @objc private func reloadGatewayConfiguration() {
        guard !reloading, !installingModule, let runner else { return }
        reloading = true
        let reconnect = runner.wantsConnection
        readConfiguration()
        let selected = configuration.gateways.first { $0.id == runner.selectedGateway.id } ?? configuration.defaultSelection
        updateRuleIntent(route: endpoints.route(for: selected), run: nil)
        runner.quitAsync { [weak self] in
            guard let self, !self.quitting else { return }
            self.relay?.stop()
            self.configureRunner()
            self.reloading = false
            self.refreshRuleIntent()
            if let online = self.lastPathSatisfied { self.runner?.handleNetworkStatus(online: online) }
            if reconnect { self.runner?.connect() }
        }
    }

    @objc private func installSurgeModule() {
        guard !installingModule, !reloading else { return }
        guard configurationValid, runner?.selectedRoute != nil else {
            showAlert("Could not install the Surge module", runner?.selectionIssue ?? "Verify the selected gateway binding first.")
            return
        }
        installingModule = true
        rebuildMenu()
        publication?.install { [weak self] result in
            guard let self, !self.quitting else { return }
            self.installingModule = false
            self.rebuildMenu()
            switch result {
            case .success(let message): self.showAlert("Surge module update", message)
            case .failure(let error): self.showAlert("Could not install the Surge module", error.localizedDescription)
            }
        }
    }

    @objc private func copyCustomSurgePolicies() {
        guard !reloading, configurationValid else { return }
        let routes = configuration.gateways.compactMap { endpoints.route(for: $0) }
        guard routes.contains(where: { !$0.gateway.usesUWRoute }) else {
            showAlert("No verified custom bindings", endpoints.issues.values.sorted().joined(separator: "\n"))
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(SurgeModule.profileDefinitions(routes: routes), forType: .string)
        showAlert("Surge policies copied", "Paste the definitions into the matching sections of your active Mac Surge profile. Then install or update the UWVPN module.")
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func testAction() {
        runner?.testConnection { message in
            let alert = NSAlert()
            alert.messageText = "UWVPN Connectivity Test"
            alert.informativeText = message
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    @objc private func openSupportFolder() {
        let dir = UWConfig.supportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func toggleAutoConnect() {
        runner?.autoConnectEnabled.toggle()
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not update Launch at Login"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        rebuildMenu()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
