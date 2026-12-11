# Shared helpers for Teamspace scripts (intended to be sourced, not executed).
# shellcheck shell=bash

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo "❌ $(basename "$0") is a shared library and should be sourced, not executed directly." >&2
  exit 1
fi

[[ -n "${_TEAMSPACE_COMMON_LOADED:-}" ]] && return 0
readonly _TEAMSPACE_COMMON_LOADED=1

TS_SSH_CONFIG="${TS_SSH_CONFIG:-${HOME}/.ssh/config}"

ts_die() {
  echo "❌ $*" >&2
  exit 1
}

ts_warn() {
  echo "⚠️  $*" >&2
}

ts_require_cmd() {
  local cmd="$1"
  local hint="${2:-}"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    if [[ -n "$hint" ]]; then
      ts_die "Required command '$cmd' not found in PATH. $hint"
    else
      ts_die "Required command '$cmd' not found in PATH."
    fi
  fi
}

# Normalize a split-DNS domain (e.g. "*.boehringer.com", ".boehringer.com", "~boehringer.com")
# into a bare domain name ("boehringer.com") and validate its characters.
ts_normalize_split_domain() {
  local d="$1"
  d="${d#"${d%%[![:space:]]*}"}"
  d="${d%"${d##*[![:space:]]}"}"
  d="${d#\*}"
  d="${d#~}"
  d="${d#.}"
  d="${d%.}"
  d="${d,,}"

  if [[ ! "$d" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ || "$d" == *".."* ]]; then
    return 1
  fi
  printf '%s\n' "$d"
}

# ---------------------------------------------------------------------------
# Parse ~/.ssh/config for Host entries starting with "i-"
# Populates parallel arrays:
#   TS_ALL_HOSTS, TS_ALL_HOSTNAMES, TS_ALL_PROFILES, TS_ALL_USERS, TS_ALL_LABELS
# ---------------------------------------------------------------------------
ts_load_ssh_hosts() {
  local ssh_config="${1:-$TS_SSH_CONFIG}"

  [[ -f "$ssh_config" ]] || ts_die "No SSH config found at $ssh_config"

  TS_ALL_HOSTS=()
  TS_ALL_HOSTNAMES=()
  TS_ALL_PROFILES=()
  TS_ALL_USERS=()
  TS_ALL_LABELS=()

  local current_host=""
  local current_hostname=""
  local current_profile=""
  local current_user="ec2-user"
  local current_label=""
  local pending_comment=""
  local line trimmed host_val proxy_cmd profile_val

  _ts_flush_host() {
    if [[ -n "$current_host" && "$current_host" =~ ^i- ]]; then
      TS_ALL_HOSTS+=("$current_host")
      TS_ALL_HOSTNAMES+=("${current_hostname:-$current_host}")
      TS_ALL_PROFILES+=("$current_profile")
      TS_ALL_USERS+=("$current_user")
      TS_ALL_LABELS+=("$current_label")
    fi
  }

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    trimmed="${line#"${line%%[![:space:]]*}"}"

    if [[ -z "$trimmed" ]]; then
      pending_comment=""
      continue
    fi

    if [[ "$trimmed" == \#* ]]; then
      # Ignore section markers like "# BEGIN TEAMSPACE MANAGED"
      if [[ "$trimmed" != "# BEGIN "* && "$trimmed" != "# END "* ]]; then
        pending_comment="${trimmed#\#}"
        pending_comment="${pending_comment#"${pending_comment%%[![:space:]]*}"}"
      else
        pending_comment=""
      fi
      continue
    fi

    if [[ "$trimmed" =~ ^[Hh][Oo][Ss][Tt][[:space:]]+(.+)$ ]]; then
      host_val="${BASH_REMATCH[1]}"
      host_val="${host_val%"${host_val##*[![:space:]]}"}"
      _ts_flush_host
      if [[ "$host_val" == *" "* || "$host_val" == *"*"* || "$host_val" == *"?"* ]]; then
        current_host=""
      else
        current_host="$host_val"
      fi
      current_hostname=""
      current_profile=""
      current_user="ec2-user"
      current_label="$pending_comment"
      pending_comment=""
    elif [[ -n "$current_host" ]]; then
      pending_comment=""
      if [[ "$trimmed" =~ ^[Hh][Oo][Ss][Tt][Nn][Aa][Mm][Ee][[:space:]]+(.+)$ ]]; then
        current_hostname="${BASH_REMATCH[1]}"
        current_hostname="${current_hostname%"${current_hostname##*[![:space:]]}"}"
      elif [[ "$trimmed" =~ ^[Pp][Rr][Oo][Xx][Yy][Cc][Oo][Mm][Mm][Aa][Nn][Dd][[:space:]]+(.+)$ ]]; then
        proxy_cmd="${BASH_REMATCH[1]}"
        if [[ "$proxy_cmd" =~ --profile[[:space:]]+([^[:space:]]+) ]]; then
          profile_val="${BASH_REMATCH[1]}"
          if [[ "$profile_val" != \$* ]]; then
            current_profile="$profile_val"
          fi
        fi
      elif [[ "$trimmed" =~ ^[Uu][Ss][Ee][Rr][[:space:]]+(.+)$ ]]; then
        current_user="${BASH_REMATCH[1]}"
        current_user="${current_user%"${current_user##*[![:space:]]}"}"
      fi
    else
      pending_comment=""
    fi
  done < "$ssh_config"
  _ts_flush_host
  unset -f _ts_flush_host

  if [[ ${#TS_ALL_HOSTS[@]} -eq 0 ]]; then
    ts_die "No SSH config entries found for hosts starting with 'i-' in $ssh_config"
  fi
}

# ---------------------------------------------------------------------------
# Select AWS profile and SSH host (interactive unless overridden via args).
# Sets: TS_PROFILE, TS_HOST, TS_HOSTNAME, TS_USER, TS_LABEL, TS_INSTANCE_REF
# ---------------------------------------------------------------------------
ts_select_profile_and_host() {
  local profile_override="${1:-}"
  local host_override="${2:-}"

  ts_load_ssh_hosts

  local -a unique_profiles=()
  local profile p already i choice

  for profile in "${TS_ALL_PROFILES[@]}"; do
    already=false
    for p in "${unique_profiles[@]+"${unique_profiles[@]}"}"; do
      [[ "$p" == "$profile" ]] && already=true && break
    done
    $already || unique_profiles+=("$profile")
  done

  local selected_profile=""
  if [[ -n "$profile_override" ]]; then
    local matched=false
    for p in "${unique_profiles[@]}"; do
      if [[ "$p" == "$profile_override" ]]; then
        matched=true
        selected_profile="$p"
        break
      fi
    done
    $matched || ts_die "Profile '$profile_override' not found in $TS_SSH_CONFIG"
    echo "✅ Using profile: ${selected_profile:-default}"
  elif [[ -n "$host_override" ]]; then
    # Infer profile from the requested host when --profile was omitted
    local -a matching_profiles=()
    for i in "${!TS_ALL_HOSTS[@]}"; do
      if [[ "${TS_ALL_HOSTS[$i]}" == "$host_override" || "${TS_ALL_HOSTNAMES[$i]}" == "$host_override" ]]; then
        matching_profiles+=("${TS_ALL_PROFILES[$i]}")
      fi
    done
    if [[ ${#matching_profiles[@]} -eq 1 ]]; then
      selected_profile="${matching_profiles[0]}"
      echo "✅ Using profile: ${selected_profile:-default}"
    elif [[ ${#matching_profiles[@]} -eq 0 ]]; then
      ts_die "Host '$host_override' not found in $TS_SSH_CONFIG"
    else
      ts_die "Host '$host_override' matches multiple profiles; specify --profile."
    fi
  elif [[ ${#unique_profiles[@]} -eq 1 ]]; then
    selected_profile="${unique_profiles[0]}"
    echo "✅ Using profile: ${selected_profile:-default}"
  else
    echo ""
    echo "❯ Select AWS profile:"
    for i in "${!unique_profiles[@]}"; do
      echo "  $((i + 1))) ${unique_profiles[$i]:-default}"
    done
    while true; do
      read -rp "Profile [1-${#unique_profiles[@]}]: " choice
      if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#unique_profiles[@]} )); then
        selected_profile="${unique_profiles[$((choice - 1))]}"
        break
      fi
      echo "⚠️  Invalid choice, try again."
    done
  fi

  local -a filtered_hosts=()
  local -a filtered_hostnames=()
  local -a filtered_users=()
  local -a filtered_labels=()

  for i in "${!TS_ALL_HOSTS[@]}"; do
    if [[ "${TS_ALL_PROFILES[$i]}" == "$selected_profile" ]]; then
      filtered_hosts+=("${TS_ALL_HOSTS[$i]}")
      filtered_hostnames+=("${TS_ALL_HOSTNAMES[$i]}")
      filtered_users+=("${TS_ALL_USERS[$i]}")
      filtered_labels+=("${TS_ALL_LABELS[$i]}")
    fi
  done

  if [[ ${#filtered_hosts[@]} -eq 0 ]]; then
    ts_die "No hosts found for profile '${selected_profile:-default}'."
  fi

  local selected_idx=-1
  if [[ -n "$host_override" ]]; then
    for i in "${!filtered_hosts[@]}"; do
      if [[ "${filtered_hosts[$i]}" == "$host_override" || "${filtered_hostnames[$i]}" == "$host_override" ]]; then
        selected_idx="$i"
        break
      fi
    done
    (( selected_idx >= 0 )) || ts_die "Host '$host_override' not found under profile '${selected_profile:-default}'."
  elif [[ ${#filtered_hosts[@]} -eq 1 ]]; then
    selected_idx=0
  else
    echo ""
    echo "❯ Select host:"
    local label
    for i in "${!filtered_hosts[@]}"; do
      label="${filtered_hosts[$i]}"
      if [[ "${filtered_hostnames[$i]}" != "${filtered_hosts[$i]}" ]]; then
        label+=" (${filtered_hostnames[$i]})"
      elif [[ -n "${filtered_labels[$i]}" ]]; then
        label+=" (${filtered_labels[$i]})"
      fi
      echo "  $((i + 1))) $label"
    done
    while true; do
      read -rp "Host [1-${#filtered_hosts[@]}]: " choice
      if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#filtered_hosts[@]} )); then
        selected_idx=$((choice - 1))
        break
      fi
      echo "⚠️  Invalid choice, try again."
    done
  fi

  TS_PROFILE="${selected_profile:-default}"
  TS_HOST="${filtered_hosts[$selected_idx]}"
  TS_HOSTNAME="${filtered_hostnames[$selected_idx]}"
  TS_USER="${filtered_users[$selected_idx]}"
  TS_LABEL="${filtered_labels[$selected_idx]}"

  if [[ "$TS_HOSTNAME" =~ ^i-[a-z0-9]+$ ]]; then
    TS_INSTANCE_REF="$TS_HOSTNAME"
  else
    TS_INSTANCE_REF="$TS_HOST"
  fi

  if [[ -n "$TS_LABEL" && "$TS_LABEL" != "$TS_HOST" ]]; then
    echo "✅ Using host: $TS_HOST ($TS_LABEL)"
  else
    echo "✅ Using host: $TS_HOST"
  fi
}

# ---------------------------------------------------------------------------
# AWS SSO session & region resolution
# ---------------------------------------------------------------------------
ts_ensure_sso_session() {
  local profile="$1"
  local -a aws_cmd=(aws --profile "$profile")
  local sts_output sts_exit sso_start_url sso_session_name

  set +e
  sts_output="$("${aws_cmd[@]}" sts get-caller-identity --output json 2>&1)"
  sts_exit=$?
  set -e

  if [[ $sts_exit -eq 0 ]]; then
    return 0
  fi

  sso_start_url="$("${aws_cmd[@]}" configure get sso_start_url 2>/dev/null || true)"
  sso_session_name="$("${aws_cmd[@]}" configure get sso_session 2>/dev/null || true)"

  if [[ -n "$sso_start_url" || -n "$sso_session_name" ]]; then
    echo "🔐 No active AWS SSO session for profile '$profile'."
    echo "➡  Running: aws sso login --profile $profile"
    aws sso login --profile "$profile"

    set +e
    sts_output="$("${aws_cmd[@]}" sts get-caller-identity --output json 2>&1)"
    sts_exit=$?
    set -e

    if [[ $sts_exit -ne 0 ]]; then
      echo "$sts_output" >&2
      ts_die "AWS SSO login did not produce a usable session for profile '$profile'."
    fi
  fi
}

ts_resolve_region() {
  local profile="$1"
  TS_REGION="${AWS_REGION:-}"

  if [[ -z "$TS_REGION" ]]; then
    TS_REGION="$(aws --profile "$profile" configure get region 2>/dev/null || true)"
  fi

  if [[ -z "$TS_REGION" ]]; then
    ts_die "No AWS region configured for profile '$profile'. Run: aws configure set region <region> --profile $profile"
  fi
}

# ---------------------------------------------------------------------------
# Wait for SSM agent to report Online after an EC2 instance boots.
# Falls back cleanly if IAM does not permit ssm:DescribeInstanceInformation.
# ---------------------------------------------------------------------------
ts_wait_for_ssm_online() {
  local profile="$1"
  local region="$2"
  local instance_id="$3"
  local max_wait="${4:-90}"
  local elapsed=0
  local interval=3
  local status rc

  echo "⏳ Waiting for SSM agent on $instance_id to become Online..."
  while (( elapsed < max_wait )); do
    set +e
    status="$(aws --profile "$profile" ssm describe-instance-information \
      --region "$region" \
      --filters "Key=InstanceIds,Values=${instance_id}" \
      --query 'InstanceInformationList[0].PingStatus' \
      --output text 2>&1)"
    rc=$?
    set -e

    if [[ $rc -ne 0 ]]; then
      if [[ "$status" == *"AccessDenied"* ]]; then
        ts_warn "Cannot check SSM status (AccessDenied); waiting 10s for instance boot..."
        sleep 10
        return 0
      fi
    elif [[ "$status" == "Online" ]]; then
      echo "✅ SSM agent is Online."
      return 0
    fi

    sleep "$interval"
    elapsed=$((elapsed + interval))
  done

  ts_warn "Timed out after ${max_wait}s waiting for SSM Online status; continuing anyway."
}

# ---------------------------------------------------------------------------
# Resolve EC2 instance and start it if stopped/stopping/pending.
# Sets: TS_INSTANCE_ID, TS_INSTANCE_STATE, TS_VPC_ID
# ---------------------------------------------------------------------------
ts_ensure_instance_running() {
  local profile="$1"
  local region="$2"
  local instance_ref="$3"
  local -a aws_cmd=(aws --profile "$profile")
  local -a describe_args=()
  local describe_output describe_exit started=false

  echo "🔍 Resolving instance: $instance_ref (region: $region)"

  if [[ "$instance_ref" =~ ^i-[a-z0-9]+$ ]]; then
    describe_args=(--instance-ids "$instance_ref")
  else
    describe_args=(--filters "Name=tag:Name,Values=$instance_ref" "Name=instance-state-name,Values=pending,running,stopping,stopped")
  fi

  set +e
  describe_output="$("${aws_cmd[@]}" ec2 describe-instances \
    --region "$region" \
    "${describe_args[@]}" \
    --query "Reservations[].Instances[] | [0].[InstanceId,State.Name,VpcId]" \
    --output text 2>&1)"
  describe_exit=$?
  set -e

  if [[ $describe_exit -ne 0 ]]; then
    echo "$describe_output" >&2
    if [[ "$describe_output" == *"NoCredentials"* || "$describe_output" == *"Unable to locate credentials"* || "$describe_output" == *"ExpiredToken"* ]]; then
      ts_die "AWS credentials are missing/expired for profile '$profile'. Run: aws sso login --profile $profile"
    fi
    exit "$describe_exit"
  fi

  read -r TS_INSTANCE_ID TS_INSTANCE_STATE TS_VPC_ID <<<"$describe_output"
  [[ "${TS_VPC_ID:-}" == "None" ]] && TS_VPC_ID=""

  if [[ -z "${TS_INSTANCE_ID:-}" || "$TS_INSTANCE_ID" == "None" ]]; then
    ts_die "No EC2 instance found for '$instance_ref' in pending/running/stopping/stopped state."
  fi

  echo "✅ Found instance ID: $TS_INSTANCE_ID (state: $TS_INSTANCE_STATE${TS_VPC_ID:+, vpc: $TS_VPC_ID})"

  case "$TS_INSTANCE_STATE" in
    stopped)
      echo "⏳ Instance is stopped. Starting instance: $TS_INSTANCE_ID"
      "${aws_cmd[@]}" ec2 start-instances --region "$region" --instance-ids "$TS_INSTANCE_ID" >/dev/null
      echo "⏳ Waiting for instance to become running..."
      "${aws_cmd[@]}" ec2 wait instance-running --region "$region" --instance-ids "$TS_INSTANCE_ID"
      started=true
      ;;
    stopping)
      echo "⏳ Instance is stopping. Waiting for it to stop first..."
      "${aws_cmd[@]}" ec2 wait instance-stopped --region "$region" --instance-ids "$TS_INSTANCE_ID"
      echo "⏳ Starting instance: $TS_INSTANCE_ID"
      "${aws_cmd[@]}" ec2 start-instances --region "$region" --instance-ids "$TS_INSTANCE_ID" >/dev/null
      echo "⏳ Waiting for instance to become running..."
      "${aws_cmd[@]}" ec2 wait instance-running --region "$region" --instance-ids "$TS_INSTANCE_ID"
      started=true
      ;;
    pending)
      echo "⏳ Instance is pending. Waiting for it to become running..."
      "${aws_cmd[@]}" ec2 wait instance-running --region "$region" --instance-ids "$TS_INSTANCE_ID"
      started=true
      ;;
  esac

  if $started; then
    ts_wait_for_ssm_online "$profile" "$region" "$TS_INSTANCE_ID"
  fi
}

# ---------------------------------------------------------------------------
# Pure-bash IPv4 arithmetic: add an integer offset to an IPv4 address.
# Example: ts_ipv4_add 10.120.0.0 2 -> 10.120.0.2
# ---------------------------------------------------------------------------
ts_ipv4_add() {
  local ip="$1"
  local offset="${2:-0}"
  local o1 o2 o3 o4 num

  if [[ ! "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    return 1
  fi

  o1=$((10#${BASH_REMATCH[1]}))
  o2=$((10#${BASH_REMATCH[2]}))
  o3=$((10#${BASH_REMATCH[3]}))
  o4=$((10#${BASH_REMATCH[4]}))

  if (( o1 > 255 || o2 > 255 || o3 > 255 || o4 > 255 )); then
    return 1
  fi

  num=$(( ((o1 << 24) | (o2 << 16) | (o3 << 8) | o4) + offset ))
  if (( num < 0 || num > 4294967295 )); then
    return 1
  fi

  printf '%d.%d.%d.%d\n' \
    $(( (num >> 24) & 255 )) \
    $(( (num >> 16) & 255 )) \
    $(( (num >> 8) & 255 )) \
    $(( num & 255 ))
}

# ---------------------------------------------------------------------------
# Discover VPC IPv4 CIDRs and primary AWS VPC DNS IP (VPC base + 2).
# Sets: TS_VPC_CIDRS (array), TS_VPC_DNS_IP
# Fails soft (leaves empty) if IAM does not permit ec2:DescribeVpcs.
# ---------------------------------------------------------------------------
ts_discover_vpc_network() {
  local profile="$1"
  local region="$2"
  local vpc_id="$3"

  TS_VPC_CIDRS=()
  TS_VPC_DNS_IP=""

  [[ -n "$vpc_id" ]] || return 0

  local raw_cidrs rc cidr primary_ip
  set +e
  raw_cidrs="$(aws --profile "$profile" ec2 describe-vpcs \
    --region "$region" \
    --vpc-ids "$vpc_id" \
    --query "Vpcs[0].CidrBlockAssociationSet[?CidrBlockState.State=='associated'].CidrBlock" \
    --output text 2>/dev/null)"
  rc=$?
  set -e

  if [[ $rc -ne 0 || -z "$raw_cidrs" || "$raw_cidrs" == "None" ]]; then
    return 0
  fi

  for cidr in $raw_cidrs; do
    if [[ "$cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
      TS_VPC_CIDRS+=("$cidr")
    fi
  done

  if [[ ${#TS_VPC_CIDRS[@]} -gt 0 ]]; then
    primary_ip="${TS_VPC_CIDRS[0]%%/*}"
    TS_VPC_DNS_IP="$(ts_ipv4_add "$primary_ip" 2 || true)"
  fi
}
