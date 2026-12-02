# tun-socks

## Overview

`tun-socks` connects local SOCKS5 clients to OpenConnect. gVisor opens the destination sockets. The helper exchanges raw IP packets with OpenConnect over the inherited `VPNFD` Unix datagram socket.

## Interface

- `tun-socks port [run-uuid]` listens on `127.0.0.1`. The port must be 1–65535 and `VPNFD` must be an open Unix datagram descriptor numbered 3 or higher. Omit the UUID to disable rule publication. Supply a lowercase UUID when enabled. [main.go:run](./main.go)
- The listener accepts SOCKS5 no-auth `CONNECT` and `UDP ASSOCIATE`. TCP destinations can be IP literals or hostnames. A UDP association returns its own loopback port and lasts at most as long as its TCP control connection. [socks.go:handle](./socks.go) · [udp.go:associate](./udp.go)
- OpenConnect supplies tunnel addresses, DNS servers and MTU through `INTERNAL_IP*` variables. It supplies split domains and included or excluded prefixes through `CISCO_*` variables. An enabled family's nonzero count requires every entry to be valid. [tunnel.go:newTunnel](./tunnel.go) · [rules.go:renderSplitRules](./rules.go)

## Invariants

- Each `VPNFD` datagram carries one raw IP packet. On write, `ENOBUFS`, `EMSGSIZE` and `EAGAIN` drop that packet and allow the next packet through. [tunnel.go:receive](./tunnel.go) · [tunnel.go:transmit](./tunnel.go)
- The link MTU is bounded by the negotiated MTU, the socket send buffer and 2048 bytes. IPv6 needs an assigned address and an effective MTU of at least 1280. Split CIDRs can name only families the stack actually configured. [main.go:run](./main.go) · [tunnel.go:newTunnel](./tunnel.go) · [rules.go:renderSplitRules](./rules.go)
- Destination connections use the gVisor NIC. For hostnames, the helper queries the assigned VPN DNS servers through that NIC and filters results to supported address families. [tunnel.go:resolve](./tunnel.go) · [tunnel.go:dialTCP](./tunnel.go) · [tunnel.go:dialUDP](./tunnel.go)
- SOCKS greetings have capacity reserved separately from active requests. A UDP association accepts unfragmented datagrams from its control peer and checks the source port when the client specified one. [socks.go:serve](./socks.go) · [socks.go:handle](./socks.go) · [udp.go:associate](./udp.go)

## Side Effects

- SOCKS forwarding starts after the listener binds. Rule I/O retries on a separate task with delays from 1 to 30 seconds. Under `~/Library/Application Support/UWVPN/rules`, the helper holds the lock registered at `live/<run-uuid>/<helper-uuid>` until exit. It stages `split.list` and `exclude.list` together and renames the complete directory to `incoming/<run-uuid>/<helper-uuid>`. A complete empty result has both files and their headings. [main.go:run](./main.go) · [rules.go:runRulePublisher](./rules.go)
- The helper installs default routes inside gVisor for the enabled families. It releases its listener on shutdown, including after reparenting to PID 1. [tunnel.go:newTunnel](./tunnel.go) · [main.go:run](./main.go)

## Verification

From this directory, run `CGO_ENABLED=0 go test -mod=readonly ./...`. The Darwin tests exercise a real `VPNFD` datagram socket under backpressure. [vpnfd_darwin_test.go:TestVPNFDSurvivesDatagramBackpressure](./vpnfd_darwin_test.go)
