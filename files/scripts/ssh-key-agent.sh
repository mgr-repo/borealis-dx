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
      if systemctl --user is-active ssh-agent.service >/dev/null 2>&1; then
        echo "✅ ssh-agent.service is running"
      else
        echo "⚠ ssh-agent.service is not running"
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

    cat > "$UNIT_PATH" <<UNIT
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

    echo "▶ Reloading systemd user daemon and enabling service..."
    systemctl --user daemon-reload
    systemctl --user enable --now ssh-add.service

    echo "✅ ssh-add.service enabled with ${#SELECTED_KEYS[@]} key(s)."
    ;;

  disable)
    echo "▶ Disabling ssh-add.service"
    systemctl --user disable --now ssh-add.service || true

    if command -v ssh-add >/dev/null 2>&1; then
      echo "▶ Removing all identities from ssh-agent"
      ssh-add -D || true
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
