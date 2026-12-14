#!/usr/bin/env bash
set -euo pipefail

unset AWS_REGION AWS_PROFILE TS_SSH_CONFIG XDG_CONFIG_HOME XDG_RUNTIME_DIR

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SSHUTTLE_SCRIPT="${REPO_ROOT}/files/scripts/teamspace-sshuttle.sh"
SPLIT_DNS_SCRIPT="${REPO_ROOT}/files/scripts/teamspace-split-dns.sh"
INSTALL_SSHUTTLE="${REPO_ROOT}/build_files/tasks/03-install-sshuttle.sh"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

MOCK_BIN="$TMPDIR/bin"
LOG_FILE="$TMPDIR/calls.log"
mkdir -p "$MOCK_BIN" "$TMPDIR/home/.ssh" "$TMPDIR/cwd" "$TMPDIR/runtime" "$TMPDIR/config"

# Plant a file matching *.boehringer.com in CWD to expose glob expansion bugs!
touch "$TMPDIR/cwd/evil.boehringer.com"

cat > "$TMPDIR/home/.ssh/config" <<'EOF'
# Bastion
Host i-0123456789abcdef0
    HostName i-0123456789abcdef0
    User ec2-user
    ProxyCommand aws --profile TeamDev ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p
EOF

for cmd in session-manager-plugin ssh resolvectl ip; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$MOCK_BIN/$cmd"
  chmod +x "$MOCK_BIN/$cmd"
done

cat > "$MOCK_BIN/sudo" <<EOF
#!/usr/bin/env bash
printf 'SUDO %s\n' "\$*" >> "$LOG_FILE"
exit 0
EOF
chmod +x "$MOCK_BIN/sudo"

cat > "$MOCK_BIN/sshuttle" <<EOF
#!/usr/bin/env bash
printf 'SSHUTTLE %s\n' "\$*" >> "$LOG_FILE"
if [[ "\${MOCK_SSHUTTLE_WAIT:-0}" == "1" ]]; then
  trap 'printf "SSHUTTLE_TERM\n" >> "$LOG_FILE"; exit 0' TERM
  touch "$TMPDIR/sshuttle.ready"
  sleep 30 &
  wait \$!
fi
exit 0
EOF
chmod +x "$MOCK_BIN/sshuttle"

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
  echo "i-0123456789abcdef0 running vpc-12345"
  exit 0
fi
if [[ "\$*" == *"ec2 describe-vpcs"* ]]; then
  # Simulate missing DescribeVpcs permission -> triggers FALLBACK_DNS_IP 100.64.250.53
  exit 1
fi
exit 0
EOF
chmod +x "$MOCK_BIN/aws"

run_sshuttle() {
  HOME="$TMPDIR/home" \
  XDG_CONFIG_HOME="$TMPDIR/config" \
  XDG_RUNTIME_DIR="$TMPDIR/runtime" \
  PATH="$MOCK_BIN:$PATH" \
  "$SSHUTTLE_SCRIPT" "$@"
}

# 1. Glob expansion test: -d '*.boehringer.com' must stay boehringer.com, NOT evil.boehringer.com
dry_out="$(cd "$TMPDIR/cwd" && run_sshuttle -p TeamDev -H i-0123456789abcdef0 -d '*.boehringer.com, internal.example.com' --dry-run)"
grep -q "Split DNS: ~boehringer.com ~internal.example.com" <<<"$dry_out" \
  || { echo "FAIL: glob expanded or misparsed domains: $dry_out" >&2; exit 1; }
! grep -q "evil.boehringer.com" <<<"$dry_out" \
  || { echo "FAIL: leaked CWD filename into split DNS!" >&2; exit 1; }

# 2. Fallback DNS IP 100.64.250.53/32 is added to routed subnets so TCP/53 works (even with --only-vpc)
grep -q "100.64.250.53/32" <<<"$dry_out" \
  || { echo "FAIL: fallback DNS IP not routed for TCP/53: $dry_out" >&2; exit 1; }

only_vpc_out="$(run_sshuttle -p TeamDev -H i-0123456789abcdef0 --only-vpc -s 10.20.0.0/16 --dry-run)"
grep -q "100.64.250.53/32" <<<"$only_vpc_out" \
  || { echo "FAIL: fallback DNS IP not routed under --only-vpc: $only_vpc_out" >&2; exit 1; }

# 3. Invalid --dns-ip, --to-ns, -s CIDR, -x CIDR, -d domain, -m method, or config boolean fail BEFORE calling AWS
: > "$LOG_FILE"
! run_sshuttle -p TeamDev -H i-0123456789abcdef0 --dns-ip not-an-ip --dry-run 2>/dev/null \
  || { echo "FAIL: accepted invalid --dns-ip" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: AWS called despite invalid --dns-ip" >&2; exit 1; }

! run_sshuttle -p TeamDev -H i-0123456789abcdef0 --to-ns 999.1.1.1 --dry-run 2>/dev/null \
  || { echo "FAIL: accepted invalid --to-ns" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: AWS called despite invalid --to-ns" >&2; exit 1; }

! run_sshuttle -p TeamDev -H i-0123456789abcdef0 -s 10.0.0.0/99 --dry-run 2>/dev/null \
  || { echo "FAIL: accepted invalid subnet CIDR" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: AWS called despite invalid subnet CIDR" >&2; exit 1; }

! run_sshuttle -p TeamDev -H i-0123456789abcdef0 -x not-a-cidr --dry-run 2>/dev/null \
  || { echo "FAIL: accepted invalid exclude CIDR" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: AWS called despite invalid exclude CIDR" >&2; exit 1; }

! run_sshuttle -p TeamDev -H i-0123456789abcdef0 -d 'bad domain!' --dry-run 2>/dev/null \
  || { echo "FAIL: accepted invalid split-DNS domain" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: AWS called despite invalid split-DNS domain" >&2; exit 1; }

! run_sshuttle -p TeamDev -H i-0123456789abcdef0 -m bogus --dry-run 2>/dev/null \
  || { echo "FAIL: accepted invalid firewall method" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: AWS called despite invalid firewall method" >&2; exit 1; }

BAD_CFG_DIR="$TMPDIR/bad-config"
mkdir -p "$BAD_CFG_DIR/teamspace-vpn"
printf 'DOCKER=yes\n' > "$BAD_CFG_DIR/teamspace-vpn/config"
! HOME="$TMPDIR/home" XDG_CONFIG_HOME="$BAD_CFG_DIR" XDG_RUNTIME_DIR="$TMPDIR/runtime" PATH="$MOCK_BIN:$PATH" \
  "$SSHUTTLE_SCRIPT" -p TeamDev -H i-0123456789abcdef0 --dry-run 2>/dev/null \
  || { echo "FAIL: accepted invalid boolean in config file" >&2; exit 1; }
[[ ! -s "$LOG_FILE" ]] || { echo "FAIL: AWS called despite invalid config boolean" >&2; exit 1; }

# 4. Lockfile truncation test: holding flock must preserve existing PID when second instance fails
LOCK_DIR="$TMPDIR/lock-runtime"
mkdir -p "$LOCK_DIR"
(
  exec 9>"$LOCK_DIR/teamspace-vpn.lock"
  flock -n 9
  printf '424242\n' >&9
  set +e
  err="$(HOME="$TMPDIR/home" XDG_CONFIG_HOME="$TMPDIR/config" XDG_RUNTIME_DIR="$LOCK_DIR" PATH="$MOCK_BIN:$PATH" \
    "$SSHUTTLE_SCRIPT" -p TeamDev -H i-0123456789abcdef0 2>&1 9>&-)"
  rc=$?
  set -e
  [[ "$rc" -ne 0 ]] || { echo "FAIL: second instance did not fail lock" >&2; exit 1; }
  grep -q "PID 424242" <<<"$err" || { echo "FAIL: lockfile PID was truncated/missing: $err" >&2; exit 1; }
  [[ "$(cat "$LOCK_DIR/teamspace-vpn.lock")" == "424242" ]] \
    || { echo "FAIL: lockfile contents modified while locked" >&2; exit 1; }
)

# 5. SIGTERM propagation while sshuttle is running forwards SIGTERM and runs split-DNS cleanup
: > "$LOG_FILE"
rm -f "$TMPDIR/sshuttle.ready"
HOME="$TMPDIR/home" \
XDG_CONFIG_HOME="$TMPDIR/config" \
XDG_RUNTIME_DIR="$TMPDIR/runtime" \
PATH="$MOCK_BIN:$PATH" \
MOCK_SSHUTTLE_WAIT=1 \
  "$SSHUTTLE_SCRIPT" -p TeamDev -H i-0123456789abcdef0 >/dev/null 2>&1 &
vpn_pid=$!
for _ in $(seq 1 50); do
  [[ -f "$TMPDIR/sshuttle.ready" ]] && break
  sleep 0.1
done
[[ -f "$TMPDIR/sshuttle.ready" ]] || { kill -KILL "$vpn_pid" 2>/dev/null || true; echo "FAIL: mock sshuttle never started" >&2; exit 1; }
kill -TERM "$vpn_pid"
set +e
wait "$vpn_pid"
vpn_rc=$?
set -e
[[ "$vpn_rc" -eq 143 ]] || { echo "FAIL: expected exit 143 on SIGTERM, got $vpn_rc" >&2; exit 1; }
grep -q "^SSHUTTLE_TERM$" "$LOG_FILE" || { echo "FAIL: SIGTERM was not forwarded to sshuttle: $(cat "$LOG_FILE")" >&2; exit 1; }
grep -q "teamspace-split-dns.sh down" "$LOG_FILE" || { echo "FAIL: split-DNS teardown did not run on SIGTERM: $(cat "$LOG_FILE")" >&2; exit 1; }

# 6. teamspace-split-dns.sh hardening: self-contained, pinned PATH, rejects dangerous & local-link IPs
! grep -q "teamspace-common.sh" "$SPLIT_DNS_SCRIPT" \
  || { echo "FAIL: teamspace-split-dns.sh must remain self-contained (must not source teamspace-common.sh)" >&2; exit 1; }
grep -q 'PATH="/usr/sbin:/usr/bin:/sbin:/bin"' "$SPLIT_DNS_SCRIPT" \
  || { echo "FAIL: teamspace-split-dns.sh does not pin safe PATH" >&2; exit 1; }

for bad_ip in 0.0.0.0 0.1.2.3 127.0.0.1 127.0.0.53 224.0.0.1 240.0.0.1 255.255.255.255 010.0.0.1 10.00.0.1 10.0.0.01; do
  ! "$SPLIT_DNS_SCRIPT" up "$bad_ip" boehringer.com 2>/dev/null \
    || { echo "FAIL: split-dns accepted dangerous or leading-zero IP $bad_ip" >&2; exit 1; }
done

grep -q "trap 'rollback_up; exit 130' INT" "$SPLIT_DNS_SCRIPT" \
  || { echo "FAIL: teamspace-split-dns.sh missing INT rollback trap" >&2; exit 1; }
grep -q "trap 'rollback_up; exit 143' TERM" "$SPLIT_DNS_SCRIPT" \
  || { echo "FAIL: teamspace-split-dns.sh missing TERM rollback trap" >&2; exit 1; }
grep -q "trap 'rollback_up; exit 129' HUP" "$SPLIT_DNS_SCRIPT" \
  || { echo "FAIL: teamspace-split-dns.sh missing HUP rollback trap" >&2; exit 1; }
grep -q "trap - ERR EXIT INT TERM HUP" "$SPLIT_DNS_SCRIPT" \
  || { echo "FAIL: teamspace-split-dns.sh does not clear ERR EXIT INT TERM HUP traps" >&2; exit 1; }

# If the host has a non-ts-dns0 local link IPv4 address, split-dns must reject it before modifying links
if command -v ip >/dev/null 2>&1; then
  local_link_ip="$(ip -4 route show proto kernel scope link 2>/dev/null | awk '$3 != "ts-dns0" && !found { for (i=1; i<=NF; i++) if ($i == "src") { print $(i+1); found=1; break } }')"
  if [[ -n "$local_link_ip" ]]; then
    set +e
    conflict_err="$("$SPLIT_DNS_SCRIPT" up "$local_link_ip" boehringer.com 2>&1)"
    conflict_rc=$?
    set -e
    [[ "$conflict_rc" -ne 0 ]] || { echo "FAIL: split-dns accepted local link IP $local_link_ip" >&2; exit 1; }
    grep -qiE "conflict|existing|refusing" <<<"$conflict_err" \
      || { echo "FAIL: split-dns did not reject local link IP $local_link_ip for route conflict: $conflict_err" >&2; exit 1; }
  fi
fi

# 7. 03-install-sshuttle.sh must NOT grant wildcard '/usr/bin/sshuttle *' or split-dns '*' and must pass visudo -cf
! grep -qF '/usr/bin/sshuttle *' "$INSTALL_SSHUTTLE" \
  || { echo "FAIL: 03-install-sshuttle.sh still grants wildcard /usr/bin/sshuttle *" >&2; exit 1; }
! grep -qF 'teamspace-split-dns.sh *' "$INSTALL_SSHUTTLE" \
  || { echo "FAIL: 03-install-sshuttle.sh still grants wildcard teamspace-split-dns.sh *" >&2; exit 1; }

RENDERED_SUDOERS="$TMPDIR/sshuttle.sudoers"
heredoc_cmd="$(awk '/^cat > \/etc\/sudoers\.d\/sshuttle <<EOF$/{p=1; print "cat <<EOF"; next} p{print} p && /^EOF$/{exit}' "$INSTALL_SSHUTTLE")"
[[ -n "$heredoc_cmd" ]] || { echo "FAIL: could not locate sudoers heredoc in $INSTALL_SSHUTTLE" >&2; exit 1; }
SSHUTTLE_PYTHONPATH_RE='/usr/lib/python3\.15/site-packages' bash -c "$heredoc_cmd" > "$RENDERED_SUDOERS"
grep -q '^Cmnd_Alias SSHUTTLE = ' "$RENDERED_SUDOERS" \
  || { echo "FAIL: rendered sudoers missing Cmnd_Alias SSHUTTLE" >&2; exit 1; }
grep -q '^%wheel ALL=NOPASSWD: SSHUTTLE$' "$RENDERED_SUDOERS" \
  || { echo "FAIL: rendered sudoers missing %wheel rule" >&2; exit 1; }
if command -v visudo >/dev/null 2>&1; then
  visudo -cf "$RENDERED_SUDOERS" >/dev/null \
    || { echo "FAIL: rendered sudoers failed visudo -cf" >&2; exit 1; }
fi

echo "PASS: teamspace-sshuttle, split-dns, and sudoers tests"
