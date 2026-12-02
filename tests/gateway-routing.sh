#!/bin/zsh
set -euo pipefail

root="${0:A:h:h}"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
source "$root/scripts/swift-sources.zsh"
uwvpn_swift_sources "$root/src/UWVPN" App/main.swift Session/KeychainStore.swift
xcrun swiftc -swift-version 5 -warnings-as-errors -o "$work/GatewayRouting" \
    "$root/tests/GatewayRouting.swift" \
    "${uwvpn_sources[@]}"
HOME="$work/home" "$work/GatewayRouting" "$work/fixture"
