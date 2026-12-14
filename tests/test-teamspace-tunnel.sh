#!/usr/bin/env bash
set -euo pipefail

unset AWS_REGION AWS_PROFILE TS_SSH_CONFIG

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/files/scripts/teamspace-tunnel.sh"

TEST_DIR="${REPO_ROOT}/.tmp-test-teamspace-tunnel-$$"
mkdir -p "$TEST_DIR"
trap 'rm -rf "$TEST_DIR"' EXIT

MOCK_BIN="$TEST_DIR/bin"
LOG_FILE="$TEST_DIR/calls.log"
mkdir -p "$MOCK_BIN" "$TEST_DIR/home/.ssh"

cat > "$TEST_DIR/home/.ssh/config" <<'EOF'
# Bastion A
Host i-0123456789abcdef0
    HostName i-0123456789abcdef0
    User ec2-user
    ProxyCommand aws --profile TeamDev ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p
EOF

cat > "$MOCK_BIN/session-manager-plugin" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MOCK_BIN/aws" <<EOF
#!/usr/bin/env bash
printf 'AWS %s\n' "\$*" >> "$LOG_FILE"
if [[ "\$*" == *"sts get-caller-identity"* ]]; then
  echo '{"Account":"123456789012"}'
  exit 0
fi
if [[ "\$*" == *"configure get region"* ]]; then
  echo "eu-west-1"
  exit 0
fi
if [[ "\$*" == *"ec2 describe-instances"* ]]; then
  echo "i-0123456789abcdef0 stopped vpc-12345"
  exit 0
fi
if [[ "\$*" == *"ec2 start-instances"* || "\$*" == *"ec2 wait instance-running"* ]]; then
  exit 0
fi
if [[ "\$*" == *"ssm describe-instance-information"* ]]; then
  echo "Online"
  exit 0
fi
if [[ "\$*" == *"ssm start-session"* ]]; then
  exit 0
fi
exit 0
EOF
chmod +x "$MOCK_BIN/session-manager-plugin" "$MOCK_BIN/aws"

# 1. --help exits 0 without external calls
: > "$LOG_FILE"
help_out="$(HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" "$SCRIPT" --help </dev/null)"
grep -q "Usage:" <<<"$help_out" || { echo "FAIL: --help missing Usage output: $help_out" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: --help made external calls: $(cat "$LOG_FILE")" >&2; exit 1; }

# 2. Invalid ports or JSON-injection hostname fail BEFORE any AWS call
: > "$LOG_FILE"
! HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" \
  "$SCRIPT" -p TeamDev -H i-0123456789abcdef0 -l 99999 -t pgdb.internal -P 5432 </dev/null 2>/dev/null \
  || { echo "FAIL: accepted invalid local port 99999" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: AWS was called despite invalid local port" >&2; exit 1; }

! HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" \
  "$SCRIPT" -p TeamDev -H i-0123456789abcdef0 -l 15432 -t pgdb.internal -P 0 </dev/null 2>/dev/null \
  || { echo "FAIL: accepted invalid target port 0" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: AWS was called despite invalid target port" >&2; exit 1; }

! HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" \
  "$SCRIPT" -p TeamDev -H i-0123456789abcdef0 -l 15432 -t 'db","portNumber":["22' -P 5432 </dev/null 2>/dev/null \
  || { echo "FAIL: accepted malformed hostname" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: AWS was called despite malformed hostname" >&2; exit 1; }

# 3. Full named flags work non-interactively, wait for SSM Online, and pass exact JSON
: > "$LOG_FILE"
HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" \
  "$SCRIPT" -p TeamDev -H i-0123456789abcdef0 -l 15432 -t pgdb.internal -P 5432 </dev/null

grep -q "ssm describe-instance-information" "$LOG_FILE" || { echo "FAIL: did not wait for SSM Online" >&2; exit 1; }
grep -qF '{"host":["pgdb.internal"],"portNumber":["5432"],"localPortNumber":["15432"]}' "$LOG_FILE" \
  || { echo "FAIL: JSON parameters mismatch: $(cat "$LOG_FILE")" >&2; exit 1; }

# 4. Long flags including --region override work non-interactively
: > "$LOG_FILE"
HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" \
  "$SCRIPT" --profile TeamDev --host i-0123456789abcdef0 --local-port 15432 --target-host pgdb.internal --target-port 5432 --region eu-central-1 </dev/null
grep -q -- "--region eu-central-1" "$LOG_FILE" \
  || { echo "FAIL: --region override not passed to aws: $(cat "$LOG_FILE")" >&2; exit 1; }
grep -qF '{"host":["pgdb.internal"],"portNumber":["5432"],"localPortNumber":["15432"]}' "$LOG_FILE" \
  || { echo "FAIL: long flags JSON parameters mismatch: $(cat "$LOG_FILE")" >&2; exit 1; }

# 5. Legacy positional arguments (5-arg and 4-arg) remain supported
: > "$LOG_FILE"
HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" \
  "$SCRIPT" i-0123456789abcdef0 15432 pgdb.internal 5432 TeamDev </dev/null
grep -qF '{"host":["pgdb.internal"],"portNumber":["5432"],"localPortNumber":["15432"]}' "$LOG_FILE" \
  || { echo "FAIL: legacy 5-arg positional mode failed" >&2; exit 1; }

: > "$LOG_FILE"
HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" \
  "$SCRIPT" i-0123456789abcdef0 15432 pgdb.internal 5432 </dev/null
grep -q -- "--profile TeamDev" "$LOG_FILE" \
  || { echo "FAIL: legacy 4-arg positional mode did not infer profile from ssh config: $(cat "$LOG_FILE")" >&2; exit 1; }
grep -qF '{"host":["pgdb.internal"],"portNumber":["5432"],"localPortNumber":["15432"]}' "$LOG_FILE" \
  || { echo "FAIL: legacy 4-arg positional mode JSON mismatch: $(cat "$LOG_FILE")" >&2; exit 1; }

# 6. Mixing named flags with positionals, invalid positional counts, unknown options, and missing option args fail cleanly
: > "$LOG_FILE"
set +e
mix_out="$(HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" "$SCRIPT" -p TeamDev i-0123456789abcdef0 15432 pgdb.internal 5432 </dev/null 2>&1)"
mix_rc=$?
short_pos_out="$(HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" "$SCRIPT" i-0123456789abcdef0 15432 </dev/null 2>&1)"
short_pos_rc=$?
bad_opt_out="$(HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" "$SCRIPT" --bogus </dev/null 2>&1)"
bad_opt_rc=$?
missing_arg_out="$(HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" "$SCRIPT" -p </dev/null 2>&1)"
missing_arg_rc=$?
set -e

[[ "$mix_rc" -ne 0 ]] || { echo "FAIL: expected non-zero when mixing flags and positionals" >&2; exit 1; }
grep -q "Do not mix named flags with positional arguments" <<<"$mix_out" || { echo "FAIL: mix error mismatch: $mix_out" >&2; exit 1; }
[[ "$short_pos_rc" -ne 0 ]] || { echo "FAIL: expected non-zero for too few positional args" >&2; exit 1; }
grep -q "Usage:" <<<"$short_pos_out" || { echo "FAIL: short positional error missing usage: $short_pos_out" >&2; exit 1; }
[[ "$bad_opt_rc" -ne 0 ]] || { echo "FAIL: expected non-zero for unknown option" >&2; exit 1; }
grep -q "Unknown option" <<<"$bad_opt_out" || { echo "FAIL: unknown option message mismatch: $bad_opt_out" >&2; exit 1; }
[[ "$missing_arg_rc" -ne 0 ]] || { echo "FAIL: expected non-zero for missing option arg" >&2; exit 1; }
grep -q "requires an argument" <<<"$missing_arg_out" || { echo "FAIL: missing arg message mismatch: $missing_arg_out" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: error cases triggered AWS calls: $(cat "$LOG_FILE")" >&2; exit 1; }

# 7. Exported AWS_PROFILE must not break -H <alias> resolution via ~/.ssh/config
mkdir -p "$TEST_DIR/alias-home/.ssh"
cat > "$TEST_DIR/alias-home/.ssh/config" <<'EOF'
# Friendly Bastion
Host bastion-dev
    HostName i-0123456789abcdef0
    User ec2-user
    ProxyCommand aws --profile TeamDev ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p
EOF

: > "$LOG_FILE"
HOME="$TEST_DIR/alias-home" AWS_PROFILE="unrelated-profile" PATH="$MOCK_BIN:$PATH" \
  "$SCRIPT" -H bastion-dev -l 15432 -t pgdb.internal -P 5432 </dev/null
grep -q -- "--profile TeamDev" "$LOG_FILE" \
  || { echo "FAIL: -H alias did not resolve profile TeamDev from ~/.ssh/config when AWS_PROFILE was exported: $(cat "$LOG_FILE")" >&2; exit 1; }
! grep -q -- "--profile unrelated-profile" "$LOG_FILE" \
  || { echo "FAIL: ambient AWS_PROFILE leaked into -H alias resolution: $(cat "$LOG_FILE")" >&2; exit 1; }
grep -q -- "--target i-0123456789abcdef0" "$LOG_FILE" \
  || { echo "FAIL: -H alias did not resolve instance ID from ~/.ssh/config: $(cat "$LOG_FILE")" >&2; exit 1; }

echo "PASS: teamspace-tunnel tests"
