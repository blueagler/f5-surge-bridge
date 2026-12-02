# UWVPN

UWVPN is a macOS menu bar app for F5 BIG-IP VPNs that use web sign-in. It exposes a fixed loopback SOCKS5 proxy for each configured gateway. The canonical UW gateways use `127.0.0.1:11080` for Surge. OpenConnect and a gVisor userspace stack carry TCP and UDP over the VPN without creating a system tunnel interface or changing macOS routes.

## Install and connect

1. On macOS 26 or later, download `UWVPN-macOS-universal.zip`, unzip it, and move `UWVPN.app` to `/Applications`. [GitHub Releases](https://github.com/blueagler/f5-surge-bridge/releases)
2. Add the definitions in [surge/uw-vpn.conf](surge/uw-vpn.conf) to your Mac Surge profile. Set `udp-relay=true` on `UW-VPN` to use UDP through Surge.
3. With Surge running, open UWVPN and choose **Install / Update Surge Module**. The app writes and enables rules for the configured gateway and login hosts.
4. Choose **Connect (Web Login)** and complete UW NetID and Duo. Use **Campus Only** once to populate the campus split rules. In Surge Rule mode, the `UW-Campus` group prefers `UW-VPN` and uses `DIRECT` when the proxy is unavailable. To send all traffic through UW, select **All Internet** in UWVPN and use `UW-VPN` as the Surge Global Proxy policy.

The menu shows local SOCKS readiness, upstream probe status and Surge rule confirmation separately. Pending confirmation can leave the last confirmed rules in effect while the new proxy already forwards traffic. In particular, an old exclusion can still send new requests directly until Surge confirms withdrawal. The UW presets check the official test page through SOCKS and require its successful VPN result. A custom gateway without `healthCheckURL` shows its upstream as unverified. **Test VPN Connectivity** runs the same check on demand. Proxy hostnames resolve through F5-provided DNS. IPv6 destinations require an IPv6 address and route from the VPN gateway.

**Disconnect (Keep Session)** retains the session for reconnecting. **Sign Out & Clear Saved Session** stops the tunnel and reports failures in Keychain deletion, browser data removal, or server sign-out. If Keychain deletion fails, UWVPN blocks reuse of that saved session across launches.

## Configure gateways

Choose **Gateway → Edit Gateway Configuration** to open `~/Library/Application Support/UWVPN/config.json`. UW presets are included by default. For a custom F5 gateway, use a unique `id`, a display `name`, and a root HTTPS URL on port 443. Choose a `defaultGateway` ID. An existing menu selection takes precedence while its ID remains in the configuration.

```json
{
  "defaultGateway": "work",
  "gateways": [
    {
      "id": "work",
      "name": "Work VPN",
      "gatewayURL": "https://vpn.example.com/",
      "splitRules": true
    }
  ],
  "directHosts": ["login.example.com"]
}
```

Each custom gateway gets a fixed Surge SOCKS policy derived from its `id` with original capitalization and its lowercase host. UWVPN assigns its loopback port once and records the assignment in `endpoint-bindings.json`. A display-name edit keeps the assignment. Removing a gateway keeps its port reserved for that identity. If another process occupies a published port, UWVPN waits for that port. The two canonical UW presets share `127.0.0.1:11080`, `UW-VPN` and `UW-Campus` and have separate sign-in sessions.

New custom split rules use the fixed SOCKS policy by default. To use your own fallback group or other existing Surge policy, set `splitPolicy` to its name, for example `"splitPolicy": "Work Campus"`. `healthCheckURL` sets the HTTPS probe. The active Profile owns policy definitions, group members and fallback behavior. After a gateway switch or restart, UWVPN confirms removal of the previous automatic rules and waits for a complete result from the current tunnel. Both lists may be empty. A same-gateway reconnect can keep confirmed rules while the helper restarts. **All Internet** can reuse **Campus Only** rules confirmed during the current UW selection. Disabling `splitRules` for a custom gateway withdraws its automatic rules when the configuration reloads.

`directHosts` optionally adds Surge exemptions for sign-in domains. After changing the configuration, choose **Gateway → Reload Gateway Configuration**. Choose **Copy Custom Surge Policies** and paste the lines into the matching sections of your active Mac Surge profile. Replace earlier definitions for those policies and retain any user-defined groups you reference. Then run **Install / Update Surge Module**. A missing policy delays automatic rules while SOCKS remains available. UWVPN leaves an absent or disabled Surge module paused until you install or enable it. Keep the definitions for the UW presets. Supported F5 sign-in flows issue both `MRHSession` and `F5_ST` cookies. [UW Surge definitions](surge/uw-vpn.conf)

The gateway relay resolves the VPN host using the physical interface's DNS servers. A gateway can list additional resolver IP addresses in `fallbackDNSServers`. The UW presets default to public fallback servers. Custom gateways default to an empty list. An explicit empty list disables those extra lookups. The relay also consults the macOS resolver if the direct lookups return no usable address. Traffic inside the VPN uses the DNS servers assigned by F5.

## Upgrade and roll back

Before upgrading, save the existing `config.json`, the relevant Surge Profiles and their included files, and `uw-vpn.sgmodule` together. On first launch UWVPN scans the old config and local and locally available iCloud Profiles, including the active Profile and its proxy includes. Keep those files readable during migration. An unreadable proxy source blocks provisional bindings until a complete rescan. Historical custom ports with competing claims stay reserved. Copy the newly assigned policy definitions for affected gateways into each relevant Profile. For a `11080` conflict, correct the conflicting Profile definition and reload the gateway configuration to restore the UW binding. External Profiles that were never present on the Mac are outside the local scan.

The upgrade carries forward the split policy referenced by the old managed module, or the old default if no module existed. If the module does not identify a unique policy for a custom gateway, its verified SOCKS endpoint remains available. Set `splitPolicy` and reload to enable its automatic rules. If a module file is edited while UWVPN is publishing it, the menu reports the files to inspect. **Install / Update Surge Module** is the explicit way to replace those contents and preserves a copy of the conflict.

To roll back, quit the new app, restore the matching old config, Profiles and module, and remove or isolate policy definitions generated by the new app. If the old snapshot already had a conflicting port, correct the old definition or disable the conflicting gateway before starting the old app. Keep the saved module file for recovery. Use a fresh sign-in for any session you signed out of.

## Build and test

Use macOS 26 or later, Xcode, and Go 1.27.3 or newer. The script builds pinned OpenConnect and OpenSSL sources and writes the app to `dist/UWVPN.app`. It reuses a previously built OpenConnect binary in `build/helpers-<arch>/bin/` when the toolchain fingerprint matches.

Personal builds use ad-hoc signing. `Info.plist` records the full Git revision, whether the checkout had local changes, and the distribution mode. Use these builds locally. GitHub Releases publishes Developer ID builds.

```sh
./scripts/build-app.sh
python3 tests/build-release.py
(cd src/tun-socks && CGO_ENABLED=0 go test -mod=readonly ./...)
codesign --verify --deep --strict dist/UWVPN.app
python3 tests/packaged-tunnel.py dist/UWVPN.app
```

See [AGENTS.md](AGENTS.md) for source entry points and verification commands. Pull-request CI builds Apple Silicon, Intel, and Universal archives without signing credentials. It extracts each archive and checks the packaged tunnel. A `vMAJOR.MINOR.PATCH` tag requires a clean checkout and produces Developer ID signed, hardened-runtime archives. Before publishing, CI notarizes all three apps, staples their tickets, verifies the extracted ZIPs with Gatekeeper, and reruns the tunnel check on the final Universal archive.

Configure the `UWVPN_SIGN_IDENTITY` repository variable with the full Developer ID Application certificate name. Configure these repository secrets:

- `UWVPN_DEVELOPER_ID_P12`: the base64-encoded Developer ID certificate and private key.
- `UWVPN_DEVELOPER_ID_P12_PASSWORD`: the certificate import password.
- `UWVPN_CI_KEYCHAIN_PASSWORD`: a strong, random password for temporary CI keychains.
- `UWVPN_APPLE_ID`, `UWVPN_APPLE_PASSWORD`, and `UWVPN_TEAM_ID`: the Apple account and app-specific password used for notarization.

The workflow stores notary credentials only in a temporary runner keychain. Keep certificates, keychain profiles, and notary credentials out of the repository and build logs. A missing signing identity, mismatched tag, ad-hoc public build, or failed notarization stops publication.

## Architecture

Surge sends matching traffic to the active gateway's loopback SOCKS port. The following path carries that traffic in both directions. OpenConnect wraps the helper's raw IP packets in the F5 tunnel.

```mermaid
flowchart LR
    Surge <-->|SOCKS5| Helper["tun-socks / gVisor"]
    Helper <-->|VPNFD datagrams| OC[OpenConnect]
    OC <-->|HTTP CONNECT| Relay[GatewayRelay]
    Relay <-->|Physical interface| F5[F5 gateway]
```

### Subdirectories & system boundaries

- For the app, the helper and the descriptor that OpenConnect passes between processes, see [Runtime components](./src/README.md).
- For architecture builds, signing and archive verification, see [Build and release scripts](./scripts/README.md).

### Global invariants

- Gateway identity determines session storage and route ownership. The ledger records the SOCKS port advertised to Surge. Split CIDRs are published only for address families active in the helper. [EndpointBindings.swift](./src/UWVPN/Gateway/EndpointBindings.swift) · [GatewayConfiguration.swift](./src/UWVPN/Gateway/GatewayConfiguration.swift) · [rules.go](./src/tun-socks/rules.go)
- The gateway relay and SOCKS listener bind to loopback. The helper installs destination routes in its own gVisor stack. OpenConnect uses the relay to reach F5 over the physical interface. [GatewayRelay.swift](./src/UWVPN/Gateway/GatewayRelay.swift) · [OpenConnectProcess.swift](./src/UWVPN/Session/OpenConnectProcess.swift) · [main.go](./src/tun-socks/main.go) · [tunnel.go](./src/tun-socks/tunnel.go)

### Global side effects

- Sign-in persists a gateway-scoped WebKit store and saves the session to Keychain. Explicit sign-out clears local state and contacts F5 when a cached session is available. [WebLoginWindow.swift](./src/UWVPN/Session/WebLoginWindow.swift) · [KeychainStore.swift](./src/UWVPN/Session/KeychainStore.swift) · [TunnelController.swift](./src/UWVPN/Session/TunnelController.swift)
- The helper publishes complete rule batches under `~/Library/Application Support/UWVPN/rules/`. The app publishes the local module and checks the active Surge engine for matching rules from that module. [rules.go](./src/tun-socks/rules.go) · [RulePublication.swift](./src/UWVPN/Surge/RulePublication.swift)

### System verification

The [build and test commands](#build-and-test) check the app signature and exercise the packaged helper through a `VPNFD` socket pair. The [app fixtures](./src/UWVPN/README.md#verification) cover sign-out, relay recovery and Surge reloads on macOS.
