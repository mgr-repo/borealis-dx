#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 status|enable|disable"
  exit 2
}

cmd=${1:-}
if [ -z "$cmd" ]; then
  echo ""
  echo "🔑 SSH key agent — what do you want to do?"
  echo ""
  select choice in "Status" "Enable" "Disable" "Exit"; do
    case "$choice" in
      Status)  cmd=status;  break ;;
      Enable)  cmd=enable;  break ;;
      Disable) cmd=disable; break ;;
      Exit)    exit 0 ;;
      *) echo "Invalid selection." ;;
    esac
  done
  [[ -z "$cmd" ]] && exit 0
fi

UNIT_PATH="$HOME/.config/systemd/user/ssh-add.service"
SSH_DIR="$HOME/.ssh"

# Filter private keys
list_private_keys() {
  [[ -d "$SSH_DIR" ]] || return 0
  local f
  while IFS= read -r -d '' f; do
    if [[ -r "$f" ]] && grep -qE '^-----BEGIN ([A-Z0-9 ]+ )?PRIVATE KEY-----' "$f" 2>/dev/null; then
      printf '%s\n' "$f"
    fi
  done < <(find "$SSH_DIR" -maxdepth 1 -type f -perm -u+r -print0 | sort -z)
}

select_keys() {
  local keys=("$@")
  local selected=()

  # Use fzf if available (multi-select)
  if command -v fzf >/dev/null 2>&1; then
    echo "Use Tab to select/deselect keys, Enter to confirm, type to filter." >&2
    echo "" >&2
    mapfile -t selected < <(printf '%s\n' "${keys[@]}" | fzf -m --prompt="Select SSH keys > " || true)
  else
    echo "Select SSH keys (enter numbers one per line, empty line to finish):" >&2
    local i input idx
    local -A seen=()
    for i in "${!keys[@]}"; do
      printf '  %d) %s\n' "$((i + 1))" "${keys[$i]}" >&2
    done
    while IFS= read -rp "Key number (blank to finish): " input || [[ -n "$input" ]]; do
      [[ -z "$input" ]] && break
      if [[ "$input" =~ ^[0-9]+$ ]] && (( 10#$input >= 1 && 10#$input <= ${#keys[@]} )); then
        idx=$((10#$input - 1))
        if [[ -z "${seen[$idx]:-}" ]]; then
          seen[$idx]=1
          selected+=("${keys[$idx]}")
        fi
      else
        echo "⚠️ Invalid selection: $input" >&2
      fi
    done
  fi

  if (( ${#selected[@]} > 0 )); then
    printf '%s\n' "${selected[@]}"
  fi
}

case "$cmd" in
  status)
    echo ""
    if systemctl --user is-enabled ssh-add.service >/dev/null 2>&1; then
      echo "✅ ssh-add.service is enabled"

      echo ""
      # The agent is socket-activated, so the service may be idle until first use.
      if systemctl --user is-active ssh-agent.socket >/dev/null 2>&1; then
        echo "✅ ssh-agent.socket is active"
      else
        echo "⚠ ssh-agent.socket is not active"
      fi
    else
      echo "⚠ ssh-add.service is not enabled"
    fi

    echo ""
    echo "🔑 Keys loaded in agent --"
    if ssh-add -l 2>/dev/null; then
      : # output already printed
    else
      echo "❌ No keys loaded (or agent not running)"
    fi
    echo ""
    ;;

  enable)
    mkdir -p "$(dirname "$UNIT_PATH")"

    mapfile -t ALL_KEYS < <(list_private_keys)

    if [ "${#ALL_KEYS[@]}" -eq 0 ]; then
      echo "❌ No private SSH keys found in $SSH_DIR"
      exit 1
    fi

    mapfile -t SELECTED_KEYS < <(select_keys "${ALL_KEYS[@]}")

    if [ "${#SELECTED_KEYS[@]}" -eq 0 ]; then
      echo "❌ No keys selected."
      exit 1
    fi

    echo "▶ Ensuring ssh-agent.socket is enabled and active..."
    systemctl --user enable --now ssh-agent.socket
    export SSH_AUTH_SOCK="${SSH_AUTH_SOCK:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/ssh-agent.socket}"

    echo "▶ Adding selected keys to agent:"
    for k in "${SELECTED_KEYS[@]}"; do
      echo "  + $k"
      ssh-add "$k"
      if ! ssh-keygen -y -P '' -f "$k" >/dev/null 2>&1; then
        echo "  ⚠ $k is passphrase-protected; ssh-add.service cannot prompt at login, so it will fail to load this key." >&2
      fi
    done

    # Build ExecStart with all keys
    EXEC_START="/usr/bin/ssh-add"
    for k in "${SELECTED_KEYS[@]}"; do
      base="$(basename -- "$k")"
      escaped_base="${base//\\/\\\\}"
      escaped_base="${escaped_base//\"/\\\"}"
      escaped_base="${escaped_base//%/%%}"
      EXEC_START+=" \"%h/.ssh/${escaped_base}\""
    done

    UNIT_TMP="$(mktemp "${UNIT_PATH}.XXXXXX")"
    trap 'rm -f "${UNIT_TMP:-}"' EXIT
    cat > "$UNIT_TMP" <<UNIT
[Unit]
Description=Add SSH keys to agent
After=ssh-agent.socket
Requires=ssh-agent.socket

[Service]
Type=oneshot
Environment=SSH_AUTH_SOCK=%t/ssh-agent.socket
ExecStart=$EXEC_START
RemainAfterExit=yes

[Install]
WantedBy=default.target
UNIT
    chmod 0644 "$UNIT_TMP"
    mv -f "$UNIT_TMP" "$UNIT_PATH"

    echo "▶ Reloading systemd user daemon and enabling service..."
    systemctl --user daemon-reload
    systemctl --user enable --now ssh-add.service

    echo "✅ ssh-add.service enabled with ${#SELECTED_KEYS[@]} key(s)."
    ;;

  disable)
    echo "▶ Disabling ssh-add.service"
    systemctl --user disable --now ssh-add.service || true

    # Remove only the keys this script configured; keys loaded manually stay.
    if command -v ssh-add >/dev/null 2>&1 && [[ -f "$UNIT_PATH" ]]; then
      exec_line="$(grep -m1 '^ExecStart=' "$UNIT_PATH" || true)"
      while [[ "$exec_line" =~ \"%h/\.ssh/(([^\"\\]|\\.)*)\" ]]; do
        name="${BASH_REMATCH[1]}"
        exec_line="${exec_line#*"${BASH_REMATCH[0]}"}"
        name="${name//\\\"/\"}"
        name="${name//\\\\/\\}"
        name="${name//%%/%}"
        echo "▶ Removing $SSH_DIR/$name from ssh-agent"
        ssh-add -d "$SSH_DIR/$name" 2>/dev/null || true
      done
    fi

    echo "▶ Removing unit file"
    rm -f "$UNIT_PATH"
    systemctl --user daemon-reload || true

    echo "✅ ssh-add.service disabled and unit removed."
    ;;

  *)
    usage
    ;;
esac
