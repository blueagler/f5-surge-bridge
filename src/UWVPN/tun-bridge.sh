#!/bin/zsh
set -eu

if (( $# < 2 || $# > 3 )) || [[ ! "$1" =~ '^[A-Za-z0-9_-]{1,48}$' || ! "$2" =~ '^[0-9]{1,5}$' ]] ||
    (( 10#$2 < 1 || 10#$2 > 65535 )); then
    print -u2 'usage: tun-bridge.sh gateway-id port [run-uuid]'
    exit 1
fi
if (( $# == 3 )) && [[ ! "$3" =~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' ]]; then
    print -u2 'tun-bridge: invalid run UUID'
    exit 1
fi
profile_id="$1"
shift
support_dir="${HOME:-}/Library/Application Support/UWVPN"
umask 077

if [[ -n ${HOME:-} ]] && mkdir -p "$support_dir" && {
    print "profile=${profile_id}"
    print "updated=$(date '+%Y-%m-%d %H:%M:%S')"
    print "ipv4=${INTERNAL_IP4_ADDRESS:-}"
    print "ipv6=${INTERNAL_IP6_ADDRESS:-}"
    print "netmask=${INTERNAL_IP4_NETMASK:-}"
    print "dns=${INTERNAL_IP4_DNS:-}"
    print "domains=${CISCO_DEF_DOMAIN:-}"
    print "split_inc=${CISCO_SPLIT_INC:-0}"
    print "split_exc=${CISCO_SPLIT_EXC:-0}"
} > "$support_dir/${profile_id}-meta.txt"; then
    :
else
    print -u2 'tun-bridge: could not write diagnostics'
fi

exec "${0:A:h}/tun-socks" "$@"
