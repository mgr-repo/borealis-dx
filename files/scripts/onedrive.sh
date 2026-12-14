#!/usr/bin/env bash
set -euo pipefail

for cmd in onedrive systemctl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required command '${cmd}' not found." >&2
    exit 1
  fi
done

WAS_ACTIVE=false
AUTH_OK=false

restore_service_on_failure() {
  if ! $AUTH_OK && $WAS_ACTIVE; then
    echo "▶ Restoring previously active OneDrive service..." >&2
    systemctl --user start onedrive.service 2>/dev/null || true
  fi
}
trap restore_service_on_failure EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

echo ""
echo "🔐 OneDrive setup & authentication"
echo ""

if ! systemctl --user is-enabled onedrive.service >/dev/null 2>&1; then
  echo "▶ Enabling OneDrive user service..."
  systemctl --user enable onedrive.service
fi

if systemctl --user is-active onedrive.service >/dev/null 2>&1; then
  WAS_ACTIVE=true
  echo "▶ Stopping OneDrive service before authentication..."
  systemctl --user stop onedrive.service
fi

echo "A browser window will open. Log in with your Microsoft account to authorize OneDrive."
echo "You need to copy the URL from the browser and paste it back here to complete the authentication."
echo "Be fast because the URL is shown only for a short time!"

RETRY_DELAY="${ONEDRIVE_RETRY_DELAY:-2}"
MAX_ATTEMPTS=3
attempt=1
while true; do
  echo "▶ Auth attempt $attempt of $MAX_ATTEMPTS..."
  if onedrive --reauth; then
    AUTH_OK=true
    echo "✅ Authentication succeeded."
    break
  else
    echo "⚠ Authentication attempt $attempt failed."
    if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
      echo "❌ All authentication attempts failed."
      exit 1
    fi
    attempt=$((attempt + 1))
    sleep "$RETRY_DELAY"
  fi
done

echo "▶ Starting OneDrive service..."
systemctl --user start onedrive.service

echo ""
echo "✅ OneDrive is authenticated and running."
echo ""
echo "📊 Status:"
systemctl --user status onedrive.service --no-pager || true
