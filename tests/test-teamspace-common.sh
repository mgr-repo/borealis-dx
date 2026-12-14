#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
COMMON="${REPO_ROOT}/files/scripts/teamspace-common.sh"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

PASS=0
FAIL=0

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "PASS: $label"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $label" >&2
    echo "  expected: $(printf '%q' "$expected")" >&2
    echo "  actual:   $(printf '%q' "$actual")" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_rc() {
  local label="$1" expected_rc="$2"
  shift 2
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  assert_eq "$label" "$expected_rc" "$rc"
}

# shellcheck source=../files/scripts/teamspace-common.sh
source "$COMMON"

# 1. Validators
assert_rc "valid port 5432" 0 ts_validate_port "5432"
assert_rc "invalid port 0" 1 ts_validate_port "0"
assert_rc "invalid port 70000" 1 ts_validate_port "70000"
assert_rc "invalid port alpha" 1 ts_validate_port "abc"

assert_rc "valid ipv4" 0 ts_validate_ipv4 "10.120.0.2"
assert_rc "valid ipv4 with single zero octets" 0 ts_validate_ipv4 "0.0.0.0"
assert_rc "invalid ipv4 octet" 1 ts_validate_ipv4 "10.120.0.256"
assert_rc "invalid ipv4 leading zero octet (octal ambiguity)" 1 ts_validate_ipv4 "010.0.0.1"
assert_rc "invalid ipv4 double zero octet" 1 ts_validate_ipv4 "10.00.0.1"
assert_rc "invalid ipv4 trailing leading-zero octet" 1 ts_validate_ipv4 "10.0.0.01"

assert_rc "valid cidr" 0 ts_validate_cidr "10.120.0.0/16"
assert_rc "invalid cidr prefix" 1 ts_validate_cidr "10.120.0.0/33"

assert_rc "valid hostname" 0 ts_validate_hostname "pgdb-01.internal.boehringer.com"
assert_rc "reject json injection hostname" 1 ts_validate_hostname 'db","portNumber":["22'
assert_rc "reject whitespace hostname" 1 ts_validate_hostname "db host"

assert_rc "valid profile name with dot" 0 ts_validate_profile_name "team.prod-1"
assert_rc "reject profile with space" 1 ts_validate_profile_name "team prod"
assert_rc "reject profile with bracket" 1 ts_validate_profile_name "team]prod"

assert_rc "valid 12-digit account id" 0 ts_validate_account_id "123456789012"
assert_rc "invalid short account id" 1 ts_validate_account_id "12345"

assert_rc "valid ec2 instance id" 0 ts_validate_instance_id "i-0123456789abcdef0"
assert_rc "invalid ec2 instance id" 1 ts_validate_instance_id "instance-1"

# 2. Atomic write & backup preserve 0600 under umask 0002 (Fedora default)
(
  umask 0002
  src="$TMPDIR/src.txt"
  dst="$TMPDIR/ssh_config"
  printf 'Host test\n' > "$src"
  ts_atomic_write_file "$dst" "$src" 0600
  mode="$(stat -c '%a' "$dst")"
  [[ "$mode" == "600" ]]
) && assert_eq "atomic write keeps 0600 under umask 0002" "0" "0" || assert_eq "atomic write keeps 0600 under umask 0002" "0" "1"

(
  umask 0002
  orig="$TMPDIR/backup_src"
  printf 'secret\n' > "$orig"
  chmod 0644 "$orig"
  ts_backup_file "$orig" 0600
  mode="$(stat -c '%a' "${orig}.bak")"
  [[ "$mode" == "600" ]]
) && assert_eq "backup file enforces 0600 under umask 0002" "0" "0" || assert_eq "backup file enforces 0600 under umask 0002" "0" "1"

# 3. Managed block extraction & replacement handle CRLF and reject malformed markers
crlf_aws="$TMPDIR/aws_crlf"
printf '[default]\r\nregion = eu-west-1\r\n# BEGIN TEAMSPACE MANAGED\r\n[profile foo.bar]\r\nsso_account_id = 111122223333\r\n# END TEAMSPACE MANAGED\r\n' > "$crlf_aws"
profiles="$(ts_list_managed_profiles "$crlf_aws")"
assert_eq "CRLF managed profile list" "foo.bar" "$profiles"

acct="$(ts_extract_aws_profile_field "foo.bar" "sso_account_id" "$crlf_aws")"
assert_eq "extract field from exact regex-meta profile" "111122223333" "$acct"

# Ensure foo.bar does NOT match fooXbar
multi_aws="$TMPDIR/aws_multi"
cat > "$multi_aws" <<'EOF'
# BEGIN TEAMSPACE MANAGED
[profile fooXbar]
sso_account_id = 999999999999
[profile foo.bar]
sso_account_id = 111122223333
# END TEAMSPACE MANAGED
EOF
acct2="$(ts_extract_aws_profile_field "foo.bar" "sso_account_id" "$multi_aws")"
assert_eq "foo.bar does not match fooXbar" "111122223333" "$acct2"

broken_file="$TMPDIR/broken_markers"
printf '# BEGIN TEAMSPACE MANAGED\n[profile orphan]\n' > "$broken_file"
assert_rc "missing END marker fails loudly" 1 ts_managed_extract "$broken_file"

# ts_managed_extract must emit zero bytes on stdout when END marker is missing
broken_stdout="$TMPDIR/broken_extract_stdout"
broken_rc=0
ts_managed_extract "$broken_file" >"$broken_stdout" 2>/dev/null || broken_rc=$?
assert_eq "missing END marker returns 1" "1" "$broken_rc"
assert_eq "missing END marker emits zero bytes on stdout" "0" "$(wc -c < "$broken_stdout" | tr -d '[:space:]')"
assert_rc "ts_list_managed_profiles propagates malformed marker error" 1 ts_list_managed_profiles "$broken_file"
assert_rc "ts_extract_aws_profile_field propagates malformed marker error" 1 ts_extract_aws_profile_field "orphan" "sso_account_id" "$broken_file"
assert_rc "ts_extract_ssh_hosts_for_profile propagates malformed marker error" 1 ts_extract_ssh_hosts_for_profile "orphan" "$broken_file"

# ts_extract_aws_profile_field on a >128KB managed block must not trigger SIGPIPE on early match
large_aws="$TMPDIR/aws_large"
{
  printf '# BEGIN TEAMSPACE MANAGED\n'
  printf '[profile first]\n'
  printf 'sso_account_id = 123456789012\n'
  awk 'BEGIN { for (i = 1; i <= 2500; i++) printf "# padding line %05d xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i }'
  printf '# END TEAMSPACE MANAGED\n'
} > "$large_aws"
large_bytes="$(wc -c < "$large_aws" | tr -d '[:space:]')"
assert_eq "large managed block test fixture exceeds 128KB" "1" "$(( large_bytes > 131072 ? 1 : 0 ))"
large_stderr="$TMPDIR/large_stderr"
large_rc=0
large_acct="$(ts_extract_aws_profile_field "first" "sso_account_id" "$large_aws" 2>"$large_stderr")" || large_rc=$?
assert_eq "large managed block field extraction returns 0 without SIGPIPE" "0" "$large_rc"
assert_eq "large managed block field extraction returns first match" "123456789012" "$large_acct"
assert_eq "large managed block field extraction emits no stderr" "0" "$(wc -c < "$large_stderr" | tr -d '[:space:]')"

# ts_managed_replace preserves outside content, enforces 0600 under umask 0002, and rejects missing markers
(
  umask 0002
  target="$TMPDIR/managed_replace_target"
  content="$TMPDIR/managed_replace_content"
  printf 'before\n# BEGIN TEAMSPACE MANAGED\nold\n# END TEAMSPACE MANAGED\nafter\n' > "$target"
  printf 'new-line\n' > "$content"
  ts_managed_replace "$target" "$content" 0600
  mode="$(stat -c '%a' "$target")"
  [[ "$mode" == "600" ]] && [[ "$(cat "$target")" == $'before\n# BEGIN TEAMSPACE MANAGED\nnew-line\n# END TEAMSPACE MANAGED\nafter' ]]
) && assert_eq "managed replace updates block and enforces 0600" "0" "0" || assert_eq "managed replace updates block and enforces 0600" "0" "1"

assert_rc "managed replace fails on missing END marker" 1 ts_managed_replace "$broken_file" "$TMPDIR/managed_replace_content" 0600

# ts_managed_replace with missing or unreadable content_file fails non-zero and leaves target intact
intact_target="$TMPDIR/managed_replace_intact"
intact_orig=$'before\n# BEGIN TEAMSPACE MANAGED\nkeep-me\n# END TEAMSPACE MANAGED\nafter'
printf '%s\n' "$intact_orig" > "$intact_target"
assert_rc "managed replace fails on missing content_file" 1 ts_managed_replace "$intact_target" "$TMPDIR/does_not_exist" 0600
assert_eq "managed replace leaves target intact when content_file is missing" "$intact_orig" "$(cat "$intact_target")"

unreadable_content="$TMPDIR/unreadable_content"
printf 'should-not-write\n' > "$unreadable_content"
chmod 000 "$unreadable_content"
if [[ "$(id -u)" -ne 0 ]]; then
  assert_rc "managed replace fails on unreadable content_file" 1 ts_managed_replace "$intact_target" "$unreadable_content" 0600
  assert_eq "managed replace leaves target intact when content_file is unreadable" "$intact_orig" "$(cat "$intact_target")"
fi
chmod 600 "$unreadable_content"

# 4. Stateful SSH block formatting, filtering & extraction
formatted_block="$(ts_format_ssh_host_block "i-0000000000000001" "My Box" "foo.bar")"
assert_rc "formatted block contains label and Host" 0 grep -q "^Host i-0000000000000001$" <<<"$formatted_block"
assert_rc "formatted block contains profile ProxyCommand" 0 grep -q -- "--profile foo.bar ssm start-session" <<<"$formatted_block"

adj_ssh="$TMPDIR/ssh_adjacent"
cat > "$adj_ssh" <<'EOF'
# Keep Box
Host i-0000000000000001
    HostName i-0000000000000001
    User ec2-user
    ProxyCommand aws --profile fooXbar ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p
# Remove Box
Host i-0000000000000002
    HostName i-0000000000000002
    User ec2-user
    ProxyCommand aws --profile foo.bar ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p
# Also Keep
Host personal-box
    HostName 192.168.1.10
EOF
filtered="$(ts_filter_ssh_blocks_without_profile "foo.bar" < "$adj_ssh")"
assert_rc "filtered keeps fooXbar" 0 grep -q "i-0000000000000001" <<<"$filtered"
assert_rc "filtered keeps personal-box" 0 grep -q "personal-box" <<<"$filtered"
assert_rc "filtered removes foo.bar" 1 grep -q "i-0000000000000002" <<<"$filtered"

managed_ssh="$TMPDIR/ssh_managed"
{
  printf '%s\n' "$TS_MARKER_BEGIN"
  cat "$adj_ssh"
  printf '%s\n' "$TS_MARKER_END"
} > "$managed_ssh"
extracted_hosts="$(ts_extract_ssh_hosts_for_profile "foo.bar" "$managed_ssh")"
assert_eq "extract ssh hosts for profile returns exact tab-separated entry" $'i-0000000000000002\tRemove Box' "$extracted_hosts"

# 4b. ts_load_ssh_hosts accepts friendly alias with HostName i-... and SSM ProxyCommand, rejects non-SSM alias
alias_ssh="$TMPDIR/ssh_alias"
cat > "$alias_ssh" <<'EOF'
# Direct Instance
Host i-0000000000000001
    HostName i-0000000000000001
    User ec2-user
    ProxyCommand aws --profile team1 ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p

# Friendly Alias
Host dev-workstation
    HostName i-0000000000000009
    User ubuntu
    ProxyCommand aws --profile team2 ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p

# Non-SSM Alias (should be ignored)
Host fake-alias
    HostName i-0000000000000008
    User ec2-user
EOF
ts_load_ssh_hosts "$alias_ssh"
assert_eq "ts_load_ssh_hosts loads direct + friendly SSM alias only" "2" "${#TS_ALL_HOSTS[@]}"
assert_eq "ts_load_ssh_hosts captures friendly alias host" "dev-workstation" "${TS_ALL_HOSTS[1]}"
assert_eq "ts_load_ssh_hosts captures friendly alias instance HostName" "i-0000000000000009" "${TS_ALL_HOSTNAMES[1]}"

# 5. ts_ensure_sso_session fails fast on non-SSO credential error
MOCK_BIN="$TMPDIR/mock_bin"
mkdir -p "$MOCK_BIN"
cat > "$MOCK_BIN/aws" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"sts get-caller-identity"* ]]; then
  echo "Unable to locate credentials" >&2
  exit 253
fi
if [[ "$*" == *"configure get sso_"* ]]; then
  exit 1
fi
exit 0
EOF
chmod +x "$MOCK_BIN/aws"
assert_rc "non-SSO sts failure exits non-zero" 1 bash -c "PATH='$MOCK_BIN:$PATH'; source '$COMMON'; ts_ensure_sso_session badprof"

# 5b. ts_resolve_region accepts explicit region_override
resolved_region="$(bash -c "PATH='$MOCK_BIN:$PATH'; source '$COMMON'; AWS_REGION=us-east-1 ts_resolve_region prof eu-central-1; printf '%s' \"\$TS_REGION\"")"
assert_eq "ts_resolve_region prefers region_override over AWS_REGION" "eu-central-1" "$resolved_region"

# 5c. ts_list_ec2_instances invokes aws ec2 describe-instances with optional region
cat > "$MOCK_BIN/aws" <<'EOF'
#!/usr/bin/env bash
printf '%s\t%s\n' "i-0123456789abcdef0" "dev-box"
EOF
chmod +x "$MOCK_BIN/aws"
listed_instances="$(bash -c "PATH='$MOCK_BIN:$PATH'; source '$COMMON'; ts_list_ec2_instances prof eu-west-1")"
assert_eq "ts_list_ec2_instances outputs instance id and name" $'i-0123456789abcdef0\tdev-box' "$listed_instances"

# 6. ts_wait_for_ssm_online fails fast on ExpiredToken instead of looping
cat > "$MOCK_BIN/aws" <<'EOF'
#!/usr/bin/env bash
echo "An error occurred (ExpiredTokenException) when calling the DescribeInstanceInformation operation" >&2
exit 254
EOF
chmod +x "$MOCK_BIN/aws"
assert_rc "SSM ExpiredToken fails fast" 1 bash -c "PATH='$MOCK_BIN:$PATH'; source '$COMMON'; ts_wait_for_ssm_online prof eu-west-1 i-0123456789abcdef0 10"

echo "Summary: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
