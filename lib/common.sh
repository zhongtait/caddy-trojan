#!/bin/bash
# EasyTrojan module: common.sh
# shellcheck shell=bash

usage() {
    cat <<'EOF'
EasyTrojan - One-click Caddy-Trojan installer

Usage:
  bash easytrojan.sh install --domain DOMAIN [--password PASSWORD] [--version VERSION] [--outbound-ip ipv4|ipv6] [--ws-path PATH|auto] [--skip-domain-check]
                             [--tls-mode auto|origin] [--origin-cert PATH] [--origin-key PATH] [--tune-system]
  bash easytrojan.sh update  [--version VERSION]
  bash easytrojan.sh renew [--force]
  bash easytrojan.sh status [--show-link] [--server ADDR] [--port PORT] [--name NAME]
  bash easytrojan.sh doctor [--network]
  bash easytrojan.sh tune-system
  bash easytrojan.sh traffic [--key HASH] [--password PASS] [--ip CLIENT_IP] [--target HOST:PORT] [--top N] [--offset N] [--sort total|up|down|target|client|ip] [--show-password] [--flat] [--json]
  bash easytrojan.sh traffic reset --yes [--key HASH]
  bash easytrojan.sh traffic prune [--days N] [--max-per-user N] [--yes]
  bash easytrojan.sh traffic enforce-quota [--dry-run]
  bash easytrojan.sh traffic schedule status|enable|disable [...]
  bash easytrojan.sh link [--server ADDR] [--port PORT] [--password PASSWORD] [--name NAME]
  bash easytrojan.sh cert auto
  bash easytrojan.sh cert origin --cert PATH --key PATH
  bash easytrojan.sh cert status
  bash easytrojan.sh ws-path status|auto|reset|/PATH
  bash easytrojan.sh firewall cf-only|off|status [--port PORT] [--refresh] [--dry-run]
  bash easytrojan.sh user add [--password PASSWORD] [--remark NAME]
  bash easytrojan.sh user remark --password PASSWORD --name NAME
  bash easytrojan.sh user quota --password PASSWORD --limit SIZE
  bash easytrojan.sh user list
  bash easytrojan.sh user del --password PASSWORD
  bash easytrojan.sh hub enable [--name NAME]
  bash easytrojan.sh hub disable|status|token|list|leave
  bash easytrojan.sh hub url [--server ADDR] [--port PORT]
  bash easytrojan.sh hub rename --name NEW_NAME
  bash easytrojan.sh hub rename --id NODE_ID --name NEW_NAME
  bash easytrojan.sh hub join --url URL --token TOKEN [--name NAME] [--server ADDR] [--port PORT]
  bash easytrojan.sh hub remove --id NODE_ID
  bash easytrojan.sh help

Legacy:
  bash easytrojan.sh <password> <domain>

Examples:
  bash easytrojan.sh install --domain example.com
  bash easytrojan.sh install --domain example.com --password 'strong_password'
  bash easytrojan.sh install --domain example.com --outbound-ip ipv6
  bash easytrojan.sh install --domain example.com --tls-mode origin \
       --origin-cert /root/origin.pem --origin-key /root/origin.key --skip-domain-check
  bash easytrojan.sh cert origin --cert /root/origin.pem --key /root/origin.key
  bash easytrojan.sh update --version v2.11.7
  bash easytrojan.sh status
  bash easytrojan.sh status --show-link
  bash easytrojan.sh status --show-link --server 104.16.1.1
  bash easytrojan.sh traffic
  bash easytrojan.sh traffic --top 20
  bash easytrojan.sh traffic --ip 220.181.38.10
  bash easytrojan.sh traffic --target example.com:443
  bash easytrojan.sh link --server 104.16.1.1
  bash easytrojan.sh user add
  bash easytrojan.sh user list

Notes:
  - A real domain is required; free IP wildcard domains are not used
  - Domain A record must point to this server before install
  - Open TCP 80 and 443 (security group / firewall) before install
  - status does not print share links by default (use --show-link)
  - --server ADDR: share-link address for Cloudflare preferred IP (SNI/Host still use domain)
  - --port PORT: connect port for share links / subscription (default 443; CF HTTPS ports ok)
  - --tls-mode auto: Caddy ACME (default). origin: Cloudflare Origin / file certs
  - --outbound-ip ipv4|ipv6: prefer this address family for Trojan outbound TCP
    connections, while retaining fallback to the other family (default: ipv4);
    UDP forwarding follows the host resolver/socket policy
  - --ws-path auto|/path: hide Trojan WebSocket behind a custom or random path
    (default /); probes to other paths receive the camouflage site instead
  - firewall cf-only: restrict inbound TCP on HTTPS port (443) to Cloudflare
    IP ranges + loopback so origin IP direct scanners cannot probe port 443
  - BBR + fq (including live interface qdisc) are enabled automatically when supported by the host kernel
  - --tune-system: opt in to high-BDP/connection-rate sysctl tuning; values are
    applied before Caddy starts and verified by reading them back
  - doctor --network: print read-only qdisc, TCP counters, softnet and Caddy FD diagnostics
  - Reinstall without --tls-mode keeps previous TLS mode; origin reuses /etc/caddy/certs if present
  - Trojan WebSocket client ALPN must be http/1.1 only (do not add h2)
  - Camouflage site defaults to CorentinTh/it-tools (override: IT_TOOLS_VERSION=..., IT_TOOLS_SHA256=...)
  - hub: optional node aggregation + base64 subscription on one machine
  - subscribe preferred IP (ALL nodes rewritten for that pull):
      https://hub-domain/sub/<token>?server=IP&port=443
      or: easytrojan hub url --server IP --port 443
  - join --server/--port: per-node default connect address (independent of ?server=)
  - hub enable --name / hub rename --name: custom display name in subscription
  - hub join saves /etc/caddy/trojan/hub-client.json so user add/del can re-sync remote hub
  - hub requires python3 >= 3.8 (auto-installs via apt/dnf/yum if missing)
EOF
}

if ! declare -F check_cmd >/dev/null 2>&1; then
    check_cmd() { command -v "$1" &>/dev/null; }
fi

detect_arch() {
    case $(uname -m) in
        x86_64|amd64)  echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *) error "Unsupported architecture: $(uname -m)" ;;
    esac
}

is_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=.
    # shellcheck disable=SC2086
    set -- $ip
    [ "$1" -le 255 ] && [ "$2" -le 255 ] && [ "$3" -le 255 ] && [ "$4" -le 255 ]
}

is_ipv6() {
    local ip="$1" suffix segment count=0
    ip=${ip#[}
    ip=${ip%]}
    [[ "$ip" == *:* ]] && [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$ip" != *:::* ]] || return 1
    if [[ "$ip" == *::* ]]; then
        suffix=${ip#*::}
        [[ "$suffix" != *::* ]] || return 1
    fi
    local IFS=:
    # shellcheck disable=SC2206
    local parts=( $ip )
    for segment in "${parts[@]}"; do
        [ -n "$segment" ] || continue
        [ "${#segment}" -le 4 ] || return 1
        count=$((count + 1))
    done
    if [[ "$ip" == *::* ]]; then
        [ "$count" -lt 8 ]
    else
        [ "$count" -eq 8 ]
    fi
}

contains_control_chars() {
    local value="$1"
    case "$value" in
        *$'\n'*|*$'\r'*) return 0 ;;
    esac
    printf '%s' "$value" | LC_ALL=C grep -q '[[:cntrl:]]'
}

normalize_server_address() {
    local addr="$1"
    [ -n "$addr" ] || return 1
    if contains_control_chars "$addr"; then
        return 1
    fi
    if [ "${addr:0:1}" = "[" ] && [ "${addr:${#addr}-1:1}" = "]" ]; then
        addr="${addr:1:${#addr}-2}"
    fi
    if is_ipv4 "$addr" || is_ipv6 "$addr"; then
        printf '%s' "$addr"
        return 0
    fi
    if [ "${#addr}" -le 253 ] \
        && [[ "$addr" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]; then
        printf '%s' "$addr" | tr '[:upper:]' '[:lower:]'
        return 0
    fi
    return 1
}

validate_password_value() {
    local value="$1"
    [ -n "$value" ] || error "Password cannot be empty"
    [ "${#value}" -le 512 ] || error "Password is too long (maximum: 512 characters)"
    if contains_control_chars "$value"; then
        error "Password must not contain control characters (including tabs or newlines)"
    fi
}

password_key() {
    local passwd="$1" key=""
    if check_cmd openssl; then
        key=$(printf '%s' "$passwd" | openssl dgst -sha224 2>/dev/null | awk '{print $NF}' || true)
    fi
    if [ -z "$key" ] && check_cmd python3; then
        key=$(python3 -c "import hashlib,sys; print(hashlib.sha224(sys.argv[1].encode()).hexdigest())" "$passwd" 2>/dev/null || true)
    fi
    [ -n "$key" ] || return 1
    printf '%s' "$key"
}

remark_file_for_password() {
    local key
    key=$(password_key "$1") || return 1
    printf '%s/%s' "${REMARKS_DIR}" "$key"
}

get_user_remark() {
    local file
    file=$(remark_file_for_password "$1") || return 0
    [ -f "$file" ] || return 0
    IFS= read -r line < "$file" || true
    printf '%s' "${line:-}"
}

validate_remark_value() {
    local value="$1"
    [ "${#value}" -le 128 ] || error "Remark is too long (maximum: 128 characters)"
    contains_control_chars "$value" && error "Remark must not contain control characters"
}

_set_user_remark() {
    local passwd="$1" remark="$2" file tmp
    validate_password_value "$passwd"
    validate_remark_value "$remark"
    mkdir -p "$REMARKS_DIR"
    chmod 750 "$REMARKS_DIR"
    file=$(remark_file_for_password "$passwd") || error "Cannot calculate password key"
    if [ -z "$remark" ]; then
        rm -f -- "$file"
        return 0
    fi
    tmp=$(mktemp "${REMARKS_DIR}/.remark.XXXXXX")
    printf '%s\n' "$remark" > "$tmp"
    chmod 640 "$tmp"
    mv -f -- "$tmp" "$file"
    chown root:caddy "$file" 2>/dev/null || true
}

set_user_remark() {
    with_config_lock _set_user_remark "$@"
}

delete_user_remark() {
    local file
    file=$(remark_file_for_password "$1") || return 0
    rm -f -- "$file"
}

parse_size_bytes() {
    local raw
    raw=$(printf '%s' "${1:-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    case "$raw" in
        ""|0|0b|unlimited|off|none)
            printf '0'
            return 0
            ;;
    esac
    if ! printf '%s' "$raw" | grep -Eq '^[0-9]+(\.[0-9]+)?(b|k|kb|kib|m|mb|mib|g|gb|gib|t|tb|tib)?$'; then
        return 1
    fi
    awk -v s="$raw" 'BEGIN{
        num = s;
        unit = "";
        if (match(s, /[a-z]+$/)) {
            unit = substr(s, RSTART);
            num = substr(s, 1, RSTART - 1);
        }
        mult = 1;
        if (unit == "" || unit == "b") mult = 1;
        else if (unit == "k" || unit == "kib") mult = 1024;
        else if (unit == "kb") mult = 1000;
        else if (unit == "m" || unit == "mib") mult = 1024 * 1024;
        else if (unit == "mb") mult = 1000 * 1000;
        else if (unit == "g" || unit == "gib") mult = 1024 * 1024 * 1024;
        else if (unit == "gb") mult = 1000 * 1000 * 1000;
        else if (unit == "t" || unit == "tib") mult = 1024 * 1024 * 1024 * 1024;
        else if (unit == "tb") mult = 1000 * 1000 * 1000 * 1000;
        else exit 1;
        val = num * mult;
        if (val < 0) exit 1;
        printf "%.0f", val;
    }'
}

format_size_bytes() {
    awk -v v="${1:-0}" 'BEGIN{
        val = v + 0;
        split("B KiB MiB GiB TiB", u, " ");
        i = 1;
        while (val >= 1024 && i < 5) {
            val /= 1024;
            i++;
        }
        if (i == 1) printf "%.0f %s", val, u[i];
        else printf "%.2f %s", val, u[i];
    }'
}

quotas_dir_path() {
    printf '%s' "${QUOTAS_DIR:-${TROJAN_DIR:-/etc/caddy/trojan}/quotas}"
}

suspended_passwd_file_path() {
    printf '%s' "${SUSPENDED_PASSWD_FILE:-${TROJAN_DIR:-/etc/caddy/trojan}/suspended-passwd.txt}"
}

traffic_schedule_conf_path() {
    printf '%s' "${TRAFFIC_SCHEDULE_CONF:-${TROJAN_DIR:-/etc/caddy/trojan}/traffic-schedule.conf}"
}

quota_file_for_password() {
    local key
    key=$(password_key "$1") || return 1
    printf '%s/%s' "$(quotas_dir_path)" "$key"
}

get_user_quota() {
    local file line=""
    file=$(quota_file_for_password "$1") || return 0
    [ -f "$file" ] || return 0
    IFS= read -r line < "$file" || true
    case "$line" in
        ''|*[!0-9]*) return 0 ;;
    esac
    printf '%s' "$line"
}

_set_user_quota() {
    local passwd="$1" limit_bytes="$2" qdir file tmp
    validate_password_value "$passwd"
    case "$limit_bytes" in
        ''|*[!0-9]*) error "Quota bytes must be a non-negative integer" ;;
    esac
    qdir=$(quotas_dir_path)
    mkdir -p "$qdir"
    chmod 750 "$qdir"
    file=$(quota_file_for_password "$passwd") || error "Cannot calculate password key"
    if [ "$limit_bytes" -eq 0 ]; then
        rm -f -- "$file"
        return 0
    fi
    tmp=$(mktemp "${qdir}/.quota.XXXXXX")
    printf '%s\n' "$limit_bytes" > "$tmp"
    chmod 640 "$tmp"
    mv -f -- "$tmp" "$file"
    chown root:caddy "$file" 2>/dev/null || true
}

set_user_quota() {
    with_config_lock _set_user_quota "$@"
}

delete_user_quota() {
    local file
    file=$(quota_file_for_password "$1") || return 0
    rm -f -- "$file"
}

_suspend_password_to_file() {
    local passwd="$1" sfile tmp
    validate_password_value "$passwd"
    sfile=$(suspended_passwd_file_path)
    mkdir -p "$(dirname "$sfile")"
    tmp=$(mktemp "$(dirname "$sfile")/.suspended.XXXXXX")
    {
        [ -f "$sfile" ] && cat "$sfile"
        printf '%s\n' "$passwd"
    } | awk 'length($0) > 0 && !seen[$0]++' > "$tmp"
    chmod 640 "$tmp"
    mv -f -- "$tmp" "$sfile"
    chown root:caddy "$sfile" 2>/dev/null || true
    _remove_password_from_file "$passwd"
}

suspend_password_to_file() {
    with_config_lock _suspend_password_to_file "$@"
}

_remove_suspended_password_from_file() {
    local passwd="$1" sfile tmp
    sfile=$(suspended_passwd_file_path)
    [ -f "$sfile" ] || return 0
    tmp=$(mktemp "$(dirname "$sfile")/.suspended.XXXXXX")
    grep -Fxv -- "$passwd" "$sfile" > "$tmp" || true
    chmod 640 "$tmp"
    mv -f -- "$tmp" "$sfile"
    chown root:caddy "$sfile" 2>/dev/null || true
}

remove_suspended_password_from_file() {
    with_config_lock _remove_suspended_password_from_file "$@"
}

_restore_suspended_passwords() {
    local filter_key="${1:-}" sfile tmp_keep line pkey restored=0
    sfile=$(suspended_passwd_file_path)
    [ -s "$sfile" ] || { printf '0'; return 0; }
    tmp_keep=$(mktemp "$(dirname "$sfile")/.suspended.XXXXXX")
    : > "$tmp_keep"
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        if [ -n "$filter_key" ]; then
            pkey=$(password_key "$line" 2>/dev/null || true)
            if [ "$pkey" != "$filter_key" ]; then
                printf '%s\n' "$line" >> "$tmp_keep"
                continue
            fi
        fi
        _persist_password "$line"
        restored=$((restored + 1))
    done < "$sfile"
    chmod 640 "$tmp_keep"
    mv -f -- "$tmp_keep" "$sfile"
    chown root:caddy "$sfile" 2>/dev/null || true
    if [ ! -s "$sfile" ]; then
        rm -f -- "$sfile"
    fi
    printf '%s' "$restored"
}

restore_suspended_passwords() {
    with_config_lock _restore_suspended_passwords "$@"
}

normalize_outbound_ip_priority() {
    local value
    value=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$value" in
        ipv4|4) printf 'ipv4' ;;
        ipv6|6) printf 'ipv6' ;;
        *) error "--outbound-ip must be ipv4 or ipv6 (got: $1)" ;;
    esac
}

read_outbound_ip_priority() {
    local value=""
    if [ -f "$OUTBOUND_IP_PRIORITY_FILE" ]; then
        value=$(head -1 "$OUTBOUND_IP_PRIORITY_FILE" 2>/dev/null || true)
    fi
    case "$value" in
        ipv4|ipv6) printf '%s' "$value" ;;
        *) printf 'ipv4' ;;
    esac
}

current_outbound_ip_priority() {
    if [ -n "${outbound_ip_priority:-}" ]; then
        printf '%s' "$outbound_ip_priority"
    else
        read_outbound_ip_priority
    fi
}

prompt_outbound_ip_priority() {
    if [ -z "${outbound_ip_priority:-}" ] && [ -t 0 ]; then
        local choice=""
        read -rp "Trojan outbound IP family [1 IPv4 (default), 2 IPv6]: " choice
        case "$choice" in
            ""|1|4|ipv4|IPv4) outbound_ip_priority="ipv4" ;;
            2|6|ipv6|IPv6) outbound_ip_priority="ipv6" ;;
            *) error "Please choose 1 (IPv4) or 2 (IPv6)" ;;
        esac
    fi
    outbound_ip_priority=$(normalize_outbound_ip_priority "${outbound_ip_priority:-ipv4}")
}

generate_random_ws_path() {
    local token=""
    if check_cmd openssl; then
        token=$(openssl rand -hex 6 2>/dev/null || true)
    fi
    if [ -z "$token" ] && check_cmd python3; then
        token=$(python3 -c 'import secrets; print(secrets.token_hex(6))' 2>/dev/null || true)
    fi
    if [ -z "$token" ]; then
        token=$(od -An -tx1 -N6 /dev/urandom 2>/dev/null | tr -d ' \n' || true)
    fi
    [ -n "$token" ] || { error "Failed to generate a random WebSocket path"; return 1; }
    printf '/ws-%s' "$token"
}

normalize_ws_path() {
    local raw="${1:-}"
    raw=$(printf '%s' "$raw" | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    case "$raw" in
        ""|/|default|reset|none)
            printf '/'
            return 0
            ;;
        auto|random)
            generate_random_ws_path
            return $?
            ;;
    esac
    [[ "$raw" == /* ]] || raw="/${raw}"
    [ "$raw" != "/" ] && raw="${raw%/}"
    [ -n "$raw" ] || raw="/"
    if [ "${#raw}" -gt 256 ]; then
        error "WebSocket path is too long (maximum 256 characters)"
        return 1
    fi
    if contains_control_chars "$raw" \
        || [[ "$raw" == *".."* ]] \
        || [[ "$raw" == *"//"* ]] \
        || ! [[ "$raw" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
        error "Invalid WebSocket path '${raw}': use [A-Za-z0-9._/-] starting with '/'"
        return 1
    fi
    printf '%s' "$raw"
}

read_ws_path() {
    local f="${WS_PATH_FILE:-}" value=""
    if [ -n "$f" ] && [ -f "$f" ]; then
        value=$(tr -d '\r\n' < "$f" 2>/dev/null || true)
        if [ -n "$value" ]; then
            normalize_ws_path "$value"
            return 0
        fi
    fi
    printf '/'
}

current_ws_path() {
    if [ -n "${ws_path:-}" ]; then
        normalize_ws_path "$ws_path"
    else
        read_ws_path
    fi
}

# Send an HTTP request with curl while keeping secrets out of argv (ps auxww).
# The hub token (if any) is written to a 0600 --config file; a JSON body (if any)
# is written to a 0600 --data-binary file. Non-secret flags/URL pass through.
#
#   http_send_json <METHOD> <URL> <TOKEN> <PAYLOAD> [extra curl flags...]
#
# TOKEN or PAYLOAD may be "" to omit. Echoes curl stdout; returns curl's status.
http_send_json() (
    local method="$1" url="$2" token="$3" payload="$4"
    shift 4
    local cfg="" body="" rc
    local -a args=(-X "$method")
    # shellcheck disable=SC2329  # invoked indirectly by the EXIT trap
    cleanup_http_send_json() {
        [ -n "$cfg" ] && rm -f "$cfg"
        [ -n "$body" ] && rm -f "$body"
    }
    trap cleanup_http_send_json EXIT
    if [ -n "$token" ] || [ -n "$payload" ]; then
        if [ -n "$token" ] && ! [[ "$token" =~ ^[A-Za-z0-9._~-]+$ ]]; then
            return 2
        fi
        cfg=$(mktemp) || return 1
        chmod 600 "$cfg" 2>/dev/null || true
        : > "$cfg"
        [ -n "$payload" ] && printf 'header = "Content-Type: application/json"\n' >> "$cfg"
        [ -n "$token" ] && printf 'header = "X-Hub-Token: %s"\n' "$token" >> "$cfg"
        args+=(--config "$cfg")
    fi
    if [ -n "$payload" ]; then
        body=$(mktemp) || { rm -f "$cfg"; return 1; }
        chmod 600 "$body" 2>/dev/null || true
        printf '%s' "$payload" > "$body"
        args+=(--data-binary "@${body}")
    fi
    curl --connect-timeout 5 --max-time 30 "$@" "${args[@]}" "$url"
    rc=$?
    return "$rc"
)

# Validate a user-supplied TCP port (1-65535); error out with a clear message.
# Ports flow unquoted into JSON payloads, so reject non-numeric input early.
validate_port() {
    local p="$1" label="${2:---port}"
    if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then
        error "${label} must be a number between 1 and 65535 (got: ${p})"
    fi
}

urlencode() {
    # Prefer python3 for O(n) performance; fall back to the pure-bash loop.
    if check_cmd python3; then
        python3 -c 'import sys,urllib.parse; sys.stdout.write(urllib.parse.quote(sys.argv[1], safe=""))' "$1" 2>/dev/null && return 0
    fi
    local s="$1" out="" i c hex
    local LC_ALL=C
    for (( i = 0; i < ${#s}; i++ )); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) out+="$c" ;;
            *)
                printf -v hex '%%%02X' "'$c"
                out+="$hex"
                ;;
        esac
    done
    printf '%s' "$out"
}

json_escape() {
    local s="$1"
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}

install_os_package() {
    local apt_pkg="$1" rpm_pkg="${2:-$1}"
    if check_cmd dnf; then
        dnf install -y "$rpm_pkg" &>/dev/null \
            || error "Failed to install $rpm_pkg via dnf"
    elif check_cmd yum; then
        yum install -y "$rpm_pkg" &>/dev/null \
            || error "Failed to install $rpm_pkg via yum"
    elif check_cmd apt-get; then
        if [ "${EASYTROJAN_APT_UPDATED:-0}" != "1" ]; then
            apt-get update -qq &>/dev/null || true
            EASYTROJAN_APT_UPDATED=1
        fi
        apt-get install -y "$apt_pkg" &>/dev/null \
            || error "Failed to install $apt_pkg via apt-get"
    else
        error "Unable to install packages: no supported package manager found"
    fi
}

install_pkg() {
    local command_name="$1" apt_pkg="${2:-$1}" rpm_pkg="${3:-${2:-$1}}"
    check_cmd "$command_name" && return 0
    info "Installing dependency: $command_name..."
    install_os_package "$apt_pkg" "$rpm_pkg"
    check_cmd "$command_name" \
        || error "Installed package for $command_name, but the command is still unavailable"
}

ensure_install_dependencies() {
    check_cmd systemctl \
        || error "systemd is required, but systemctl is unavailable"

    # Network, archive, TLS, binary validation and camouflage-site tools.
    install_pkg curl
    install_pkg tar
    install_pkg unzip
    install_pkg openssl
    install_pkg file
    # Configuration writes are serialized with flock; util-linux provides it
    # on Debian and RHEL-family systems.
    install_pkg flock util-linux util-linux

    # ip and ss share one package, whose name differs by distribution family.
    install_pkg ip iproute2 iproute
    install_pkg ss iproute2 iproute

    # Creating the dedicated caddy account requires these commands.
    install_pkg useradd passwd shadow-utils
    install_pkg groupadd passwd shadow-utils

    # HTTPS downloads need a system trust store even when curl already exists.
    if [ ! -r /etc/ssl/certs/ca-certificates.crt ] \
        && [ ! -r /etc/pki/tls/certs/ca-bundle.crt ]; then
        info "Installing dependency: CA certificates..."
        install_os_package ca-certificates ca-certificates
    fi
}


prompt_domain() {
    if [ -z "${caddy_domain:-}" ]; then
        if [ -t 0 ]; then
            read -rp "Domain (required, A record must point to this server): " caddy_domain
        else
            error "Domain required. Use --domain example.com"
        fi
    fi
    # Normalize: strip scheme/path/port/spaces, lowercase, drop trailing dots
    caddy_domain=$(printf '%s' "${caddy_domain:-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    caddy_domain=${caddy_domain#http://}
    caddy_domain=${caddy_domain#https://}
    caddy_domain=${caddy_domain%%/*}
    caddy_domain=${caddy_domain%%:*}
    caddy_domain=${caddy_domain%.}
    caddy_domain=${caddy_domain%.}
    [ -n "$caddy_domain" ] || error "Domain cannot be empty"
    if ! [[ "$caddy_domain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
        error "Invalid domain: $caddy_domain"
    fi
}
prompt_password() {
    if [ -z "${trojan_passwd:-}" ]; then
        if [ -t 0 ]; then
            read -rsp "Trojan password: " trojan_passwd
            echo
            read -rsp "Confirm password: " trojan_passwd2
            echo
            [ "$trojan_passwd" = "$trojan_passwd2" ] || error "Passwords do not match"
        else
            error "Password required. Use --password or run interactively."
        fi
    fi
    validate_password_value "$trojan_passwd"
    if [ "${#trojan_passwd}" -lt 12 ]; then
        warn "Password is shorter than 12 characters. A strong random password is recommended."
    fi
}

# Assigns the shared entry-point globals consumed by install/manage modules
# (those cross-module reads are invisible to per-file static analysis).
# shellcheck disable=SC2034
parse_common_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --password)
                [ -n "${2:-}" ] || error "--password requires a value"
                trojan_passwd="$2"
                shift 2
                ;;
            --domain)
                [ -n "${2:-}" ] || error "--domain requires a value"
                caddy_domain="$2"
                shift 2
                ;;
            --version)
                [ -n "${2:-}" ] || error "--version requires a value"
                release_version="$2"
                shift 2
                ;;
            --outbound-ip|--ip-priority)
                [ -n "${2:-}" ] || error "--outbound-ip requires ipv4 or ipv6"
                outbound_ip_priority=$(normalize_outbound_ip_priority "$2")
                shift 2
                ;;
            --ws-path|--websocket-path)
                [ -n "${2:-}" ] || error "--ws-path requires a path (e.g. /ws-secret or auto)"
                ws_path="$2"
                shift 2
                ;;
            --skip-domain-check)
                skip_domain_check="1"
                shift
                ;;
            --tls-mode)
                [ -n "${2:-}" ] || error "--tls-mode requires auto or origin"
                tls_mode="$2"
                shift 2
                ;;
            --origin-cert)
                [ -n "${2:-}" ] || error "--origin-cert requires a path"
                origin_cert_src="$2"
                shift 2
                ;;
            --origin-key)
                [ -n "${2:-}" ] || error "--origin-key requires a path"
                origin_key_src="$2"
                shift 2
                ;;
            --tune-system)
                tune_system="1"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                error "Unknown argument: $1"
                ;;
        esac
    done
}

detect_public_ip() {
    # Probe all services in parallel; first valid IPv4 wins.
    local pids=() tmpdir
    tmpdir=$(mktemp -d) || return 1
    local services=("https://ipv4.ip.sb" "https://api.ipify.org" "https://ifconfig.me" "https://icanhazip.com")
    local i svc
    for i in "${!services[@]}"; do
        svc="${services[$i]}"
        (
            local ip
            ip=$(curl -fsS --connect-timeout 3 --max-time 6 "$svc" 2>/dev/null | tr -d '[:space:]')
            if is_ipv4 "$ip"; then
                # Each probe needs its own staging file.  $$ is shared by all
                # subshells, so using it here lets concurrent probes truncate
                # or move one another's result before the winner is observed.
                local result_file="$tmpdir/result-${i}"
                printf '%s\n' "$ip" > "$result_file"
                mv -n "$result_file" "$tmpdir/found" 2>/dev/null || true
            fi
        ) &
        pids+=($!)
    done
    local found="" waited=0
    # Wait for the first service to report a valid IPv4 address (poll up to 6.5s)
    while [ "$waited" -lt 65 ]; do
        if [ -s "$tmpdir/found" ]; then
            found=$(head -n 1 "$tmpdir/found" 2>/dev/null || true)
            break
        fi
        local any_alive=0
        for pid in "${pids[@]}"; do
            if kill -0 "$pid" 2>/dev/null; then
                any_alive=1
                break
            fi
        done
        [ "$any_alive" -eq 1 ] || break
        sleep 0.1
        waited=$((waited + 1))
    done
    # Terminate and reap any remaining background probes before returning
    kill "${pids[@]}" 2>/dev/null || true
    for i in "${!pids[@]}"; do
        wait "${pids[$i]}" 2>/dev/null || true
    done
    rm -rf -- "$tmpdir"
    if [ -n "$found" ] && is_ipv4 "$found"; then
        printf '%s' "$found"
        return 0
    fi
    return 1
}

resolve_domain_ipv4_list() {
    local domain="$1" ips=""
    if check_cmd dig; then
        ips=$(dig +short +time=2 +tries=1 A "$domain" 2>/dev/null | grep -E '^[0-9.]+$' || true)
    fi
    if [ -z "$ips" ] && check_cmd getent; then
        ips=$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u || true)
    fi
    if [ -z "$ips" ] && check_cmd host; then
        ips=$(host -t A -W 2 "$domain" 2>/dev/null | awk '/has address/ {print $4}' || true)
    fi
    if [ -z "$ips" ] && check_cmd python3; then
        ips=$(python3 -c 'import socket,sys
try:
    for a in socket.getaddrinfo(sys.argv[1], None, socket.AF_INET):
        print(a[4][0])
except Exception:
    pass
' "$domain" 2>/dev/null | sort -u || true)
    fi
    if [ -z "$ips" ]; then
        ips=$(ping "$domain" -c 1 -W 5 2>/dev/null | sed '1{s/[^(]*(//;s/).*//;q}' || true)
    fi
    # unique keep order and filter valid IPv4 only
    local ip
    while IFS= read -r ip; do
        is_ipv4 "$ip" && printf '%s\n' "$ip"
    done < <(printf '%s\n' "$ips" | tr ' ' '\n' | awk 'NF && !seen[$0]++')
}

resolve_domain_ipv4() {
    resolve_domain_ipv4_list "$1" | head -n 1
}

domain_points_to_ip() {
    local domain="$1" expect="$2" ip
    while IFS= read -r ip; do
        [ "$ip" = "$expect" ] && return 0
    done < <(resolve_domain_ipv4_list "$domain")
    return 1
}

read_installed_domain() {
    if [ -f "$DOMAIN_FILE" ]; then
        head -1 "$DOMAIN_FILE"
        return 0
    fi
    if [ -f "$CADDYFILE" ]; then
        awk '
            $0 ~ /^:443,/ {
                line=$0
                sub(/^:443,[[:space:]]*/, "", line)
                sub(/[[:space:]].*$/, "", line)
                print line
                exit
            }
        ' "$CADDYFILE"
        return 0
    fi
    return 1
}

build_share_link() {
    local domain="$1" passwd="$2" transport="${3:-ws}" server="${4:-}" port="${5:-443}" name="${6:-$1}" ws_path_arg="${7:-}"
    local encoded display_name addr
    encoded=$(urlencode "$passwd")
    display_name=$(urlencode "$name")
    if ! addr=$(normalize_server_address "${server:-$domain}"); then
        error "Invalid server address: ${server:-$domain}"
    fi
    port="${port:-443}"
    if is_ipv6 "$addr"; then
        addr="[${addr}]"
    fi
    if [ "$transport" = "ws" ]; then
        local active_ws_path encoded_ws_path
        if [ -n "$ws_path_arg" ]; then
            active_ws_path="$ws_path_arg"
        else
            active_ws_path=$(read_ws_path)
        fi
        encoded_ws_path=$(urlencode "$active_ws_path")
        # Address may be CF anycast IP; SNI + WS Host must remain the real domain.
        # WebSocket Upgrade is HTTP/1.1; h2-first ALPN causes intermittent handshake failures.
        printf 'trojan://%s@%s:%s?security=tls&sni=%s&alpn=http%%2F1.1&type=ws&host=%s&path=%s&udp=1&fp=chrome&allowInsecure=0#%s' \
            "$encoded" "$addr" "$port" "$domain" "$domain" "$encoded_ws_path" "$display_name"
    else
        printf 'trojan://%s@%s:%s?security=tls&sni=%s&alpn=http%%2F1.1&type=tcp&udp=1&fp=chrome&allowInsecure=0#%s' \
            "$encoded" "$addr" "$port" "$domain" "$display_name"
    fi
}
