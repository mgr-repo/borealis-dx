#!/usr/bin/env bash

set -euo pipefail

if [[ "${EUID}" -eq 0 ]]; then
  echo "Error: Run this command as your regular user, not as root or with sudo." >&2
  exit 1
fi

if [[ -z "${HOME:-}" || ! -d "${HOME}" ]]; then
  echo "Error: User home directory is not available; cannot store backup archive." >&2
  exit 1
fi

if [[ ! -t 0 ]]; then
  echo "Error: This command requires an interactive terminal for confirmation." >&2
  exit 1
fi

for cmd in sudo tar firewall-cmd firewall-offline-cmd systemctl restorecon; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required command '${cmd}' not found." >&2
    exit 1
  fi
done

cat <<'EOF'

Firewalld Reset to borealis-dx Image Defaults
=============================================

This action will:
  1. Back up all files in /etc/firewalld to a mode-0600 archive in your home directory.
  2. Remove all local /etc/firewalld overrides, custom zones, policies, services,
     ipsets, helpers, icmptypes, and direct rules so image defaults take effect
     (default zone: FedoraWorkstation with dhcpv6-client, mdns, kdeconnect).
  3. Reload firewalld, which discards runtime-only rules (including active
     rootful Podman/netavark rules).
  4. Restart docker.service if it is currently running so Docker recreates its
     docker zone and docker-forwarding policy (briefly interrupting running
     container networking).

Unchanged:
  - NetworkManager connection profiles (interfaces pinned to another zone stay there)
  - /etc/docker/daemon.json
  - sshd service state

EOF

read -r -p "Continue and reset local firewalld configuration? [y/N]: " reply
if [[ ! "${reply}" =~ ^[Yy]([Ee][Ss])?$ ]]; then
  echo "Aborted. No changes were made."
  exit 0
fi

echo "Requesting sudo authorization..."
if ! sudo -v; then
  echo "Error: sudo authorization denied. No changes were made." >&2
  exit 1
fi

timestamp="$(date +%Y%m%d-%H%M%S)"
BACKUP_FILE="${HOME}/firewalld-backup-${timestamp}.tar.gz"
if [[ -e "${BACKUP_FILE}" ]]; then
  BACKUP_FILE="${HOME}/firewalld-backup-${timestamp}-$$.tar.gz"
fi

echo "Creating backup archive at ${BACKUP_FILE}..."
if ! (
  umask 077
  sudo tar -C /etc --selinux --acls --xattrs -czf - firewalld > "${BACKUP_FILE}"
); then
  rm -f "${BACKUP_FILE}"
  echo "Error: Failed to create backup archive. No configuration changes were made." >&2
  exit 1
fi

chmod 0600 "${BACKUP_FILE}"

if [[ ! -s "${BACKUP_FILE}" ]] || ! tar -tzf "${BACKUP_FILE}" >/dev/null 2>&1; then
  rm -f "${BACKUP_FILE}"
  echo "Error: Backup archive verification failed. No configuration changes were made." >&2
  exit 1
fi

echo "Backup created and verified: ${BACKUP_FILE}"

SNAPSHOT_DIR=""
cleanup() {
  if [[ -n "${SNAPSHOT_DIR}" ]]; then
    sudo rm -rf "${SNAPSHOT_DIR}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

if ! SNAPSHOT_DIR="$(sudo mktemp -d /run/firewalld-reset.XXXXXX)"; then
  echo "Error: Failed to create temporary rollback snapshot directory. No changes were made." >&2
  exit 1
fi
sudo chmod 0700 "${SNAPSHOT_DIR}"

if ! sudo cp -a /etc/firewalld "${SNAPSHOT_DIR}/firewalld"; then
  echo "Error: Failed to snapshot /etc/firewalld for rollback. No changes were made." >&2
  exit 1
fi

rollback_firewalld() {
  echo "Attempting to restore previous /etc/firewalld configuration..." >&2
  sudo find /etc/firewalld -mindepth 1 -maxdepth 1 -exec rm -rf {} + || true
  if ! sudo cp -a "${SNAPSHOT_DIR}/firewalld/." /etc/firewalld/; then
    echo "Error: Rollback copy failed; restore manually from: ${BACKUP_FILE}" >&2
    return 1
  fi
  sudo restorecon -RF /etc/firewalld >/dev/null 2>&1 || true
  if systemctl is-active --quiet firewalld.service; then
    sudo firewall-cmd --reload >/dev/null 2>&1 || true
  fi
  echo "Previous configuration restored from snapshot. Your backup remains at: ${BACKUP_FILE}" >&2
}

apply_reset() {
  local subdir
  for subdir in zones policies services helpers icmptypes ipsets; do
    if sudo test -d "/etc/firewalld/${subdir}"; then
      sudo find "/etc/firewalld/${subdir}" -maxdepth 1 \( -type f -o -type l \) \
        \( -name '*.xml' -o -name '*.xml.old' \) -delete
    fi
  done

  sudo rm -f /etc/firewalld/direct.xml /etc/firewalld/direct.xml.old

  # Restore FedoraWorkstation firewalld.conf without using `firewall-cmd --reset-to-defaults`,
  # which resets DefaultZone to 'public' and IPv6_rpfilter to 'strict'.
  if sudo test -f /usr/etc/firewalld/firewalld-workstation.conf; then
    sudo install -m 0644 -o root -g root \
      /usr/etc/firewalld/firewalld-workstation.conf \
      /etc/firewalld/firewalld-workstation.conf
  fi
  if ! sudo test -f /etc/firewalld/firewalld-workstation.conf; then
    echo "Error: /etc/firewalld/firewalld-workstation.conf is missing; cannot link firewalld.conf." >&2
    return 1
  fi
  sudo ln -sfn firewalld-workstation.conf /etc/firewalld/firewalld.conf
  sudo restorecon -RF /etc/firewalld
}

echo "Resetting /etc/firewalld to image defaults..."
if ! apply_reset; then
  echo "Error: Failed to reset /etc/firewalld files." >&2
  rollback_firewalld
  exit 1
fi

if systemctl is-active --quiet firewalld.service; then
  echo "Reloading firewalld..."
  if ! sudo firewall-cmd --reload; then
    echo "Error: firewalld reload failed." >&2
    rollback_firewalld
    exit 1
  fi

  active_default="$(sudo firewall-cmd --get-default-zone 2>/dev/null || true)"
  if [[ "${active_default}" != "FedoraWorkstation" ]]; then
    echo "Error: Expected default zone 'FedoraWorkstation' after reload, got '${active_default}'." >&2
    rollback_firewalld
    exit 1
  fi
else
  echo "Note: firewalld.service is not active; verifying offline configuration..."
  if ! sudo firewall-offline-cmd --check-config; then
    echo "Error: Offline firewalld configuration check failed." >&2
    rollback_firewalld
    exit 1
  fi

  offline_default="$(sudo firewall-offline-cmd --get-default-zone 2>/dev/null || true)"
  if [[ "${offline_default}" != "FedoraWorkstation" ]]; then
    echo "Error: Expected default zone 'FedoraWorkstation', got '${offline_default}'." >&2
    rollback_firewalld
    exit 1
  fi
fi

if systemctl is-active --quiet docker.service; then
  echo "Restarting docker.service so Docker recreates its firewalld zone and forwarding policy..."
  if ! sudo systemctl restart docker.service; then
    echo "Error: firewalld reset succeeded, but restarting docker.service failed." >&2
    echo "Inspect with: sudo systemctl status docker.service" >&2
    echo "Your firewalld backup is saved at: ${BACKUP_FILE}" >&2
    exit 1
  fi
fi

echo ""
echo "Firewalld reset complete."
echo "Backup saved at: ${BACKUP_FILE}"
if systemctl is-active --quiet firewalld.service; then
  echo ""
  echo "Active FedoraWorkstation zone:"
  sudo firewall-cmd --zone=FedoraWorkstation --list-all
fi
