#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/files/scripts/teamspace-connect-ssh.sh"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

MOCK_BIN="$TMPDIR/bin"
LOG_FILE="$TMPDIR/calls.log"
mkdir -p "$MOCK_BIN" "$TMPDIR/home/.ssh"

cat > "$TMPDIR/home/.ssh/config" <<'EOF'
# Dev Bastion
Host i-0123456789abcdef0
    HostName i-0123456789abcdef0
    User ec2-user
    ProxyCommand aws --profile TeamDev ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p
EOF

cat > "$MOCK_BIN/session-manager-plugin" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MOCK_BIN/ssh" <<EOF
#!/usr/bin/env bash
printf 'SSH %s\n' "\$*" >> "$LOG_FILE"
EOF

cat > "$MOCK_BIN/aws" <<EOF
#!/usr/bin/env bash
printf 'AWS %s\n' "\$*" >> "$LOG_FILE"
if [[ "\$*" == *"sts get-caller-identity"* ]]; then
  echo '{"Account":"123456789012"}'
  exit 0
fi
if [[ "\$*" == *"configure get region"* ]]; then
  if [[ "\${MOCK_NO_REGION:-0}" == "1" ]]; then
    exit 1
  fi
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
exit 0
EOF
chmod +x "$MOCK_BIN/session-manager-plugin" "$MOCK_BIN/ssh" "$MOCK_BIN/aws"

# 1. --help works without AWS or SSH calls
: > "$LOG_FILE"
help_out="$(HOME="$TMPDIR/home" PATH="$MOCK_BIN:$PATH" "$SCRIPT" --help </dev/null)"
grep -q "Usage:" <<<"$help_out" || { echo "FAIL: --help missing Usage output: $help_out" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: --help made external calls: $(cat "$LOG_FILE")" >&2; exit 1; }

# 2. Full parameterized invocation starts stopped instance, waits for SSM Online, passes extra ssh args
: > "$LOG_FILE"
HOME="$TMPDIR/home" PATH="$MOCK_BIN:$PATH" \
  "$SCRIPT" -p TeamDev -H i-0123456789abcdef0 -- -v -L 8080:localhost:80 </dev/null

grep -q "ssm describe-instance-information" "$LOG_FILE" || { echo "FAIL: did not wait for SSM Online" >&2; exit 1; }
grep -q "^SSH -v -L 8080:localhost:80 i-0123456789abcdef0$" "$LOG_FILE" || { echo "FAIL: ssh args mismatch: $(cat "$LOG_FILE")" >&2; exit 1; }

# 3. Missing region prints clear message instead of silent set -e crash
set +e
err_out="$(HOME="$TMPDIR/home" PATH="$MOCK_BIN:$PATH" MOCK_NO_REGION=1 \
  "$SCRIPT" -p TeamDev -H i-0123456789abcdef0 </dev/null 2>&1)"
rc=$?
set -e
[[ "$rc" -ne 0 ]] || { echo "FAIL: expected non-zero when region missing" >&2; exit 1; }
grep -q "No AWS region configured" <<<"$err_out" || { echo "FAIL: missing region message not printed: $err_out" >&2; exit 1; }

# 4. Long flags (--profile, --host, --region) override missing configured region and work with no extra ssh args
: > "$LOG_FILE"
HOME="$TMPDIR/home" PATH="$MOCK_BIN:$PATH" MOCK_NO_REGION=1 \
  "$SCRIPT" --profile TeamDev --host i-0123456789abcdef0 --region eu-central-1 </dev/null

grep -q -- "--region eu-central-1" "$LOG_FILE" || { echo "FAIL: region override not passed to aws: $(cat "$LOG_FILE")" >&2; exit 1; }
grep -q "^SSH i-0123456789abcdef0$" "$LOG_FILE" || { echo "FAIL: ssh invocation without extra args mismatch: $(cat "$LOG_FILE")" >&2; exit 1; }

# 5. Unknown option and missing option argument fail cleanly
set +e
bad_opt_out="$(HOME="$TMPDIR/home" PATH="$MOCK_BIN:$PATH" "$SCRIPT" --bogus </dev/null 2>&1)"
bad_opt_rc=$?
missing_arg_out="$(HOME="$TMPDIR/home" PATH="$MOCK_BIN:$PATH" "$SCRIPT" -p </dev/null 2>&1)"
missing_arg_rc=$?
set -e
[[ "$bad_opt_rc" -ne 0 ]] || { echo "FAIL: expected non-zero for unknown option" >&2; exit 1; }
grep -q "Unknown option" <<<"$bad_opt_out" || { echo "FAIL: unknown option message mismatch: $bad_opt_out" >&2; exit 1; }
[[ "$missing_arg_rc" -ne 0 ]] || { echo "FAIL: expected non-zero for missing option arg" >&2; exit 1; }
grep -q "requires an argument" <<<"$missing_arg_out" || { echo "FAIL: missing arg message mismatch: $missing_arg_out" >&2; exit 1; }

echo "PASS: teamspace-connect-ssh tests"
