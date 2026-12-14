#!/usr/bin/env bash
set -euo pipefail

unset AWS_REGION AWS_PROFILE TS_AWS_CONFIG TS_SSH_CONFIG

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/files/scripts/manage-teamspace-config.sh"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

MOCK_BIN="$TMPDIR/bin"
mkdir -p "$MOCK_BIN"

cat > "$MOCK_BIN/session-manager-plugin" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MOCK_BIN/aws" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"sts get-caller-identity"* ]]; then
  if [[ "${MOCK_SSO_TERM:-0}" == "1" ]]; then
    echo "Token has expired" >&2
    exit 255
  fi
  echo '{"Account":"123456789012"}'
  exit 0
fi
if [[ "$*" == *"configure get sso_session"* ]]; then
  if [[ "${MOCK_SSO_TERM:-0}" == "1" ]]; then
    echo "term.prof"
    exit 0
  fi
fi
if [[ "$*" == *"sso login"* ]]; then
  if [[ "${MOCK_SSO_TERM:-0}" == "1" ]]; then
    kill -TERM "$PPID"
    exit 0
  fi
  exit 0
fi
if [[ "$*" == *"ec2 describe-instances"* ]]; then
  if [[ "${MOCK_EC2_FAIL:-0}" == "1" ]]; then
    echo "AccessDenied: not authorized" >&2
    exit 254
  fi
  if [[ "${MOCK_EC2_SYNC_ALT:-0}" == "1" ]]; then
    printf 'i-0fedcba9876543210\tUpdated Dev Box\n'
    exit 0
  fi
  printf 'i-0123456789abcdef0\tTeamspace Dev Box\n'
  exit 0
fi
exit 0
EOF
chmod +x "$MOCK_BIN/session-manager-plugin" "$MOCK_BIN/aws"

# 0. --help works at top level and per subcommand without touching configs
help_out="$(HOME="$TMPDIR/nohome" "$SCRIPT" --help </dev/null)"
grep -q "Usage:" <<<"$help_out" || { echo "FAIL: --help missing Usage" >&2; exit 1; }
for sub in add sync delete show; do
  sub_help="$(HOME="$TMPDIR/nohome" "$SCRIPT" "$sub" --help </dev/null)"
  grep -q "Usage:" <<<"$sub_help" || { echo "FAIL: $sub --help missing Usage" >&2; exit 1; }
done

# 1. Under Fedora umask 0002, migration keeps ~/.ssh/config and ~/.aws/config (and backups) mode 0600
#    and preserves adjacent non-SSM Host blocks outside the managed block
TEST_HOME="$TMPDIR/home1"
mkdir -p -m 0700 "$TEST_HOME/.ssh" "$TEST_HOME/.aws"
cat > "$TEST_HOME/.ssh/config" <<'EOF'
Host personal-git
    HostName github.com
    User git
# Existing SSM
Host i-0000000000000001
    HostName i-0000000000000001
    User ec2-user
    ProxyCommand aws --profile LegacyProf ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p
Host another-personal
    HostName 10.0.0.5
EOF
chmod 0600 "$TEST_HOME/.ssh/config"

(
  umask 0002
  HOME="$TEST_HOME" PATH="$MOCK_BIN:$PATH" \
    "$SCRIPT" add -p foo.bar -a 123456789012 --all-instances </dev/null
)

mode="$(stat -c '%a' "$TEST_HOME/.ssh/config")"
[[ "$mode" == "600" ]] || { echo "FAIL: ~/.ssh/config mode is $mode, expected 600" >&2; exit 1; }
aws_mode="$(stat -c '%a' "$TEST_HOME/.aws/config")"
[[ "$aws_mode" == "600" ]] || { echo "FAIL: ~/.aws/config mode is $aws_mode, expected 600" >&2; exit 1; }
bak_mode="$(stat -c '%a' "$TEST_HOME/.ssh/config.bak")"
[[ "$bak_mode" == "600" ]] || { echo "FAIL: ~/.ssh/config.bak mode is $bak_mode, expected 600" >&2; exit 1; }
grep -q "Host personal-git" "$TEST_HOME/.ssh/config" || { echo "FAIL: personal-git lost" >&2; exit 1; }
grep -q "Host another-personal" "$TEST_HOME/.ssh/config" || { echo "FAIL: another-personal lost" >&2; exit 1; }
# Verify personal-git was NOT pulled inside the managed block
managed_only="$(awk '/# BEGIN TEAMSPACE MANAGED/{f=1;next}/# END TEAMSPACE MANAGED/{f=0}f' "$TEST_HOME/.ssh/config")"
! grep -q "personal-git" <<<"$managed_only" || { echo "FAIL: personal-git leaked into managed block" >&2; exit 1; }
! grep -q "another-personal" <<<"$managed_only" || { echo "FAIL: another-personal leaked into managed block" >&2; exit 1; }
# Verify spaces in EC2 Name tag were preserved
grep -q "^# Teamspace Dev Box$" "$TEST_HOME/.ssh/config" || { echo "FAIL: EC2 Name with spaces was truncated" >&2; exit 1; }

# 1b. Add a regex-similar profile fooXbar with repeatable -i, custom region/role/sso-url, and --no-sso-login
(
  umask 0002
  HOME="$TEST_HOME" PATH="$MOCK_BIN:$PATH" \
    "$SCRIPT" add -p fooXbar -a 999999999999 \
      -i i-0aaaa1111bbbb2222 -i i-0cccc3333dddd4444 \
      -r eu-central-1 --role CustomRole --sso-url https://custom.awsapps.com/start \
      --no-sso-login </dev/null
)
grep -q "^sso_role_name = CustomRole$" "$TEST_HOME/.aws/config" || { echo "FAIL: custom --role not written" >&2; exit 1; }
grep -q "^region = eu-central-1$" "$TEST_HOME/.aws/config" || { echo "FAIL: custom --region not written" >&2; exit 1; }
grep -q "^sso_start_url = https://custom.awsapps.com/start$" "$TEST_HOME/.aws/config" || { echo "FAIL: custom --sso-url not written" >&2; exit 1; }
grep -q "^Host i-0aaaa1111bbbb2222$" "$TEST_HOME/.ssh/config" || { echo "FAIL: first -i instance missing" >&2; exit 1; }
grep -q "^Host i-0cccc3333dddd4444$" "$TEST_HOME/.ssh/config" || { echo "FAIL: second -i instance missing" >&2; exit 1; }

# 2. show works with -p and exact profile match (foo.bar must not match fooXbar)
out="$(HOME="$TEST_HOME" PATH="$MOCK_BIN:$PATH" "$SCRIPT" show -p foo.bar)"
grep -q "123456789012" <<<"$out" || { echo "FAIL: show missing account id" >&2; exit 1; }
grep -q "i-0123456789abcdef0" <<<"$out" || { echo "FAIL: show missing instance id" >&2; exit 1; }
! grep -q "999999999999" <<<"$out" || { echo "FAIL: show matched fooXbar when asked for foo.bar" >&2; exit 1; }
! grep -q "i-0aaaa1111bbbb2222" <<<"$out" || { echo "FAIL: show leaked fooXbar hosts into foo.bar" >&2; exit 1; }

# 3. sync surfaces AWS API failure instead of silently claiming "No instances found"
! HOME="$TEST_HOME" PATH="$MOCK_BIN:$PATH" MOCK_EC2_FAIL=1 \
  "$SCRIPT" sync -p foo.bar </dev/null 2>/dev/null \
  || { echo "FAIL: sync masked AWS API error" >&2; exit 1; }

# 3b. sync updates foo.bar instances while keeping fooXbar and LegacyProf intact and preserving 0600
(
  umask 0002
  HOME="$TEST_HOME" PATH="$MOCK_BIN:$PATH" MOCK_EC2_SYNC_ALT=1 \
    "$SCRIPT" sync -p foo.bar </dev/null
)
sync_mode="$(stat -c '%a' "$TEST_HOME/.ssh/config")"
[[ "$sync_mode" == "600" ]] || { echo "FAIL: ~/.ssh/config mode after sync is $sync_mode, expected 600" >&2; exit 1; }
grep -q "^Host i-0fedcba9876543210$" "$TEST_HOME/.ssh/config" || { echo "FAIL: sync did not add new instance" >&2; exit 1; }
grep -q "^# Updated Dev Box$" "$TEST_HOME/.ssh/config" || { echo "FAIL: sync truncated EC2 Name with spaces" >&2; exit 1; }
! grep -q "^Host i-0123456789abcdef0$" "$TEST_HOME/.ssh/config" || { echo "FAIL: sync left stale instance" >&2; exit 1; }
grep -q "^Host i-0aaaa1111bbbb2222$" "$TEST_HOME/.ssh/config" || { echo "FAIL: sync removed fooXbar host" >&2; exit 1; }
grep -q "^Host i-0000000000000001$" "$TEST_HOME/.ssh/config" || { echo "FAIL: sync removed LegacyProf host" >&2; exit 1; }

# 4. Aborted/invalid add rolls back ~/.aws/config so no orphan profile is left behind
! HOME="$TEST_HOME" PATH="$MOCK_BIN:$PATH" \
  "$SCRIPT" add -p orphan.prof -a 123456789012 -i bad-id --no-sso-login </dev/null 2>/dev/null \
  || { echo "FAIL: invalid manual instance id was accepted" >&2; exit 1; }
! grep -qF "[profile orphan.prof]" "$TEST_HOME/.aws/config" \
  || { echo "FAIL: orphan profile left in ~/.aws/config after invalid -i" >&2; exit 1; }

# 4b. Failure AFTER writing ~/.aws/config (e.g. EC2 describe failure during --all-instances) rolls back ~/.aws/config
! HOME="$TEST_HOME" PATH="$MOCK_BIN:$PATH" MOCK_EC2_FAIL=1 \
  "$SCRIPT" add -p rollback.prof -a 123456789012 --all-instances </dev/null 2>/dev/null \
  || { echo "FAIL: add --all-instances succeeded despite EC2 failure" >&2; exit 1; }
! grep -qF "[profile rollback.prof]" "$TEST_HOME/.aws/config" \
  || { echo "FAIL: rollback.prof left in ~/.aws/config after EC2 failure" >&2; exit 1; }

# 5. delete refuses non-TTY without --yes, succeeds with --yes, preserves fooXbar and LegacyProf
! HOME="$TEST_HOME" PATH="$MOCK_BIN:$PATH" "$SCRIPT" delete -p foo.bar </dev/null 2>/dev/null \
  || { echo "FAIL: delete proceeded non-interactively without --yes" >&2; exit 1; }
(
  umask 0002
  HOME="$TEST_HOME" PATH="$MOCK_BIN:$PATH" "$SCRIPT" delete -p foo.bar --yes </dev/null
)
del_ssh_mode="$(stat -c '%a' "$TEST_HOME/.ssh/config")"
del_aws_mode="$(stat -c '%a' "$TEST_HOME/.aws/config")"
[[ "$del_ssh_mode" == "600" && "$del_aws_mode" == "600" ]] \
  || { echo "FAIL: delete broke 0600 permissions (ssh=$del_ssh_mode aws=$del_aws_mode)" >&2; exit 1; }
! grep -qF "[profile foo.bar]" "$TEST_HOME/.aws/config" || { echo "FAIL: foo.bar still in aws config" >&2; exit 1; }
! grep -qF "[sso-session foo.bar]" "$TEST_HOME/.aws/config" || { echo "FAIL: foo.bar sso-session still in aws config" >&2; exit 1; }
! grep -q "i-0fedcba9876543210" "$TEST_HOME/.ssh/config" || { echo "FAIL: foo.bar host still in ssh config" >&2; exit 1; }
grep -qF "[profile fooXbar]" "$TEST_HOME/.aws/config" || { echo "FAIL: fooXbar was removed from aws config" >&2; exit 1; }
grep -qF "[sso-session fooXbar]" "$TEST_HOME/.aws/config" || { echo "FAIL: fooXbar sso-session was removed from aws config" >&2; exit 1; }
grep -q "i-0aaaa1111bbbb2222" "$TEST_HOME/.ssh/config" || { echo "FAIL: fooXbar host was removed from ssh config" >&2; exit 1; }
grep -q "i-0000000000000001" "$TEST_HOME/.ssh/config" || { echo "FAIL: LegacyProf host was removed" >&2; exit 1; }

# 6. Pre-existing CRLF ~/.aws/config migration preserves [default] and non-SSO profiles outside managed block
TEST_HOME2="$TMPDIR/home2"
mkdir -p -m 0700 "$TEST_HOME2/.ssh" "$TEST_HOME2/.aws"
printf '[default]\r\nregion = us-east-1\r\n\r\n[profile personal]\r\nregion = eu-west-1\r\n\r\n[profile LegacyProf]\r\nsso_session = LegacyProf\r\nsso_account_id = 111122223333\r\nsso_role_name = BI-WCDEUseCases\r\nregion = eu-west-1\r\n[sso-session LegacyProf]\r\nsso_start_url = https://example.awsapps.com/start\r\nsso_region = eu-west-1\r\n' > "$TEST_HOME2/.aws/config"
chmod 0644 "$TEST_HOME2/.aws/config"

(
  umask 0002
  HOME="$TEST_HOME2" PATH="$MOCK_BIN:$PATH" "$SCRIPT" show -p LegacyProf >/dev/null
)
aws2_mode="$(stat -c '%a' "$TEST_HOME2/.aws/config")"
aws2_bak_mode="$(stat -c '%a' "$TEST_HOME2/.aws/config.bak")"
[[ "$aws2_mode" == "600" && "$aws2_bak_mode" == "600" ]] \
  || { echo "FAIL: migrated aws config/bak modes are $aws2_mode/$aws2_bak_mode, expected 600/600" >&2; exit 1; }
aws2_managed="$(awk '/# BEGIN TEAMSPACE MANAGED/{f=1;next}/# END TEAMSPACE MANAGED/{f=0}f' "$TEST_HOME2/.aws/config")"
grep -qF "[profile LegacyProf]" <<<"$aws2_managed" || { echo "FAIL: LegacyProf not migrated into managed block" >&2; exit 1; }
! grep -qF "[profile personal]" <<<"$aws2_managed" || { echo "FAIL: non-SSO personal profile leaked into managed block" >&2; exit 1; }
grep -qF "[profile personal]" "$TEST_HOME2/.aws/config" || { echo "FAIL: personal profile lost during migration" >&2; exit 1; }
grep -qF "[default]" "$TEST_HOME2/.aws/config" || { echo "FAIL: default profile lost during migration" >&2; exit 1; }
! grep -q $'\r' "$TEST_HOME2/.aws/config" || { echo "FAIL: CRLF not stripped from migrated aws config" >&2; exit 1; }

# 7. Duplicate profile and unknown options fail cleanly
! HOME="$TEST_HOME2" PATH="$MOCK_BIN:$PATH" \
  "$SCRIPT" add -p LegacyProf -a 111122223333 -i i-0123456789abcdef0 --no-sso-login </dev/null 2>/dev/null \
  || { echo "FAIL: duplicate profile was accepted" >&2; exit 1; }
! HOME="$TEST_HOME2" PATH="$MOCK_BIN:$PATH" "$SCRIPT" add --bogus </dev/null 2>/dev/null \
  || { echo "FAIL: unknown add flag was accepted" >&2; exit 1; }
! HOME="$TEST_HOME2" PATH="$MOCK_BIN:$PATH" "$SCRIPT" boguscmd </dev/null 2>/dev/null \
  || { echo "FAIL: unknown subcommand was accepted" >&2; exit 1; }

# 8. Dedicated TMPDIR must be completely empty after both successful and failed runs (no leaked temp files)
SCRIPT_TMP="$TMPDIR/script-tmp"
mkdir -p "$SCRIPT_TMP"

HOME="$TEST_HOME2" PATH="$MOCK_BIN:$PATH" TMPDIR="$SCRIPT_TMP" \
  "$SCRIPT" add -p clean.ok -a 123456789012 --all-instances </dev/null
[[ -z "$(ls -A "$SCRIPT_TMP")" ]] \
  || { echo "FAIL: temp files leaked after successful add: $(ls -A "$SCRIPT_TMP")" >&2; exit 1; }

HOME="$TEST_HOME2" PATH="$MOCK_BIN:$PATH" TMPDIR="$SCRIPT_TMP" \
  "$SCRIPT" sync -p clean.ok </dev/null
[[ -z "$(ls -A "$SCRIPT_TMP")" ]] \
  || { echo "FAIL: temp files leaked after successful sync: $(ls -A "$SCRIPT_TMP")" >&2; exit 1; }

! HOME="$TEST_HOME2" PATH="$MOCK_BIN:$PATH" TMPDIR="$SCRIPT_TMP" MOCK_EC2_FAIL=1 \
  "$SCRIPT" add -p clean.fail -a 123456789012 --all-instances </dev/null 2>/dev/null \
  || { echo "FAIL: add --all-instances unexpectedly succeeded under MOCK_EC2_FAIL=1" >&2; exit 1; }
[[ -z "$(ls -A "$SCRIPT_TMP")" ]] \
  || { echo "FAIL: temp files leaked after failed add: $(ls -A "$SCRIPT_TMP")" >&2; exit 1; }

HOME="$TEST_HOME2" PATH="$MOCK_BIN:$PATH" TMPDIR="$SCRIPT_TMP" \
  "$SCRIPT" delete -p clean.ok --yes </dev/null
[[ -z "$(ls -A "$SCRIPT_TMP")" ]] \
  || { echo "FAIL: temp files leaked after successful delete: $(ls -A "$SCRIPT_TMP")" >&2; exit 1; }

# 9. SIGTERM during cmd_add (e.g. during aws sso login) triggers _cleanup, rolls back ~/.aws/config, and leaves SCRIPT_TMP empty
pre_term_aws="$(cat "$TEST_HOME2/.aws/config")"
term_rc=0
HOME="$TEST_HOME2" PATH="$MOCK_BIN:$PATH" TMPDIR="$SCRIPT_TMP" MOCK_SSO_TERM=1 \
  "$SCRIPT" add -p term.prof -a 123456789012 --all-instances </dev/null >/dev/null 2>&1 || term_rc=$?
[[ "$term_rc" -eq 143 ]] \
  || { echo "FAIL: expected exit code 143 on SIGTERM, got $term_rc" >&2; exit 1; }
! grep -qF "[profile term.prof]" "$TEST_HOME2/.aws/config" \
  || { echo "FAIL: orphan profile term.prof left in ~/.aws/config after SIGTERM" >&2; exit 1; }
! grep -qF "[sso-session term.prof]" "$TEST_HOME2/.aws/config" \
  || { echo "FAIL: orphan sso-session term.prof left in ~/.aws/config after SIGTERM" >&2; exit 1; }
[[ "$(cat "$TEST_HOME2/.aws/config")" == "$pre_term_aws" ]] \
  || { echo "FAIL: ~/.aws/config was not restored to pre-add contents after SIGTERM" >&2; exit 1; }
[[ "$(stat -c '%a' "$TEST_HOME2/.aws/config")" == "600" ]] \
  || { echo "FAIL: ~/.aws/config mode changed after SIGTERM rollback" >&2; exit 1; }
[[ -z "$(ls -A "$SCRIPT_TMP")" ]] \
  || { echo "FAIL: temp files leaked after SIGTERM during add: $(ls -A "$SCRIPT_TMP")" >&2; exit 1; }

# 10. Malformed managed-block markers in ~/.aws/config (missing END marker) cause show, sync, and delete to exit non-zero
MALFORMED_HOME="$TMPDIR/home-malformed"
mkdir -p -m 0700 "$MALFORMED_HOME/.ssh" "$MALFORMED_HOME/.aws"
cat > "$MALFORMED_HOME/.aws/config" <<'EOF'
# BEGIN TEAMSPACE MANAGED
[profile broken.prof]
sso_account_id = 123456789012
EOF
cat > "$MALFORMED_HOME/.ssh/config" <<'EOF'
# BEGIN TEAMSPACE MANAGED
# END TEAMSPACE MANAGED
EOF
chmod 0600 "$MALFORMED_HOME/.aws/config" "$MALFORMED_HOME/.ssh/config"

for bad_cmd in "show" "sync" "delete"; do
  bad_rc=0
  bad_out="$(HOME="$MALFORMED_HOME" PATH="$MOCK_BIN:$PATH" "$SCRIPT" "$bad_cmd" </dev/null 2>&1)" || bad_rc=$?
  [[ "$bad_rc" -ne 0 ]] \
    || { echo "FAIL: '$bad_cmd' exited 0 on malformed ~/.aws/config markers: $bad_out" >&2; exit 1; }
  grep -q "Malformed managed block markers" <<<"$bad_out" \
    || { echo "FAIL: '$bad_cmd' did not report malformed markers: $bad_out" >&2; exit 1; }
done

# 11. sync -p <name> and delete -p <name> --yes exit non-zero when zero managed profiles exist
EMPTY_HOME="$TMPDIR/home-empty"
mkdir -p -m 0700 "$EMPTY_HOME/.ssh" "$EMPTY_HOME/.aws"
cat > "$EMPTY_HOME/.aws/config" <<'EOF'
# BEGIN TEAMSPACE MANAGED
# END TEAMSPACE MANAGED
EOF
cat > "$EMPTY_HOME/.ssh/config" <<'EOF'
# BEGIN TEAMSPACE MANAGED
# END TEAMSPACE MANAGED
EOF
chmod 0600 "$EMPTY_HOME/.aws/config" "$EMPTY_HOME/.ssh/config"

sync_missing_rc=0
sync_missing_out="$(HOME="$EMPTY_HOME" PATH="$MOCK_BIN:$PATH" "$SCRIPT" sync -p missing </dev/null 2>&1)" || sync_missing_rc=$?
[[ "$sync_missing_rc" -ne 0 ]] \
  || { echo "FAIL: sync -p missing exited 0 with zero managed profiles: $sync_missing_out" >&2; exit 1; }
grep -q "Profile 'missing' not found" <<<"$sync_missing_out" \
  || { echo "FAIL: sync -p missing unexpected message: $sync_missing_out" >&2; exit 1; }

del_missing_rc=0
del_missing_out="$(HOME="$EMPTY_HOME" PATH="$MOCK_BIN:$PATH" "$SCRIPT" delete -p missing --yes </dev/null 2>&1)" || del_missing_rc=$?
[[ "$del_missing_rc" -ne 0 ]] \
  || { echo "FAIL: delete -p missing --yes exited 0 with zero managed profiles: $del_missing_out" >&2; exit 1; }
grep -q "Profile 'missing' not found" <<<"$del_missing_out" \
  || { echo "FAIL: delete -p missing --yes unexpected message: $del_missing_out" >&2; exit 1; }

# Interactive/no-flag invocations with zero profiles still exit 0 with friendly message
HOME="$EMPTY_HOME" PATH="$MOCK_BIN:$PATH" "$SCRIPT" show </dev/null >/dev/null
HOME="$EMPTY_HOME" PATH="$MOCK_BIN:$PATH" "$SCRIPT" sync </dev/null >/dev/null
HOME="$EMPTY_HOME" PATH="$MOCK_BIN:$PATH" "$SCRIPT" delete </dev/null >/dev/null

echo "PASS: manage-teamspace-config tests"
