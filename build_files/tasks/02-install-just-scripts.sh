#!/usr/bin/bash

set -ouex pipefail

### Install ujust recipes and helper scripts
install -Dm0644 /ctx/files/ujust/firewall.just /usr/share/ublue-os/just/firewall.just
install -Dm0644 /ctx/files/ujust/onedrive.just /usr/share/ublue-os/just/onedrive.just
install -Dm0644 /ctx/files/ujust/ssh-key-agent.just /usr/share/ublue-os/just/ssh-key-agent.just
install -Dm0644 /ctx/files/ujust/teamspace.just /usr/share/ublue-os/just/teamspace.just

# Install custom ujust entry to import optional recipes (60-custom.just)
install -Dm0644 /ctx/files/ujust/60-custom.just /usr/share/ublue-os/just/60-custom.just

# Install helper scripts for ujust recipes
install -Dm0755 /ctx/files/scripts/firewall-rules-reset.sh /usr/share/ublue-os/just/scripts/firewall-rules-reset.sh
install -Dm0755 /ctx/files/scripts/onedrive.sh /usr/share/ublue-os/just/scripts/onedrive.sh
install -Dm0755 /ctx/files/scripts/ssh-key-agent.sh /usr/share/ublue-os/just/scripts/ssh-key-agent.sh
install -Dm0755 /ctx/files/scripts/manage-teamspace-config.sh /usr/share/ublue-os/just/scripts/manage-teamspace-config.sh
install -Dm0755 /ctx/files/scripts/teamspace-connect-ssh.sh /usr/share/ublue-os/just/scripts/teamspace-connect-ssh.sh
install -Dm0755 /ctx/files/scripts/teamspace-tunnel.sh /usr/share/ublue-os/just/scripts/teamspace-tunnel.sh
install -Dm0644 /ctx/files/scripts/teamspace-common.sh /usr/share/ublue-os/just/scripts/teamspace-common.sh
install -Dm0755 /ctx/files/scripts/teamspace-split-dns.sh /usr/share/ublue-os/just/scripts/teamspace-split-dns.sh
install -Dm0755 /ctx/files/scripts/teamspace-forward.sh /usr/share/ublue-os/just/scripts/teamspace-forward.sh
install -Dm0755 /ctx/files/scripts/teamspace-sshuttle.sh /usr/share/ublue-os/just/scripts/teamspace-sshuttle.sh