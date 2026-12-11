#!/usr/bin/env bash
#
# Select/start a Teamspace EC2 instance (bastion) and use it as an SSH
# ProxyJump to open an interactive shell on a target SSH server that is
# only reachable from within the Teamspace network.
#
# Any parameter not given on the command line is asked for interactively;
# press Enter to accept the shown default. Previously used target hosts are
# remembered under $XDG_CONFIG_HOME/teamspace-ssh-jump (~/.config by default)
# and offered as a selection.

set -euo pipefail

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] [target-host]

Opens a shell on <target-host> by hopping through a Teamspace EC2 instance
using 'ssh -J <bastion> <target-host>'.

Any option not supplied here is asked for interactively (Enter accepts the
default shown in brackets). Previously used hosts are offered as a selection.

Options:
  -P <profile>   AWS profile name (overrides interactive selection)
  -H <bastion>   Teamspace SSH host/instance (overrides interactive selection)
  -u <user>      Login user on the target host
  -p <port>      SSH port on the target host (default: 22)
  -i <identity>  Identity file (private key) for the target host
  -L <spec>      Extra local port forward, passed through to ssh -L
                 (repeatable), e.g. -L 8080:localhost:80
  -h             Show this help

Example:
  $(basename "$0") -u ubuntu -i ~/.ssh/target_key -L 8443:localhost:443 10.0.1.20
EOF
}

PROFILE_OVERRIDE=""
BASTION_OVERRIDE=""
TARGET_HOST=""
TARGET_USER=""
TARGET_PORT=""
TARGET_IDENTITY=""
USER_GIVEN=false
PORT_GIVEN=false
IDENTITY_GIVEN=false
declare -a LOCAL_FORWARDS=()

while getopts ":P:H:u:p:i:L:h" opt; do
  case "$opt" in
    P) PROFILE_OVERRIDE="$OPTARG" ;;
    H) BASTION_OVERRIDE="$OPTARG" ;;
    u) TARGET_USER="$OPTARG"; USER_GIVEN=true ;;
    p) TARGET_PORT="$OPTARG"; PORT_GIVEN=true ;;
    i) TARGET_IDENTITY="$OPTARG"; IDENTITY_GIVEN=true ;;
    L) LOCAL_FORWARDS+=("$OPTARG") ;;
    h) usage; exit 0 ;;
    \?) echo "❌ Invalid option: -$OPTARG" >&2; usage; exit 1 ;;
    :) echo "❌ Option -$OPTARG requires an argument" >&2; usage; exit 1 ;;
  esac
done
shift $((OPTIND - 1))

[[ $# -ge 1 ]] && TARGET_HOST="$1"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=teamspace-common.sh
source "${SCRIPT_DIR}/teamspace-common.sh"

# ---------------------------------------------------------------------------
# Remembered target hosts (XDG Base Directory compliant config file)
# ---------------------------------------------------------------------------
TARGET_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/teamspace-ssh-jump"
TARGET_CONFIG_FILE="$TARGET_CONFIG_DIR/hosts"

declare -a SAVED_HOSTS=()
declare -a SAVED_USERS=()
declare -a SAVED_PORTS=()
declare -a SAVED_IDENTITIES=()

load_saved_targets() {
  [[ -f "$TARGET_CONFIG_FILE" ]] || return 0
  local h u p i
  while IFS='|' read -r h u p i || [[ -n "$h" ]]; do
    [[ -z "$h" ]] && continue
    SAVED_HOSTS+=("$h")
    SAVED_USERS+=("$u")
    SAVED_PORTS+=("$p")
    SAVED_IDENTITIES+=("$i")
  done < "$TARGET_CONFIG_FILE"
}

save_target() {
  mkdir -p -m 0700 "$TARGET_CONFIG_DIR"
  local -a keep=("${TARGET_HOST}|${TARGET_USER}|${TARGET_PORT}|${TARGET_IDENTITY}")
  if [[ -f "$TARGET_CONFIG_FILE" ]]; then
    local h u p i
    while IFS='|' read -r h u p i || [[ -n "$h" ]]; do
      [[ -z "$h" ]] && continue
      [[ "$h" == "$TARGET_HOST" && "$u" == "$TARGET_USER" ]] && continue
      keep+=("${h}|${u}|${p}|${i}")
    done < "$TARGET_CONFIG_FILE"
  fi
  local tmp
  tmp="$(mktemp "$TARGET_CONFIG_DIR/.hosts.XXXXXX")"
  printf '%s\n' "${keep[@]:0:15}" > "$tmp"
  chmod 0600 "$tmp"
  mv "$tmp" "$TARGET_CONFIG_FILE"
}

select_target_host() {
  load_saved_targets
  if [[ ${#SAVED_HOSTS[@]} -gt 0 ]]; then
    echo ""
    echo "❯ Select target host:"
    local idx label
    for idx in "${!SAVED_HOSTS[@]}"; do
      label="${SAVED_HOSTS[$idx]}"
      [[ -n "${SAVED_USERS[$idx]}" ]] && label="${SAVED_USERS[$idx]}@$label"
      [[ -n "${SAVED_PORTS[$idx]}" ]] && label="$label:${SAVED_PORTS[$idx]}"
      echo "  $((idx + 1))) $label"
    done
    local new_choice=$(( ${#SAVED_HOSTS[@]} + 1 ))
    echo "  ${new_choice}) Enter a new host"
    local choice
    while true; do
      read -rp "Target host [1-${new_choice}]: " choice
      if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= new_choice )); then
        break
      fi
      echo "⚠️  Invalid choice, try again."
    done
    if (( choice != new_choice )); then
      idx=$((choice - 1))
      TARGET_HOST="${SAVED_HOSTS[$idx]}"
      $USER_GIVEN || TARGET_USER="${SAVED_USERS[$idx]}"
      $PORT_GIVEN || TARGET_PORT="${SAVED_PORTS[$idx]}"
      $IDENTITY_GIVEN || TARGET_IDENTITY="${SAVED_IDENTITIES[$idx]}"
      return 0
    fi
  fi
  while [[ -z "$TARGET_HOST" ]]; do
    read -rp "Target host: " TARGET_HOST
  done
}

[[ -z "$TARGET_HOST" ]] && select_target_host

if ! $USER_GIVEN; then
  read -rp "Target user (blank = none) [${TARGET_USER:-none}]: " input
  TARGET_USER="${input:-$TARGET_USER}"
fi

if ! $PORT_GIVEN; then
  read -rp "Target port [${TARGET_PORT:-22}]: " input
  TARGET_PORT="${input:-${TARGET_PORT:-22}}"
fi

if [[ -n "$TARGET_PORT" ]]; then
  if [[ ! "$TARGET_PORT" =~ ^[0-9]+$ ]] || (( TARGET_PORT < 1 || TARGET_PORT > 65535 )); then
    ts_die "Invalid target port: $TARGET_PORT"
  fi
fi

if ! $IDENTITY_GIVEN; then
  read -rp "Identity file (blank = auto) [${TARGET_IDENTITY:-auto}]: " input
  TARGET_IDENTITY="${input:-$TARGET_IDENTITY}"
fi

# Expand leading "~/" when entered interactively (read does not perform tilde expansion)
if [[ "$TARGET_IDENTITY" == "~/"* ]]; then
  TARGET_IDENTITY="${HOME}/${TARGET_IDENTITY#~/}"
fi

if [[ -n "$TARGET_IDENTITY" && ! -f "$TARGET_IDENTITY" ]]; then
  ts_die "Identity file not found: $TARGET_IDENTITY"
fi

save_target

ts_require_cmd aws
ts_require_cmd session-manager-plugin
ts_require_cmd ssh

ts_select_profile_and_host "$PROFILE_OVERRIDE" "$BASTION_OVERRIDE"
ts_ensure_sso_session "$TS_PROFILE"
ts_resolve_region "$TS_PROFILE"
ts_ensure_instance_running "$TS_PROFILE" "$TS_REGION" "$TS_INSTANCE_REF"

# ---------------------------------------------------------------------------
# Jump through the Teamspace instance to open a shell on the target host
# ---------------------------------------------------------------------------
declare -a SSH_ARGS=(-J "$TS_HOST")
[[ -n "$TARGET_PORT" ]] && SSH_ARGS+=(-p "$TARGET_PORT")
[[ -n "$TARGET_IDENTITY" ]] && SSH_ARGS+=(-i "$TARGET_IDENTITY")
for fwd in "${LOCAL_FORWARDS[@]+"${LOCAL_FORWARDS[@]}"}"; do
  SSH_ARGS+=(-L "$fwd")
done

TARGET_DEST="$TARGET_HOST"
[[ -n "$TARGET_USER" ]] && TARGET_DEST="${TARGET_USER}@${TARGET_HOST}"

echo ""
echo "🔗 Jumping via $TS_HOST to: ssh ${SSH_ARGS[*]} $TARGET_DEST"
echo ""

exec ssh "${SSH_ARGS[@]}" "$TARGET_DEST"
