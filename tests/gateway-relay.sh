#!/bin/zsh
set -euo pipefail
root="${0:A:h:h}"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
source "$root/scripts/swift-sources.zsh"
uwvpn_swift_sources "$root/src/UWVPN" App/main.swift
xcrun swiftc -swift-version 5 -warnings-as-errors -o "$work/check" \
    "$root/tests/GatewayRelayRecovery.swift" "${uwvpn_sources[@]}"
"$work/check" "$work/config.json"
