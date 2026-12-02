# UWVPN runtime

## Overview

OpenConnect connects the two runtime components. The Swift app starts it with the F5 session and gateway relay. OpenConnect starts the bridge script with an inherited `VPNFD`. The script hands that descriptor to the Go helper, which serves the SOCKS port advertised to Surge.

## Subdirectories & Boundaries

| Component | Responsibility |
| --- | --- |
| [UWVPN app](./UWVPN/README.md) | Owns the menu, persistent SOCKS bindings, WebKit and Keychain sessions, the physical-interface relay and OpenConnect lifecycle. Publishes and confirms the currently selected gateway's Surge rules. |
| [tun-socks helper](./tun-socks/README.md) | Owns the loopback SOCKS listener, destination DNS and TCP/UDP connections inside gVisor. Registers its process lifetime and publishes the split and exclusion lists as one batch. |

Gateway DNS and destination DNS follow different paths. The app resolves the **F5 gateway** before the VPN is available. Once connected, the helper resolves **SOCKS destinations** through the VPN using the DNS servers assigned by F5. [GatewayRelay.swift](./UWVPN/Gateway/GatewayRelay.swift) · [tunnel.go](./tun-socks/tunnel.go)
