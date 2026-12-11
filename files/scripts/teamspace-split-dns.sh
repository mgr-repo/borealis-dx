#!/usr/bin/env bash
# Root-scoped helper for Teamspace sshuttle split-domain DNS via systemd-resolved.
# Manages ONLY the dedicated dummy interface "ts-dns0" so real network interfaces
# are never modified.

set -euo pipefail

readonly IFACE="ts-dns0"
readonly IFACE_ADDR="169.254.254.1/32"

die() { echo "❌ $*" >&2; exit 1; }

validate_ipv4() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  local o1=$((10#${BASH_REMATCH[1]}))
  local o2=$((10#${BASH_REMATCH[2]}))
  local o3=$((10#${BASH_REMATCH[3]}))
  local o4=$((10#${BASH_REMATCH[4]}))
  (( o1 <= 255 && o2 <= 255 && o3 <= 255 && o4 <= 255 ))
}

normalize_domain() {
  local d="$1"
  d="${d#\*}"
  d="${d#~}"
  d="${d#.}"
  d="${d%.}"
  d="${d,,}"
  [[ "$d" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && "$d" != *".."* ]] || return 1
  printf '~%s\n' "$d"
}

cmd_up() {
  [[ $# -ge 2 ]] || die "Usage: $0 up <dns-ipv4> <domain> [domain...]"

  local dns_ip="$1"
  shift

  validate_ipv4 "$dns_ip" || die "Invalid IPv4 DNS address: $dns_ip"

  local -a routing_domains=()
  local raw norm
  for raw in "$@"; do
    norm="$(normalize_domain "$raw")" || die "Invalid split-DNS domain: $raw"
    routing_domains+=("$norm")
  done

  ip link del dev "$IFACE" 2>/dev/null || true
  ip link add "$IFACE" type dummy
  ip addr add "$IFACE_ADDR" dev "$IFACE"
  ip link set "$IFACE" up
  sysctl -qw "net.ipv4.conf.${IFACE}.route_localnet=1"

  # Ensure systemd-resolved's link-bound socket can route to dns_ip before
  # sshuttle's OUTPUT nat rule redirects UDP/53 (and TCP/53 if in routed CIDRs).
  ip route replace "${dns_ip}/32" dev "$IFACE"

  # Wait briefly for systemd-resolved to register the new dummy link via netlink.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    resolvectl status "$IFACE" >/dev/null 2>&1 && break
    sleep 0.1
  done

  resolvectl dns "$IFACE" "$dns_ip"
  resolvectl domain "$IFACE" "${routing_domains[@]}"
  resolvectl default-route "$IFACE" false
  resolvectl dnssec "$IFACE" false
  resolvectl flush-caches
}

cmd_down() {
  if ip link show dev "$IFACE" >/dev/null 2>&1; then
    ip link del dev "$IFACE"
  fi
  resolvectl flush-caches 2>/dev/null || true
}

case "${1:-}" in
  up)
    shift
    cmd_up "$@"
    ;;
  down)
    cmd_down
    ;;
  *)
    die "Usage: $0 up <dns-ipv4> <domain...> | down"
    ;;
esac
