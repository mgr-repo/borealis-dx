#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SSH_AGENT_SCRIPT="${REPO_ROOT}/files/scripts/ssh-key-agent.sh"
ONEDRIVE_SCRIPT="${REPO_ROOT}/files/scripts/onedrive.sh"
FIREWALL_SCRIPT="${REPO_ROOT}/files/scripts/firewall-rules-reset.sh"

TMPDIR="${REPO_ROOT}/.test-tmp-aux-$$"
mkdir -p "$TMPDIR"
trap 'rm -rf "$TMPDIR"' EXIT

MOCK_BIN="$TMPDIR/bin"
LOG_FILE="$TMPDIR/calls.log"
mkdir -p "$MOCK_BIN" "$TMPDIR/home/.ssh" "$TMPDIR/runtime"

# Plant real private keys (one with space and % in name) + non-key noise files
cat > "$TMPDIR/home/.ssh/id_ed25519" <<'EOF'
-----BEGIN OPENSSH PRIVATE KEY-----
dummy
-----END OPENSSH PRIVATE KEY-----
EOF
cat > "$TMPDIR/home/.ssh/work 100%.key" <<'EOF'
-----BEGIN PRIVATE KEY-----
dummy
-----END PRIVATE KEY-----
EOF
printf 'ssh-ed25519 AAAA test\n' > "$TMPDIR/home/.ssh/authorized_keys"
printf 'Host foo\n' > "$TMPDIR/home/.ssh/config~"
chmod 600 "$TMPDIR/home/.ssh/id_ed25519" "$TMPDIR/home/.ssh/work 100%.key"

cat > "$MOCK_BIN/systemctl" <<EOF
#!/usr/bin/env bash
printf 'SYSTEMCTL %s\n' "\$*" >> "$LOG_FILE"
if [[ "\$*" == *"is-enabled onedrive.service"* ]]; then exit 0; fi
if [[ "\$*" == *"is-active onedrive.service"* ]]; then
  if [[ "\${MOCK_ONEDRIVE_ACTIVE:-1}" == "1" ]]; then exit 0; else exit 3; fi
fi
exit 0
EOF

cat > "$MOCK_BIN/ssh-add" <<EOF
#!/usr/bin/env bash
printf 'SSH_ADD sock=%s args=%s\n' "\${SSH_AUTH_SOCK:-}" "\$*" >> "$LOG_FILE"
exit 0
EOF

cat > "$MOCK_BIN/onedrive" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$MOCK_BIN/systemctl" "$MOCK_BIN/ssh-add" "$MOCK_BIN/onedrive"

# Build a PATH without fzf so the fallback interactive picker is exercised
NO_FZF_BIN="$TMPDIR/no_fzf_bin"
mkdir -p "$NO_FZF_BIN"
for tool in bash grep find dirname basename mkdir cat rm chmod systemctl ssh-add sort id; do
  if [[ -x "$MOCK_BIN/$tool" ]]; then
    ln -s "$MOCK_BIN/$tool" "$NO_FZF_BIN/$tool"
  elif command -v "$tool" >/dev/null 2>&1; then
    ln -s "$(command -v "$tool")" "$NO_FZF_BIN/$tool"
  fi
done

# 1. ssh-key-agent.sh non-fzf enable:
#    - exits cleanly on empty line even while stdin remains open (under timeout 5)
#    - deduplicates duplicate selection (1 entered twice)
#    - excludes authorized_keys and config~ from picker & unit
#    - enables ssh-agent.socket and sets SSH_AUTH_SOCK before ssh-add
#    - escapes spaces and % in ExecStart
: > "$LOG_FILE"
MENU_STDERR="$TMPDIR/menu.stderr"
PICKER_FIFO="$TMPDIR/picker.fifo"
mkfifo "$PICKER_FIFO"
( printf '1\n1\n2\n\n'; exec sleep 10 ) > "$PICKER_FIFO" 2>/dev/null &
FEEDER_PID=$!
picker_rc=0
timeout 5 env -u SSH_AUTH_SOCK HOME="$TMPDIR/home" XDG_RUNTIME_DIR="$TMPDIR/runtime" PATH="$NO_FZF_BIN" \
  "$SSH_AGENT_SCRIPT" enable < "$PICKER_FIFO" 2>"$MENU_STDERR" || picker_rc=$?
kill "$FEEDER_PID" 2>/dev/null || true
wait "$FEEDER_PID" 2>/dev/null || true
[[ "$picker_rc" -eq 0 ]] \
  || { echo "FAIL: non-fzf key picker hung or failed on empty line (rc=$picker_rc)" >&2; exit 1; }

UNIT="$TMPDIR/home/.config/systemd/user/ssh-add.service"
[[ -f "$UNIT" ]] || { echo "FAIL: ssh-add.service not created" >&2; exit 1; }

# Verify authorized_keys and config~ excluded from menu and unit
! grep -q "authorized_keys" "$MENU_STDERR" || { echo "FAIL: authorized_keys listed in menu" >&2; exit 1; }
! grep -q "config~" "$MENU_STDERR" || { echo "FAIL: config~ listed in menu" >&2; exit 1; }
! grep -q "authorized_keys" "$UNIT" || { echo "FAIL: authorized_keys included in unit" >&2; exit 1; }
! grep -q "config~" "$UNIT" || { echo "FAIL: config~ included in unit" >&2; exit 1; }

# Verify ssh-agent.socket enabled BEFORE ssh-add, and SSH_AUTH_SOCK populated
sock_line="$(grep -n 'SYSTEMCTL --user enable --now ssh-agent.socket' "$LOG_FILE" | head -n1 | cut -d: -f1 || true)"
add_line="$(grep -n '^SSH_ADD ' "$LOG_FILE" | head -n1 | cut -d: -f1 || true)"
[[ -n "$sock_line" ]] || { echo "FAIL: ssh-agent.socket was not enabled" >&2; exit 1; }
[[ -n "$add_line" ]] || { echo "FAIL: ssh-add was not called" >&2; exit 1; }
(( sock_line < add_line )) || { echo "FAIL: ssh-agent.socket enabled after ssh-add" >&2; exit 1; }
grep -q "SSH_ADD sock=$TMPDIR/runtime/ssh-agent.socket " "$LOG_FILE" \
  || { echo "FAIL: SSH_AUTH_SOCK not set before ssh-add: $(cat "$LOG_FILE")" >&2; exit 1; }

# Verify deduplication (only 2 ssh-add calls, not 3)
add_count="$(grep -c '^SSH_ADD ' "$LOG_FILE")"
[[ "$add_count" -eq 2 ]] || { echo "FAIL: expected 2 deduplicated ssh-add calls, got $add_count" >&2; exit 1; }

# Verify ExecStart escaping of spaces and %
grep -qF 'ExecStart=/usr/bin/ssh-add "%h/.ssh/id_ed25519" "%h/.ssh/work 100%%.key"' "$UNIT" \
  || { echo "FAIL: ExecStart escaping wrong: $(grep ExecStart "$UNIT")" >&2; exit 1; }

# 1b. Verify ExecStart escaping of backslash and double quote
mkdir -p "$TMPDIR/home_esc/.ssh"
cat > "$TMPDIR/home_esc/.ssh/a\\b\"c%.key" <<'EOF'
-----BEGIN PRIVATE KEY-----
dummy
-----END PRIVATE KEY-----
EOF
chmod 600 "$TMPDIR/home_esc/.ssh/a\\b\"c%.key"
timeout 5 env -u SSH_AUTH_SOCK HOME="$TMPDIR/home_esc" XDG_RUNTIME_DIR="$TMPDIR/runtime" PATH="$NO_FZF_BIN" \
  "$SSH_AGENT_SCRIPT" enable <<<$'1\n\n' >/dev/null 2>&1 \
  || { echo "FAIL: ssh-key-agent enable failed on backslash/quote key name" >&2; exit 1; }
ESC_UNIT="$TMPDIR/home_esc/.config/systemd/user/ssh-add.service"
grep -qF 'ExecStart=/usr/bin/ssh-add "%h/.ssh/a\\b\"c%%.key"' "$ESC_UNIT" \
  || { echo "FAIL: ExecStart backslash/quote escaping wrong: $(grep ExecStart "$ESC_UNIT")" >&2; exit 1; }

# 2. ssh-key-agent.sh top-level EOF exits 0 cleanly
timeout 5 env HOME="$TMPDIR/home" PATH="$NO_FZF_BIN" \
  "$SSH_AGENT_SCRIPT" </dev/null >/dev/null 2>&1 \
  || { echo "FAIL: top-level EOF did not exit 0 cleanly" >&2; exit 1; }

# 3. onedrive.sh restarts previously-active service when reauth fails
: > "$LOG_FILE"
! HOME="$TMPDIR/home" PATH="$MOCK_BIN:$PATH" ONEDRIVE_RETRY_DELAY=0 MOCK_ONEDRIVE_ACTIVE=1 \
  "$ONEDRIVE_SCRIPT" >/dev/null 2>&1 \
  || { echo "FAIL: onedrive.sh should exit non-zero when all auth attempts fail" >&2; exit 1; }
grep -q "SYSTEMCTL --user start onedrive.service" "$LOG_FILE" \
  || { echo "FAIL: onedrive.sh left previously-active service stopped after failed reauth" >&2; exit 1; }

# 3b. onedrive.sh does NOT start service on failed reauth if it was previously inactive
: > "$LOG_FILE"
! HOME="$TMPDIR/home" PATH="$MOCK_BIN:$PATH" ONEDRIVE_RETRY_DELAY=0 MOCK_ONEDRIVE_ACTIVE=0 \
  "$ONEDRIVE_SCRIPT" >/dev/null 2>&1 \
  || { echo "FAIL: onedrive.sh should exit non-zero when inactive and auth fails" >&2; exit 1; }
! grep -q "SYSTEMCTL --user start onedrive.service" "$LOG_FILE" \
  || { echo "FAIL: onedrive.sh started previously-inactive service after failed reauth" >&2; exit 1; }

# 3c. onedrive.sh checks required commands upfront
: > "$LOG_FILE"
NO_ONEDRIVE_BIN="$TMPDIR/no_onedrive_bin"
mkdir -p "$NO_ONEDRIVE_BIN"
ln -s "$MOCK_BIN/systemctl" "$NO_ONEDRIVE_BIN/systemctl"
! HOME="$TMPDIR/home" PATH="$NO_ONEDRIVE_BIN" "$ONEDRIVE_SCRIPT" >/dev/null 2>&1 \
  || { echo "FAIL: onedrive.sh did not fail when onedrive binary is missing" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] \
  || { echo "FAIL: onedrive.sh called systemctl despite missing onedrive binary" >&2; exit 1; }

# 3d. onedrive.sh restores previously-active service when interrupted by SIGTERM
: > "$LOG_FILE"
TERM_BIN="$TMPDIR/term_bin"
mkdir -p "$TERM_BIN"
ln -s "$MOCK_BIN/systemctl" "$TERM_BIN/systemctl"
cat > "$TERM_BIN/onedrive" <<'EOF'
#!/usr/bin/env bash
kill -TERM "$PPID"
exit 1
EOF
chmod +x "$TERM_BIN/onedrive"
term_rc=0
HOME="$TMPDIR/home" PATH="$TERM_BIN:$PATH" ONEDRIVE_RETRY_DELAY=0 MOCK_ONEDRIVE_ACTIVE=1 \
  "$ONEDRIVE_SCRIPT" >/dev/null 2>&1 || term_rc=$?
[[ "$term_rc" -eq 143 ]] \
  || { echo "FAIL: onedrive.sh expected exit 143 on SIGTERM, got $term_rc" >&2; exit 1; }
grep -q "SYSTEMCTL --user start onedrive.service" "$LOG_FILE" \
  || { echo "FAIL: onedrive.sh did not restore previously-active service on SIGTERM" >&2; exit 1; }

# 4. firewall-rules-reset.sh guards symlink target existence
grep -q 'test -f /etc/firewalld/firewalld-workstation.conf' "$FIREWALL_SCRIPT" \
  || { echo "FAIL: firewall-rules-reset.sh does not guard firewalld-workstation.conf before symlink" >&2; exit 1; }

# 4b. Behavioral check: apply_reset returns non-zero without calling ln when firewalld-workstation.conf is missing
FW_LOG="$TMPDIR/fw_calls.log"
: > "$FW_LOG"
fw_rc=0
bash -euo pipefail -c '
  FW_LOG="$1"
  sudo() {
    printf "%s\n" "$*" >> "$FW_LOG"
    case "$*" in
      "test -d "*) return 1 ;;
      "test -f /usr/etc/firewalld/firewalld-workstation.conf") return 1 ;;
      "test -f /etc/firewalld/firewalld-workstation.conf") return 1 ;;
      *) return 0 ;;
    esac
  }
  eval "$(sed -n "/^apply_reset()/,/^}/p" "$2")"
  apply_reset
' _ "$FW_LOG" "$FIREWALL_SCRIPT" >/dev/null 2>&1 || fw_rc=$?
[[ "$fw_rc" -ne 0 ]] \
  || { echo "FAIL: apply_reset succeeded despite missing firewalld-workstation.conf" >&2; exit 1; }
! grep -q '^ln ' "$FW_LOG" \
  || { echo "FAIL: apply_reset invoked ln despite missing firewalld-workstation.conf" >&2; exit 1; }

echo "PASS: auxiliary scripts tests"
