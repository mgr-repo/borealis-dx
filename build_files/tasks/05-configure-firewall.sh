#!/usr/bin/bash

set -ouex pipefail

### Install hardened FedoraWorkstation vendor zone and remove Aurora's /etc override
install -Dm0644 \
  /ctx/files/firewalld/zones/FedoraWorkstation.xml \
  /usr/lib/firewalld/zones/FedoraWorkstation.xml

rm -f \
  /etc/firewalld/zones/FedoraWorkstation.xml \
  /etc/firewalld/zones/FedoraWorkstation.xml.old

### Configure localhost-only default port publishing for Docker and Podman
install -Dm0644 \
  /ctx/files/docker/daemon.json \
  /etc/docker/daemon.json

install -Dm0644 \
  /ctx/files/containers/containers.conf.d/50-borealis-localhost-ports.conf \
  /usr/share/containers/containers.conf.d/50-borealis-localhost-ports.conf

### Fail-fast build-time validation
firewall-offline-cmd --check-config

if [[ -e /etc/firewalld/zones/FedoraWorkstation.xml ]]; then
  echo "ERROR: /etc/firewalld/zones/FedoraWorkstation.xml still exists and would shadow vendor defaults." >&2
  exit 1
fi

default_zone="$(firewall-offline-cmd --get-default-zone)"
if [[ "$default_zone" != "FedoraWorkstation" ]]; then
  echo "ERROR: Expected default zone 'FedoraWorkstation', got '${default_zone}'." >&2
  exit 1
fi

actual_services="$(firewall-offline-cmd --zone=FedoraWorkstation --list-services | tr ' ' '\n' | sed '/^$/d' | sort | tr '\n' ' ' | sed 's/ $//')"
expected_services="dhcpv6-client kdeconnect mdns"
if [[ "$actual_services" != "$expected_services" ]]; then
  echo "ERROR: Expected FedoraWorkstation services '${expected_services}', got '${actual_services}'." >&2
  exit 1
fi

actual_ports="$(firewall-offline-cmd --zone=FedoraWorkstation --list-ports)"
if [[ -n "$actual_ports" ]]; then
  echo "ERROR: Expected no open ports in FedoraWorkstation, got '${actual_ports}'." >&2
  exit 1
fi

if firewall-offline-cmd --zone=FedoraWorkstation --query-forward >/dev/null 2>&1; then
  echo "ERROR: Intra-zone forwarding must be disabled in FedoraWorkstation." >&2
  exit 1
fi

if firewall-offline-cmd --zone=FedoraWorkstation --query-masquerade >/dev/null 2>&1; then
  echo "ERROR: Masquerading must be disabled in FedoraWorkstation." >&2
  exit 1
fi

firewall-offline-cmd --zone=FedoraWorkstation --list-all

jq empty /etc/docker/daemon.json
dockerd --validate --config-file /etc/docker/daemon.json

python3 -c '
import tomllib
with open("/usr/share/containers/containers.conf.d/50-borealis-localhost-ports.conf", "rb") as f:
    data = tomllib.load(f)
assert data.get("network", {}).get("default_host_ips") == ["127.0.0.1"], data
'
