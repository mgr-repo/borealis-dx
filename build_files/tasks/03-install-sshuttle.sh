#!/usr/bin/bash

set -ouex pipefail

# Install sshuttle
dnf5 install -y sshuttle

# Preconfigure passwordless sudoers for sshuttle and split-DNS helper (%wheel group).
# Generate via sshuttle itself so PYTHONPATH matches the image's Python version,
# normalize the random alias name for reproducible layers, and also allow direct
# /usr/bin/sshuttle invocation (e.g. with --no-sudo-pythonpath) plus the scoped
# ts-dns0 split-DNS helper.
install -d -m 0750 -o root -g root /etc/sudoers.d
/usr/bin/sshuttle --sudoers-no-modify --sudoers-user '%wheel' \
  | sed -E \
      -e 's/SSHUTTLE[0-9A-Fa-f]+/SSHUTTLE/g' \
      -e 's|^(Cmnd_Alias SSHUTTLE = .+)$|\1, /usr/bin/sshuttle *, /usr/share/ublue-os/just/scripts/teamspace-split-dns.sh *|' \
  > /etc/sudoers.d/sshuttle

grep -q '^Cmnd_Alias SSHUTTLE = ' /etc/sudoers.d/sshuttle
grep -q '^%wheel ' /etc/sudoers.d/sshuttle

chown root:root /etc/sudoers.d/sshuttle
chmod 0440 /etc/sudoers.d/sshuttle
visudo -cf /etc/sudoers.d/sshuttle
