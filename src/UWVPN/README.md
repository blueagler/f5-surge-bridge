# UWVPN macOS app

## Overview

The AppKit menu owns gateway selection and sign-in. `TunnelRunner` manages OpenConnect and monitors the selected SOCKS port. The gateway relay carries connections to F5 on the physical network interface. The [Go helper](../tun-socks/README.md) serves SOCKS clients.

## Interface

- `GatewayConfiguration.load` reads `~/Library/Application Support/UWVPN/config.json` and supplies UW presets when the file is absent. Field validation covers IDs, root HTTPS URLs, DNS settings and policy names. `EndpointBindings` resolves the validated settings against historical port ownership before the menu offers a listener or policy. [GatewayConfiguration.swift](./Gateway/GatewayConfiguration.swift) · [EndpointBindings.swift](./Gateway/EndpointBindings.swift)
- The menu calls `connect`, `disconnect`, `testConnection` and `quitAsync`. The app forwards network changes and system wake to the runner. `WebLoginController` completes sign-in when WebKit has valid `MRHSession` and `F5_ST` cookies for the gateway host and root path. [AppDelegate.swift](./App/AppDelegate.swift) · [TunnelController.swift](./Session/TunnelController.swift) · [WebLoginWindow.swift](./Session/WebLoginWindow.swift)
- OpenConnect receives the cookie on stdin and runs `tun-bridge.sh <gateway-id> <socks-port> [run-uuid]` in script-tun mode. The script forwards the port, optional UUID and inherited packet descriptor to `tun-socks`. Each OpenConnect launch gets its own UUID. [OpenConnectProcess.swift](./Session/OpenConnectProcess.swift) · [tun-bridge.sh](./tun-bridge.sh)
- `SurgeModule.profileDefinitions` produces custom proxy and legacy group entries for the Profile. `RulePublication` handles manual installs and automatic publication on one queue. It checks the policy referenced by the new rules and requires readback of the ordered effective rules from the local module in the same active Profile. [SurgeModule.swift](./Surge/SurgeModule.swift) · [RulePublication.swift](./Surge/RulePublication.swift)

## Invariants

- `<id>@<lowercase-host>` identifies the saved session and determines the WebKit store and custom SOCKS policy. The two canonical UW ID and host pairs share port `11080` and the `UW-VPN` and `UW-Campus` policies. [GatewayConfiguration.swift](./Gateway/GatewayConfiguration.swift) · [UWPresets.swift](./Gateway/UWPresets.swift)
- The loopback HTTP relay accepts `CONNECT` only to configured gateways on port 443. It binds outgoing gateway sockets to the selected physical interface and excludes unspecified addresses and Surge fake addresses in both IP families. Listener recovery reuses the original port. [GatewayRelay.swift](./Gateway/GatewayRelay.swift)
- A SOCKS greeting proves local readiness. The menu displays `Connected` after a separate upstream probe succeeds. Two consecutive local failures trigger recovery. An upstream probe failure marks the connection degraded and keeps the tunnel running. [TunnelController.swift](./Session/TunnelController.swift) · [AppDelegate.swift](./App/AppDelegate.swift)
- Disconnect retains the session. Sign-out blocks reuse if Keychain deletion fails and waits for browser cleanup and any server hangup. Server confirmation requires an explicit session-cookie deletion or expiry in the hangup response. [TunnelController.swift](./Session/TunnelController.swift)

## Side Effects

- Web sign-in uses a per-gateway WebKit store. The app reads and writes the session in Keychain, sends authenticated keepalives and requests server sign-out. [WebLoginWindow.swift](./Session/WebLoginWindow.swift) · [KeychainStore.swift](./Session/KeychainStore.swift) · [TunnelController.swift](./Session/TunnelController.swift)
- The bridge attempts to write `<gateway-id>-meta.txt` before handing off to the helper. The app polls for complete lists from the current run and its live helper, caches both files together, and retains the references used by confirmed and pending modules. [tun-bridge.sh](./tun-bridge.sh) · [RuleBatches.swift](./Surge/RuleBatches.swift) · [RulePublication.swift](./Surge/RulePublication.swift)
- The publisher persists a pending module transaction before atomic exchange. It compares the exchanged-out bytes against the journal before reload and retains external edits at the reported paths. One app instance owns recovery and cleanup. [ModuleJournal.swift](./Surge/ModuleJournal.swift) · [AppDelegate.swift](./App/AppDelegate.swift)

## Verification

From the repository root, run the fixtures for session recovery, route ownership, Surge reloads and gateway relay recovery.

```sh
/bin/zsh tests/tunnel-recovery.sh
/bin/zsh tests/gateway-routing.sh
/bin/zsh tests/gateway-relay.sh
/bin/zsh -n src/UWVPN/tun-bridge.sh
```
