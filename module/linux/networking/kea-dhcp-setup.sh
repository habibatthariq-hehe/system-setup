#!/usr/bin/env bash
# ==============================================================================
# ISC KEA DHCPv4 & DHCPv6 INTERACTIVE SETUP, SUBNET, RESERVATION & INTERFACE MANAGER
# Supported OS: Debian, Red Hat (RHEL/Rocky/Alma/CentOS/Fedora) & openSUSE/SUSE
# Features: Distro Auto-Detection, Pure-Bash IPv4/IPv6/CIDR/MAC/DUID Validation,
#           Full DHCPv4 & DHCPv6 (IA_NA/IA_PD) Subnet CRUD, Static Reservations CRUD,
#           Listening Interface Management, Lease Viewer & Pool Utilization,
#           Service Management (Start/Stop/Restart/Reload/Enable/Disable),
#           Least-Privilege Firewall (UDP 67 & UDP 547 + fe80::/10), Safe JSON (jq),
#           Transactional Lock & Auto-Rollback, SHA-256 Backup Verification,
#           IPv6 Sysctl & Security Diagnostics, Audit Logging, Cancel Anywhere & Hardened Guard
# ==============================================================================

set -uo pipefail
umask 027

# ----------------------------- Security Environment Hardening -----------------
unset CDPATH ENV BASH_ENV GLOBIGNORE LD_PRELOAD LD_LIBRARY_PATH \
      PYTHONPATH PYTHONSTARTUP PYTHONHOME PERL5OPT RUBYOPT TMPDIR 2>/dev/null || true
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
IFS=$' \t\n'
hash -r 2>/dev/null || true

# ----------------------------- UI Colors & Formatting -------------------------
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'
CYAN=$'\033[0;36m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
RESET=$'\033[0m'

# ----------------------------- Paths & Defaults -------------------------------
KEA_CONF_OVERRIDE="${KEA_CONF_OVERRIDE:-${KEA_CONF:-}}"
KEA_CONF="${KEA_CONF_OVERRIDE:-/etc/kea/kea-dhcp4.conf}"
BACKUP_DIR="${KEA_BACKUP_DIR:-/var/backups/kea-dhcp4}"
LEASE_FILE="${KEA_LEASE_FILE:-/var/lib/kea/kea-leases4.csv}"
MUTATION_LOCK_PATH="${KEA_SETUP_LOCK_PATH:-/run/lock/kea-dhcp4-setup.lock}"
AUDIT_LOG_PATH="${KEA_AUDIT_LOG:-/var/log/kea-dhcp-setup.log}"

# DHCPv6 Paths & Defaults
KEA6_CONF_OVERRIDE="${KEA6_CONF_OVERRIDE:-${KEA6_CONF:-}}"
KEA6_CONF="${KEA6_CONF_OVERRIDE:-/etc/kea/kea-dhcp6.conf}"
BACKUP6_DIR="${KEA6_BACKUP_DIR:-/var/backups/kea-dhcp6}"
LEASE6_FILE="${KEA6_LEASE_FILE:-/var/lib/kea/kea-leases6.csv}"

# Runtime detected values
PKG_MGR=""
DISTRO_NAME="Unknown"
DISTRO_FAMILY=""
OS_ID=""
OS_ID_LIKE=""
KEA_PKG=""
KEA_SVC=""
KEA6_PKG=""
KEA6_SVC=""
KEA_GROUP="root"
KEA_USER="root"
KEA6_GROUP="root"
KEA6_USER="root"

# ----------------------------- Helper Functions -------------------------------

print_banner() {
    printf '%s\n' "${CYAN}${BOLD}╔═══════════════════════════════════════════════════════════════════╗${RESET}"
    printf '%s\n' "${CYAN}${BOLD}║        ISC KEA DHCPv4 & DHCPv6 INTERACTIVE SETUP TOOL             ║${RESET}"
    printf '%s\n' "${CYAN}${BOLD}╚═══════════════════════════════════════════════════════════════════╝${RESET}"
    printf '\n'
}

print_separator() {
    printf '%s\n' "${DIM}─────────────────────────────────────────────────────────────────────${RESET}"
}

log_info()    { printf '  %s[INFO]%s    %s\n' "${BLUE}${BOLD}" "${RESET}" "$1"; }
log_success() { printf '  %s[OK]%s      %s\n' "${GREEN}${BOLD}" "${RESET}" "$1"; }
log_warn()    { printf '  %s[WARN]%s    %s\n' "${YELLOW}${BOLD}" "${RESET}" "$1"; }
log_error()   { printf '  %s[ERROR]%s   %s\n' "${RED}${BOLD}" "${RESET}" "$1" >&2; }

# Strip ANSI CSI/OSC escape sequences and control characters from untrusted text
sanitize_terminal_text() {
    local input="${1:-}"
    printf '%s' "$input" | LC_ALL=C awk '
        {
            gsub(/\033\[[0-9;?]*[ -\/]*[@-~]/, "")
            gsub(/\033\][^\007\033]*(\007|\033\\)/, "")
            gsub(/[[:cntrl:]]/, "")
            printf "%s", $0
        }
    '
}

validate_safe_abs_path() {
    local label="$1" path="$2"
    if [ -z "$path" ]; then
        log_error "Invalid ${label}: path cannot be empty."
        return 1
    fi
    if [[ "$path" != /* || "$path" == "/" ]]; then
        log_error "Invalid ${label}: must be a non-root absolute path."
        return 1
    fi
    if [[ "$path" =~ [[:cntrl:]] ]]; then
        log_error "Invalid ${label}: path contains control characters."
        return 1
    fi
    if [[ "$path" =~ (^|/)\.\.($|/) ]]; then
        log_error "Invalid ${label}: path traversal (..) is not allowed."
        return 1
    fi
    if [[ "$path" =~ [[:space:]] ]]; then
        log_error "Invalid ${label}: whitespace is not allowed in managed paths."
        return 1
    fi
    return 0
}

check_path_symlink_safety() {
    local label="$1" path="$2" parent
    parent=$(dirname "$path")
    if [ -L "$path" ]; then
        log_error "Security error: ${label} cannot be a symlink (${path})."
        return 1
    fi
    if [ -L "$parent" ]; then
        log_error "Security error: parent directory of ${label} cannot be a symlink (${parent})."
        return 1
    fi
    return 0
}

validate_runtime_paths() {
    validate_safe_abs_path "KEA_CONF" "$KEA_CONF" || exit 1
    validate_safe_abs_path "BACKUP_DIR" "$BACKUP_DIR" || exit 1
    validate_safe_abs_path "LEASE_FILE" "$LEASE_FILE" || exit 1
    validate_safe_abs_path "MUTATION_LOCK_PATH" "$MUTATION_LOCK_PATH" || exit 1
    validate_safe_abs_path "AUDIT_LOG_PATH" "$AUDIT_LOG_PATH" || exit 1
    validate_safe_abs_path "KEA6_CONF" "$KEA6_CONF" || exit 1
    validate_safe_abs_path "BACKUP6_DIR" "$BACKUP6_DIR" || exit 1
    validate_safe_abs_path "LEASE6_FILE" "$LEASE6_FILE" || exit 1

    check_path_symlink_safety "KEA_CONF" "$KEA_CONF" || exit 1
    check_path_symlink_safety "BACKUP_DIR" "$BACKUP_DIR" || exit 1
    check_path_symlink_safety "LEASE_FILE" "$LEASE_FILE" || exit 1
    check_path_symlink_safety "MUTATION_LOCK_PATH" "$MUTATION_LOCK_PATH" || exit 1
    check_path_symlink_safety "AUDIT_LOG_PATH" "$AUDIT_LOG_PATH" || exit 1
    check_path_symlink_safety "KEA6_CONF" "$KEA6_CONF" || exit 1
    check_path_symlink_safety "BACKUP6_DIR" "$BACKUP6_DIR" || exit 1
    check_path_symlink_safety "LEASE6_FILE" "$LEASE6_FILE" || exit 1

    if ! [[ "$INTERRUPT_WINDOW" =~ ^[0-9]+$ ]] || (( 10#$INTERRUPT_WINDOW < 1 || 10#$INTERRUPT_WINDOW > 60 )); then
        log_warn "Invalid KEA_INTERRUPT_WINDOW; using default (5s)."
        INTERRUPT_WINDOW=5
    else
        INTERRUPT_WINDOW=$((10#$INTERRUPT_WINDOW))
    fi
}

# Compute hex SHA-256 digest of a regular file
compute_sha256() {
    local file="$1"
    [ -f "$file" ] && [ ! -L "$file" ] || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -- "$file" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$file" 2>/dev/null | awk '{print $NF}'
    else
        return 1
    fi
}

# Append sanitized audit trail entry to root-only audit log
audit_log() {
    local action="$1" detail="${2:-}"
    local log_dir actor ts safe_action safe_detail
    log_dir=$(dirname "$AUDIT_LOG_PATH")

    [ -L "$log_dir" ] && return 1
    [ -L "$AUDIT_LOG_PATH" ] && return 1
    mkdir -p -- "$log_dir" 2>/dev/null || return 1

    actor=$(sanitize_terminal_text "${SUDO_USER:-root}")
    [ -z "$actor" ] && actor="root"
    safe_action=$(sanitize_terminal_text "$action")
    safe_detail=$(sanitize_terminal_text "$detail")
    ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo "unknown-time")

    (
        umask 077
        printf '%s pid=%s actor=%s uid=%s action=%s detail="%s"\n' \
            "$ts" "$$" "$actor" "${EUID:-unknown}" "$safe_action" "$safe_detail" >> "$AUDIT_LOG_PATH"
    ) 2>/dev/null || return 1

    chmod 600 -- "$AUDIT_LOG_PATH" 2>/dev/null || true
    chown root:root -- "$AUDIT_LOG_PATH" 2>/dev/null || true
    return 0
}

# ----------------------------- Private Temp Workspace & Exit Cleanup ----------

SCRIPT_TMP_DIR=""

init_temp_workspace() {
    local base_dir="/tmp"
    if [ -d "/run" ] && [ -w "/run" ] && [ ! -L "/run" ]; then
        base_dir="/run"
    fi
    SCRIPT_TMP_DIR=$(umask 077 && mktemp -d "${base_dir}/kea-dhcp-setup.XXXXXX") || {
        log_error "Failed to create private temporary workspace in ${base_dir}."
        exit 1
    }
    chmod 700 -- "$SCRIPT_TMP_DIR" || { rm -rf -- "$SCRIPT_TMP_DIR"; exit 1; }
    chown root:root -- "$SCRIPT_TMP_DIR" 2>/dev/null || true
}

make_temp_file() {
    if [ -z "$SCRIPT_TMP_DIR" ] || [ ! -d "$SCRIPT_TMP_DIR" ] || [ -L "$SCRIPT_TMP_DIR" ]; then
        init_temp_workspace
    fi
    (umask 077 && mktemp "${SCRIPT_TMP_DIR}/kea-tmp.XXXXXX")
}

cleanup_on_exit() {
    if (( MUTATION_ACTIVE == 1 )); then
        mutation_cleanup_candidates
        MUTATION_ACTIVE=0
        mutation_release_lock
    fi
    if [ -n "$SCRIPT_TMP_DIR" ] && [ -d "$SCRIPT_TMP_DIR" ] && [ ! -L "$SCRIPT_TMP_DIR" ]; then
        rm -rf -- "$SCRIPT_TMP_DIR"
    fi
    SCRIPT_TMP_DIR=""
}

# ----------------------------- Interrupt & Signal Protection ------------------

INTERRUPT_WINDOW="${KEA_INTERRUPT_WINDOW:-5}"
INTERRUPT_ARMED=0
INTERRUPT_ARMED_AT=0
INTERRUPT_FIRST_SIGNAL=""

reset_interrupt_guard() {
    INTERRUPT_ARMED=0
    INTERRUPT_ARMED_AT=0
    INTERRUPT_FIRST_SIGNAL=""
}

is_interrupt_armed() {
    if (( INTERRUPT_ARMED == 1 )); then
        if (( (SECONDS - INTERRUPT_ARMED_AT) <= INTERRUPT_WINDOW )); then
            return 0
        fi
        reset_interrupt_guard
    fi
    return 1
}

graceful_interrupt_exit() {
    local status="${1:-130}"
    echo ""
    if (( MUTATION_ACTIVE == 1 )); then
        log_warn "Exit confirmation received during an active transaction; rolling back Kea DHCPv4 configuration..."
        mutation_restore_changed || true
        mutation_cleanup_candidates
        MUTATION_ACTIVE=0
        mutation_release_lock
    else
        log_warn "Exit confirmation received (second Ctrl+C). Stopping script safely..."
    fi
    cleanup_on_exit
    trap - INT TERM HUP QUIT TSTP EXIT
    exit "$status"
}

handle_interrupt_signal() {
    local sig="$1"

    if [[ "$sig" == "INT" ]] && is_interrupt_armed; then
        graceful_interrupt_exit 130
    fi

    INTERRUPT_ARMED=1
    INTERRUPT_ARMED_AT="$SECONDS"
    INTERRUPT_FIRST_SIGNAL="$sig"

    echo ""
    if [[ "$sig" == "INT" ]]; then
        log_warn "Ctrl+C (SIGINT) interrupt detected. Script will not exit immediately."
    else
        log_warn "Interrupt signal SIG${sig} detected. Script will not exit immediately."
    fi

    if (( MUTATION_ACTIVE == 1 )); then
        log_warn "WARNING: A Kea DHCPv4 configuration transaction is active (automatic rollback will run if terminated)."
    fi

    log_info "Press ${BOLD}Ctrl+C${RESET} again within ${BOLD}${INTERRUPT_WINDOW} seconds${RESET} to exit, or continue input to keep running."
}

setup_signal_traps() {
    trap 'handle_interrupt_signal INT'  INT
    trap 'handle_interrupt_signal TERM' TERM
    trap 'handle_interrupt_signal HUP'  HUP
    trap 'handle_interrupt_signal QUIT' QUIT
    trap 'handle_interrupt_signal TSTP' TSTP
    trap 'cleanup_on_exit' EXIT
}

safe_read() {
    local __sr_prompt="" __sr_var="" __sr_rc=0
    if [[ "${1:-}" == "-p" ]]; then
        __sr_prompt="$2"
        __sr_var="$3"
    else
        __sr_var="$1"
    fi

    while true; do
        __sr_rc=0
        if [ -n "$__sr_prompt" ]; then
            read -r -p "$__sr_prompt" "$__sr_var" || __sr_rc=$?
        else
            read -r "$__sr_var" || __sr_rc=$?
        fi

        if (( __sr_rc == 0 )); then
            reset_interrupt_guard
            return 0
        elif (( __sr_rc > 128 )); then
            continue
        else
            printf -v "$__sr_var" '%s' ""
            if [ -t 0 ]; then
                echo ""
                log_warn "EOF input (Ctrl+D) ignored. Use the exit menu option or press Ctrl+C twice to quit."
                continue
            fi
            return "$__sr_rc"
        fi
    done
}

is_cancel() {
    local val="${1,,}"
    [[ "$val" =~ ^(c|cancel|q|quit|exit)$ ]]
}

pause_and_clear() {
    local msg="${1:-Press [Enter] to continue...}"
    echo ""
    safe_read -p "  ${msg}" _
    clear
}

check_root() {
    if (( EUID != 0 )); then
        log_error "This script must be run as root. Please run with sudo."
        exit 1
    fi
}

check_bash_version() {
    if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 2) )); then
        log_error "Bash 4.2+ is required (detected ${BASH_VERSION})."
        exit 1
    fi
}

trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# ----------------------------- IPv4, CIDR & MAC Math --------------------------

is_valid_ipv4() {
    local ip="$1" octet
    [[ "$ip" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || return 1
    for octet in "${BASH_REMATCH[@]:1}"; do
        (( 10#$octet <= 255 )) || return 1
    done
    return 0
}

ipv4_to_int() {
    local -a oct
    IFS=. read -ra oct <<< "$1"
    (( ${#oct[@]} == 4 )) || return 1
    printf '%u\n' "$(( (10#${oct[0]} << 24) | (10#${oct[1]} << 16) | (10#${oct[2]} << 8) | 10#${oct[3]} ))"
}

int_to_ipv4() {
    local value="$1"
    printf '%d.%d.%d.%d\n' \
        "$(( (value >> 24) & 255 ))" "$(( (value >> 16) & 255 ))" \
        "$(( (value >> 8) & 255 ))" "$(( value & 255 ))"
}

cidr_to_netmask() {
    local prefix="$1" mask_int
    [[ "$prefix" =~ ^[0-9]+$ ]] && (( 10#$prefix >= 1 && 10#$prefix <= 30 )) || return 1
    mask_int=$(( (0xFFFFFFFF << (32 - 10#$prefix)) & 0xFFFFFFFF ))
    int_to_ipv4 "$mask_int"
}

netmask_to_cidr() {
    is_valid_ipv4 "$1" || return 1
    local mask prefix=0 bit_seen_zero=0 i
    mask=$(ipv4_to_int "$1") || return 1
    for (( i=31; i>=0; i-- )); do
        if (( (mask >> i) & 1 )); then
            (( bit_seen_zero == 0 )) || return 1
            prefix=$((prefix + 1))
        else
            bit_seen_zero=1
        fi
    done
    (( prefix >= 1 && prefix <= 30 )) || return 1
    printf '%d\n' "$prefix"
}

# Accepts "/24", "24", or "255.255.255.0" -> outputs "prefix|netmask"
parse_mask_or_cidr() {
    local input="${1#/}" prefix mask
    if [[ "$input" =~ ^[0-9]{1,2}$ ]]; then
        mask=$(cidr_to_netmask "$input") || return 1
        printf '%d|%s\n' "$((10#$input))" "$mask"
    else
        prefix=$(netmask_to_cidr "$1") || return 1
        printf '%d|%s\n' "$prefix" "$1"
    fi
}

is_valid_netmask() {
    netmask_to_cidr "$1" >/dev/null 2>&1
}

compute_broadcast() {
    local net="$1" msk="$2" net_int mask_int bcast_int
    is_valid_ipv4 "$net" && is_valid_netmask "$msk" || return 1
    net_int=$(ipv4_to_int "$net") || return 1
    mask_int=$(ipv4_to_int "$msk") || return 1
    bcast_int=$(( net_int | (~mask_int & 0xFFFFFFFF) ))
    int_to_ipv4 "$bcast_int"
}

subnet_network_valid() {
    local network="$1" mask="$2" network_int mask_int
    is_valid_ipv4 "$network" && is_valid_netmask "$mask" || return 1
    network_int=$(ipv4_to_int "$network") || return 1
    mask_int=$(ipv4_to_int "$mask") || return 1
    (( (network_int & mask_int) == network_int ))
}

validate_subnet_pool() {
    local network="$1" mask="$2" start="$3" end="$4"
    local network_int mask_int broadcast_int start_int end_int
    subnet_network_valid "$network" "$mask" || return 1
    is_valid_ipv4 "$start" && is_valid_ipv4 "$end" || return 1
    network_int=$(ipv4_to_int "$network") || return 1
    mask_int=$(ipv4_to_int "$mask") || return 1
    start_int=$(ipv4_to_int "$start") || return 1
    end_int=$(ipv4_to_int "$end") || return 1
    broadcast_int=$(( network_int | (~mask_int & 0xFFFFFFFF) ))
    (( start_int > network_int && end_int < broadcast_int && start_int <= end_int ))
}

validate_subnet_gateway() {
    local network="$1" mask="$2" start="$3" end="$4" gateway="$5"
    local network_int mask_int broadcast_int start_int end_int gateway_int
    validate_subnet_pool "$network" "$mask" "$start" "$end" || return 1
    is_valid_ipv4 "$gateway" || return 1
    network_int=$(ipv4_to_int "$network") || return 1
    mask_int=$(ipv4_to_int "$mask") || return 1
    start_int=$(ipv4_to_int "$start") || return 1
    end_int=$(ipv4_to_int "$end") || return 1
    gateway_int=$(ipv4_to_int "$gateway") || return 1
    broadcast_int=$(( network_int | (~mask_int & 0xFFFFFFFF) ))
    (( (gateway_int & mask_int) == network_int && gateway_int > network_int && gateway_int < broadcast_int )) || return 1
    (( gateway_int < start_int || gateway_int > end_int ))
}

# Returns 0 if $ip is a usable host address inside $cidr (excludes network & broadcast)
ip_is_usable_host_in_cidr() {
    local ip="$1" cidr="$2"
    local net="${cidr%/*}" pre="${cidr#*/}" mask net_int mask_int bcast_int ip_int
    is_valid_ipv4 "$ip" || return 1
    mask=$(cidr_to_netmask "$pre") || return 1
    net_int=$(ipv4_to_int "$net") || return 1
    mask_int=$(ipv4_to_int "$mask") || return 1
    ip_int=$(ipv4_to_int "$ip") || return 1
    bcast_int=$(( net_int | (~mask_int & 0xFFFFFFFF) ))
    (( (ip_int & mask_int) == net_int && ip_int > net_int && ip_int < bcast_int ))
}

# Returns 0 if two CIDRs overlap, 1 otherwise
cidrs_overlap() {
    local cidr_a="$1" cidr_b="$2"
    local net_a="${cidr_a%/*}" pre_a="${cidr_a#*/}"
    local net_b="${cidr_b%/*}" pre_b="${cidr_b#*/}"
    local msk_a msk_b start_a end_a start_b end_b
    msk_a=$(cidr_to_netmask "$pre_a") || return 1
    msk_b=$(cidr_to_netmask "$pre_b") || return 1
    start_a=$(ipv4_to_int "$net_a") || return 1
    end_a=$(ipv4_to_int "$(compute_broadcast "$net_a" "$msk_a")") || return 1
    start_b=$(ipv4_to_int "$net_b") || return 1
    end_b=$(ipv4_to_int "$(compute_broadcast "$net_b" "$msk_b")") || return 1
    (( start_a <= end_b && start_b <= end_a ))
}

default_subnet_values() {
    local network="$1" mask="$2" network_int mask_int broadcast_int first last start end gateway
    subnet_network_valid "$network" "$mask" || return 1
    network_int=$(ipv4_to_int "$network") || return 1
    mask_int=$(ipv4_to_int "$mask") || return 1
    broadcast_int=$(( network_int | (~mask_int & 0xFFFFFFFF) ))
    first=$((network_int + 1)); last=$((broadcast_int - 1))
    gateway=$first
    start=$((network_int + 100)); end=$((network_int + 200))
    (( start > gateway )) || start=$((gateway + 1))
    (( end <= last )) || end=$last
    if (( start > end )); then start=$last; end=$last; fi
    printf '%s|%s|%s\n' "$(int_to_ipv4 "$start")" "$(int_to_ipv4 "$end")" "$(int_to_ipv4 "$gateway")"
}

# ----------------------------- IP Calculation Helpers (DHCPv4) ---------------

# Calculate subnet details from an IP + mask (CIDR or dotted netmask).
# Prints aligned network, broadcast, netmask, prefix, first/last usable, host counts.
calc_ipv4_subnet() {
    local ip="$1" mask_input="$2" parsed prefix netmask
    local ip_int mask_int net_int bcast_int first last total_hosts usable_hosts

    is_valid_ipv4 "$ip" || { log_error "Invalid IPv4 address: $ip"; return 1; }

    if [[ "$mask_input" == /* ]]; then
        parsed=$(parse_mask_or_cidr "$mask_input") || { log_error "Invalid CIDR: $mask_input"; return 1; }
    elif [[ "$mask_input" =~ ^[0-9]{1,2}$ ]]; then
        parsed=$(parse_mask_or_cidr "/$mask_input") || { log_error "Invalid prefix: $mask_input"; return 1; }
    else
        if ! is_valid_netmask "$mask_input"; then
            log_error "Invalid netmask: $mask_input"
            return 1
        fi
        parsed=$(parse_mask_or_cidr "$mask_input") || { log_error "Invalid netmask: $mask_input"; return 1; }
    fi

    prefix="${parsed%|*}"
    netmask="${parsed#*|}"

    if (( 10#$prefix < 1 || 10#$prefix > 30 )); then
        log_error "Prefix /$prefix out of DHCP range (/1 through /30)."
        return 1
    fi

    ip_int=$(ipv4_to_int "$ip") || return 1
    mask_int=$(ipv4_to_int "$netmask") || return 1
    net_int=$(( ip_int & mask_int ))
    bcast_int=$(( net_int | (~mask_int & 0xFFFFFFFF) ))
    first=$(( net_int + 1 ))
    last=$(( bcast_int - 1 ))
    total_hosts=$(( 1 << (32 - 10#$prefix) ))
    usable_hosts=$(( total_hosts - 2 ))
    (( usable_hosts < 0 )) && usable_hosts=0

    echo ""
    print_separator
    printf '%s\n' "  ${BOLD}IPv4 Subnet Calculation${RESET}"
    print_separator
    printf "    %-22s : %s\n" "Input IP" "$ip"
    printf "    %-22s : %s\n" "Netmask (dotted)" "$netmask"
    printf "    %-22s : /%s\n" "Prefix length" "$prefix"
    printf "    %-22s : %s\n" "Network address" "$(int_to_ipv4 "$net_int")"
    printf "    %-22s : %s\n" "Broadcast address" "$(int_to_ipv4 "$bcast_int")"
    printf "    %-22s : %s\n" "First usable host" "$(int_to_ipv4 "$first")"
    printf "    %-22s : %s\n" "Last usable host" "$(int_to_ipv4 "$last")"
    printf "    %-22s : %s\n" "Total addresses (/32)" "$total_hosts"
    printf "    %-22s : %s\n" "Usable hosts" "$usable_hosts"
    print_separator
    return 0
}

# Suggest the first free usable host IP in a configured subnet.
# Skips dynamic pool ranges, existing reservations, and active leases.
suggest_next_free_ip() {
    local subnet_id="$1" clean_tmp subnet_cidr
    local net pre mask net_int bcast_int first last i ip_str
    local -a reserved_ips=() leased_ips=() pool_starts=() pool_ends=()

    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    subnet_cidr=$(jq -r --argjson sid "$subnet_id" '.Dhcp4.subnet4[] | select(.id == $sid) | .subnet // ""' "$clean_tmp")
    if [ -z "$subnet_cidr" ]; then
        rm -f "$clean_tmp"
        log_error "Subnet ID $subnet_id not found."
        return 1
    fi

    net="${subnet_cidr%/*}"
    pre="${subnet_cidr#*/}"
    mask=$(cidr_to_netmask "$pre") || { rm -f "$clean_tmp"; return 1; }
    net_int=$(ipv4_to_int "$net") || { rm -f "$clean_tmp"; return 1; }
    bcast_int=$(( net_int | (~$(ipv4_to_int "$mask") & 0xFFFFFFFF) ))
    first=$(( net_int + 1 ))
    last=$(( bcast_int - 1 ))

    # Collect reserved IPs
    while IFS= read -r rip; do
        [ -n "$rip" ] && reserved_ips+=("$rip")
    done < <(jq -r --argjson sid "$subnet_id" '.Dhcp4.subnet4[] | select(.id == $sid) | (.reservations // [])[] | .["ip-address"] // empty' "$clean_tmp")

    # Collect pool ranges
    while IFS= read -r pool; do
        [ -z "$pool" ] && continue
        if [[ "$pool" == *-* ]]; then
            pool_starts+=("$(ipv4_to_int "$(trim_ws "${pool%-*}")")")
            pool_ends+=("$(ipv4_to_int "$(trim_ws "${pool#*-}")")")
        fi
    done < <(jq -r --argjson sid "$subnet_id" '.Dhcp4.subnet4[] | select(.id == $sid) | (.pools // [])[] | .pool // empty' "$clean_tmp")

    rm -f "$clean_tmp"

    # Collect active leased IPs
    if [ -f "$LEASE_FILE" ]; then
        while IFS=$'\t' read -r lip _; do
            [ -n "$lip" ] && leased_ips+=("$lip")
        done < <(parse_leases_tsv "active" 2>/dev/null | cut -f1)
    fi

    local in_pool reserved leased found=0
    local cap=4096 count=0
    for (( i=first; i<=last && count < cap; i++, count++ )); do
        ip_str=$(int_to_ipv4 "$i")
        in_pool=0
        if (( ${#pool_starts[@]} > 0 )); then
            local j
            for (( j=0; j<${#pool_starts[@]}; j++ )); do
                if (( i >= pool_starts[j] && i <= pool_ends[j] )); then
                    in_pool=1
                    break
                fi
            done
        fi
        reserved=0
        for rip in "${reserved_ips[@]+"${reserved_ips[@]}"}"; do
            if [[ "$rip" == "$ip_str" ]]; then reserved=1; break; fi
        done
        leased=0
        for lip in "${leased_ips[@]+"${leased_ips[@]}"}"; do
            if [[ "$lip" == "$ip_str" ]]; then leased=1; break; fi
        done
        if (( in_pool == 0 && reserved == 0 && leased == 0 )); then
            printf '%s\n' "$ip_str"
            found=1
            break
        fi
    done

    if (( found == 0 )); then
        log_warn "No free out-of-pool IP found within first ${cap} addresses (or subnet exhausted)."
        return 1
    fi
    return 0
}

# Validates unicast client MAC (accepts aa:bb:cc:dd:ee:ff, aa-bb-cc-dd-ee-ff, aabb.ccdd.eeff)
# Outputs normalized lowercase colon-separated MAC
normalize_mac() {
    local raw hex first_byte
    raw=$(trim_ws "$1")
    if [[ "$raw" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]] || \
       [[ "$raw" =~ ^([0-9A-Fa-f]{2}-){5}[0-9A-Fa-f]{2}$ ]] || \
       [[ "$raw" =~ ^([0-9A-Fa-f]{4}\.){2}[0-9A-Fa-f]{4}$ ]]; then
        hex="${raw//[:.-]/}"
        hex="${hex,,}"
    else
        return 1
    fi

    # Reject all-zeros and broadcast MAC
    [[ "$hex" == "000000000000" || "$hex" == "ffffffffffff" ]] && return 1
    # Reject multicast MAC (I/G bit = LSB of first octet must be 0 for unicast hosts)
    first_byte=$(( 16#${hex:0:2} ))
    (( (first_byte & 1) == 0 )) || return 1

    printf '%s:%s:%s:%s:%s:%s\n' \
        "${hex:0:2}" "${hex:2:2}" "${hex:4:2}" \
        "${hex:6:2}" "${hex:8:2}" "${hex:10:2}"
}

is_valid_lease_time() {
    [[ "$1" =~ ^[1-9][0-9]{0,7}$ ]] && (( 10#$1 >= 60 && 10#$1 <= 31536000 ))
}

is_valid_domain() {
    local domain="$1" label
    [[ ${#domain} -le 253 && "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || return 1
    [[ "$domain" != *..* ]] || return 1
    local -a labels
    IFS=. read -ra labels <<< "$domain"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && "$label" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
    done
}

is_valid_hostname() {
    is_valid_domain "$1"
}

validate_and_normalize_dns() {
    local raw="$1" item trimmed out=""
    local -a parts normalized=()
    IFS=',' read -ra parts <<< "$raw"
    (( ${#parts[@]} > 0 )) || return 1
    for item in "${parts[@]}"; do
        trimmed=$(trim_ws "$item")
        is_valid_ipv4 "$trimmed" || return 1
        normalized+=("$trimmed")
    done
    for item in "${normalized[@]}"; do
        out+="${out:+, }${item}"
    done
    printf '%s\n' "$out"
}

is_valid_interface_name() {
    local iface="${1:-}"
    [[ "$iface" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}$ ]] || return 1
    [[ "$iface" != "lo" && "$iface" != "." && "$iface" != ".." ]] || return 1
    return 0
}

is_valid_interface() {
    local iface="$1"
    is_valid_interface_name "$iface" && [ -e "/sys/class/net/$iface" ]
}

interface_has_ip_in_subnet() {
    local iface="$1" network="$2" mask="$3"
    local net_int mask_int ip ip_int
    net_int=$(ipv4_to_int "$network") || return 1
    mask_int=$(ipv4_to_int "$mask") || return 1
    while IFS= read -r ip; do
        is_valid_ipv4 "$ip" || continue
        ip_int=$(ipv4_to_int "$ip") || continue
        if (( (ip_int & mask_int) == net_int )); then
            return 0
        fi
    done < <(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '{print $4}' | cut -d/ -f1)
    return 1
}

# ----------------------------- Transactional Mutation Engine ------------------

MUTATION_LOCK_FD=""
MUTATION_ACTIVE=0
MUTATION_CANDIDATES=()
MUTATION_TARGETS=()
MUTATION_BACKUPS=()
MUTATION_EXISTED=()
MUTATION_CHANGED=()

mutation_register_candidate() {
    (( MUTATION_ACTIVE == 1 )) && MUTATION_CANDIDATES+=("$1")
}

mutation_unregister_candidate() {
    local candidate="$1" candidate_path
    local -a kept=()
    if (( ${#MUTATION_CANDIDATES[@]} > 0 )); then
        for candidate_path in "${MUTATION_CANDIDATES[@]}"; do
            [[ "$candidate_path" == "$candidate" ]] || kept+=("$candidate_path")
        done
    fi
    MUTATION_CANDIDATES=("${kept[@]+"${kept[@]}"}")
}

mutation_register_snapshot() {
    local target="$1" backup="$2" existed="$3" index
    for index in "${!MUTATION_TARGETS[@]}"; do
        [[ "${MUTATION_TARGETS[$index]}" == "$target" ]] && return 0
    done
    MUTATION_TARGETS+=("$target")
    MUTATION_BACKUPS+=("$backup")
    MUTATION_EXISTED+=("$existed")
    MUTATION_CHANGED+=(0)
}

mutation_mark_changed() {
    local target="$1" index
    for index in "${!MUTATION_TARGETS[@]}"; do
        if [[ "${MUTATION_TARGETS[$index]}" == "$target" ]]; then
            MUTATION_CHANGED[$index]=1
            return 0
        fi
    done
    return 1
}

# Kea daemons run unprivileged (Debian: User=_kea, RHEL/SUSE: User=kea), so the
# config directory must be traversable and the config group-readable by that user.
# Always (re)assert this: a pre-existing directory with wrong owner/mode is the
# most common reason kea-dhcp4/6 die with "Permission denied" on startup.
ensure_kea_config_dir() {
    local dir="$1" group="${2:-$KEA_GROUP}" mode="750"
    mkdir -p -- "$dir" || return 1
    # Shared /etc/kea for both daemons: if their groups ever differ, keep the
    # directory traversable (o+x, no listing) so neither daemon is locked out;
    # the config files themselves stay 640 root:<daemon-group>.
    if [[ "$KEA_GROUP" != "$KEA6_GROUP" ]]; then
        mode="751"
    fi
    chown "root:${group}" -- "$dir" || {
        log_error "Failed to set owner root:${group} on config directory ${dir}."
        return 1
    }
    chmod "$mode" -- "$dir" || {
        log_error "Failed to set permissions (${mode}) on config directory ${dir}."
        return 1
    }
    return 0
}

# Verify the (unprivileged) Kea daemon user can actually read the config.
# 'kea-dhcp4 -t' run as root passes even for root:root 0600 files, masking this.
verify_daemon_can_read_config() {
    local file="$1" user="$2"
    [ -n "$user" ] && [[ "$user" != "root" ]] || return 0
    id "$user" >/dev/null 2>&1 || {
        log_error "Kea service user '${user}' does not exist; install the Kea package first."
        return 1
    }
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "$user" -- test -r "$file" 2>/dev/null || {
            log_error "Kea user '${user}' cannot read ${file} (check owner/mode and parent directory)."
            return 1
        }
    fi
    return 0
}

make_candidate_file() {
    local target="$1" result_var="$2" dir tmp dir_existed=0
    dir=$(dirname "$target")
    if [ -L "$dir" ]; then
        log_error "Refusing to stage file inside symlink directory: $dir"
        return 1
    fi
    ensure_kea_config_dir "$dir" || return 1
    tmp=$(umask 077 && mktemp "${dir}/.kea-setup.XXXXXX") || return 1
    chmod 600 -- "$tmp" || { rm -f -- "$tmp"; return 1; }
    mutation_register_candidate "$tmp"
    printf -v "$result_var" '%s' "$tmp"
}

install_candidate_file() {
    local candidate="$1" target="$2" mark_changed="${3:-1}"
    local daemon_user="$KEA_USER" daemon_group="$KEA_GROUP"
    if [[ "$target" == "$KEA6_CONF" ]]; then
        daemon_user="$KEA6_USER"
        daemon_group="$KEA6_GROUP"
    fi
    if [ -L "$target" ]; then
        log_error "Refusing to overwrite symlink target: $target"
        return 1
    fi
    ensure_kea_config_dir "$(dirname "$target")" "$daemon_group" || return 1
    # Never copy owner/mode from the previous file (--reference): if it was
    # root:root 0600 the daemon (e.g. _kea) could not read the new config.
    # Installed config is always root:<daemon-group> 0640, and chown failures
    # (e.g. group does not exist) must abort instead of installing unreadable.
    chmod 640 -- "$candidate" || return 1
    chown "root:${daemon_group}" -- "$candidate" || {
        log_error "Failed to set group ${daemon_group} on ${candidate}; aborting install."
        return 1
    }
    # Enforce least-privilege ceiling: never allow world access or group/other write on config
    chmod go-w,o-rwx -- "$candidate" || return 1
    mv -f -- "$candidate" "$target" || return 1
    mutation_unregister_candidate "$candidate"
    if [[ "$mark_changed" == "1" ]]; then
        mutation_mark_changed "$target" || true
    fi
    verify_daemon_can_read_config "$target" "$daemon_user" || return 1
    return 0
}

ensure_backup_dir() {
    local target_dir="${1:-$BACKUP_DIR}"
    if [ -L "$target_dir" ]; then
        log_error "Backup directory cannot be a symlink: $target_dir"
        return 1
    fi
    mkdir -p -- "$target_dir" || return 1
    chmod 700 -- "$target_dir" || return 1
    chown root:root -- "$target_dir" 2>/dev/null || true
}

create_backup_file() {
    local source="$1" backup="$2" dir tmp sha_file sha_tmp digest
    dir=$(dirname "$backup")
    ensure_backup_dir "$dir" || return 1
    if [ -L "$source" ] || [ ! -f "$source" ]; then
        log_error "Refusing to back up missing or symlink source: $source"
        return 1
    fi
    if [ -L "$backup" ]; then
        log_error "Refusing to write backup to symlink: $backup"
        return 1
    fi
    tmp=$(umask 077 && mktemp "${dir}/.kea-backup.XXXXXX") || return 1
    mutation_register_candidate "$tmp"
    if ! cp -p -- "$source" "$tmp" || ! chmod 600 -- "$tmp"; then
        rm -f -- "$tmp"
        mutation_unregister_candidate "$tmp"
        return 1
    fi
    chown root:root -- "$tmp" 2>/dev/null || true
    if ! mv -f -- "$tmp" "$backup"; then
        rm -f -- "$tmp"
        mutation_unregister_candidate "$tmp"
        return 1
    fi
    mutation_unregister_candidate "$tmp"

    # Write SHA-256 integrity sidecar for tamper detection
    sha_file="${backup}.sha256"
    if [ ! -L "$sha_file" ] && digest=$(compute_sha256 "$backup"); then
        sha_tmp=$(umask 077 && mktemp "${dir}/.kea-sha.XXXXXX") || return 0
        mutation_register_candidate "$sha_tmp"
        if printf '%s  %s\n' "$digest" "$(basename "$backup")" > "$sha_tmp" && chmod 600 -- "$sha_tmp"; then
            chown root:root -- "$sha_tmp" 2>/dev/null || true
            mv -f -- "$sha_tmp" "$sha_file" 2>/dev/null || rm -f -- "$sha_tmp"
        else
            rm -f -- "$sha_tmp"
        fi
        mutation_unregister_candidate "$sha_tmp"
    fi
    return 0
}

# Verify backup ownership, permissions, and SHA-256 sidecar integrity.
# Return codes:
#   0 = verified (SHA-256 matches)
#   2 = legacy backup without .sha256 sidecar (permissions & ownership OK)
#   1 = untrusted, symlink, bad permissions, or SHA-256 mismatch (tampered)
verify_backup_integrity() {
    local backup="$1"
    local f_mode sha_file sha_mode expected actual

    [ -f "$backup" ] && [ ! -L "$backup" ] || return 1
    [ -O "$backup" ] || return 1

    f_mode=$(stat -c '%a' -- "$backup" 2>/dev/null || echo "777")
    if ! [[ "$f_mode" =~ ^[0-7]{3,4}$ ]] || (( (8#$f_mode & 0022) != 0 )); then
        return 1
    fi

    sha_file="${backup}.sha256"
    if [ ! -e "$sha_file" ]; then
        return 2
    fi
    [ -f "$sha_file" ] && [ ! -L "$sha_file" ] && [ -O "$sha_file" ] || return 1
    sha_mode=$(stat -c '%a' -- "$sha_file" 2>/dev/null || echo "777")
    if ! [[ "$sha_mode" =~ ^[0-7]{3,4}$ ]] || (( (8#$sha_mode & 0022) != 0 )); then
        return 1
    fi

    expected=$(awk 'NR==1 {print $1}' "$sha_file" 2>/dev/null)
    [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || return 1
    actual=$(compute_sha256 "$backup") || return 1
    [[ "${actual,,}" == "${expected,,}" ]] || return 1
    return 0
}

restore_config_file() {
    local target="$1" backup="$2" existed="$3" restore_tmp=""
    if [ -L "$target" ]; then
        log_error "Refusing to restore over symlink target: $target"
        return 1
    fi
    if [[ "$existed" == "1" ]]; then
        if [ -L "$backup" ] || [ ! -f "$backup" ]; then
            log_error "Refusing to restore from missing or symlink backup: $backup"
            return 1
        fi
        make_candidate_file "$target" restore_tmp || return 1
        cp -p -- "$backup" "$restore_tmp" || { rm -f -- "$restore_tmp"; return 1; }
        install_candidate_file "$restore_tmp" "$target" 0 || { rm -f -- "$restore_tmp"; return 1; }
    else
        rm -f -- "$target"
    fi
}

mutation_restore_changed() {
    local index failed=0
    for index in "${!MUTATION_TARGETS[@]}"; do
        if (( MUTATION_CHANGED[index] == 1 )); then
            if (( MUTATION_EXISTED[index] == 1 )) && [ ! -f "${MUTATION_BACKUPS[$index]}" ]; then
                log_error "Recovery snapshot for ${MUTATION_TARGETS[$index]} is missing."
                failed=1
                continue
            fi
            if restore_config_file "${MUTATION_TARGETS[$index]}" "${MUTATION_BACKUPS[$index]}" "${MUTATION_EXISTED[$index]}"; then
                MUTATION_CHANGED[$index]=0
                log_warn "Restored ${MUTATION_TARGETS[$index]} to previous state."
                audit_log "auto_rollback" "Restored ${MUTATION_TARGETS[$index]} from ${MUTATION_BACKUPS[$index]:-removal}"
            else
                log_error "Could not recover ${MUTATION_TARGETS[$index]}."
                failed=1
            fi
        fi
    done
    return "$failed"
}

mutation_cleanup_candidates() {
    local candidate
    if (( ${#MUTATION_CANDIDATES[@]} > 0 )); then
        for candidate in "${MUTATION_CANDIDATES[@]}"; do
            [ -n "$candidate" ] && rm -f "$candidate"
        done
    fi
    MUTATION_CANDIDATES=()
}

mutation_release_lock() {
    if [ -n "$MUTATION_LOCK_FD" ]; then
        flock -u "$MUTATION_LOCK_FD" 2>/dev/null || true
        exec {MUTATION_LOCK_FD}>&-
        MUTATION_LOCK_FD=""
    fi
}

with_mutation_lock() {
    local action_rc=0 cleanup_rc=0 lock_dir
    lock_dir=$(dirname "$MUTATION_LOCK_PATH")
    mkdir -p "$lock_dir" || { log_error "Could not create lock directory: $lock_dir"; return 1; }
    if [ -L "$MUTATION_LOCK_PATH" ]; then
        log_error "Security error: lock path is a symlink ($MUTATION_LOCK_PATH)."
        return 1
    fi

    local _prev_umask
    _prev_umask=$(umask)
    umask 077
    exec {MUTATION_LOCK_FD}>"$MUTATION_LOCK_PATH" || { umask "$_prev_umask"; log_error "Could not open lock file."; return 1; }
    umask "$_prev_umask"
    chmod 600 -- "$MUTATION_LOCK_PATH" 2>/dev/null || true
    chown root:root -- "$MUTATION_LOCK_PATH" 2>/dev/null || true
    if ! flock -n "$MUTATION_LOCK_FD"; then
        exec {MUTATION_LOCK_FD}>&-
        MUTATION_LOCK_FD=""
        log_error "Another Kea DHCP setup or rollback operation is already running."
        return 1
    fi

    MUTATION_ACTIVE=1
    MUTATION_CANDIDATES=()
    MUTATION_TARGETS=()
    MUTATION_BACKUPS=()
    MUTATION_EXISTED=()
    MUTATION_CHANGED=()

    setup_signal_traps

    "$@" || action_rc=$?
    if (( action_rc != 0 )); then
        mutation_restore_changed || cleanup_rc=1
    fi
    mutation_cleanup_candidates
    MUTATION_ACTIVE=0
    mutation_release_lock
    setup_signal_traps

    (( cleanup_rc == 0 )) || return 1
    return "$action_rc"
}

# ----------------------------- Distro & Service Detection ---------------------

# Safely parse PRETTY_NAME, NAME, ID, and ID_LIKE from /etc/os-release without sourcing
parse_os_release_safe() {
    local os_file="${1:-/etc/os-release}"
    local line key val pretty="" name="" id="" id_like=""
    # /etc/os-release is a symlink on many distros (e.g. Ubuntu/Debian/Fedora),
    # so resolve it rather than rejecting symlinks outright.
    if [ -L "$os_file" ]; then
        local resolved
        resolved=$(readlink -f -- "$os_file" 2>/dev/null) || return 1
        [ -n "$resolved" ] && [ -r "$resolved" ] && [ -f "$resolved" ] && [ ! -L "$resolved" ] || return 1
        os_file="$resolved"
    else
        [ -r "$os_file" ] && [ -f "$os_file" ] || return 1
    fi

    while IFS= read -r line || [ -n "$line" ]; do
        line=$(trim_ws "$line")
        [[ -z "$line" || "$line" == \#* || "$line" != *=* ]] && continue
        key="${line%%=*}"
        val="${line#*=}"
        case "$key" in
            PRETTY_NAME|NAME|ID|ID_LIKE)
                if [[ "$val" == \"*\" && ${#val} -ge 2 ]]; then
                    val="${val:1:${#val}-2}"
                elif [[ "$val" == \'*\' && ${#val} -ge 2 ]]; then
                    val="${val:1:${#val}-2}"
                fi
                val=$(sanitize_terminal_text "$val")
                case "$key" in
                    PRETTY_NAME) pretty="$val" ;;
                    NAME)        name="$val" ;;
                    ID)          id="${val,,}" ;;
                    ID_LIKE)     id_like="${val,,}" ;;
                esac
                ;;
        esac
    done < "$os_file"

    DISTRO_NAME="${pretty:-${name:-Unknown}}"
    OS_ID="$id"
    OS_ID_LIKE="$id_like"
    return 0
}

detect_distro_family_from_os_release() {
    local token
    for token in $OS_ID $OS_ID_LIKE; do
        case "$token" in
            debian|ubuntu|linuxmint|devuan|raspbian|kali|pop)
                printf '%s\n' "debian"
                return 0
                ;;
            rhel|redhat|fedora|centos|rocky|almalinux|ol|eurolinux|scientific|amzn)
                printf '%s\n' "rhel"
                return 0
                ;;
            opensuse|opensuse-*|suse|sles|sled)
                printf '%s\n' "suse"
                return 0
                ;;
        esac
    done
    return 1
}

detect_environment() {
    DISTRO_NAME="Unknown"
    OS_ID=""
    OS_ID_LIKE=""
    DISTRO_FAMILY=""
    PKG_MGR=""
    KEA_PKG=""
    KEA6_PKG=""

    if [ -r /etc/os-release ] && [ -f /etc/os-release ]; then
        parse_os_release_safe /etc/os-release || true
    fi

    local detected_family=""
    if [ -n "${OS_ID}${OS_ID_LIKE}" ]; then
        if ! detected_family=$(detect_distro_family_from_os_release); then
            log_error "Unsupported Linux distribution: ${DISTRO_NAME} (ID=${OS_ID:-unknown})."
            log_error "Supported distribution families: Debian, Red Hat (RHEL/Rocky/Alma/CentOS/Fedora), and openSUSE/SUSE."
            exit 1
        fi
    fi

    case "$detected_family" in
        debian)
            if command -v apt-get >/dev/null 2>&1; then
                PKG_MGR="apt"
                DISTRO_FAMILY="debian"
                KEA_PKG="kea-dhcp4-server"
                KEA6_PKG="kea-dhcp6-server"
            fi
            ;;
        rhel)
            if command -v dnf >/dev/null 2>&1; then
                PKG_MGR="dnf"
                DISTRO_FAMILY="rhel"
                KEA_PKG="kea"
                KEA6_PKG="kea"
            elif command -v yum >/dev/null 2>&1; then
                PKG_MGR="yum"
                DISTRO_FAMILY="rhel"
                KEA_PKG="kea"
                KEA6_PKG="kea"
            fi
            ;;
        suse)
            if command -v zypper >/dev/null 2>&1; then
                PKG_MGR="zypper"
                DISTRO_FAMILY="suse"
                KEA_PKG="kea"
                KEA6_PKG="kea"
            fi
            ;;
        "")
            # Fallback only when /etc/os-release lacks ID/ID_LIKE
            if command -v apt-get >/dev/null 2>&1; then
                PKG_MGR="apt"
                DISTRO_FAMILY="debian"
                KEA_PKG="kea-dhcp4-server"
                KEA6_PKG="kea-dhcp6-server"
            elif command -v dnf >/dev/null 2>&1; then
                PKG_MGR="dnf"
                DISTRO_FAMILY="rhel"
                KEA_PKG="kea"
                KEA6_PKG="kea"
            elif command -v yum >/dev/null 2>&1; then
                PKG_MGR="yum"
                DISTRO_FAMILY="rhel"
                KEA_PKG="kea"
                KEA6_PKG="kea"
            elif command -v zypper >/dev/null 2>&1; then
                PKG_MGR="zypper"
                DISTRO_FAMILY="suse"
                KEA_PKG="kea"
                KEA6_PKG="kea"
            fi
            ;;
    esac

    if [ -z "$DISTRO_FAMILY" ] || [ -z "$PKG_MGR" ]; then
        log_error "Unsupported Linux distribution or missing supported package manager (${DISTRO_NAME})."
        log_error "Only Debian (apt), Red Hat (dnf/yum), and openSUSE/SUSE (zypper) families are supported."
        exit 1
    fi

    detect_kea_service_and_owner
}

detect_kea_service_and_owner() {
    local kea4_found=0 kea6_found=0
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl list-unit-files --type=service 2>/dev/null | grep -q '^kea-dhcp4-server\.service'; then
            KEA_SVC="kea-dhcp4-server"
            kea4_found=1
        elif systemctl list-unit-files --type=service 2>/dev/null | grep -q '^kea-dhcp4\.service'; then
            KEA_SVC="kea-dhcp4"
            kea4_found=1
        fi
    fi

    if [ -z "$KEA_SVC" ]; then
        if [[ "$DISTRO_FAMILY" == "debian" ]]; then
            KEA_SVC="kea-dhcp4-server"
        else
            KEA_SVC="kea-dhcp4"
        fi
    fi

    KEA6_SVC=""
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl list-unit-files --type=service 2>/dev/null | grep -q '^kea-dhcp6-server\.service'; then
            KEA6_SVC="kea-dhcp6-server"
            kea6_found=1
        elif systemctl list-unit-files --type=service 2>/dev/null | grep -q '^kea-dhcp6\.service'; then
            KEA6_SVC="kea-dhcp6"
            kea6_found=1
        fi
    fi

    if [ -z "$KEA6_SVC" ]; then
        if [[ "$DISTRO_FAMILY" == "debian" ]]; then
            KEA6_SVC="kea-dhcp6-server"
        else
            KEA6_SVC="kea-dhcp6"
        fi
    fi

    resolve_kea_service_owner "$KEA_SVC" KEA_USER KEA_GROUP "$kea4_found"
    resolve_kea_service_owner "$KEA6_SVC" KEA6_USER KEA6_GROUP "$kea6_found"
}

# Resolve the user/group a Kea unit actually runs as. The unit is authoritative:
# Debian sets User=_kea (no Group=, so the user's primary group applies), RHEL/
# SUSE set User=kea. Falling back to group-only detection (or silently to
# root:root) made configs and lease dirs unreadable/unwritable by the daemon.
# $4 = 1 if the unit file exists, 0 if the package is not installed yet.
resolve_kea_service_owner() {
    local svc="$1" user_var="$2" group_var="$3" unit_found="${4:-0}"
    local svc_user="" svc_group="" resolved_user="" resolved_group="" cand
    if (( unit_found == 1 )) && command -v systemctl >/dev/null 2>&1; then
        svc_user=$(trim_ws "$(systemctl show "$svc" -p User --value 2>/dev/null || true)")
        svc_group=$(trim_ws "$(systemctl show "$svc" -p Group --value 2>/dev/null || true)")
    fi
    if [ -n "$svc_user" ]; then
        resolved_user="$svc_user"
    elif (( unit_found == 1 )); then
        resolved_user="root"
    else
        for cand in _kea kea; do
            if getent passwd "$cand" >/dev/null 2>&1; then
                resolved_user="$cand"
                break
            fi
        done
        if [ -z "$resolved_user" ]; then
            # Not installed yet: keep the expected name; detection re-runs
            # after install, and ownership helpers hard-fail before then.
            if [[ "$DISTRO_FAMILY" == "debian" ]]; then
                resolved_user="_kea"
            else
                resolved_user="kea"
            fi
        fi
    fi
    if [ -n "$svc_group" ]; then
        resolved_group="$svc_group"
    elif [[ "$resolved_user" != "root" ]]; then
        resolved_group=$(id -gn "$resolved_user" 2>/dev/null || true)
    fi
    [ -n "$resolved_group" ] || resolved_group="root"
    printf -v "$user_var" '%s' "$resolved_user"
    printf -v "$group_var" '%s' "$resolved_group"
}

install_dependencies() {
    print_separator
    log_info "Detected OS: $DISTRO_NAME (Family: $DISTRO_FAMILY, Package Manager: $PKG_MGR)"

    local need_kea=0 need_jq=0
    command -v kea-dhcp4 >/dev/null 2>&1 || need_kea=1
    command -v jq >/dev/null 2>&1 || need_jq=1

    if (( need_kea == 0 && need_jq == 0 )); then
        log_success "kea-dhcp4 and jq are already installed."
        detect_kea_service_and_owner
        return 0
    fi

    local -a pkgs=()
    (( need_kea == 1 )) && pkgs+=("$KEA_PKG")
    (( need_jq == 1 )) && pkgs+=("jq")

    local pkg
    for pkg in "${pkgs[@]}"; do
        if ! [[ "$pkg" =~ ^[a-z0-9][a-z0-9._+-]*$ ]]; then
            log_error "Invalid package name rejected: $pkg"
            return 1
        fi
    done

    log_info "Packages to install: ${pkgs[*]}"
    safe_read -p "  Proceed with installation? [Y/n]: " confirm
    is_cancel "$confirm" && { log_warn "Cancelled."; return 1; }
    [[ "${confirm,,}" =~ ^(n|no)$ ]] && { log_warn "Installation skipped."; return 1; }

    case "$PKG_MGR" in
        apt)
            DEBIAN_FRONTEND=noninteractive apt-get update -qq && \
            DEBIAN_FRONTEND=noninteractive apt-get install -y -- "${pkgs[@]}"
            ;;
        dnf)
            dnf install -y -- "${pkgs[@]}"
            ;;
        yum)
            yum install -y -- "${pkgs[@]}"
            ;;
        zypper)
            zypper --non-interactive install -- "${pkgs[@]}"
            ;;
        *)
            log_error "Unsupported package manager. Only Debian (apt), Red Hat (dnf/yum), and openSUSE/SUSE (zypper) are supported."
            return 1
            ;;
    esac

    if ! command -v kea-dhcp4 >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        log_error "Installation finished, but kea-dhcp4 or jq is still missing."
        return 1
    fi

    detect_kea_service_and_owner
    audit_log "install_dependencies" "Installed packages (${pkgs[*]}) via ${PKG_MGR}"
    log_success "Dependencies installed (Service: $KEA_SVC, Group: $KEA_GROUP)."
    return 0
}

ensure_runtime_tools() {
    if ! command -v kea-dhcp4 >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        log_warn "kea-dhcp4 or jq is not installed yet."
        install_dependencies || return 1
    fi
    return 0
}

install_dependencies_v6() {
    print_separator
    log_info "Detected OS: $DISTRO_NAME (Family: $DISTRO_FAMILY, Package Manager: $PKG_MGR)"

    local need_kea6=0 need_jq=0
    command -v kea-dhcp6 >/dev/null 2>&1 || need_kea6=1
    command -v jq >/dev/null 2>&1 || need_jq=1

    if (( need_kea6 == 0 && need_jq == 0 )); then
        log_success "kea-dhcp6 and jq are already installed."
        detect_kea_service_and_owner
        return 0
    fi

    local -a pkgs=()
    (( need_kea6 == 1 )) && pkgs+=("$KEA6_PKG")
    (( need_jq == 1 )) && pkgs+=("jq")

    local pkg
    for pkg in "${pkgs[@]}"; do
        if ! [[ "$pkg" =~ ^[a-z0-9][a-z0-9._+-]*$ ]]; then
            log_error "Invalid package name rejected: $pkg"
            return 1
        fi
    done

    log_info "DHCPv6 packages to install: ${pkgs[*]}"
    safe_read -p "  Proceed with installation? [Y/n]: " confirm
    is_cancel "$confirm" && { log_warn "Cancelled."; return 1; }
    [[ "${confirm,,}" =~ ^(n|no)$ ]] && { log_warn "Installation skipped."; return 1; }

    case "$PKG_MGR" in
        apt)
            DEBIAN_FRONTEND=noninteractive apt-get update -qq && \
            DEBIAN_FRONTEND=noninteractive apt-get install -y -- "${pkgs[@]}"
            ;;
        dnf)
            dnf install -y -- "${pkgs[@]}"
            ;;
        yum)
            yum install -y -- "${pkgs[@]}"
            ;;
        zypper)
            zypper --non-interactive install -- "${pkgs[@]}"
            ;;
        *)
            log_error "Unsupported package manager. Only Debian (apt), Red Hat (dnf/yum), and openSUSE/SUSE (zypper) are supported."
            return 1
            ;;
    esac

    if ! command -v kea-dhcp6 >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        log_error "Installation finished, but kea-dhcp6 or jq is still missing."
        return 1
    fi

    detect_kea_service_and_owner
    audit_log "install_dependencies_v6" "Installed packages (${pkgs[*]}) via ${PKG_MGR}"
    log_success "DHCPv6 dependencies installed (Service: $KEA6_SVC, Group: $KEA_GROUP)."
    return 0
}

ensure_runtime_tools_v6() {
    if ! command -v kea-dhcp6 >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        log_warn "kea-dhcp6 or jq is not installed yet."
        install_dependencies_v6 || return 1
    fi
    return 0
}

# ----------------------------- JSON & Kea Helpers -----------------------------

# Safely strips //, /* */, and # comments (JSONC) from Kea configs without corrupting strings
normalize_kea_json() {
    local input_file="$1" output_file="$2"
    if [ -L "$output_file" ]; then
        log_error "Refusing to write normalized JSON to symlink: $output_file"
        return 1
    fi
    if jq empty "$input_file" >/dev/null 2>&1; then
        cp -- "$input_file" "$output_file"
        chmod 600 -- "$output_file" 2>/dev/null || true
        return 0
    fi

    if command -v python3 >/dev/null 2>&1; then
        python3 -I - "$input_file" "$output_file" <<'PYEOF'
import json, re, sys

src, dst = sys.argv[1], sys.argv[2]
with open(src, "r", encoding="utf-8") as f:
    text = f.read()

pattern = re.compile(
    r'("(?:\\.|[^"\\])*")|(/\*[\s\S]*?\*/|//[^\n]*|#[^\n]*)',
    re.MULTILINE
)
cleaned = pattern.sub(lambda m: m.group(1) if m.group(1) is not None else "", text)
cleaned = re.sub(r',(\s*[}\]])', r'\1', cleaned)
data = json.loads(cleaned)
with open(dst, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PYEOF
        return $?
    fi

    log_error "Existing $input_file contains comments or non-strict JSON, and python3 is unavailable to sanitize it."
    return 1
}

validate_kea_config() {
    local candidate="$1"
    if ! jq empty "$candidate" >/dev/null 2>&1; then
        log_error "Candidate configuration is not valid JSON."
        return 1
    fi
    if ! command -v kea-dhcp4 >/dev/null 2>&1; then
        log_error "kea-dhcp4 binary not found; cannot validate syntax."
        return 1
    fi
    local err_out err_line
    if ! err_out=$(kea-dhcp4 -t "$candidate" 2>&1); then
        log_error "kea-dhcp4 syntax validation failed:"
        while IFS= read -r err_line; do
            printf '    %s\n' "$(sanitize_terminal_text "$err_line")" >&2
        done <<< "$err_out"
        return 1
    fi
    # Validating the installed file as root masks daemon permission failures.
    if [[ "$candidate" == "$KEA_CONF" ]]; then
        verify_daemon_can_read_config "$candidate" "$KEA_USER" || return 1
    fi
    return 0
}

check_existing_subnet_overlap() {
    local config_file="$1" new_cidr="$2" exclude_id="${3:-}" clean_tmp="" existing_cidr
    clean_tmp=$(make_temp_file) || return 2
    if ! normalize_kea_json "$config_file" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 2
    fi

    local jq_filter='.Dhcp4.subnet4[]? | .subnet // empty'
    if [[ -n "$exclude_id" && "$exclude_id" =~ ^[0-9]+$ ]]; then
        jq_filter=".Dhcp4.subnet4[]? | select((.id // -1) != ${exclude_id}) | .subnet // empty"
    fi

    while IFS= read -r existing_cidr; do
        [ -z "$existing_cidr" ] && continue
        if cidrs_overlap "$new_cidr" "$existing_cidr"; then
            log_error "Subnet $new_cidr overlaps with existing subnet $existing_cidr."
            rm -f "$clean_tmp"
            return 1
        fi
    done < <(jq -r "$jq_filter" "$clean_tmp" 2>/dev/null)
    rm -f "$clean_tmp"
    return 0
}

# Returns 0 if $ip falls inside any dynamic pool of subnet $subnet_id
ip_in_subnet_pools() {
    local config_file="$1" subnet_id="$2" ip="$3"
    local clean_tmp="" pool_entry ip_int p_start p_end s_int e_int p_net p_pre p_mask
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$config_file" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    ip_int=$(ipv4_to_int "$ip") || { rm -f "$clean_tmp"; return 1; }
    while IFS= read -r pool_entry; do
        [ -z "$pool_entry" ] && continue
        if [[ "$pool_entry" == *-* ]]; then
            p_start=$(trim_ws "${pool_entry%-*}")
            p_end=$(trim_ws "${pool_entry#*-}")
            if is_valid_ipv4 "$p_start" && is_valid_ipv4 "$p_end"; then
                s_int=$(ipv4_to_int "$p_start")
                e_int=$(ipv4_to_int "$p_end")
                if (( ip_int >= s_int && ip_int <= e_int )); then
                    rm -f "$clean_tmp"
                    return 0
                fi
            fi
        elif [[ "$pool_entry" == */* ]]; then
            p_net="${pool_entry%/*}"
            p_pre="${pool_entry#*/}"
            if p_mask=$(cidr_to_netmask "$p_pre"); then
                s_int=$(ipv4_to_int "$p_net")
                e_int=$(ipv4_to_int "$(compute_broadcast "$p_net" "$p_mask")")
                if (( ip_int >= s_int && ip_int <= e_int )); then
                    rm -f "$clean_tmp"
                    return 0
                fi
            fi
        fi
    done < <(jq -r --argjson sid "$subnet_id" '.Dhcp4.subnet4[] | select(.id == $sid) | .pools[]?.pool // empty' "$clean_tmp" 2>/dev/null)

    rm -f "$clean_tmp"
    return 1
}

# Checks MAC/IP uniqueness & gateway collision within subnet $subnet_id
# Optional $5 excludes a MAC (normalized lowercase) during edit
check_reservation_conflicts() {
    local config_file="$1" subnet_id="$2" mac="$3" ip="$4" exclude_mac="${5:-}"
    local clean_tmp="" gw_ip dup_mac dup_ip
    clean_tmp=$(make_temp_file) || return 2
    if ! normalize_kea_json "$config_file" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 2
    fi

    gw_ip=$(jq -r --argjson sid "$subnet_id" '
        .Dhcp4.subnet4[] | select(.id == $sid) |
        ((.["option-data"] // []) | map(select(.name == "routers")) | .[0].data) // ""
    ' "$clean_tmp" 2>/dev/null)

    if [ -n "$gw_ip" ] && [[ "$ip" == "$gw_ip" ]]; then
        log_error "IP $ip matches the subnet gateway ($gw_ip). Choose a different host IP."
        rm -f "$clean_tmp"
        return 1
    fi

    dup_mac=$(jq -r \
        --argjson sid "$subnet_id" \
        --arg mac "${mac,,}" \
        --arg excl "${exclude_mac,,}" \
        '.Dhcp4.subnet4[] | select(.id == $sid) | (.reservations // [])[] |
         select((.["hw-address"] // "" | ascii_downcase) != $excl) |
         select((.["hw-address"] // "" | ascii_downcase) == $mac) |
         .["ip-address"] // "unknown"' "$clean_tmp" 2>/dev/null | head -n 1)

    if [ -n "$dup_mac" ]; then
        log_error "MAC $mac is already reserved in Subnet ID $subnet_id (assigned to $dup_mac)."
        rm -f "$clean_tmp"
        return 1
    fi

    dup_ip=$(jq -r \
        --argjson sid "$subnet_id" \
        --arg ip "$ip" \
        --arg excl "${exclude_mac,,}" \
        '.Dhcp4.subnet4[] | select(.id == $sid) | (.reservations // [])[] |
         select((.["hw-address"] // "" | ascii_downcase) != $excl) |
         select((.["ip-address"] // "") == $ip) |
         .["hw-address"] // "unknown"' "$clean_tmp" 2>/dev/null | head -n 1)

    if [ -n "$dup_ip" ]; then
        log_error "IP $ip is already reserved in Subnet ID $subnet_id (assigned to MAC $dup_ip)."
        rm -f "$clean_tmp"
        return 1
    fi

    rm -f "$clean_tmp"
    return 0
}

compute_kea_timers() {
    local valid_lt="$1" renew_var="$2" rebind_var="$3"
    local renew=$(( valid_lt / 2 ))
    local rebind=$(( (valid_lt * 7) / 8 ))
    (( renew < 30 )) && renew=30
    (( rebind <= renew )) && rebind=$(( renew + 15 ))
    (( rebind >= valid_lt )) && rebind=$(( valid_lt - 1 ))
    printf -v "$renew_var" '%d' "$renew"
    printf -v "$rebind_var" '%d' "$rebind"
}

build_subnet_json() {
    local id="$1" cidr="$2" pool_start="$3" pool_end="$4"
    local gateway="$5" dns_list="$6" domain="$7"
    local valid_lt="$8" max_lt="$9" authoritative="${10}"

    local renew_timer=0 rebind_timer=0
    compute_kea_timers "$valid_lt" renew_timer rebind_timer

    jq -n \
        --argjson id "$id" \
        --arg subnet "$cidr" \
        --arg pool "${pool_start} - ${pool_end}" \
        --arg gw "$gateway" \
        --arg dns "$dns_list" \
        --arg domain "$domain" \
        --argjson valid_lt "$valid_lt" \
        --argjson max_lt "$max_lt" \
        --argjson renew "$renew_timer" \
        --argjson rebind "$rebind_timer" \
        --argjson auth "$authoritative" \
        '{
            id: $id,
            subnet: $subnet,
            pools: [ { pool: $pool } ],
            "valid-lifetime": $valid_lt,
            "max-valid-lifetime": $max_lt,
            "renew-timer": $renew,
            "rebind-timer": $rebind,
            authoritative: $auth,
            "option-data": (
                [ { name: "routers", data: $gw } ]
                + (if ($dns | length) > 0 then [ { name: "domain-name-servers", data: $dns } ] else [] end)
                + (if ($domain | length) > 0 then [ { name: "domain-name", data: $domain } ] else [] end)
            )
        }'
}

generate_full_kea_config() {
    local output_file="$1" iface="$2" subnet_json="$3" valid_lt="$4" max_lt="$5" authoritative="$6"
    local renew_timer=0 rebind_timer=0
    compute_kea_timers "$valid_lt" renew_timer rebind_timer

    jq -n \
        --arg iface "$iface" \
        --arg lease_file "$LEASE_FILE" \
        --argjson subnet "$subnet_json" \
        --argjson valid_lt "$valid_lt" \
        --argjson max_lt "$max_lt" \
        --argjson renew "$renew_timer" \
        --argjson rebind "$rebind_timer" \
        --argjson auth "$authoritative" \
        '{
            Dhcp4: {
                "interfaces-config": {
                    interfaces: [ $iface ],
                    "dhcp-socket-type": "raw"
                },
                "lease-database": {
                    type: "memfile",
                    persist: true,
                    name: $lease_file,
                    "lfc-interval": 3600
                },
                "expired-leases-processing": {
                    "reclaim-timer-wait-time": 10,
                    "flush-reclaimed-timer-wait-time": 25,
                    "hold-reclaimed-time": 3600,
                    "max-reclaim-leases": 100,
                    "max-reclaim-time": 250,
                    "unwarned-reclaim-cycles": 5
                },
                "renew-timer": $renew,
                "rebind-timer": $rebind,
                "valid-lifetime": $valid_lt,
                "max-valid-lifetime": $max_lt,
                authoritative: $auth,
                subnet4: [ $subnet ],
                loggers: [
                    {
                        name: "kea-dhcp4",
                        output_options: [
                            { output: "syslog" }
                        ],
                        severity: "INFO",
                        debuglevel: 0
                    }
                ]
            }
        }' > "$output_file"
}

append_subnet_to_kea_config() {
    local existing_file="$1" output_file="$2" iface="$3"
    local cidr="$4" pool_start="$5" pool_end="$6" gateway="$7"
    local dns_list="$8" domain="$9" valid_lt="${10}" max_lt="${11}" authoritative="${12}"

    local clean_tmp="" next_id subnet_json
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    next_id=$(jq -r '([.Dhcp4.subnet4[]?.id // 0] | max // 0) + 1' "$clean_tmp") || return 1
    subnet_json=$(build_subnet_json "$next_id" "$cidr" "$pool_start" "$pool_end" \
        "$gateway" "$dns_list" "$domain" "$valid_lt" "$max_lt" "$authoritative") || return 1

    jq \
        --arg iface "$iface" \
        --argjson new_subnet "$subnet_json" \
        '
        .Dhcp4["interfaces-config"].interfaces = (
            ((.Dhcp4["interfaces-config"].interfaces // []) + [$iface]) | unique
        )
        | .Dhcp4.subnet4 = ((.Dhcp4.subnet4 // []) + [$new_subnet])
        ' "$clean_tmp" > "$output_file"
}

update_subnet_in_kea_config() {
    local existing_file="$1" output_file="$2" target_id="$3" iface_add="$4"
    local cidr="$5" pool_start="$6" pool_end="$7" gateway="$8"
    local dns_list="$9" domain="${10}" valid_lt="${11}" max_lt="${12}" authoritative="${13}"

    local clean_tmp="" renew_timer=0 rebind_timer=0
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    if ! jq -e --argjson id "$target_id" 'any(.Dhcp4.subnet4[]?; .id == $id)' "$clean_tmp" >/dev/null 2>&1; then
        log_error "Subnet ID $target_id no longer exists in $existing_file."
        return 1
    fi

    compute_kea_timers "$valid_lt" renew_timer rebind_timer

    jq \
        --argjson id "$target_id" \
        --arg iface_add "$iface_add" \
        --arg subnet "$cidr" \
        --arg pool "${pool_start} - ${pool_end}" \
        --arg gw "$gateway" \
        --arg dns "$dns_list" \
        --arg domain "$domain" \
        --argjson valid_lt "$valid_lt" \
        --argjson max_lt "$max_lt" \
        --argjson renew "$renew_timer" \
        --argjson rebind "$rebind_timer" \
        --argjson auth "$authoritative" \
        '
        (if ($iface_add | length) > 0 then
            .Dhcp4["interfaces-config"].interfaces = (
                ((.Dhcp4["interfaces-config"].interfaces // []) + [$iface_add]) | unique
            )
         else . end)
        | .Dhcp4.subnet4 |= map(
            if .id == $id then
                .subnet = $subnet
                | .pools = (
                    if ((.pools // []) | length) > 1 then
                        [ (.pools[0] + { pool: $pool }) ] + .pools[1:]
                    else
                        [ { pool: $pool } ]
                    end
                  )
                | .["valid-lifetime"] = $valid_lt
                | .["max-valid-lifetime"] = $max_lt
                | .["renew-timer"] = $renew
                | .["rebind-timer"] = $rebind
                | .authoritative = $auth
                | .["option-data"] = (
                    ((.["option-data"] // [])
                        | map(select(.name != "routers" and .name != "domain-name-servers" and .name != "domain-name")))
                    + [ { name: "routers", data: $gw } ]
                    + (if ($dns | length) > 0 then [ { name: "domain-name-servers", data: $dns } ] else [] end)
                    + (if ($domain | length) > 0 then [ { name: "domain-name", data: $domain } ] else [] end)
                  )
            else
                .
            end
        )
        ' "$clean_tmp" > "$output_file"
}

delete_subnet_in_kea_config() {
    local existing_file="$1" output_file="$2" target_id="$3"
    local clean_tmp=""
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    if ! jq -e --argjson id "$target_id" 'any(.Dhcp4.subnet4[]?; .id == $id)' "$clean_tmp" >/dev/null 2>&1; then
        log_error "Subnet ID $target_id not found in $existing_file."
        return 1
    fi

    jq --argjson id "$target_id" '
        .Dhcp4.subnet4 |= map(select(.id != $id))
    ' "$clean_tmp" > "$output_file"
}

add_reservation_in_kea_config() {
    local existing_file="$1" output_file="$2" subnet_id="$3" mac="$4" ip="$5" hostname="$6"
    local clean_tmp=""
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    if ! jq -e --argjson sid "$subnet_id" 'any(.Dhcp4.subnet4[]?; .id == $sid)' "$clean_tmp" >/dev/null 2>&1; then
        log_error "Subnet ID $subnet_id not found."
        return 1
    fi

    jq \
        --argjson sid "$subnet_id" \
        --arg mac "$mac" \
        --arg ip "$ip" \
        --arg host "$hostname" \
        '
        .Dhcp4.subnet4 |= map(
            if .id == $sid then
                .reservations = ((.reservations // []) + [
                    { "hw-address": $mac, "ip-address": $ip }
                    + (if ($host | length) > 0 then { hostname: $host } else {} end)
                ])
            else
                .
            end
        )
        ' "$clean_tmp" > "$output_file"
}

update_reservation_in_kea_config() {
    local existing_file="$1" output_file="$2" subnet_id="$3" old_mac="$4" new_mac="$5" new_ip="$6" hostname="$7"
    local clean_tmp=""
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    if ! jq -e --argjson sid "$subnet_id" --arg old_mac "${old_mac,,}" '
        any(.Dhcp4.subnet4[]? | select(.id == $sid) | (.reservations // [])[];
            (.["hw-address"] // "" | ascii_downcase) == $old_mac)
    ' "$clean_tmp" >/dev/null 2>&1; then
        log_error "Reservation for MAC $old_mac not found in Subnet ID $subnet_id."
        return 1
    fi

    jq \
        --argjson sid "$subnet_id" \
        --arg old_mac "${old_mac,,}" \
        --arg new_mac "$new_mac" \
        --arg new_ip "$new_ip" \
        --arg host "$hostname" \
        '
        .Dhcp4.subnet4 |= map(
            if .id == $sid then
                .reservations = ((.reservations // []) | map(
                    if ((.["hw-address"] // "" | ascii_downcase) == $old_mac) then
                        .["hw-address"] = $new_mac
                        | .["ip-address"] = $new_ip
                        | (if ($host | length) > 0 then .hostname = $host else del(.hostname) end)
                    else
                        .
                    end
                ))
            else
                .
            end
        )
        ' "$clean_tmp" > "$output_file"
}

delete_reservation_in_kea_config() {
    local existing_file="$1" output_file="$2" subnet_id="$3" target_mac="$4"
    local clean_tmp=""
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    if ! jq -e --argjson sid "$subnet_id" --arg mac "${target_mac,,}" '
        any(.Dhcp4.subnet4[]? | select(.id == $sid) | (.reservations // [])[];
            (.["hw-address"] // "" | ascii_downcase) == $mac)
    ' "$clean_tmp" >/dev/null 2>&1; then
        log_error "Reservation for MAC $target_mac not found in Subnet ID $subnet_id."
        return 1
    fi

    jq \
        --argjson sid "$subnet_id" \
        --arg mac "${target_mac,,}" \
        '
        .Dhcp4.subnet4 |= map(
            if .id == $sid then
                .reservations = ((.reservations // []) | map(
                    select((.["hw-address"] // "" | ascii_downcase) != $mac)
                ))
            else
                .
            end
        )
        ' "$clean_tmp" > "$output_file"
}

add_interface_in_kea_config() {
    local existing_file="$1" output_file="$2" iface="$3"
    local clean_tmp=""
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    jq --arg iface "$iface" '
        .Dhcp4["interfaces-config"] = (
            (.Dhcp4["interfaces-config"] // {})
            | .interfaces = (((.interfaces // []) + [$iface]) | unique)
            | .["dhcp-socket-type"] = (.["dhcp-socket-type"] // "raw")
        )
    ' "$clean_tmp" > "$output_file"
}

remove_interface_in_kea_config() {
    local existing_file="$1" output_file="$2" iface="$3"
    local clean_tmp=""
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    if ! jq -e --arg iface "$iface" 'any(.Dhcp4["interfaces-config"].interfaces[]?; . == $iface)' "$clean_tmp" >/dev/null 2>&1; then
        log_error "Interface '$iface' is not present in $existing_file."
        return 1
    fi

    jq --arg iface "$iface" '
        .Dhcp4["interfaces-config"].interfaces = (
            (.Dhcp4["interfaces-config"].interfaces // []) | map(select(. != $iface))
        )
    ' "$clean_tmp" > "$output_file"
}

restart_kea_service() {
    if ! command -v systemctl >/dev/null 2>&1; then
        log_warn "systemctl not found; please restart kea-dhcp4 manually."
        return 0
    fi
    systemctl enable "$KEA_SVC" >/dev/null 2>&1 || true
    if ! systemctl restart "$KEA_SVC"; then
        log_error "Failed to restart systemd service: $KEA_SVC"
        return 1
    fi
    sleep 1
    if ! systemctl is-active --quiet "$KEA_SVC"; then
        log_error "Service $KEA_SVC is not active after restart."
        return 1
    fi
    return 0
}

# ----------------------------- Transactional Actions --------------------------

prepare_lease_dir_for() {
    local lease_file="$1" daemon_user="$2" daemon_group="$3"
    local lease_dir dir_mode="770"
    lease_dir=$(dirname "$lease_file")
    if [ -L "$lease_dir" ]; then
        log_error "Security error: lease directory cannot be a symlink ($lease_dir)."
        return 1
    fi
    if [ -L "$lease_file" ]; then
        log_error "Security error: lease file cannot be a symlink ($lease_file)."
        return 1
    fi
    mkdir -p -- "$lease_dir" || return 1
    [[ "$daemon_user" == "root" ]] && dir_mode="750"
    chown "${daemon_user}:${daemon_group}" -- "$lease_dir" || {
        log_error "Failed to set owner ${daemon_user}:${daemon_group} on lease directory: $lease_dir"
        return 1
    }
    chmod "$dir_mode" -- "$lease_dir" || {
        log_error "Failed to set permissions ($dir_mode) on lease directory: $lease_dir"
        return 1
    }
    if [ -e "$lease_file" ]; then
        chown "${daemon_user}:${daemon_group}" -- "$lease_file" || {
            log_error "Failed to set owner ${daemon_user}:${daemon_group} on lease file: $lease_file"
            return 1
        }
        chmod 660 -- "$lease_file" || {
            log_error "Failed to set permissions (660) on lease file: $lease_file"
            return 1
        }
    fi
    if [ -e "${lease_file}.lock" ] && [ ! -L "${lease_file}.lock" ]; then
        chown "${daemon_user}:${daemon_group}" -- "${lease_file}.lock" || {
            log_error "Failed to set owner ${daemon_user}:${daemon_group} on lease lock file: ${lease_file}.lock"
            return 1
        }
    fi
    return 0
}

prepare_lease_dir() {
    prepare_lease_dir_for "$LEASE_FILE" "$KEA_USER" "$KEA_GROUP"
}

commit_candidate_tx() {
    local candidate="$1" success_msg="$2"
    # Stage with the daemon's final owner/mode so it can be validated as that
    # user (root-run 'kea-dhcp4 -t' would pass even if _kea cannot read it).
    chmod 640 -- "$candidate" || return 1
    chown "root:${KEA_GROUP}" -- "$candidate" || {
        log_error "Failed to set group ${KEA_GROUP} on ${candidate}; aborting."
        return 1
    }
    log_info "Validating updated configuration with kea-dhcp4 -t..."
    validate_kea_config "$candidate" || return 1
    verify_daemon_can_read_config "$candidate" "$KEA_USER" || return 1
    log_success "Configuration syntax is valid."

    install_candidate_file "$candidate" "$KEA_CONF" 1 || {
        log_error "Failed to atomically install $KEA_CONF."
        return 1
    }

    prepare_lease_dir || return 1

    log_info "Restarting service $KEA_SVC..."
    if ! restart_kea_service; then
        log_error "Service restart failed! Triggering automatic rollback..."
        return 1
    fi

    audit_log "config_commit" "$success_msg"
    log_success "$success_msg"
    return 0
}

snapshot_existing_kea_conf() {
    local tag="$1" ts backup_path
    if [ ! -f "$KEA_CONF" ]; then
        log_error "Configuration file not found: $KEA_CONF"
        return 1
    fi
    ts=$(date '+%Y%m%d-%H%M%S')
    backup_path="${BACKUP_DIR}/kea-dhcp4.conf.${ts}.${tag}.bak"
    create_backup_file "$KEA_CONF" "$backup_path" || {
        log_error "Failed to create backup before modifying configuration."
        return 1
    }
    log_info "Backup saved: $backup_path"
    mutation_register_snapshot "$KEA_CONF" "$backup_path" 1
}

apply_kea_config_tx() {
    local mode="$1" iface="$2" cidr="$3" pool_start="$4" pool_end="$5"
    local gateway="$6" dns_list="$7" domain="$8" valid_lt="$9" max_lt="${10}" authoritative="${11}"

    local existed=0 backup_path="" candidate="" ts
    ts=$(date '+%Y%m%d-%H%M%S')

    if [ -f "$KEA_CONF" ]; then
        existed=1
        backup_path="${BACKUP_DIR}/kea-dhcp4.conf.${ts}.${mode}.bak"
        create_backup_file "$KEA_CONF" "$backup_path" || {
            log_error "Failed to create backup before modifying configuration."
            return 1
        }
        log_info "Backup saved: $backup_path"
    fi
    mutation_register_snapshot "$KEA_CONF" "$backup_path" "$existed"

    prepare_lease_dir || return 1
    make_candidate_file "$KEA_CONF" candidate || return 1

    if [[ "$mode" == "append" && "$existed" == "1" ]]; then
        append_subnet_to_kea_config "$KEA_CONF" "$candidate" "$iface" "$cidr" \
            "$pool_start" "$pool_end" "$gateway" "$dns_list" "$domain" \
            "$valid_lt" "$max_lt" "$authoritative" || {
            log_error "Failed to merge new subnet into existing Kea JSON."
            return 1
        }
    else
        local subnet_json
        subnet_json=$(build_subnet_json 1 "$cidr" "$pool_start" "$pool_end" \
            "$gateway" "$dns_list" "$domain" "$valid_lt" "$max_lt" "$authoritative") || return 1
        generate_full_kea_config "$candidate" "$iface" "$subnet_json" \
            "$valid_lt" "$max_lt" "$authoritative" || return 1
    fi

    commit_candidate_tx "$candidate" "Kea DHCPv4 configuration applied and $KEA_SVC is active!"
}

edit_kea_subnet_tx() {
    local target_id="$1" iface_add="$2" cidr="$3" pool_start="$4" pool_end="$5"
    local gateway="$6" dns_list="$7" domain="$8" valid_lt="$9" max_lt="${10}" authoritative="${11}"
    local candidate=""

    snapshot_existing_kea_conf "edit-id${target_id}" || return 1
    prepare_lease_dir || return 1
    make_candidate_file "$KEA_CONF" candidate || return 1

    update_subnet_in_kea_config "$KEA_CONF" "$candidate" "$target_id" "$iface_add" \
        "$cidr" "$pool_start" "$pool_end" "$gateway" "$dns_list" "$domain" \
        "$valid_lt" "$max_lt" "$authoritative" || {
        log_error "Failed to update subnet ID $target_id in JSON."
        return 1
    }

    commit_candidate_tx "$candidate" "Subnet ID $target_id updated and $KEA_SVC is active!"
}

delete_kea_subnet_tx() {
    local target_id="$1" candidate=""
    snapshot_existing_kea_conf "del-id${target_id}" || return 1
    make_candidate_file "$KEA_CONF" candidate || return 1
    delete_subnet_in_kea_config "$KEA_CONF" "$candidate" "$target_id" || return 1
    commit_candidate_tx "$candidate" "Subnet ID $target_id deleted and $KEA_SVC is active!"
}

add_kea_reservation_tx() {
    local subnet_id="$1" mac="$2" ip="$3" hostname="$4" candidate=""
    snapshot_existing_kea_conf "res-add-id${subnet_id}" || return 1
    make_candidate_file "$KEA_CONF" candidate || return 1
    add_reservation_in_kea_config "$KEA_CONF" "$candidate" "$subnet_id" "$mac" "$ip" "$hostname" || return 1
    commit_candidate_tx "$candidate" "Static reservation ($mac -> $ip) added and $KEA_SVC is active!"
}

edit_kea_reservation_tx() {
    local subnet_id="$1" old_mac="$2" new_mac="$3" new_ip="$4" hostname="$5" candidate=""
    snapshot_existing_kea_conf "res-edit-id${subnet_id}" || return 1
    make_candidate_file "$KEA_CONF" candidate || return 1
    update_reservation_in_kea_config "$KEA_CONF" "$candidate" "$subnet_id" "$old_mac" "$new_mac" "$new_ip" "$hostname" || return 1
    commit_candidate_tx "$candidate" "Static reservation ($new_mac -> $new_ip) updated and $KEA_SVC is active!"
}

delete_kea_reservation_tx() {
    local subnet_id="$1" target_mac="$2" candidate=""
    snapshot_existing_kea_conf "res-del-id${subnet_id}" || return 1
    make_candidate_file "$KEA_CONF" candidate || return 1
    delete_reservation_in_kea_config "$KEA_CONF" "$candidate" "$subnet_id" "$target_mac" || return 1
    commit_candidate_tx "$candidate" "Static reservation ($target_mac) deleted and $KEA_SVC is active!"
}

add_kea_interface_tx() {
    local iface="$1" candidate=""
    snapshot_existing_kea_conf "iface-add" || return 1
    make_candidate_file "$KEA_CONF" candidate || return 1
    add_interface_in_kea_config "$KEA_CONF" "$candidate" "$iface" || return 1
    commit_candidate_tx "$candidate" "Listening interface '$iface' added and $KEA_SVC is active!"
}

remove_kea_interface_tx() {
    local iface="$1" candidate=""
    snapshot_existing_kea_conf "iface-del" || return 1
    make_candidate_file "$KEA_CONF" candidate || return 1
    remove_interface_in_kea_config "$KEA_CONF" "$candidate" "$iface" || return 1
    commit_candidate_tx "$candidate" "Listening interface '$iface' removed and $KEA_SVC is active!"
}

rollback_kea_config_tx() {
    local chosen_backup="$1" existed=0 pre_backup="" ts v_rc=0
    ts=$(date '+%Y%m%d-%H%M%S')

    log_info "Verifying backup integrity and permissions before rollback..."
    verify_backup_integrity "$chosen_backup" || v_rc=$?
    if (( v_rc == 1 )); then
        log_error "Security error: backup failed ownership, permission, or SHA-256 integrity check! Rollback aborted."
        audit_log "rollback_rejected" "Integrity check failed for $(basename "$chosen_backup")"
        return 1
    elif (( v_rc == 2 )); then
        log_warn "Selected backup has no SHA-256 sidecar (legacy snapshot); proceeding with syntax validation."
    else
        log_success "SHA-256 integrity verification passed."
    fi

    log_info "Validating selected backup before rollback..."
    validate_kea_config "$chosen_backup" || {
        log_error "Selected backup failed validation; rollback aborted."
        return 1
    }

    if [ -f "$KEA_CONF" ]; then
        existed=1
        pre_backup="${BACKUP_DIR}/kea-dhcp4.conf.${ts}.pre-rollback.bak"
        create_backup_file "$KEA_CONF" "$pre_backup" || return 1
        log_info "Pre-rollback snapshot saved: $pre_backup"
    fi
    mutation_register_snapshot "$KEA_CONF" "$pre_backup" "$existed"

    local candidate=""
    make_candidate_file "$KEA_CONF" candidate || return 1
    cp -p -- "$chosen_backup" "$candidate" || return 1
    install_candidate_file "$candidate" "$KEA_CONF" 1 || return 1

    log_info "Restarting service $KEA_SVC..."
    if ! restart_kea_service; then
        log_error "Service failed after rollback! Restoring pre-rollback config..."
        return 1
    fi

    audit_log "config_rollback" "Rolled back $KEA_CONF to $(basename "$chosen_backup")"
    log_success "Rollback succeeded and $KEA_SVC is active."
    return 0
}

run_tx_with_recovery() {
    if ! with_mutation_lock "$@"; then
        log_warn "Attempting to restart $KEA_SVC with restored configuration..."
        restart_kea_service || log_error "Manual intervention required for $KEA_SVC."
        return 1
    fi
    return 0
}

# ----------------------------- Display & Selection Helpers --------------------

list_network_interfaces() {
    printf '%s\n' "  ${BOLD}Available OS Network Interfaces:${RESET}"
    local path iface ip_info state
    for path in /sys/class/net/*; do
        iface=$(basename "$path")
        [[ "$iface" == "lo" ]] && continue
        state=$(cat "$path/operstate" 2>/dev/null || echo "unknown")
        ip_info=$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '{print $4}' | paste -sd ", " -)
        [ -z "$ip_info" ] && ip_info="no IPv4"
        printf "    %-15s %-10s %s\n" "$iface" "[$state]" "$ip_info"
    done
    echo ""
}

print_subnets_table() {
    if [ ! -f "$KEA_CONF" ]; then
        log_warn "Configuration file not found: $KEA_CONF"
        return 1
    fi

    local clean_tmp count
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    count=$(jq -r '(.Dhcp4.subnet4 // []) | length' "$clean_tmp" 2>/dev/null || echo 0)
    if (( count == 0 )); then
        log_warn "No subnets configured in $KEA_CONF."
        rm -f "$clean_tmp"
        return 1
    fi

    local ifaces
    ifaces=$(jq -r '(.Dhcp4["interfaces-config"].interfaces // []) | join(", ")' "$clean_tmp")
    log_info "Listening interfaces: ${ifaces:-(none)}"
    echo ""
    printf "    ${BOLD}%-4s %-18s %-31s %-15s %s${RESET}\n" "ID" "SUBNET (CIDR)" "PRIMARY POOL" "GATEWAY" "RES"
    print_separator
    jq -r '
        .Dhcp4.subnet4[] |
        [
            (.id // "N/A" | tostring),
            (.subnet // "-"),
            ((.pools[0].pool // "-") + (if ((.pools // []) | length) > 1 then " (+" + (((.pools | length) - 1) | tostring) + ")" else "" end)),
            (((.["option-data"] // []) | map(select(.name == "routers")) | .[0].data) // "-"),
            (((.reservations // []) | length) | tostring)
        ] | @tsv
    ' "$clean_tmp" | while IFS=$'\t' read -r sid scidr spool sgw sres; do
        printf "    %-4s %-18s %-31s %-15s %s\n" \
            "$(sanitize_terminal_text "$sid")" "$(sanitize_terminal_text "$scidr")" \
            "$(sanitize_terminal_text "$spool")" "$(sanitize_terminal_text "$sgw")" \
            "$(sanitize_terminal_text "$sres")"
    done

    rm -f "$clean_tmp"
    return 0
}

# Optional $1 = subnet_id filter. Returns 0 if >=1 reservation displayed, 1 otherwise.
print_reservations_table() {
    local filter_sid="${1:-}"
    if [ ! -f "$KEA_CONF" ]; then
        log_warn "Configuration file not found: $KEA_CONF"
        return 1
    fi

    local clean_tmp count
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    if [ -n "$filter_sid" ]; then
        count=$(jq -r --argjson sid "$filter_sid" '
            [.Dhcp4.subnet4[]? | select(.id == $sid) | (.reservations // [])[]] | length
        ' "$clean_tmp" 2>/dev/null || echo 0)
    else
        count=$(jq -r '[.Dhcp4.subnet4[]? | (.reservations // [])[]] | length' "$clean_tmp" 2>/dev/null || echo 0)
    fi

    if (( count == 0 )); then
        if [ -n "$filter_sid" ]; then
            log_info "No static host reservations in Subnet ID ${filter_sid}."
        else
            log_info "No static host reservations configured yet."
        fi
        rm -f "$clean_tmp"
        return 1
    fi

    printf "    ${BOLD}%-4s %-6s %-18s %-19s %-16s %s${RESET}\n" "#" "SUBID" "SUBNET" "MAC ADDRESS" "RESERVED IP" "HOSTNAME"
    print_separator

    local idx=1
    jq -r --arg fsid "$filter_sid" '
        .Dhcp4.subnet4[]? |
        select(($fsid == "") or ((.id | tostring) == $fsid)) |
        .id as $sid | .subnet as $scidr |
        (.reservations // [])[] |
        [
            ($sid | tostring),
            ($scidr // "-"),
            (.["hw-address"] // "-"),
            (.["ip-address"] // "-"),
            (.hostname // "-")
        ] | @tsv
    ' "$clean_tmp" | while IFS=$'\t' read -r sid scidr rmac rip rhost; do
        printf "    %-4d %-6s %-18s %-19s %-16s %s\n" \
            "$idx" "$(sanitize_terminal_text "$sid")" "$(sanitize_terminal_text "$scidr")" \
            "$(sanitize_terminal_text "$rmac")" "$(sanitize_terminal_text "$rip")" \
            "$(sanitize_terminal_text "$rhost")"
        ((idx++))
    done

    rm -f "$clean_tmp"
    return 0
}

print_configured_interfaces() {
    if [ ! -f "$KEA_CONF" ]; then
        log_warn "Configuration file not found: $KEA_CONF"
        return 1
    fi

    local clean_tmp
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    local -a ifaces=()
    mapfile -t ifaces < <(jq -r '.Dhcp4["interfaces-config"].interfaces[]? // empty' "$clean_tmp")
    local sock_type
    sock_type=$(jq -r '.Dhcp4["interfaces-config"]["dhcp-socket-type"] // "raw"' "$clean_tmp")
    rm -f "$clean_tmp"

    log_info "DHCP socket type: $sock_type"
    if (( ${#ifaces[@]} == 0 )); then
        log_warn "No listening interfaces configured in $KEA_CONF."
        return 1
    fi

    echo ""
    printf "    ${BOLD}%-4s %-16s %-12s %s${RESET}\n" "#" "INTERFACE" "OS STATUS" "IPv4 ADDRESSES"
    print_separator
    local idx=1 entry dev_name state ip_info
    for entry in "${ifaces[@]}"; do
        dev_name="${entry%%/*}"
        if [[ "$entry" == "*" ]]; then
            state="wildcard"
            ip_info="all active interfaces"
        elif is_valid_interface_name "$dev_name" && [ -e "/sys/class/net/$dev_name" ]; then
            state=$(cat "/sys/class/net/$dev_name/operstate" 2>/dev/null || echo "unknown")
            ip_info=$(ip -4 -o addr show dev "$dev_name" 2>/dev/null | awk '{print $4}' | paste -sd ", " -)
            [ -z "$ip_info" ] && ip_info="no IPv4"
        else
            state="MISSING!"
            ip_info="device not found on host"
        fi
        printf "    %-4d %-16s %-12s %s\n" \
            "$idx" "$(sanitize_terminal_text "$entry")" "[$state]" "$(sanitize_terminal_text "$ip_info")"
        ((idx++))
    done
    return 0
}

select_subnet_id() {
    local result_var="$1" prompt_text="${2:-Enter Subnet ID (or 'c' to cancel): }"
    print_subnets_table || return 1
    echo ""

    local clean_tmp __sel_target_id
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    while true; do
        safe_read -p "  ${prompt_text}" __sel_target_id
        if is_cancel "$__sel_target_id"; then
            rm -f "$clean_tmp"
            log_warn "Cancelled."
            return 1
        fi
        if [[ "$__sel_target_id" =~ ^[0-9]+$ ]] && \
           jq -e --argjson id "$__sel_target_id" 'any(.Dhcp4.subnet4[]?; .id == $id)' "$clean_tmp" >/dev/null 2>&1; then
            rm -f "$clean_tmp"
            printf -v "$result_var" '%s' "$__sel_target_id"
            return 0
        fi
        log_error "Subnet ID '$__sel_target_id' not found."
    done
}

# ----------------------------- Subnet CRUD Workflows --------------------------

prompt_add_subnet() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Add Kea DHCPv4 Subnet${RESET} ${DIM}(type 'c' or 'cancel' at any prompt to abort)${RESET}"
    print_separator

    ensure_runtime_tools || return 1

    local mode="replace"
    if [ -f "$KEA_CONF" ]; then
        echo ""
        log_info "Existing configuration found at: $KEA_CONF"
        echo "    1) Replace entire configuration (clean fresh setup)"
        echo "    2) Append new subnet to existing configuration"
        while true; do
            safe_read -p "  Choose mode [1/2] (default: 2): " mode_choice
            is_cancel "$mode_choice" && { log_warn "Cancelled."; return 0; }
            mode_choice="${mode_choice:-2}"
            case "$mode_choice" in
                1) mode="replace"; break ;;
                2) mode="append"; break ;;
                *) log_error "Please enter 1 or 2." ;;
            esac
        done
    fi

    echo ""
    list_network_interfaces
    local iface
    while true; do
        safe_read -p "  Listening interface (e.g. eth0, ens18): " iface
        is_cancel "$iface" && { log_warn "Cancelled."; return 0; }
        is_valid_interface "$iface" && break
        log_error "Invalid or non-existent interface (loopback 'lo' is not allowed)."
    done

    local network mask_input parsed prefix netmask cidr
    while true; do
        safe_read -p "  Network address (e.g. 192.168.10.0): " network
        is_cancel "$network" && { log_warn "Cancelled."; return 0; }
        if ! is_valid_ipv4 "$network"; then
            log_error "Invalid IPv4 address."
            continue
        fi

        safe_read -p "  Netmask or CIDR prefix (e.g. /24 or 255.255.255.0) [/24]: " mask_input
        is_cancel "$mask_input" && { log_warn "Cancelled."; return 0; }
        mask_input="${mask_input:-/24}"

        if ! parsed=$(parse_mask_or_cidr "$mask_input"); then
            log_error "Invalid netmask/CIDR (must be /1 through /30)."
            continue
        fi
        prefix="${parsed%|*}"
        netmask="${parsed#*|}"

        if ! subnet_network_valid "$network" "$netmask"; then
            log_error "$network is not a valid aligned network address for /$prefix ($netmask)."
            continue
        fi

        cidr="${network}/${prefix}"

        if [[ "$mode" == "append" && -f "$KEA_CONF" ]]; then
            check_existing_subnet_overlap "$KEA_CONF" "$cidr"
            local ov_rc=$?
            if (( ov_rc == 1 )); then
                continue
            elif (( ov_rc == 2 )); then
                log_error "Cannot parse existing config for append mode. Use Replace mode or fix $KEA_CONF."
                return 1
            fi
        fi
        break
    done

    if ! interface_has_ip_in_subnet "$iface" "$network" "$netmask"; then
        log_warn "Interface '$iface' currently has no IPv4 address inside $cidr."
        log_warn "Kea requires an IP in $cidr on '$iface' unless serving via DHCP relay."
    fi

    local defaults def_start def_end def_gw
    defaults=$(default_subnet_values "$network" "$netmask")
    IFS='|' read -r def_start def_end def_gw <<< "$defaults"

    local pool_start pool_end
    while true; do
        safe_read -p "  DHCP pool start IP [${def_start}]: " pool_start
        is_cancel "$pool_start" && { log_warn "Cancelled."; return 0; }
        pool_start="${pool_start:-$def_start}"

        safe_read -p "  DHCP pool end IP   [${def_end}]: " pool_end
        is_cancel "$pool_end" && { log_warn "Cancelled."; return 0; }
        pool_end="${pool_end:-$def_end}"

        if validate_subnet_pool "$network" "$netmask" "$pool_start" "$pool_end"; then
            break
        fi
        log_error "Invalid pool range for $cidr (must be usable hosts with start <= end)."
    done

    local gateway
    while true; do
        safe_read -p "  Default gateway (router) [${def_gw}]: " gateway
        is_cancel "$gateway" && { log_warn "Cancelled."; return 0; }
        gateway="${gateway:-$def_gw}"
        if validate_subnet_gateway "$network" "$netmask" "$pool_start" "$pool_end" "$gateway"; then
            break
        fi
        log_error "Gateway must be inside $cidr and outside the DHCP pool ($pool_start - $pool_end)."
    done

    local dns_raw dns_norm
    while true; do
        safe_read -p "  DNS server(s) comma-separated [${gateway}, 1.1.1.1]: " dns_raw
        is_cancel "$dns_raw" && { log_warn "Cancelled."; return 0; }
        dns_raw="${dns_raw:-${gateway}, 1.1.1.1}"
        if dns_norm=$(validate_and_normalize_dns "$dns_raw"); then
            break
        fi
        log_error "Invalid DNS list. Use valid IPv4 addresses separated by commas."
    done

    local domain
    while true; do
        safe_read -p "  Domain name (optional, Enter to skip): " domain
        is_cancel "$domain" && { log_warn "Cancelled."; return 0; }
        [ -z "$domain" ] && break
        is_valid_domain "$domain" && break
        log_error "Invalid domain name format."
    done

    local valid_lt max_lt auth_input authoritative="true"
    while true; do
        safe_read -p "  Valid lease lifetime in seconds (60-31536000) [3600]: " valid_lt
        is_cancel "$valid_lt" && { log_warn "Cancelled."; return 0; }
        valid_lt="${valid_lt:-3600}"
        is_valid_lease_time "$valid_lt" && break
        log_error "Lease lifetime must be between 60 and 31536000 seconds."
    done

    while true; do
        local def_max=$(( valid_lt * 2 ))
        (( def_max > 31536000 )) && def_max=31536000
        safe_read -p "  Max lease lifetime in seconds [${def_max}]: " max_lt
        is_cancel "$max_lt" && { log_warn "Cancelled."; return 0; }
        max_lt="${max_lt:-$def_max}"
        if is_valid_lease_time "$max_lt" && (( max_lt >= valid_lt )); then
            break
        fi
        log_error "Max lifetime must be valid and >= valid lifetime ($valid_lt)."
    done

    safe_read -p "  Authoritative server for this subnet? [Y/n]: " auth_input
    is_cancel "$auth_input" && { log_warn "Cancelled."; return 0; }
    [[ "${auth_input,,}" =~ ^(n|no)$ ]] && authoritative="false"

    echo ""
    print_separator
    printf '%s\n' "  ${BOLD}New Subnet Summary${RESET}"
    print_separator
    printf "    %-20s : %s\n" "Mode" "${mode^^}"
    printf "    %-20s : %s\n" "Interface" "$iface"
    printf "    %-20s : %s (Broadcast: %s)\n" "Subnet (CIDR)" "$cidr" "$(compute_broadcast "$network" "$netmask")"
    printf "    %-20s : %s - %s\n" "IP Pool" "$pool_start" "$pool_end"
    printf "    %-20s : %s\n" "Gateway" "$gateway"
    printf "    %-20s : %s\n" "DNS Servers" "$dns_norm"
    printf "    %-20s : %s\n" "Domain Name" "${domain:-(none)}"
    printf "    %-20s : %ss (max: %ss)\n" "Lease Lifetime" "$valid_lt" "$max_lt"
    printf "    %-20s : %s\n" "Authoritative" "$authoritative"
    print_separator

    safe_read -p "  Apply this configuration now? [y/N]: " apply_confirm
    if [[ ! "${apply_confirm,,}" =~ ^(y|yes)$ ]]; then
        log_warn "Operation cancelled. No changes were made."
        return 0
    fi

    run_tx_with_recovery apply_kea_config_tx \
        "$mode" "$iface" "$cidr" "$pool_start" "$pool_end" \
        "$gateway" "$dns_norm" "$domain" "$valid_lt" "$max_lt" "$authoritative"
}

prompt_edit_subnet() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Edit Existing Kea DHCPv4 Subnet${RESET} ${DIM}(Enter = keep current, 'c' = cancel)${RESET}"
    print_separator

    ensure_runtime_tools || return 1

    local target_id=""
    select_subnet_id target_id "Enter Subnet ID to edit (or 'c' to cancel): " || return 0

    local clean_tmp
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    local cur_cidr cur_pool cur_gw cur_dns cur_domain cur_valid_lt cur_max_lt cur_auth extra_pools
    cur_cidr=$(jq -r --argjson id "$target_id" '.Dhcp4.subnet4[] | select(.id == $id) | .subnet // ""' "$clean_tmp")
    cur_pool=$(jq -r --argjson id "$target_id" '.Dhcp4.subnet4[] | select(.id == $id) | .pools[0].pool // ""' "$clean_tmp")
    extra_pools=$(jq -r --argjson id "$target_id" '.Dhcp4.subnet4[] | select(.id == $id) | ((.pools // []) | length)' "$clean_tmp")
    cur_gw=$(jq -r --argjson id "$target_id" '.Dhcp4.subnet4[] | select(.id == $id) | ((.["option-data"] // []) | map(select(.name == "routers")) | .[0].data) // ""' "$clean_tmp")
    cur_dns=$(jq -r --argjson id "$target_id" '.Dhcp4.subnet4[] | select(.id == $id) | ((.["option-data"] // []) | map(select(.name == "domain-name-servers")) | .[0].data) // ""' "$clean_tmp")
    cur_domain=$(jq -r --argjson id "$target_id" '.Dhcp4.subnet4[] | select(.id == $id) | ((.["option-data"] // []) | map(select(.name == "domain-name")) | .[0].data) // ""' "$clean_tmp")
    cur_valid_lt=$(jq -r --argjson id "$target_id" '(.Dhcp4["valid-lifetime"] // 3600) as $g | .Dhcp4.subnet4[] | select(.id == $id) | (.["valid-lifetime"] // $g)' "$clean_tmp")
    cur_max_lt=$(jq -r --argjson id "$target_id" '(.Dhcp4["max-valid-lifetime"] // 7200) as $g | .Dhcp4.subnet4[] | select(.id == $id) | (.["max-valid-lifetime"] // $g)' "$clean_tmp")
    cur_auth=$(jq -r --argjson id "$target_id" '(.Dhcp4.authoritative // true) as $g | .Dhcp4.subnet4[] | select(.id == $id) | (if has("authoritative") then .authoritative else $g end)' "$clean_tmp")
    rm -f "$clean_tmp"

    local cur_net="${cur_cidr%/*}" cur_prefix="${cur_cidr#*/}"
    local cur_start="" cur_end=""
    if [[ "$cur_pool" == *-* ]]; then
        cur_start=$(trim_ws "${cur_pool%-*}")
        cur_end=$(trim_ws "${cur_pool#*-}")
    fi

    echo ""
    log_info "Editing Subnet ID ${BOLD}${target_id}${RESET} (${cur_cidr}). Custom options & reservations will be preserved."
    (( extra_pools > 1 )) && log_warn "This subnet has $extra_pools pools; editing updates pool #1 and preserves the rest."
    print_separator

    local network mask_input parsed prefix netmask cidr
    while true; do
        safe_read -p "  Network address [${cur_net}]: " network
        is_cancel "$network" && { log_warn "Cancelled."; return 0; }
        network="${network:-$cur_net}"
        if ! is_valid_ipv4 "$network"; then
            log_error "Invalid IPv4 address."
            continue
        fi

        safe_read -p "  Netmask or CIDR prefix [/${cur_prefix}]: " mask_input
        is_cancel "$mask_input" && { log_warn "Cancelled."; return 0; }
        mask_input="${mask_input:-/${cur_prefix}}"

        if ! parsed=$(parse_mask_or_cidr "$mask_input"); then
            log_error "Invalid netmask/CIDR (must be /1 through /30)."
            continue
        fi
        prefix="${parsed%|*}"
        netmask="${parsed#*|}"

        if ! subnet_network_valid "$network" "$netmask"; then
            log_error "$network is not aligned for /$prefix ($netmask)."
            continue
        fi

        cidr="${network}/${prefix}"
        check_existing_subnet_overlap "$KEA_CONF" "$cidr" "$target_id"
        local ov_rc=$?
        if (( ov_rc == 1 )); then
            continue
        elif (( ov_rc == 2 )); then
            log_error "Failed to parse $KEA_CONF."
            return 1
        fi
        break
    done

    local def_start="$cur_start" def_end="$cur_end" def_gw="$cur_gw"
    if [[ "$cidr" != "$cur_cidr" ]] || ! validate_subnet_pool "$network" "$netmask" "$cur_start" "$cur_end"; then
        local defaults
        defaults=$(default_subnet_values "$network" "$netmask")
        IFS='|' read -r def_start def_end def_gw <<< "$defaults"
        log_warn "CIDR changed; suggested pool/gateway defaults updated for $cidr."
    fi

    local iface_add=""
    safe_read -p "  Add another listening interface? (optional, Enter to keep current): " iface_add
    is_cancel "$iface_add" && { log_warn "Cancelled."; return 0; }
    while [ -n "$iface_add" ]; do
        is_valid_interface "$iface_add" && break
        log_error "Invalid or non-existent interface."
        safe_read -p "  Add another listening interface? (Enter to skip): " iface_add
        is_cancel "$iface_add" && { log_warn "Cancelled."; return 0; }
    done

    local pool_start pool_end
    while true; do
        safe_read -p "  DHCP pool start IP [${def_start}]: " pool_start
        is_cancel "$pool_start" && { log_warn "Cancelled."; return 0; }
        pool_start="${pool_start:-$def_start}"

        safe_read -p "  DHCP pool end IP   [${def_end}]: " pool_end
        is_cancel "$pool_end" && { log_warn "Cancelled."; return 0; }
        pool_end="${pool_end:-$def_end}"

        if validate_subnet_pool "$network" "$netmask" "$pool_start" "$pool_end"; then
            break
        fi
        log_error "Invalid pool range for $cidr."
    done

    local gateway
    while true; do
        safe_read -p "  Default gateway (router) [${def_gw}]: " gateway
        is_cancel "$gateway" && { log_warn "Cancelled."; return 0; }
        gateway="${gateway:-$def_gw}"
        if validate_subnet_gateway "$network" "$netmask" "$pool_start" "$pool_end" "$gateway"; then
            break
        fi
        log_error "Gateway must be inside $cidr and outside the DHCP pool."
    done

    local dns_raw dns_norm def_dns="${cur_dns:-${gateway}, 1.1.1.1}"
    while true; do
        safe_read -p "  DNS server(s) comma-separated [${def_dns}]: " dns_raw
        is_cancel "$dns_raw" && { log_warn "Cancelled."; return 0; }
        dns_raw="${dns_raw:-$def_dns}"
        if dns_norm=$(validate_and_normalize_dns "$dns_raw"); then
            break
        fi
        log_error "Invalid DNS list. Use valid IPv4 addresses separated by commas."
    done

    local domain dom_input
    while true; do
        safe_read -p "  Domain name ('-' to clear) [${cur_domain:-(none)}]: " dom_input
        is_cancel "$dom_input" && { log_warn "Cancelled."; return 0; }
        if [ -z "$dom_input" ]; then
            domain="$cur_domain"
            break
        elif [[ "$dom_input" == "-" || "${dom_input,,}" == "none" ]]; then
            domain=""
            break
        elif is_valid_domain "$dom_input"; then
            domain="$dom_input"
            break
        fi
        log_error "Invalid domain name format."
    done

    local valid_lt max_lt auth_input authoritative="$cur_auth"
    while true; do
        safe_read -p "  Valid lease lifetime in seconds [${cur_valid_lt}]: " valid_lt
        is_cancel "$valid_lt" && { log_warn "Cancelled."; return 0; }
        valid_lt="${valid_lt:-$cur_valid_lt}"
        is_valid_lease_time "$valid_lt" && break
        log_error "Lease lifetime must be between 60 and 31536000 seconds."
    done

    while true; do
        local def_max="$cur_max_lt"
        (( def_max < valid_lt )) && def_max=$(( valid_lt * 2 ))
        (( def_max > 31536000 )) && def_max=31536000
        safe_read -p "  Max lease lifetime in seconds [${def_max}]: " max_lt
        is_cancel "$max_lt" && { log_warn "Cancelled."; return 0; }
        max_lt="${max_lt:-$def_max}"
        if is_valid_lease_time "$max_lt" && (( max_lt >= valid_lt )); then
            break
        fi
        log_error "Max lifetime must be valid and >= valid lifetime ($valid_lt)."
    done

    local auth_prompt="[Y/n]"
    [[ "$cur_auth" == "false" ]] && auth_prompt="[y/N]"
    safe_read -p "  Authoritative server for this subnet? ${auth_prompt}: " auth_input
    is_cancel "$auth_input" && { log_warn "Cancelled."; return 0; }
    if [[ "${auth_input,,}" =~ ^(y|yes)$ ]]; then
        authoritative="true"
    elif [[ "${auth_input,,}" =~ ^(n|no)$ ]]; then
        authoritative="false"
    fi

    echo ""
    print_separator
    printf '%s\n' "  ${BOLD}Updated Subnet Summary (ID: ${target_id})${RESET}"
    print_separator
    printf "    %-20s : %s\n" "Subnet (CIDR)" "$cidr (was: $cur_cidr)"
    printf "    %-20s : %s - %s\n" "Primary Pool" "$pool_start" "$pool_end"
    printf "    %-20s : %s\n" "Gateway" "$gateway"
    printf "    %-20s : %s\n" "DNS Servers" "$dns_norm"
    printf "    %-20s : %s\n" "Domain Name" "${domain:-(none)}"
    printf "    %-20s : %ss (max: %ss)\n" "Lease Lifetime" "$valid_lt" "$max_lt"
    printf "    %-20s : %s\n" "Authoritative" "$authoritative"
    [ -n "$iface_add" ] && printf "    %-20s : +%s\n" "Add Interface" "$iface_add"
    print_separator

    safe_read -p "  Save changes to Subnet ID ${target_id}? [y/N]: " save_confirm
    if [[ ! "${save_confirm,,}" =~ ^(y|yes)$ ]]; then
        log_warn "Edit cancelled. No changes were made."
        return 0
    fi

    run_tx_with_recovery edit_kea_subnet_tx \
        "$target_id" "$iface_add" "$cidr" "$pool_start" "$pool_end" \
        "$gateway" "$dns_norm" "$domain" "$valid_lt" "$max_lt" "$authoritative"
}

prompt_delete_subnet() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Delete Kea DHCPv4 Subnet${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    ensure_runtime_tools || return 1

    local target_id=""
    select_subnet_id target_id "Enter Subnet ID to delete (or 'c' to cancel): " || return 0

    local clean_tmp total_subnets target_cidr res_count
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi
    total_subnets=$(jq -r '(.Dhcp4.subnet4 // []) | length' "$clean_tmp")
    target_cidr=$(jq -r --argjson id "$target_id" '.Dhcp4.subnet4[] | select(.id == $id) | .subnet // "-"' "$clean_tmp")
    res_count=$(jq -r --argjson id "$target_id" '.Dhcp4.subnet4[] | select(.id == $id) | ((.reservations // []) | length)' "$clean_tmp")
    rm -f "$clean_tmp"

    echo ""
    log_warn "You are about to delete Subnet ID ${BOLD}${target_id}${RESET} (${target_cidr})."
    (( res_count > 0 )) && log_warn "This subnet contains ${res_count} static host reservation(s) that will also be removed!"
    if (( total_subnets <= 1 )); then
        log_warn "This is the LAST remaining subnet. Deleting it leaves Kea with 0 active subnets."
    fi

    safe_read -p "  Confirm deletion of Subnet ID ${target_id} (${target_cidr})? [y/N]: " del_confirm
    if [[ ! "${del_confirm,,}" =~ ^(y|yes)$ ]]; then
        log_warn "Deletion cancelled. No changes were made."
        return 0
    fi

    run_tx_with_recovery delete_kea_subnet_tx "$target_id"
}

subnet_management_menu() {
    clear
    while true; do
        print_banner
        printf '%s\n' "  ${BOLD}Subnet Management (CRUD)${RESET}"
        print_separator
        echo "    1) Add Subnet (Replace / Append)"
        echo "    2) Edit Existing Subnet (by ID)"
        echo "    3) Delete Existing Subnet (by ID)"
        echo "    4) List Configured Subnets"
        echo "    0) Back to Main Menu"
        print_separator

        safe_read -p "  Select an option [0-4]: " sub_opt
        case "$sub_opt" in
            1) prompt_add_subnet; pause_and_clear "Press [Enter] to return to Subnet Management..." ;;
            2) prompt_edit_subnet; pause_and_clear "Press [Enter] to return to Subnet Management..." ;;
            3) prompt_delete_subnet; pause_and_clear "Press [Enter] to return to Subnet Management..." ;;
            4)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}Configured Subnets${RESET}"
                print_separator
                print_subnets_table || true
                pause_and_clear "Press [Enter] to return to Subnet Management..."
                ;;
            0|b|back|c|cancel|q)
                clear
                return 0
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                clear
                ;;
        esac
    done
}

# ----------------------------- Static Reservations CRUD -----------------------

prompt_add_reservation() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Add Static Host Reservation (MAC -> IP)${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    ensure_runtime_tools || return 1

    local subnet_id=""
    select_subnet_id subnet_id "Select Subnet ID for new reservation (or 'c' to cancel): " || return 0

    local clean_tmp subnet_cidr
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi
    subnet_cidr=$(jq -r --argjson sid "$subnet_id" '.Dhcp4.subnet4[] | select(.id == $sid) | .subnet // ""' "$clean_tmp")
    rm -f "$clean_tmp"

    echo ""
    log_info "Selected Subnet ID ${BOLD}${subnet_id}${RESET} (${subnet_cidr})"
    print_reservations_table "$subnet_id" || true
    echo ""

    # 1. MAC Address
    local mac_raw mac_norm
    while true; do
        safe_read -p "  Client MAC address (e.g. aa:bb:cc:dd:ee:ff): " mac_raw
        is_cancel "$mac_raw" && { log_warn "Cancelled."; return 0; }
        if mac_norm=$(normalize_mac "$mac_raw"); then
            break
        fi
        log_error "Invalid unicast MAC address (rejects multicast, broadcast, and all-zeros)."
    done

    # 2. Reserved IP Address
    local res_ip
    while true; do
        safe_read -p "  Static IPv4 address inside ${subnet_cidr}: " res_ip
        is_cancel "$res_ip" && { log_warn "Cancelled."; return 0; }
        if ! ip_is_usable_host_in_cidr "$res_ip" "$subnet_cidr"; then
            log_error "$res_ip is not a usable host address inside $subnet_cidr."
            continue
        fi
        check_reservation_conflicts "$KEA_CONF" "$subnet_id" "$mac_norm" "$res_ip"
        local cf_rc=$?
        if (( cf_rc == 1 )); then
            continue
        elif (( cf_rc == 2 )); then
            return 1
        fi
        if ip_in_subnet_pools "$KEA_CONF" "$subnet_id" "$res_ip"; then
            log_warn "Note: $res_ip falls inside a dynamic DHCP pool."
            log_warn "Kea supports in-pool reservations, though out-of-pool IPs are recommended."
        fi
        break
    done

    # 3. Optional Hostname
    local hostname
    while true; do
        safe_read -p "  Hostname (optional, Enter to skip): " hostname
        is_cancel "$hostname" && { log_warn "Cancelled."; return 0; }
        [ -z "$hostname" ] && break
        is_valid_hostname "$hostname" && break
        log_error "Invalid hostname (RFC 1123 alphanumeric and hyphens only)."
    done

    echo ""
    print_separator
    printf '%s\n' "  ${BOLD}New Static Reservation Summary${RESET}"
    print_separator
    printf "    %-18s : ID %s (%s)\n" "Subnet" "$subnet_id" "$subnet_cidr"
    printf "    %-18s : %s\n" "MAC Address" "$mac_norm"
    printf "    %-18s : %s\n" "Static IP" "$res_ip"
    printf "    %-18s : %s\n" "Hostname" "${hostname:-(none)}"
    print_separator

    safe_read -p "  Add this reservation now? [y/N]: " confirm
    if [[ ! "${confirm,,}" =~ ^(y|yes)$ ]]; then
        log_warn "Cancelled. No changes were made."
        return 0
    fi

    run_tx_with_recovery add_kea_reservation_tx "$subnet_id" "$mac_norm" "$res_ip" "$hostname"
}

prompt_edit_reservation() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Edit Static Host Reservation${RESET} ${DIM}(Enter = keep current, 'c' = cancel)${RESET}"
    print_separator

    ensure_runtime_tools || return 1

    local subnet_id=""
    select_subnet_id subnet_id "Select Subnet ID containing the reservation (or 'c' to cancel): " || return 0

    echo ""
    print_reservations_table "$subnet_id" || return 0
    echo ""

    local clean_tmp subnet_cidr
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi
    subnet_cidr=$(jq -r --argjson sid "$subnet_id" '.Dhcp4.subnet4[] | select(.id == $sid) | .subnet // ""' "$clean_tmp")

    local -a res_macs=() res_ips=() res_hosts=()
    while IFS=$'\t' read -r rmac rip rhost; do
        res_macs+=("$rmac")
        res_ips+=("$rip")
        res_hosts+=("$rhost")
    done < <(jq -r --argjson sid "$subnet_id" '
        .Dhcp4.subnet4[] | select(.id == $sid) | (.reservations // [])[] |
        [(.["hw-address"] // ""), (.["ip-address"] // ""), (.hostname // "")] | @tsv
    ' "$clean_tmp")
    rm -f "$clean_tmp"

    local pick
    while true; do
        safe_read -p "  Select reservation # to edit (1-${#res_macs[@]}, or 'c' to cancel): " pick
        is_cancel "$pick" && { log_warn "Cancelled."; return 0; }
        if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#res_macs[@]} )); then
            break
        fi
        log_error "Invalid selection."
    done

    local idx=$(( pick - 1 ))
    local old_mac="${res_macs[$idx]}" cur_ip="${res_ips[$idx]}" cur_host="${res_hosts[$idx]}"

    echo ""
    log_info "Editing reservation #${pick} in Subnet ID ${subnet_id} (${subnet_cidr})."
    print_separator

    # 1. MAC Address
    local mac_raw new_mac
    while true; do
        safe_read -p "  Client MAC address [${old_mac}]: " mac_raw
        is_cancel "$mac_raw" && { log_warn "Cancelled."; return 0; }
        mac_raw="${mac_raw:-$old_mac}"
        if new_mac=$(normalize_mac "$mac_raw"); then
            break
        fi
        log_error "Invalid unicast MAC address."
    done

    # 2. Static IP
    local new_ip
    while true; do
        safe_read -p "  Static IPv4 address [${cur_ip}]: " new_ip
        is_cancel "$new_ip" && { log_warn "Cancelled."; return 0; }
        new_ip="${new_ip:-$cur_ip}"
        if ! ip_is_usable_host_in_cidr "$new_ip" "$subnet_cidr"; then
            log_error "$new_ip is not a usable host address inside $subnet_cidr."
            continue
        fi
        check_reservation_conflicts "$KEA_CONF" "$subnet_id" "$new_mac" "$new_ip" "$old_mac"
        local cf_rc=$?
        if (( cf_rc == 1 )); then
            continue
        elif (( cf_rc == 2 )); then
            return 1
        fi
        if ip_in_subnet_pools "$KEA_CONF" "$subnet_id" "$new_ip"; then
            log_warn "Note: $new_ip falls inside a dynamic DHCP pool."
        fi
        break
    done

    # 3. Hostname
    local new_host host_input
    while true; do
        safe_read -p "  Hostname ('-' to clear) [${cur_host:-(none)}]: " host_input
        is_cancel "$host_input" && { log_warn "Cancelled."; return 0; }
        if [ -z "$host_input" ]; then
            new_host="$cur_host"
            break
        elif [[ "$host_input" == "-" || "${host_input,,}" == "none" ]]; then
            new_host=""
            break
        elif is_valid_hostname "$host_input"; then
            new_host="$host_input"
            break
        fi
        log_error "Invalid hostname format."
    done

    echo ""
    print_separator
    printf '%s\n' "  ${BOLD}Updated Static Reservation Summary${RESET}"
    print_separator
    printf "    %-18s : ID %s (%s)\n" "Subnet" "$subnet_id" "$subnet_cidr"
    printf "    %-18s : %s (was: %s)\n" "MAC Address" "$new_mac" "$old_mac"
    printf "    %-18s : %s (was: %s)\n" "Static IP" "$new_ip" "$cur_ip"
    printf "    %-18s : %s\n" "Hostname" "${new_host:-(none)}"
    print_separator

    safe_read -p "  Save changes to this reservation? [y/N]: " confirm
    if [[ ! "${confirm,,}" =~ ^(y|yes)$ ]]; then
        log_warn "Cancelled. No changes were made."
        return 0
    fi

    run_tx_with_recovery edit_kea_reservation_tx "$subnet_id" "$old_mac" "$new_mac" "$new_ip" "$new_host"
}

prompt_delete_reservation() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Delete Static Host Reservation${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    ensure_runtime_tools || return 1

    local subnet_id=""
    select_subnet_id subnet_id "Select Subnet ID containing the reservation (or 'c' to cancel): " || return 0

    echo ""
    print_reservations_table "$subnet_id" || return 0
    echo ""

    local clean_tmp
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    local -a res_macs=() res_ips=() res_hosts=()
    while IFS=$'\t' read -r rmac rip rhost; do
        res_macs+=("$rmac")
        res_ips+=("$rip")
        res_hosts+=("$rhost")
    done < <(jq -r --argjson sid "$subnet_id" '
        .Dhcp4.subnet4[] | select(.id == $sid) | (.reservations // [])[] |
        [(.["hw-address"] // ""), (.["ip-address"] // ""), (.hostname // "-")] | @tsv
    ' "$clean_tmp")
    rm -f "$clean_tmp"

    local pick
    while true; do
        safe_read -p "  Select reservation # to delete (1-${#res_macs[@]}, or 'c' to cancel): " pick
        is_cancel "$pick" && { log_warn "Cancelled."; return 0; }
        if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#res_macs[@]} )); then
            break
        fi
        log_error "Invalid selection."
    done

    local idx=$(( pick - 1 ))
    local del_mac="${res_macs[$idx]}" del_ip="${res_ips[$idx]}" del_host="${res_hosts[$idx]}"

    echo ""
    log_warn "You are about to delete static reservation: ${BOLD}${del_mac}${RESET} -> ${BOLD}${del_ip}${RESET} (${del_host})"
    safe_read -p "  Confirm deletion? [y/N]: " confirm
    if [[ ! "${confirm,,}" =~ ^(y|yes)$ ]]; then
        log_warn "Deletion cancelled. No changes were made."
        return 0
    fi

    run_tx_with_recovery delete_kea_reservation_tx "$subnet_id" "$del_mac"
}

reservations_management_menu() {
    clear
    while true; do
        print_banner
        printf '%s\n' "  ${BOLD}Static Host Reservations Management (MAC -> IP CRUD)${RESET}"
        print_separator
        echo "    1) Add Static Reservation (Manual)"
        echo "    2) Convert Active Lease to Static Reservation"
        echo "    3) Edit Static Reservation"
        echo "    4) Delete Static Reservation"
        echo "    5) List All Static Reservations"
        echo "    0) Back to Main Menu"
        print_separator

        safe_read -p "  Select an option [0-5]: " res_opt
        case "$res_opt" in
            1) prompt_add_reservation; pause_and_clear "Press [Enter] to return to Reservations Menu..." ;;
            2) prompt_convert_lease_to_reservation; pause_and_clear "Press [Enter] to return to Reservations Menu..." ;;
            3) prompt_edit_reservation; pause_and_clear "Press [Enter] to return to Reservations Menu..." ;;
            4) prompt_delete_reservation; pause_and_clear "Press [Enter] to return to Reservations Menu..." ;;
            5)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}All Static Host Reservations${RESET}"
                print_separator
                print_reservations_table || true
                pause_and_clear "Press [Enter] to return to Reservations Menu..."
                ;;
            0|b|back|c|cancel|q)
                clear
                return 0
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                clear
                ;;
        esac
    done
}

# ----------------------------- Listening Interfaces Management ----------------

prompt_add_interface() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Add Listening Interface${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    ensure_runtime_tools || return 1
    if [ ! -f "$KEA_CONF" ]; then
        log_error "Configuration file $KEA_CONF does not exist yet. Add a subnet first."
        return 0
    fi

    print_configured_interfaces || true
    echo ""
    list_network_interfaces

    local clean_tmp iface
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    while true; do
        safe_read -p "  Interface name to add (e.g. eth1, ens19): " iface
        if is_cancel "$iface"; then
            rm -f "$clean_tmp"
            log_warn "Cancelled."
            return 0
        fi
        if ! is_valid_interface "$iface"; then
            log_error "Invalid or non-existent OS interface (loopback 'lo' is not allowed)."
            continue
        fi
        if jq -e --arg iface "$iface" 'any(.Dhcp4["interfaces-config"].interfaces[]?; . == $iface)' "$clean_tmp" >/dev/null 2>&1; then
            log_error "Interface '$iface' is already configured in Kea."
            continue
        fi
        break
    done
    rm -f "$clean_tmp"

    local has_ipv4
    has_ipv4=$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '{print $4}' | paste -sd ", " -)
    if [ -z "$has_ipv4" ]; then
        log_warn "Interface '$iface' currently has no IPv4 address assigned."
    else
        log_info "Interface '$iface' IPv4 address(es): $has_ipv4"
    fi

    safe_read -p "  Add '$iface' to Kea listening interfaces? [y/N]: " confirm
    if [[ ! "${confirm,,}" =~ ^(y|yes)$ ]]; then
        log_warn "Cancelled. No changes were made."
        return 0
    fi

    run_tx_with_recovery add_kea_interface_tx "$iface"
}

prompt_remove_interface() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Remove Listening Interface${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    ensure_runtime_tools || return 1
    print_configured_interfaces || return 0
    echo ""

    local clean_tmp
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    local -a ifaces=()
    mapfile -t ifaces < <(jq -r '.Dhcp4["interfaces-config"].interfaces[]? // empty' "$clean_tmp")

    local pick
    while true; do
        safe_read -p "  Select interface # to remove (1-${#ifaces[@]}, or 'c' to cancel): " pick
        if is_cancel "$pick"; then
            rm -f "$clean_tmp"
            log_warn "Cancelled."
            return 0
        fi
        if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#ifaces[@]} )); then
            break
        fi
        log_error "Invalid selection."
    done

    local target_iface="${ifaces[$(( pick - 1 ))]}"
    local dev_name="${target_iface%%/*}"

    # Check if any configured subnet matches an IP on the interface being removed
    local matched_subnets="" scidr snet spre smask
    if is_valid_interface_name "$dev_name" && [ -e "/sys/class/net/$dev_name" ]; then
        while IFS= read -r scidr; do
            [ -z "$scidr" ] && continue
            snet="${scidr%/*}"
            spre="${scidr#*/}"
            smask=$(cidr_to_netmask "$spre" 2>/dev/null) || continue
            if interface_has_ip_in_subnet "$dev_name" "$snet" "$smask"; then
                matched_subnets+="${matched_subnets:+, }${scidr}"
            fi
        done < <(jq -r '.Dhcp4.subnet4[]?.subnet // empty' "$clean_tmp")
    fi
    rm -f "$clean_tmp"

    echo ""
    log_warn "You are about to remove listening interface: ${BOLD}${target_iface}${RESET}"
    [ -n "$matched_subnets" ] && log_warn "Active subnet(s) bound to this interface's IP: ${matched_subnets}"
    if (( ${#ifaces[@]} <= 1 )); then
        log_warn "This is the LAST listening interface! Removing it will stop Kea from serving DHCP requests."
    fi

    safe_read -p "  Confirm removal of interface '${target_iface}'? [y/N]: " confirm
    if [[ ! "${confirm,,}" =~ ^(y|yes)$ ]]; then
        log_warn "Removal cancelled. No changes were made."
        return 0
    fi

    run_tx_with_recovery remove_kea_interface_tx "$target_iface"
}

interface_management_menu() {
    clear
    while true; do
        print_banner
        printf '%s\n' "  ${BOLD}Listening Interface Management${RESET}"
        print_separator
        echo "    1) View Configured & OS Interfaces"
        echo "    2) Add Listening Interface"
        echo "    3) Remove Listening Interface"
        echo "    0) Back to Main Menu"
        print_separator

        safe_read -p "  Select an option [0-3]: " if_opt
        case "$if_opt" in
            1)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}Configured Kea Listening Interfaces${RESET}"
                print_separator
                print_configured_interfaces || true
                echo ""
                print_separator
                list_network_interfaces
                pause_and_clear "Press [Enter] to return to Interface Management..."
                ;;
            2) prompt_add_interface; pause_and_clear "Press [Enter] to return to Interface Management..." ;;
            3) prompt_remove_interface; pause_and_clear "Press [Enter] to return to Interface Management..." ;;
            0|b|back|c|cancel|q)
                clear
                return 0
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                clear
                ;;
        esac
    done
}

# ----------------------------- Lease Viewer & Pool Utilization ----------------

format_epoch_local() {
    local epoch="$1"
    if [[ "$epoch" =~ ^[0-9]+$ ]] && (( epoch > 0 )); then
        date -d "@${epoch}" '+%Y-%m-%d %H:%M' 2>/dev/null || printf '%s' "$epoch"
    else
        printf '%s' "-"
    fi
}

format_remaining_duration() {
    local expire="$1" now="$2"
    if ! [[ "$expire" =~ ^[0-9]+$ ]] || (( expire <= 0 )); then
        printf '%s' "-"
        return
    fi
    local diff=$(( expire - now ))
    if (( diff <= 0 )); then
        printf '%s' "expired"
        return
    fi
    local d=$(( diff / 86400 ))
    local h=$(( (diff % 86400) / 3600 ))
    local m=$(( (diff % 3600) / 60 ))
    local s=$(( diff % 60 ))
    if (( d > 0 )); then
        printf '%dd %dh' "$d" "$h"
    elif (( h > 0 )); then
        printf '%dh %dm' "$h" "$m"
    elif (( m > 0 )); then
        printf '%dm' "$m"
    else
        printf '%ds' "$s"
    fi
}

# Parses Kea memfile CSV (append-only journal): keeps latest record per IP.
# Usage: parse_leases_tsv [active|all]
# Output TSV: ip  mac  subnet_id  valid_lifetime  expire_epoch  hostname  status
parse_leases_tsv() {
    local mode="${1:-active}"
    [ -f "$LEASE_FILE" ] || return 1

    local now
    now=$(date +%s)

    LC_ALL=C awk -F',' -v now="$now" -v mode="$mode" '
        function clean_field(s) {
            gsub(/^[ \t\r\n"]+|[ \t\r\n"]+$/, "", s)
            gsub(/\033\[[0-9;?]*[ -\/]*[@-~]/, "", s)
            gsub(/\033\][^\007\033]*(\007|\033\\)/, "", s)
            gsub(/[[:cntrl:]]/, "", s)
            return s
        }
        NR == 1 {
            c_addr=1; c_hw=2; c_vlt=4; c_exp=5; c_sid=6; c_host=9; c_state=10
            for (i=1; i<=NF; i++) {
                h = clean_field(tolower($i))
                if (h == "address")             c_addr = i
                else if (h == "hwaddr")         c_hw = i
                else if (h == "valid_lifetime") c_vlt = i
                else if (h == "expire")         c_exp = i
                else if (h == "subnet_id")      c_sid = i
                else if (h == "hostname")       c_host = i
                else if (h == "state")          c_state = i
            }
            next
        }
        {
            addr = clean_field($c_addr)
            if (addr == "") next
            hw    = clean_field($c_hw)
            vlt   = clean_field($c_vlt)
            exp_t = clean_field($c_exp)
            sid   = clean_field($c_sid)
            host  = clean_field($c_host)
            st    = (c_state <= NF) ? clean_field($c_state) : "0"
            if (st == "") st = "0"

            if (!(addr in seen)) {
                order[++n] = addr
                seen[addr] = 1
            }
            l_hw[addr]   = hw
            l_vlt[addr]  = vlt + 0
            l_exp[addr]  = exp_t + 0
            l_sid[addr]  = sid
            l_host[addr] = host
            l_st[addr]   = st + 0
        }
        END {
            for (i=1; i<=n; i++) {
                a = order[i]
                status = "active"
                if (l_st[a] == 1) {
                    status = "declined"
                } else if (l_st[a] == 2) {
                    status = "reclaimed"
                } else if (l_vlt[a] <= 0 || l_exp[a] <= 0) {
                    status = "released"
                } else if (l_exp[a] <= now) {
                    status = "expired"
                }

                if (mode == "active" && status != "active") continue
                printf "%s\t%s\t%s\t%d\t%d\t%s\t%s\n", \
                    a, (l_hw[a] != "" ? l_hw[a] : "-"), \
                    (l_sid[a] != "" ? l_sid[a] : "-"), \
                    l_vlt[a], l_exp[a], \
                    (l_host[a] != "" ? l_host[a] : "-"), status
            }
        }
    ' "$LEASE_FILE" | sort -t$'\t' -k3,3n -k1,1V
}

# Usage: print_leases_table [active|all] [search_query] [filter_subnet_id]
print_leases_table() {
    local mode="${1:-active}" query="${2:-}" filter_sid="${3:-}"
    local query_lc="${query,,}"

    if [ ! -f "$LEASE_FILE" ]; then
        log_info "Lease file not found: $LEASE_FILE"
        return 1
    fi

    # Load existing reservations for [RES] marker
    local -A reserved_macs=() reserved_ips=()
    if [ -f "$KEA_CONF" ] && command -v jq >/dev/null 2>&1; then
        local clean_tmp
        clean_tmp=$(make_temp_file) || clean_tmp=""
        if [ -n "$clean_tmp" ] && normalize_kea_json "$KEA_CONF" "$clean_tmp" 2>/dev/null; then
            local r_sid r_mac r_ip
            while IFS=$'\t' read -r r_sid r_mac r_ip; do
                [ -n "$r_mac" ] && reserved_macs["${r_sid}|${r_mac,,}"]=1
                [ -n "$r_ip" ] && reserved_ips["${r_sid}|${r_ip}"]=1
            done < <(jq -r '
                .Dhcp4.subnet4[]? | .id as $sid | (.reservations // [])[] |
                [($sid | tostring), (.["hw-address"] // ""), (.["ip-address"] // "")] | @tsv
            ' "$clean_tmp" 2>/dev/null)
        fi
        [ -n "$clean_tmp" ] && rm -f "$clean_tmp"
    fi

    local now count=0
    now=$(date +%s)
    local -a rows=()
    local ip mac sid vlt exp host status

    while IFS=$'\t' read -r ip mac sid vlt exp host status; do
        [ -z "$ip" ] && continue
        if [ -n "$filter_sid" ] && [[ "$sid" != "$filter_sid" ]]; then
            continue
        fi
        if [ -n "$query_lc" ]; then
            if [[ "${ip,,}" != *"$query_lc"* && "${mac,,}" != *"$query_lc"* && "${host,,}" != *"$query_lc"* ]]; then
                continue
            fi
        fi
        rows+=("${ip}"$'\t'"${mac}"$'\t'"${sid}"$'\t'"${vlt}"$'\t'"${exp}"$'\t'"${host}"$'\t'"${status}")
        ((++count))
    done < <(parse_leases_tsv "$mode")

    if (( count == 0 )); then
        if [ -n "$query" ] || [ -n "$filter_sid" ]; then
            log_info "No matching leases found."
        elif [[ "$mode" == "active" ]]; then
            log_info "No active leases recorded."
        else
            log_info "No lease records found in $LEASE_FILE."
        fi
        return 1
    fi

    printf "    ${BOLD}%-4s %-16s %-18s %-6s %-25s %-18s %s${RESET}\n" "#" "IP ADDRESS" "MAC ADDRESS" "SUBID" "EXPIRES (REMAINING)" "HOSTNAME" "STATE"
    print_separator

    local idx=1 row exp_str rem_str exp_col res_tag st_badge
    for row in "${rows[@]}"; do
        IFS=$'\t' read -r ip mac sid vlt exp host status <<< "$row"
        exp_str=$(format_epoch_local "$exp")
        rem_str=$(format_remaining_duration "$exp" "$now")
        exp_col="${exp_str} (${rem_str})"

        res_tag=""
        if [[ -n "${reserved_macs["${sid}|${mac,,}"]:-}" || -n "${reserved_ips["${sid}|${ip}"]:-}" ]]; then
            res_tag=" ${CYAN}[RES]${RESET}"
        fi

        case "$status" in
            active)   st_badge="${GREEN}${status}${RESET}${res_tag}" ;;
            expired)  st_badge="${YELLOW}${status}${RESET}${res_tag}" ;;
            declined) st_badge="${RED}${status}${RESET}${res_tag}" ;;
            *)        st_badge="${DIM}${status}${RESET}${res_tag}" ;;
        esac

        printf "    %-4d %-16s %-18s %-6s %-25s %-18s %s\n" "$idx" "$ip" "$mac" "$sid" "$exp_col" "${host:0:18}" "$st_badge"
        ((++idx))
    done

    echo ""
    local safe_query=""
    [ -n "$query" ] && safe_query=$(sanitize_terminal_text "$query")
    log_info "Showing ${count} lease(s) (Mode: ${mode}${filter_sid:+, Subnet ID: $filter_sid}${safe_query:+, Filter: '$safe_query'})."
    return 0
}

print_pool_utilization() {
    if [ ! -f "$KEA_CONF" ]; then
        log_warn "Configuration file not found: $KEA_CONF"
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        log_warn "jq is required to calculate pool utilization."
        return 1
    fi

    local clean_tmp
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    local count
    count=$(jq -r '(.Dhcp4.subnet4 // []) | length' "$clean_tmp" 2>/dev/null || echo 0)
    if (( count == 0 )); then
        log_warn "No subnets configured in $KEA_CONF."
        rm -f "$clean_tmp"
        return 1
    fi

    # Collect active leases once
    local -a active_ips=() active_sids=()
    local ip mac sid vlt exp host status
    if [ -f "$LEASE_FILE" ]; then
        while IFS=$'\t' read -r ip mac sid vlt exp host status; do
            [ -z "$ip" ] && continue
            active_ips+=("$ip")
            active_sids+=("$sid")
        done < <(parse_leases_tsv "active")
    fi

    printf "    ${BOLD}%-6s %-18s %-10s %-12s %-12s %s${RESET}\n" "SUBID" "SUBNET" "POOL CAP" "IN-POOL ACT" "TOTAL ACT" "UTILIZATION"
    print_separator

    local scidr pools_joined pool_item p_start p_end p_net p_pre p_mask s_int e_int
    while IFS=$'\t' read -r sid scidr pools_joined; do
        local capacity=0 in_pool_active=0 total_active=0
        local -a p_starts=() p_ends=()

        if [ -n "$pools_joined" ]; then
            local -a pool_list=()
            IFS='|' read -ra pool_list <<< "$pools_joined"
            for pool_item in "${pool_list[@]}"; do
                pool_item=$(trim_ws "$pool_item")
                [ -z "$pool_item" ] && continue
                if [[ "$pool_item" == *-* ]]; then
                    p_start=$(trim_ws "${pool_item%-*}")
                    p_end=$(trim_ws "${pool_item#*-}")
                    if is_valid_ipv4 "$p_start" && is_valid_ipv4 "$p_end"; then
                        s_int=$(ipv4_to_int "$p_start")
                        e_int=$(ipv4_to_int "$p_end")
                        if (( e_int >= s_int )); then
                            capacity=$(( capacity + (e_int - s_int + 1) ))
                            p_starts+=("$s_int")
                            p_ends+=("$e_int")
                        fi
                    fi
                elif [[ "$pool_item" == */* ]]; then
                    p_net="${pool_item%/*}"
                    p_pre="${pool_item#*/}"
                    if p_mask=$(cidr_to_netmask "$p_pre" 2>/dev/null); then
                        s_int=$(ipv4_to_int "$p_net")
                        e_int=$(ipv4_to_int "$(compute_broadcast "$p_net" "$p_mask")")
                        if (( e_int >= s_int )); then
                            capacity=$(( capacity + (e_int - s_int + 1) ))
                            p_starts+=("$s_int")
                            p_ends+=("$e_int")
                        fi
                    fi
                fi
            done
        fi

        local i j lip_int
        if (( ${#active_ips[@]} > 0 )); then
            for (( i=0; i<${#active_ips[@]}; i++ )); do
                [[ "${active_sids[$i]}" == "$sid" ]] || continue
                ((++total_active))
                if (( ${#p_starts[@]} > 0 )) && is_valid_ipv4 "${active_ips[$i]}"; then
                    lip_int=$(ipv4_to_int "${active_ips[$i]}")
                    for (( j=0; j<${#p_starts[@]}; j++ )); do
                        if (( lip_int >= p_starts[j] && lip_int <= p_ends[j] )); then
                            ((++in_pool_active))
                            break
                        fi
                    done
                fi
            done
        fi

        local pct=0 pct_badge
        if (( capacity > 0 )); then
            pct=$(( (in_pool_active * 100) / capacity ))
            if (( pct >= 90 )); then
                pct_badge="${RED}${BOLD}${pct}% (CRITICAL)${RESET}"
            elif (( pct >= 75 )); then
                pct_badge="${YELLOW}${BOLD}${pct}% (HIGH)${RESET}"
            else
                pct_badge="${GREEN}${pct}%${RESET}"
            fi
        else
            pct_badge="${DIM}N/A (no pool)${RESET}"
        fi

        printf "    %-6s %-18s %-10d %-12d %-12d %s\n" "$sid" "$scidr" "$capacity" "$in_pool_active" "$total_active" "$pct_badge"
    done < <(jq -r '
        .Dhcp4.subnet4[] |
        [
            (.id | tostring),
            (.subnet // "-"),
            ((.pools // []) | map(.pool // empty) | join("|"))
        ] | @tsv
    ' "$clean_tmp" 2>/dev/null)

    rm -f "$clean_tmp"
    return 0
}

prompt_convert_lease_to_reservation() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Convert Active Lease to Static Reservation${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    ensure_runtime_tools || return 1
    if [ ! -f "$KEA_CONF" ]; then
        log_error "Configuration file $KEA_CONF does not exist yet. Add a subnet first."
        return 0
    fi
    if [ ! -f "$LEASE_FILE" ]; then
        log_warn "Lease file not found: $LEASE_FILE"
        return 0
    fi

    local -a l_ips=() l_macs=() l_sids=() l_exps=() l_hosts=()
    local ip mac sid vlt exp host status
    while IFS=$'\t' read -r ip mac sid vlt exp host status; do
        [ -z "$ip" ] && continue
        l_ips+=("$ip")
        l_macs+=("$mac")
        l_sids+=("$sid")
        l_exps+=("$exp")
        l_hosts+=("$host")
    done < <(parse_leases_tsv "active")

    if (( ${#l_ips[@]} == 0 )); then
        log_warn "No active leases available to convert."
        return 0
    fi

    print_leases_table "active" || return 0
    echo ""

    local pick
    while true; do
        safe_read -p "  Select active lease # to convert (1-${#l_ips[@]}, or 'c' to cancel): " pick
        is_cancel "$pick" && { log_warn "Cancelled."; return 0; }
        if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#l_ips[@]} )); then
            break
        fi
        log_error "Invalid selection."
    done

    local idx=$(( pick - 1 ))
    local sel_ip="${l_ips[$idx]}"
    local sel_mac="${l_macs[$idx]}"
    local subnet_id="${l_sids[$idx]}"
    local sel_host="${l_hosts[$idx]}"
    [[ "$sel_host" == "-" ]] && sel_host=""
    sel_host="${sel_host%.}"

    local mac_norm
    if ! mac_norm=$(normalize_mac "$sel_mac"); then
        log_error "Lease MAC address '$sel_mac' is invalid or not a unicast client MAC."
        return 1
    fi

    local clean_tmp subnet_cidr="" existing_mac_ip=""
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp"; then
        rm -f "$clean_tmp"
        return 1
    fi

    if [[ "$subnet_id" =~ ^[0-9]+$ ]]; then
        subnet_cidr=$(jq -r --argjson sid "$subnet_id" '.Dhcp4.subnet4[]? | select(.id == $sid) | .subnet // ""' "$clean_tmp")
    fi

    if [ -z "$subnet_cidr" ]; then
        log_warn "Lease subnet_id ('$subnet_id') was not found in $KEA_CONF. Please choose target subnet."
        rm -f "$clean_tmp"
        select_subnet_id subnet_id "Select Subnet ID for reservation (or 'c' to cancel): " || return 0
        clean_tmp=$(make_temp_file) || return 1
        normalize_kea_json "$KEA_CONF" "$clean_tmp" || { rm -f "$clean_tmp"; return 1; }
        subnet_cidr=$(jq -r --argjson sid "$subnet_id" '.Dhcp4.subnet4[]? | select(.id == $sid) | .subnet // ""' "$clean_tmp")
    fi

    # Pre-check if this MAC already has a reservation in target subnet
    existing_mac_ip=$(jq -r --argjson sid "$subnet_id" --arg mac "${mac_norm,,}" '
        .Dhcp4.subnet4[]? | select(.id == $sid) | (.reservations // [])[] |
        select((.["hw-address"] // "" | ascii_downcase) == $mac) |
        .["ip-address"] // "unknown"
    ' "$clean_tmp" 2>/dev/null | head -n 1)
    rm -f "$clean_tmp"

    if [ -n "$existing_mac_ip" ]; then
        log_warn "MAC ${mac_norm} already has a static reservation in Subnet ID ${subnet_id} (-> ${existing_mac_ip})."
        log_info "Use 'Edit Static Reservation' in Reservations Management to modify it."
        return 0
    fi

    echo ""
    log_info "Converting lease: MAC ${BOLD}${mac_norm}${RESET} (current IP: ${sel_ip}) in Subnet ID ${subnet_id} (${subnet_cidr})"
    print_separator

    local res_ip
    while true; do
        safe_read -p "  Static IPv4 address inside ${subnet_cidr} [${sel_ip}]: " res_ip
        is_cancel "$res_ip" && { log_warn "Cancelled."; return 0; }
        res_ip="${res_ip:-$sel_ip}"
        if ! ip_is_usable_host_in_cidr "$res_ip" "$subnet_cidr"; then
            log_error "$res_ip is not a usable host address inside $subnet_cidr."
            continue
        fi
        check_reservation_conflicts "$KEA_CONF" "$subnet_id" "$mac_norm" "$res_ip"
        local cf_rc=$?
        if (( cf_rc == 1 )); then
            continue
        elif (( cf_rc == 2 )); then
            return 1
        fi
        if ip_in_subnet_pools "$KEA_CONF" "$subnet_id" "$res_ip"; then
            log_warn "Note: $res_ip falls inside a dynamic DHCP pool."
            log_warn "Kea supports in-pool reservations, though an out-of-pool IP is recommended."
        fi
        break
    done

    local def_host=""
    if [ -n "$sel_host" ] && is_valid_hostname "$sel_host"; then
        def_host="$sel_host"
    fi

    local hostname host_input
    while true; do
        safe_read -p "  Hostname ('-' to clear) [${def_host:-(none)}]: " host_input
        is_cancel "$host_input" && { log_warn "Cancelled."; return 0; }
        if [ -z "$host_input" ]; then
            hostname="$def_host"
            break
        elif [[ "$host_input" == "-" || "${host_input,,}" == "none" ]]; then
            hostname=""
            break
        elif is_valid_hostname "$host_input"; then
            hostname="$host_input"
            break
        fi
        log_error "Invalid hostname (RFC 1123 alphanumeric and hyphens only)."
    done

    echo ""
    print_separator
    printf '%s\n' "  ${BOLD}Convert Lease -> Static Reservation Summary${RESET}"
    print_separator
    printf "    %-18s : ID %s (%s)\n" "Subnet" "$subnet_id" "$subnet_cidr"
    printf "    %-18s : %s\n" "MAC Address" "$mac_norm"
    printf "    %-18s : %s\n" "Static IP" "$res_ip"
    printf "    %-18s : %s\n" "Hostname" "${hostname:-(none)}"
    print_separator

    safe_read -p "  Save this static reservation now? [y/N]: " confirm
    if [[ ! "${confirm,,}" =~ ^(y|yes)$ ]]; then
        log_warn "Cancelled. No changes were made."
        return 0
    fi

    run_tx_with_recovery add_kea_reservation_tx "$subnet_id" "$mac_norm" "$res_ip" "$hostname"
}

lease_viewer_menu() {
    clear
    while true; do
        print_banner
        printf '%s\n' "  ${BOLD}Lease Viewer, Search & Pool Utilization${RESET}"
        print_separator
        echo "    1) Full Overview (Subnets, Reservations, Utilization & Active Leases)"
        echo "    2) View All Active Leases (Formatted & Remaining Time)"
        echo "    3) Search Leases (by IP, MAC, or Hostname)"
        echo "    4) Filter Active Leases by Subnet ID"
        echo "    5) Pool Utilization Report per Subnet"
        echo "    6) View All Lease Records (Active / Expired / Declined / Released)"
        echo "    7) Convert Active Lease to Static Reservation"
        echo "    0) Back to Main Menu"
        print_separator

        safe_read -p "  Select an option [0-7]: " lv_opt
        case "$lv_opt" in
            1)
                view_overview_and_leases
                pause_and_clear "Press [Enter] to return to Lease Viewer..."
                ;;
            2)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}Active DHCPv4 Leases${RESET}"
                print_separator
                print_leases_table "active" || true
                pause_and_clear "Press [Enter] to return to Lease Viewer..."
                ;;
            3)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}Search DHCPv4 Leases${RESET} ${DIM}(type 'c' to cancel)${RESET}"
                print_separator
                safe_read -p "  Search keyword (IP, MAC, or Hostname): " search_q
                search_q=$(trim_ws "$search_q")
                if ! is_cancel "$search_q" && [ -n "$search_q" ]; then
                    safe_read -p "  Include expired/declined leases? [y/N]: " inc_all
                    local s_mode="active"
                    [[ "${inc_all,,}" =~ ^(y|yes)$ ]] && s_mode="all"
                    echo ""
                    print_leases_table "$s_mode" "$search_q" || true
                fi
                pause_and_clear "Press [Enter] to return to Lease Viewer..."
                ;;
            4)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}Filter Active Leases by Subnet ID${RESET}"
                print_separator
                local f_sid=""
                if select_subnet_id f_sid "Select Subnet ID to filter (or 'c' to cancel): "; then
                    echo ""
                    print_leases_table "active" "" "$f_sid" || true
                fi
                pause_and_clear "Press [Enter] to return to Lease Viewer..."
                ;;
            5)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}DHCPv4 Pool Utilization Report${RESET}"
                print_separator
                print_pool_utilization || true
                pause_and_clear "Press [Enter] to return to Lease Viewer..."
                ;;
            6)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}All Lease Records (${LEASE_FILE})${RESET}"
                print_separator
                print_leases_table "all" || true
                pause_and_clear "Press [Enter] to return to Lease Viewer..."
                ;;
            7)
                prompt_convert_lease_to_reservation
                pause_and_clear "Press [Enter] to return to Lease Viewer..."
                ;;
            0|b|back|c|cancel|q)
                clear
                return 0
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                clear
                ;;
        esac
    done
}

# ----------------------------- Overview, Diagnostics & Rollback ---------------

view_overview_and_leases() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Subnets, Pool Utilization, Static Reservations & Active Leases${RESET}"
    print_separator

    print_subnets_table || true

    echo ""
    print_separator
    printf '%s\n' "  ${BOLD}Pool Utilization:${RESET}"
    print_pool_utilization || true

    echo ""
    print_separator
    printf '%s\n' "  ${BOLD}Static Host Reservations:${RESET}"
    print_reservations_table || true

    echo ""
    print_separator
    printf '%s\n' "  ${BOLD}Active Leases (${LEASE_FILE}):${RESET}"
    print_leases_table "active" || true
}

debug_and_validate() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Validation, Diagnostics & Security Audit${RESET}"
    print_separator

    log_info "OS       : $DISTRO_NAME (Family: $DISTRO_FAMILY, PkgMgr: $PKG_MGR)"
    log_info "Service  : $KEA_SVC (User: $KEA_USER, Group: $KEA_GROUP)"
    log_info "Config   : $KEA_CONF"

    if [ -f "$KEA_CONF" ]; then
        local perms mode_oct conf_dir conf_dir_mode
        perms=$(stat -c '%a %U:%G' -- "$KEA_CONF" 2>/dev/null || echo "unknown")
        mode_oct=$(stat -c '%a' -- "$KEA_CONF" 2>/dev/null || echo "")
        log_info "Perms    : $perms"
        if [[ "$mode_oct" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode_oct & 0027) != 0 )); then
            log_warn "Config permissions ($mode_oct) are overly permissive; recommended: 640 (root:${KEA_GROUP})."
        fi
        conf_dir=$(dirname "$KEA_CONF")
        conf_dir_mode=$(stat -c '%a' -- "$conf_dir" 2>/dev/null || echo "")
        if [[ "$conf_dir_mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$conf_dir_mode & 0027) != 0 )); then
            log_warn "Config directory ($conf_dir) permissions ($conf_dir_mode) are overly permissive; recommended: 750."
        fi
        if validate_kea_config "$KEA_CONF"; then
            log_success "kea-dhcp4 -t passed."
        fi

        # Warn if wildcard listening interface '*' is configured
        if command -v jq >/dev/null 2>&1; then
            local clean_tmp
            clean_tmp=$(make_temp_file) || clean_tmp=""
            if [ -n "$clean_tmp" ] && normalize_kea_json "$KEA_CONF" "$clean_tmp" 2>/dev/null; then
                if jq -e 'any(.Dhcp4["interfaces-config"].interfaces[]?; . == "*")' "$clean_tmp" >/dev/null 2>&1; then
                    log_warn "Security notice: wildcard '*' is configured in interfaces-config; bind explicit LAN interfaces instead."
                fi
            fi
            [ -n "$clean_tmp" ] && rm -f -- "$clean_tmp"
        fi
    else
        log_warn "Config file does not exist yet."
    fi

    print_separator
    printf '%s\n' "  ${BOLD}Security Hardening Audit:${RESET}"
    local lease_dir lease_mode bkp_mode audit_mode
    lease_dir=$(dirname "$LEASE_FILE")
    if [ -d "$lease_dir" ]; then
        lease_mode=$(stat -c '%a' -- "$lease_dir" 2>/dev/null || echo "")
        if [[ "$lease_mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$lease_mode & 0007) != 0 )); then
            log_warn "Lease directory ($lease_dir) is world-accessible (mode $lease_mode); recommended: 770 or 750."
        else
            log_success "LeaseDir : ${lease_dir} (mode ${lease_mode:-unknown})"
        fi
    fi
    if [ -f "$LEASE_FILE" ]; then
        local lease_owner
        lease_owner=$(stat -c '%U:%G' -- "$LEASE_FILE" 2>/dev/null || echo "unknown")
        if [[ "$lease_owner" != "${KEA_USER}:${KEA_GROUP}" ]]; then
            log_warn "LeaseFile: ${LEASE_FILE} owned by ${lease_owner}; expected ${KEA_USER}:${KEA_GROUP} (daemon cannot write it)."
        else
            log_success "LeaseFile: ${LEASE_FILE} (owner ${lease_owner})"
        fi
    fi
    if [ -d "$BACKUP_DIR" ]; then
        bkp_mode=$(stat -c '%a' -- "$BACKUP_DIR" 2>/dev/null || echo "")
        if [[ "$bkp_mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$bkp_mode & 0077) != 0 )); then
            log_warn "Backup directory ($BACKUP_DIR) permissions ($bkp_mode) should be restricted to 700."
        else
            log_success "BackupDir: ${BACKUP_DIR} (mode ${bkp_mode:-unknown})"
        fi

        local bkp_file b_ok=0 b_legacy=0 b_bad=0 v_rc=0
        while IFS= read -r bkp_file; do
            [ -f "$bkp_file" ] || continue
            v_rc=0
            verify_backup_integrity "$bkp_file" || v_rc=$?
            case "$v_rc" in
                0) ((++b_ok)) ;;
                2) ((++b_legacy)) ;;
                *) ((++b_bad)) ;;
            esac
        done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'kea-dhcp4.conf.*.bak' 2>/dev/null)
        if (( b_bad > 0 )); then
            log_warn "Backups  : ${b_ok} verified, ${b_legacy} legacy, ${b_bad} FAILED integrity/permission check!"
        elif (( b_ok + b_legacy > 0 )); then
            log_info "Backups  : ${b_ok} SHA-256 verified, ${b_legacy} legacy (no sidecar)."
        fi
    fi
    if [ -f "$AUDIT_LOG_PATH" ]; then
        audit_mode=$(stat -c '%a' -- "$AUDIT_LOG_PATH" 2>/dev/null || echo "")
        if [[ "$audit_mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$audit_mode & 0077) != 0 )); then
            log_warn "AuditLog : ${AUDIT_LOG_PATH} (mode ${audit_mode}) should be restricted to 600."
        else
            log_success "AuditLog : ${AUDIT_LOG_PATH} (mode ${audit_mode:-unknown})"
        fi
    else
        log_info "AuditLog : ${AUDIT_LOG_PATH} (will be created on first change)"
    fi
    if command -v systemctl >/dev/null 2>&1; then
        local s_nnp s_ps
        s_nnp=$(systemctl show -p NoNewPrivileges --value "$KEA_SVC" 2>/dev/null || echo "unknown")
        s_ps=$(systemctl show -p ProtectSystem --value "$KEA_SVC" 2>/dev/null || echo "unknown")
        log_info "Systemd  : NoNewPrivileges=${s_nnp:-no}, ProtectSystem=${s_ps:-no}"
    fi

    print_separator
    if command -v systemctl >/dev/null 2>&1; then
        printf '%s\n' "  ${BOLD}Service Status:${RESET}"
        systemctl status "$KEA_SVC" --no-pager -l 2>&1 | sed 's/^/  /' | head -n 15
    fi

    print_separator
    printf '%s\n' "  ${BOLD}UDP Port 67 Listener:${RESET}"
    if command -v ss >/dev/null 2>&1; then
        ss -ulnp 2>/dev/null | grep -E '(:67\b|kea)' | sed 's/^/    /' || log_warn "Nothing listening on UDP port 67."
    fi

    print_separator
    printf '%s\n' "  ${BOLD}Firewall Status (DHCPv4 UDP 67):${RESET}"
    check_firewall_dhcp_status

    print_separator
    printf '%s\n' "  ${BOLD}Recent Logs (last 10 entries):${RESET}"
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -u "$KEA_SVC" -n 10 --no-pager 2>/dev/null | sed 's/^/  /'
    fi
}

prompt_rollback() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Rollback Kea DHCPv4 Configuration${RESET}"
    print_separator

    if [ -L "$BACKUP_DIR" ]; then
        log_error "Security error: backup directory cannot be a symlink ($BACKUP_DIR)."
        return 1
    fi
    if [ ! -d "$BACKUP_DIR" ]; then
        log_warn "No backup directory found ($BACKUP_DIR)."
        return 0
    fi

    local -a backups=() backup_tags=()
    local f v_rc=0
    while IFS= read -r f; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        v_rc=0
        verify_backup_integrity "$f" || v_rc=$?
        if (( v_rc == 0 )); then
            backups+=("$f")
            backup_tags+=("${GREEN}[SHA-256 OK]${RESET}")
        elif (( v_rc == 2 )); then
            backups+=("$f")
            backup_tags+=("${YELLOW}[legacy/no-sha256]${RESET}")
        else
            log_warn "Skipping untrusted or tampered backup: $(basename "$f")"
        fi
    done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'kea-dhcp4.conf.*.bak' -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2-)

    if (( ${#backups[@]} == 0 )); then
        log_warn "No valid backups available in $BACKUP_DIR."
        return 0
    fi

    local i=1 idx=0 b
    for b in "${backups[@]}"; do
        printf "    %2d) %-45s %s\n" "$i" "$(basename "$b")" "${backup_tags[$idx]}"
        ((++i))
        ((++idx))
    done
    echo ""

    local choice
    while true; do
        safe_read -p "  Select backup number to restore (or 'c' to cancel): " choice
        is_cancel "$choice" && { log_warn "Cancelled."; return 0; }
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#backups[@]} )); then
            break
        fi
        log_error "Invalid selection."
    done

    local selected="${backups[$((choice - 1))]}"
    safe_read -p "  Confirm rollback to $(basename "$selected")? [y/N]: " confirm
    if [[ ! "${confirm,,}" =~ ^(y|yes)$ ]]; then
        log_warn "Rollback cancelled."
        return 0
    fi

    run_tx_with_recovery rollback_kea_config_tx "$selected"
}

# ----------------------------- Firewall Management (DHCPv4 UDP 67) ------------

# Output configured non-wildcard Kea listening interface device names (one per line)
get_configured_kea_interfaces() {
    [ -f "$KEA_CONF" ] && command -v jq >/dev/null 2>&1 || return 1
    local clean_tmp entry dev
    clean_tmp=$(make_temp_file) || return 1
    if ! normalize_kea_json "$KEA_CONF" "$clean_tmp" 2>/dev/null; then
        rm -f -- "$clean_tmp"
        return 1
    fi
    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        [[ "$entry" == "*" ]] && continue
        dev="${entry%%/*}"
        if is_valid_interface_name "$dev"; then
            printf '%s\n' "$dev"
        fi
    done < <(jq -r '.Dhcp4["interfaces-config"].interfaces[]? // empty' "$clean_tmp" 2>/dev/null | sort -u)
    rm -f -- "$clean_tmp"
}

detect_firewall_backend() {
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        echo "firewalld"
    elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
        echo "ufw"
    elif command -v nft >/dev/null 2>&1 && nft list ruleset 2>/dev/null | grep -q 'table '; then
        echo "nftables"
    elif { command -v iptables >/dev/null 2>&1 && {
        iptables -S INPUT 2>/dev/null | grep -qE '^-P INPUT (DROP|REJECT)' ||
        (( $(iptables -S INPUT 2>/dev/null | wc -l) > 1 ))
    }; } || { command -v ip6tables >/dev/null 2>&1 && {
        ip6tables -S INPUT 2>/dev/null | grep -qE '^-P INPUT (DROP|REJECT)' ||
        (( $(ip6tables -S INPUT 2>/dev/null | wc -l) > 1 ))
    }; }; then
        echo "iptables"
    else
        echo "none"
    fi
}

check_firewall_dhcp_status() {
    local fw
    fw=$(detect_firewall_backend)
    log_info "Detected active firewall: ${BOLD}${fw}${RESET}"

    case "$fw" in
        firewalld)
            local zone services ports has_67=0 has_68=0
            zone=$(firewall-cmd --get-default-zone 2>/dev/null || echo "public")
            services=$(firewall-cmd --zone="$zone" --list-services 2>/dev/null || true)
            ports=$(firewall-cmd --zone="$zone" --list-ports 2>/dev/null || true)
            log_info "Active default zone : $zone"
            log_info "Allowed services    : ${services:-(none)}"
            log_info "Allowed ports       : ${ports:-(none)}"

            if grep -qw 'dhcp' <<< "$services" || grep -qE '(^| )67/udp( |$)|67-68/udp' <<< "$ports"; then
                has_67=1
            fi
            if grep -qE '(^| )68/udp( |$)|67-68/udp' <<< "$ports"; then
                has_68=1
            fi

            if (( has_67 == 1 )); then
                log_success "DHCPv4 server port (UDP 67 / service dhcp) is allowed in firewalld zone '$zone'."
                if (( has_68 == 1 )); then
                    log_info "Note: UDP 68 is also open (not required for a DHCPv4 server; only UDP 67 is needed)."
                fi
            else
                log_warn "UDP 67 (DHCPv4 server) is NOT allowed in firewalld zone '$zone'."
            fi
            ;;
        ufw)
            local ufw_out has_67=0 has_68=0
            ufw_out=$(ufw status 2>/dev/null || true)
            echo "$ufw_out" | grep -iE '(67|68|bootp|dhcp)' | sed 's/^/    /' || true
            if echo "$ufw_out" | grep -qiE '(67/udp|67:68/udp|bootps|dhcp).*ALLOW'; then
                has_67=1
            fi
            if echo "$ufw_out" | grep -qiE '(68/udp|67:68/udp|bootpc).*ALLOW'; then
                has_68=1
            fi

            if (( has_67 == 1 )); then
                log_success "UFW allows DHCPv4 server port (UDP 67)."
                if (( has_68 == 1 )); then
                    log_info "Note: UDP 68 is also allowed (optional; DHCPv4 servers only require inbound UDP 67)."
                fi
            else
                log_warn "UFW is active and no ALLOW rule for UDP 67 was detected."
            fi
            ;;
        nftables)
            local nft_rules
            nft_rules=$(nft list ruleset 2>/dev/null || true)
            if echo "$nft_rules" | grep -qE 'udp dport.*(67|bootps)'; then
                log_success "Found nftables rule referencing UDP port 67 (bootps)."
                echo "$nft_rules" | grep -E 'udp dport.*(67|68|bootps|bootpc)' | sed 's/^/    /' | head -n 10
            else
                log_warn "nftables has active tables, but no explicit UDP 67 allow rule was detected."
            fi
            ;;
        iptables)
            local ipt_in policy
            ipt_in=$(iptables -S INPUT 2>/dev/null || true)
            policy=$(echo "$ipt_in" | awk '/^-P INPUT/ {print $3}')
            log_info "iptables INPUT default policy: ${policy:-unknown}"
            if echo "$ipt_in" | grep -qE '(-p udp|--protocol udp).*(--dport 67|--dports [^ ]*67).*ACCEPT'; then
                log_success "iptables INPUT allows UDP port 67."
                echo "$ipt_in" | grep -E '67|68' | sed 's/^/    /'
            else
                log_warn "No explicit iptables INPUT ACCEPT rule for UDP 67 found."
            fi
            ;;
        none)
            log_info "No active firewall detected (ufw/firewalld/nftables/iptables filter inactive)."
            ;;
    esac
}

firewall_allow_dhcp() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Allow DHCPv4 Server Traffic (UDP 67 - Least Privilege)${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    local fw
    fw=$(detect_firewall_backend)
    log_info "Active firewall backend: ${BOLD}${fw}${RESET}"

    if [[ "$fw" == "none" ]]; then
        log_warn "No active firewall is currently enforcing rules. No firewall change needed."
        return 0
    fi

    # Suggest first configured Kea listening interface for least-privilege scoping
    local -a kea_ifaces=()
    mapfile -t kea_ifaces < <(get_configured_kea_interfaces 2>/dev/null || true)
    local def_iface=""
    if (( ${#kea_ifaces[@]} > 0 )); then
        def_iface="${kea_ifaces[0]}"
        log_info "Configured Kea listening interface(s): ${kea_ifaces[*]}"
    fi

    echo ""
    list_network_interfaces

    local scope_iface="" iface_input=""
    while true; do
        if [ -n "$def_iface" ]; then
            safe_read -p "  Restrict rule to interface [${def_iface}] (type 'all' for any interface, 'c' to cancel): " iface_input
        else
            safe_read -p "  Restrict rule to interface (recommended, or type 'all' for any interface, 'c' to cancel): " iface_input
        fi
        is_cancel "$iface_input" && { log_warn "Cancelled."; return 0; }
        iface_input=$(trim_ws "$iface_input")
        if [ -z "$iface_input" ] && [ -n "$def_iface" ]; then
            scope_iface="$def_iface"
            break
        elif [[ "${iface_input,,}" == "all" || "${iface_input}" == "*" ]]; then
            scope_iface=""
            log_warn "Scoping to ALL interfaces exposes DHCPv4 on every active link (including WAN/untrusted)."
            break
        elif is_valid_interface "$iface_input"; then
            scope_iface="$iface_input"
            break
        fi
        log_error "Invalid or non-existent interface. Enter a valid OS interface name or 'all'."
    done

    # Least privilege: DHCPv4 server only needs inbound UDP 67 (bootps)
    local include_68="no" opt_68=""
    safe_read -p "  Also allow inbound UDP 68 (client port - NOT needed for server)? [y/N]: " opt_68
    is_cancel "$opt_68" && { log_warn "Cancelled."; return 0; }
    [[ "${opt_68,,}" =~ ^(y|yes)$ ]] && include_68="yes"

    echo ""
    case "$fw" in
        firewalld)
            local zone=""
            if [ -n "$scope_iface" ]; then
                zone=$(firewall-cmd --get-zone-of-interface="$scope_iface" 2>/dev/null || true)
                if [ -z "$zone" ] || [[ "$zone" == "no zone" ]]; then
                    zone=$(firewall-cmd --get-default-zone 2>/dev/null || echo "public")
                    log_warn "Interface '${scope_iface}' is not bound to a dedicated firewalld zone; using default zone '${zone}'."
                else
                    log_info "Detected firewalld zone for '${scope_iface}': ${zone}"
                fi
            else
                zone=$(firewall-cmd --get-default-zone 2>/dev/null || echo "public")
            fi

            log_info "Will configure firewalld zone '${zone}' (permanent + reload):"
            echo "    - firewall-cmd --permanent --zone=${zone} --add-service=dhcp  (UDP 67)"
            if [[ "$include_68" == "yes" ]]; then
                echo "    - firewall-cmd --permanent --zone=${zone} --add-port=68/udp"
            fi
            echo "    - firewall-cmd --reload"
            safe_read -p "  Apply these firewalld rules? [y/N]: " confirm
            [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }

            if firewall-cmd --permanent --zone="$zone" --add-service=dhcp >/dev/null && \
               { [[ "$include_68" != "yes" ]] || firewall-cmd --permanent --zone="$zone" --add-port=68/udp >/dev/null; } && \
               firewall-cmd --reload >/dev/null; then
                local fwd_ports="UDP 67"
                [[ "$include_68" == "yes" ]] && fwd_ports="UDP 67 & 68"
                audit_log "firewall_allow" "firewalld zone=${zone} ports=${fwd_ports}"
                log_success "firewalld updated: DHCPv4 (${fwd_ports}) allowed in zone '${zone}'."
            else
                log_error "Failed to apply firewalld rules."
                return 1
            fi
            ;;
        ufw)
            local ufw_port="67"
            [[ "$include_68" == "yes" ]] && ufw_port="67:68"

            if [ -n "$scope_iface" ]; then
                log_info "Will run: ufw allow in on ${scope_iface} to any port ${ufw_port} proto udp comment 'Kea DHCPv4'"
            else
                log_info "Will run: ufw allow ${ufw_port}/udp comment 'Kea DHCPv4'"
            fi
            safe_read -p "  Apply this UFW rule? [y/N]: " confirm
            [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }

            if [ -n "$scope_iface" ]; then
                if ufw allow in on "$scope_iface" to any port "$ufw_port" proto udp comment 'Kea DHCPv4'; then
                    audit_log "firewall_allow" "ufw iface=${scope_iface} ports=${ufw_port}/udp"
                    log_success "UFW rule added for DHCPv4 (UDP ${ufw_port}) on ${scope_iface}."
                else
                    log_error "Failed to add UFW rule."
                    return 1
                fi
            else
                if ufw allow "${ufw_port}/udp" comment 'Kea DHCPv4'; then
                    audit_log "firewall_allow" "ufw iface=all ports=${ufw_port}/udp"
                    log_success "UFW rule added for DHCPv4 (UDP ${ufw_port})."
                else
                    log_error "Failed to add UFW rule."
                    return 1
                fi
            fi
            ;;
        nftables)
            local nft_port_expr="67"
            [[ "$include_68" == "yes" ]] && nft_port_expr="{ 67, 68 }"

            local -a nft_iface_args=()
            local nft_iface_disp=""
            if [ -n "$scope_iface" ]; then
                nft_iface_args=(iifname "$scope_iface")
                nft_iface_disp="iifname \"${scope_iface}\" "
            fi

            if nft list chain inet filter input >/dev/null 2>&1; then
                log_info "Detected 'table inet filter' -> 'chain input'."
                log_info "Will run: nft add rule inet filter input ${nft_iface_disp}udp dport ${nft_port_expr} accept comment \"Kea-DHCPv4\""
                safe_read -p "  Apply this runtime nftables rule? [y/N]: " confirm
                [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }

                if nft add rule inet filter input "${nft_iface_args[@]}" udp dport "$nft_port_expr" accept comment '"Kea-DHCPv4"'; then
                    audit_log "firewall_allow" "nftables iface=${scope_iface:-all} dport=${nft_port_expr}"
                    log_success "Runtime nftables rule added to inet filter input."
                    log_warn "Remember to persist your ruleset (e.g., nft list ruleset > /etc/nftables.conf)."
                else
                    log_error "Failed to add nftables rule."
                    return 1
                fi
            else
                log_warn "Custom nftables layout detected (no standard 'inet filter input' chain)."
                log_info "Add this rule manually to your active input chain:"
                printf '    %sudp dport %s accept comment "Kea-DHCPv4"\n' "$nft_iface_disp" "$nft_port_expr"
            fi
            ;;
        iptables)
            local -a iface_args=() ports=(67)
            [ -n "$scope_iface" ] && iface_args=(-i "$scope_iface")
            [[ "$include_68" == "yes" ]] && ports=(67 68)

            log_info "Will insert iptables INPUT ACCEPT rule(s) for UDP ${ports[*]}${scope_iface:+ on $scope_iface}."
            safe_read -p "  Apply these iptables rules? [y/N]: " confirm
            [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }

            local port
            for port in "${ports[@]}"; do
                if ! iptables -C INPUT "${iface_args[@]}" -p udp --dport "$port" -j ACCEPT 2>/dev/null; then
                    iptables -I INPUT 1 "${iface_args[@]}" -p udp --dport "$port" -j ACCEPT || {
                        log_error "Failed to add iptables rule for UDP port $port."
                        return 1
                    }
                fi
            done
            audit_log "firewall_allow" "iptables iface=${scope_iface:-all} ports=${ports[*]}"
            log_success "iptables rule(s) added for UDP ${ports[*]}${scope_iface:+ on $scope_iface}."
            if command -v netfilter-persistent >/dev/null 2>&1; then
                netfilter-persistent save >/dev/null 2>&1 && log_success "Rules persisted via netfilter-persistent."
            else
                log_warn "Note: iptables rules are runtime-only unless saved (e.g., iptables-save)."
            fi
            ;;
    esac
    return 0
}

firewall_remove_dhcp() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Remove DHCPv4 Firewall Rules (UDP 67 / Legacy 68)${RESET}"
    print_separator

    local fw
    fw=$(detect_firewall_backend)
    log_info "Active firewall backend: ${BOLD}${fw}${RESET}"

    if [[ "$fw" == "none" ]]; then
        log_warn "No active firewall detected."
        return 0
    fi

    local scope_iface=""
    if [[ "$fw" == "ufw" || "$fw" == "iptables" || "$fw" == "firewalld" ]]; then
        echo ""
        list_network_interfaces
        while true; do
            safe_read -p "  Target specific interface? (Enter for global/default rules, or 'c' to cancel): " scope_iface
            is_cancel "$scope_iface" && { log_warn "Cancelled."; return 0; }
            scope_iface=$(trim_ws "$scope_iface")
            [ -z "$scope_iface" ] && break
            is_valid_interface "$scope_iface" && break
            log_error "Invalid or non-existent interface."
        done
    fi

    safe_read -p "  Confirm removing DHCPv4 allow rules from ${fw}${scope_iface:+ (interface: $scope_iface)}? [y/N]: " confirm
    [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }

    case "$fw" in
        firewalld)
            local zone=""
            if [ -n "$scope_iface" ]; then
                zone=$(firewall-cmd --get-zone-of-interface="$scope_iface" 2>/dev/null || true)
            fi
            if [ -z "$zone" ] || [[ "$zone" == "no zone" ]]; then
                zone=$(firewall-cmd --get-default-zone 2>/dev/null || echo "public")
            fi
            firewall-cmd --permanent --zone="$zone" --remove-service=dhcp >/dev/null 2>&1 || true
            firewall-cmd --permanent --zone="$zone" --remove-port=67-68/udp >/dev/null 2>&1 || true
            firewall-cmd --permanent --zone="$zone" --remove-port=67/udp >/dev/null 2>&1 || true
            firewall-cmd --permanent --zone="$zone" --remove-port=68/udp >/dev/null 2>&1 || true
            if firewall-cmd --reload >/dev/null 2>&1; then
                audit_log "firewall_remove" "firewalld zone=${zone}"
                log_success "DHCPv4 rules removed from firewalld zone '${zone}'."
            else
                log_error "Rules updated, but firewalld reload failed."
                return 1
            fi
            ;;
        ufw)
            if [ -n "$scope_iface" ]; then
                ufw delete allow in on "$scope_iface" to any port 67 proto udp >/dev/null 2>&1 || true
                ufw delete allow in on "$scope_iface" to any port 67:68 proto udp >/dev/null 2>&1 || true
                ufw delete allow in on "$scope_iface" to any port 68 proto udp >/dev/null 2>&1 || true
                audit_log "firewall_remove" "ufw iface=${scope_iface}"
                log_success "Interface-scoped UFW DHCPv4 rules removed for '${scope_iface}'."
            else
                ufw delete allow 67/udp >/dev/null 2>&1 || true
                ufw delete allow 67:68/udp >/dev/null 2>&1 || true
                ufw delete allow 68/udp >/dev/null 2>&1 || true
                audit_log "firewall_remove" "ufw iface=all"
                log_success "Global UFW DHCPv4 rules removed (specify an interface to remove interface-scoped rules)."
            fi
            ;;
        nftables)
            if nft list chain inet filter input >/dev/null 2>&1; then
                local handle removed=0
                while IFS= read -r handle; do
                    [ -z "$handle" ] && continue
                    nft delete rule inet filter input handle "$handle" && ((++removed))
                done < <(nft -a list chain inet filter input 2>/dev/null | awk '/Kea-DHCPv4/ {print $NF}')
                if (( removed > 0 )); then
                    audit_log "firewall_remove" "nftables removed=${removed}"
                log_success "Removed ${removed} Kea-DHCPv4 rule(s) from nftables inet filter input."
                else
                    log_warn "No 'Kea-DHCPv4' tagged rules found in inet filter input."
                fi
            else
                log_warn "Please remove custom nftables DHCP rules manually."
            fi
            ;;
        iptables)
            local -a iface_args=()
            [ -n "$scope_iface" ] && iface_args=(-i "$scope_iface")
            local port removed=0
            for port in 67 68; do
                while iptables -C INPUT "${iface_args[@]}" -p udp --dport "$port" -j ACCEPT 2>/dev/null; do
                    iptables -D INPUT "${iface_args[@]}" -p udp --dport "$port" -j ACCEPT || break
                    ((++removed))
                done
            done
            if (( removed > 0 )); then
                audit_log "firewall_remove" "iptables iface=${scope_iface:-all} removed=${removed}"
                log_success "Removed ${removed} iptables INPUT ACCEPT rule(s) for DHCPv4${scope_iface:+ on $scope_iface}."
            else
                log_warn "No matching iptables INPUT ACCEPT rules found${scope_iface:+ on $scope_iface}."
            fi
            command -v netfilter-persistent >/dev/null 2>&1 && netfilter-persistent save >/dev/null 2>&1 || true
            ;;
    esac
    return 0
}

firewall_management_menu() {
    clear
    while true; do
        print_banner
        printf '%s\n' "  ${BOLD}Firewall Management (DHCPv4 UDP 67)${RESET}"
        print_separator
        echo "    1) Check Firewall Status & UDP 67 Rules"
        echo "    2) Allow DHCPv4 Traffic (Least Privilege: UDP 67 + Interface Scope)"
        echo "    3) Remove DHCPv4 Rules (Close UDP 67 / Legacy 68)"
        echo "    0) Back to Main Menu"
        print_separator

        safe_read -p "  Select an option [0-3]: " fw_opt
        case "$fw_opt" in
            1)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}Firewall Status & DHCPv4 Rules${RESET}"
                print_separator
                check_firewall_dhcp_status
                pause_and_clear "Press [Enter] to return to Firewall Management..."
                ;;
            2) firewall_allow_dhcp; pause_and_clear "Press [Enter] to return to Firewall Management..." ;;
            3) firewall_remove_dhcp; pause_and_clear "Press [Enter] to return to Firewall Management..." ;;
            0|b|back|c|cancel|q)
                clear
                return 0
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                clear
                ;;
        esac
    done
}

# ----------------------------- Service Management -----------------------------

service_action_start() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Start Kea DHCPv4 Service (${KEA_SVC})${RESET}"
    print_separator

    if ! command -v systemctl >/dev/null 2>&1; then
        log_error "systemctl is not available on this system."
        return 1
    fi

    if systemctl is-active --quiet "$KEA_SVC" 2>/dev/null; then
        log_info "Service '$KEA_SVC' is already active (running)."
        return 0
    fi

    if [ -f "$KEA_CONF" ]; then
        log_info "Validating configuration ($KEA_CONF) before starting..."
        if ! validate_kea_config "$KEA_CONF"; then
            log_error "Start aborted: configuration validation failed."
            return 1
        fi
        log_success "Configuration syntax is valid."
    else
        log_warn "Configuration file $KEA_CONF does not exist yet."
    fi

    log_info "Starting service $KEA_SVC..."
    if ! systemctl start "$KEA_SVC"; then
        log_error "Failed to start systemd service: $KEA_SVC"
        log_info "Check logs with: journalctl -u $KEA_SVC -n 20 --no-pager"
        return 1
    fi

    sleep 1
    if systemctl is-active --quiet "$KEA_SVC" 2>/dev/null; then
        audit_log "service_start" "service=$KEA_SVC"
        log_success "Service '$KEA_SVC' started and is now active."
        return 0
    else
        log_error "Service '$KEA_SVC' failed to stay active after start."
        log_info "Check logs with: journalctl -u $KEA_SVC -n 20 --no-pager"
        return 1
    fi
}

service_action_restart() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Restart Kea DHCPv4 Service (${KEA_SVC})${RESET}"
    print_separator

    if ! command -v systemctl >/dev/null 2>&1; then
        log_error "systemctl is not available on this system."
        return 1
    fi

    if [ -f "$KEA_CONF" ]; then
        log_info "Validating configuration ($KEA_CONF) before restarting..."
        if ! validate_kea_config "$KEA_CONF"; then
            log_error "Restart aborted: configuration validation failed."
            return 1
        fi
        log_success "Configuration syntax is valid."
    else
        log_warn "Configuration file $KEA_CONF does not exist yet."
    fi

    log_info "Restarting service $KEA_SVC..."
    if ! systemctl restart "$KEA_SVC"; then
        log_error "Failed to restart systemd service: $KEA_SVC"
        log_info "Check logs with: journalctl -u $KEA_SVC -n 20 --no-pager"
        return 1
    fi

    sleep 1
    if systemctl is-active --quiet "$KEA_SVC" 2>/dev/null; then
        audit_log "service_restart" "service=$KEA_SVC"
        log_success "Service '$KEA_SVC' restarted and is active."
        return 0
    else
        log_error "Service '$KEA_SVC' is not active after restart."
        log_info "Check logs with: journalctl -u $KEA_SVC -n 20 --no-pager"
        return 1
    fi
}

service_action_enable() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Enable Kea DHCPv4 Service (${KEA_SVC})${RESET}"
    print_separator

    if ! command -v systemctl >/dev/null 2>&1; then
        log_error "systemctl is not available on this system."
        return 1
    fi

    log_info "Enabling service $KEA_SVC to start automatically on boot..."
    if systemctl enable "$KEA_SVC" >/dev/null 2>&1; then
        audit_log "service_enable" "service=$KEA_SVC"
        log_success "Service '$KEA_SVC' is now enabled on boot."
        return 0
    else
        log_error "Failed to enable systemd service: $KEA_SVC"
        return 1
    fi
}

service_action_disable() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Disable Kea DHCPv4 Service (${KEA_SVC})${RESET}"
    print_separator

    if ! command -v systemctl >/dev/null 2>&1; then
        log_error "systemctl is not available on this system."
        return 1
    fi

    log_info "Disabling service $KEA_SVC from starting automatically on boot..."
    if systemctl disable "$KEA_SVC" >/dev/null 2>&1; then
        audit_log "service_disable" "service=$KEA_SVC"
        log_success "Service '$KEA_SVC' is now disabled on boot."
        if systemctl is-active --quiet "$KEA_SVC" 2>/dev/null; then
            log_info "Note: '$KEA_SVC' is still currently running until stopped or rebooted."
        fi
        return 0
    else
        log_error "Failed to disable systemd service: $KEA_SVC"
        return 1
    fi
}

service_action_stop() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Stop Kea DHCPv4 Service (${KEA_SVC})${RESET}"
    print_separator

    if ! command -v systemctl >/dev/null 2>&1; then
        log_error "systemctl is not available on this system."
        return 1
    fi

    if ! systemctl is-active --quiet "$KEA_SVC" 2>/dev/null; then
        log_info "Service '$KEA_SVC' is already stopped (inactive)."
        return 0
    fi

    log_warn "Stopping '$KEA_SVC' will halt DHCPv4 lease allocation and renewals."
    safe_read -p "  Confirm stopping service '$KEA_SVC'? [y/N]: " confirm
    if [[ ! "${confirm,,}" =~ ^(y|yes)$ ]]; then
        log_warn "Stop cancelled."
        return 0
    fi

    log_info "Stopping service $KEA_SVC..."
    if ! systemctl stop "$KEA_SVC"; then
        log_error "Failed to stop systemd service: $KEA_SVC"
        return 1
    fi

    sleep 1
    if ! systemctl is-active --quiet "$KEA_SVC" 2>/dev/null; then
        audit_log "service_stop" "service=$KEA_SVC"
        log_success "Service '$KEA_SVC' has been stopped."
        return 0
    else
        log_error "Service '$KEA_SVC' is still active after stop request."
        return 1
    fi
}

service_action_reload() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Reload Kea DHCPv4 Service (${KEA_SVC})${RESET}"
    print_separator

    if ! command -v systemctl >/dev/null 2>&1; then
        log_error "systemctl is not available on this system."
        return 1
    fi

    if ! systemctl is-active --quiet "$KEA_SVC" 2>/dev/null; then
        log_warn "Service '$KEA_SVC' is not running. Use 'Start Service' instead."
        return 1
    fi

    if [ -f "$KEA_CONF" ]; then
        log_info "Validating configuration ($KEA_CONF) before reloading..."
        if ! validate_kea_config "$KEA_CONF"; then
            log_error "Reload aborted: configuration validation failed."
            return 1
        fi
        log_success "Configuration syntax is valid."
    else
        log_warn "Configuration file $KEA_CONF does not exist yet."
    fi

    log_info "Reloading service $KEA_SVC..."
    if systemctl reload "$KEA_SVC" 2>/dev/null; then
        log_info "systemd reload signal accepted."
    else
        log_info "Unit does not define ExecReload; sending SIGHUP to $KEA_SVC main process..."
        if ! systemctl kill -s HUP --kill-who=main "$KEA_SVC"; then
            log_error "Failed to reload $KEA_SVC via SIGHUP."
            log_info "Check logs with: journalctl -u $KEA_SVC -n 20 --no-pager"
            return 1
        fi
    fi

    sleep 1
    if systemctl is-active --quiet "$KEA_SVC" 2>/dev/null; then
        audit_log "service_reload" "service=$KEA_SVC"
        log_success "Service '$KEA_SVC' reloaded successfully without stopping."
        return 0
    else
        log_error "Service '$KEA_SVC' is not active after reload."
        log_info "Check logs with: journalctl -u $KEA_SVC -n 20 --no-pager"
        return 1
    fi
}

service_management_menu() {
    clear
    detect_kea_service_and_owner
    while true; do
        print_banner

        local svc_active="unknown" svc_enabled="unknown" active_badge enabled_badge
        if command -v systemctl >/dev/null 2>&1; then
            svc_active=$(systemctl is-active "$KEA_SVC" 2>/dev/null || true)
            svc_enabled=$(systemctl is-enabled "$KEA_SVC" 2>/dev/null || true)
            [ -z "$svc_active" ] && svc_active="unknown"
            [ -z "$svc_enabled" ] && svc_enabled="unknown"
        fi

        if [[ "$svc_active" == "active" ]]; then
            active_badge="${GREEN}${svc_active}${RESET}"
        else
            active_badge="${YELLOW}${svc_active}${RESET}"
        fi

        if [[ "$svc_enabled" == "enabled" ]]; then
            enabled_badge="${GREEN}${svc_enabled}${RESET}"
        else
            enabled_badge="${YELLOW}${svc_enabled}${RESET}"
        fi

        printf '%s\n' "  ${BOLD}Service Management${RESET} ${DIM}(${KEA_SVC})${RESET}"
        printf '%s\n' "  ${DIM}Status: ${active_badge}${DIM} | Boot: ${enabled_badge}${RESET}"
        print_separator
        echo "    1) Start Service (${KEA_SVC})"
        echo "    2) Stop Service (${KEA_SVC})"
        echo "    3) Restart Service (${KEA_SVC})"
        echo "    4) Reload Service (${KEA_SVC}) (Config reload without downtime)"
        echo "    5) Enable Service (Auto-start on boot)"
        echo "    6) Disable Service (No auto-start on boot)"
        echo "    0) Back to Main Menu"
        print_separator

        safe_read -p "  Select an option [0-6]: " svc_opt
        case "$svc_opt" in
            1) service_action_start; pause_and_clear "Press [Enter] to return to Service Management..." ;;
            2) service_action_stop; pause_and_clear "Press [Enter] to return to Service Management..." ;;
            3) service_action_restart; pause_and_clear "Press [Enter] to return to Service Management..." ;;
            4) service_action_reload; pause_and_clear "Press [Enter] to return to Service Management..." ;;
            5) service_action_enable; pause_and_clear "Press [Enter] to return to Service Management..." ;;
            6) service_action_disable; pause_and_clear "Press [Enter] to return to Service Management..." ;;
            0|b|back|c|cancel|q)
                clear
                return 0
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                clear
                ;;
        esac
    done
}

# ==============================================================================
# DHCPv6 MODULE: PURE-BASH IPv6 VALIDATION, SECURITY CHECKS, CRUD & DIAGNOSTICS
# ==============================================================================

# ----------------------------- IPv6 Math, DUID & Security Checks --------------

# Expand any valid RFC 4291 IPv6 address into 8 zero-padded lowercase 4-hex-digit groups.
# Rejects IPv4-embedded forms, multiple '::', invalid characters, and malformed groups.
expand_ipv6() {
    local raw="${1,,}"
    [ -n "$raw" ] || return 1
    [[ "$raw" =~ ^[0-9a-f:]+$ ]] || return 1
    [[ "$raw" != *:::* ]] || return 1

    # Reject leading or trailing single colon (e.g., ':1' or '1:')
    if [[ "$raw" == :* && "$raw" != ::* ]]; then return 1; fi
    if [[ "$raw" == *: && "$raw" != *:: ]]; then return 1; fi

    local -a left=() right=() full=()
    local g missing i

    if [[ "$raw" == *::* ]]; then
        local left_part="${raw%%::*}"
        local right_part="${raw#*::}"
        # Only a single '::' is permitted
        [[ "$right_part" == *::* ]] && return 1

        if [ -n "$left_part" ]; then
            IFS=':' read -ra left <<< "$left_part"
        fi
        if [ -n "$right_part" ]; then
            IFS=':' read -ra right <<< "$right_part"
        fi
        missing=$(( 8 - ${#left[@]} - ${#right[@]} ))
        (( missing >= 1 )) || return 1

        for g in "${left[@]}"; do
            [[ "$g" =~ ^[0-9a-f]{1,4}$ ]] || return 1
            full+=("$(printf '%04x' "0x$g")")
        done
        for (( i=0; i<missing; i++ )); do
            full+=("0000")
        done
        for g in "${right[@]}"; do
            [[ "$g" =~ ^[0-9a-f]{1,4}$ ]] || return 1
            full+=("$(printf '%04x' "0x$g")")
        done
    else
        IFS=':' read -ra left <<< "$raw"
        (( ${#left[@]} == 8 )) || return 1
        for g in "${left[@]}"; do
            [[ "$g" =~ ^[0-9a-f]{1,4}$ ]] || return 1
            full+=("$(printf '%04x' "0x$g")")
        done
    fi

    (( ${#full[@]} == 8 )) || return 1
    printf '%s:%s:%s:%s:%s:%s:%s:%s\n' "${full[@]}"
}

is_valid_ipv6() {
    expand_ipv6 "$1" >/dev/null 2>&1
}

# Apply network mask (bits=0..128) to expanded IPv6 address -> network address (all host bits 0)
ipv6_apply_mask() {
    local ip="$1" prefix="$2" exp i mask h_val
    [[ "$prefix" =~ ^[0-9]+$ ]] && (( 10#$prefix >= 0 && 10#$prefix <= 128 )) || return 1
    exp=$(expand_ipv6 "$ip") || return 1

    local -a parts out=()
    IFS=':' read -ra parts <<< "$exp"
    local rem=$(( 10#$prefix ))

    for (( i=0; i<8; i++ )); do
        h_val=$(( 16#${parts[$i]} ))
        if (( rem >= 16 )); then
            out+=("$(printf '%04x' "$h_val")")
            rem=$(( rem - 16 ))
        elif (( rem > 0 )); then
            mask=$(( (0xFFFF << (16 - rem)) & 0xFFFF ))
            out+=("$(printf '%04x' "$(( h_val & mask ))")")
            rem=0
        else
            out+=("0000")
        fi
    done

    printf '%s:%s:%s:%s:%s:%s:%s:%s\n' "${out[@]}"
}

# Compute highest (last) IPv6 address inside prefix/len (all host bits 1)
ipv6_subnet_end() {
    local ip="$1" prefix="$2" exp i host_mask h_val
    [[ "$prefix" =~ ^[0-9]+$ ]] && (( 10#$prefix >= 0 && 10#$prefix <= 128 )) || return 1
    exp=$(expand_ipv6 "$ip") || return 1

    local -a parts out=()
    IFS=':' read -ra parts <<< "$exp"
    local rem=$(( 10#$prefix ))

    for (( i=0; i<8; i++ )); do
        h_val=$(( 16#${parts[$i]} ))
        if (( rem >= 16 )); then
            out+=("$(printf '%04x' "$h_val")")
            rem=$(( rem - 16 ))
        elif (( rem > 0 )); then
            host_mask=$(( (1 << (16 - rem)) - 1 ))
            out+=("$(printf '%04x' "$(( h_val | host_mask ))")")
            rem=0
        else
            out+=("ffff")
        fi
    done

    printf '%s:%s:%s:%s:%s:%s:%s:%s\n' "${out[@]}"
}

# Security classification of an IPv6 address scope
classify_ipv6_scope() {
    local exp h0 h1
    exp=$(expand_ipv6 "$1") || { printf 'invalid\n'; return 1; }

    if [[ "$exp" == "0000:0000:0000:0000:0000:0000:0000:0000" ]]; then
        printf 'unspecified\n'; return 0
    elif [[ "$exp" == "0000:0000:0000:0000:0000:0000:0000:0001" ]]; then
        printf 'loopback\n'; return 0
    elif [[ "$exp" == 0000:0000:0000:0000:0000:ffff:* ]]; then
        printf 'ipv4-mapped\n'; return 0
    fi

    h0=$(( 16#${exp:0:4} ))
    h1=$(( 16#${exp:5:4} ))

    if (( (h0 & 0xFF00) == 0xFF00 )); then
        printf 'multicast\n'
    elif (( (h0 & 0xFFC0) == 0xFE80 )); then
        printf 'link-local\n'
    elif (( (h0 & 0xFFC0) == 0xFEC0 )); then
        printf 'site-local-deprecated\n'
    elif (( h0 == 0x2001 && h1 == 0x0DB8 )); then
        printf 'documentation\n'
    elif (( (h0 & 0xFF00) == 0xFD00 )); then
        printf 'ula-local\n'
    elif (( (h0 & 0xFF00) == 0xFC00 )); then
        printf 'ula-reserved\n'
    elif (( (h0 & 0xE000) == 0x2000 )); then
        printf 'global-unicast\n'
    else
        printf 'reserved-other\n'
    fi
}

# Hard-reject unsafe IPv6 address scopes for DHCPv6 stateful allocation / DNS
is_safe_dhcpv6_unicast() {
    local scope
    scope=$(classify_ipv6_scope "$1") || return 1
    case "$scope" in
        global-unicast|ula-local|ula-reserved|documentation)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Validate IPv6 subnet CIDR (aligned network, prefix length 16..126, safe unicast scope)
validate_ipv6_subnet() {
    local cidr="$1" net pre exp masked
    [[ "$cidr" == */* ]] || return 1
    net="${cidr%/*}"
    pre="${cidr#*/}"
    [[ "$pre" =~ ^[0-9]+$ ]] && (( 10#$pre >= 16 && 10#$pre <= 126 )) || return 1
    exp=$(expand_ipv6 "$net") || return 1
    masked=$(ipv6_apply_mask "$exp" "$pre") || return 1
    [[ "$exp" == "$masked" ]] || return 1
    is_safe_dhcpv6_unicast "$exp" || return 1
    return 0
}

# Exact 128-bit overlap check between two IPv6 CIDRs (0 = overlap, 1 = disjoint)
ipv6_cidrs_overlap() {
    local LC_ALL=C
    local cidr_a="$1" cidr_b="$2"
    local start_a end_a start_b end_b
    start_a=$(ipv6_apply_mask "${cidr_a%/*}" "${cidr_a#*/}") || return 1
    end_a=$(ipv6_subnet_end "${cidr_a%/*}" "${cidr_a#*/}") || return 1
    start_b=$(ipv6_apply_mask "${cidr_b%/*}" "${cidr_b#*/}") || return 1
    end_b=$(ipv6_subnet_end "${cidr_b%/*}" "${cidr_b#*/}") || return 1

    # Fixed-width zero-padded lowercase hex compares identically to unsigned 128-bit integers under LC_ALL=C
    [[ ! "$start_a" > "$end_b" && ! "$start_b" > "$end_a" ]]
}

# Returns 0 if $ip is a usable host inside $cidr (rejects subnet-router anycast all-zeros host ID)
ipv6_is_usable_host_in_cidr() {
    local LC_ALL=C
    local ip="$1" cidr="$2"
    local net="${cidr%/*}" pre="${cidr#*/}"
    local exp_ip net_start net_end
    exp_ip=$(expand_ipv6 "$ip") || return 1
    is_safe_dhcpv6_unicast "$exp_ip" || return 1
    net_start=$(ipv6_apply_mask "$net" "$pre") || return 1
    net_end=$(ipv6_subnet_end "$net" "$pre") || return 1

    # Exclude subnet-router anycast address (net_start, per RFC 4291 Sec 2.6.1)
    [[ "$exp_ip" > "$net_start" && ! "$exp_ip" > "$net_end" ]]
}

# Validate IPv6 IA_NA pool range inside $cidr
validate_ipv6_pool() {
    local LC_ALL=C
    local cidr="$1" start_ip="$2" end_ip="$3"
    local exp_start exp_end
    ipv6_is_usable_host_in_cidr "$start_ip" "$cidr" || return 1
    ipv6_is_usable_host_in_cidr "$end_ip" "$cidr" || return 1
    exp_start=$(expand_ipv6 "$start_ip") || return 1
    exp_end=$(expand_ipv6 "$end_ip") || return 1
    [[ ! "$exp_start" > "$exp_end" ]]
}

# Validate IPv6 IA_PD prefix delegation pool (prefix/prefix-len -> delegated-len)
validate_ipv6_pd_pool() {
    local pd_prefix="$1" pd_len="$2" del_len="$3" exp masked
    [[ "$pd_len" =~ ^[0-9]+$ && "$del_len" =~ ^[0-9]+$ ]] || return 1
    (( 10#$pd_len >= 16 && 10#$pd_len < 10#$del_len && 10#$del_len <= 128 )) || return 1
    exp=$(expand_ipv6 "$pd_prefix") || return 1
    masked=$(ipv6_apply_mask "$exp" "$pd_len") || return 1
    [[ "$exp" == "$masked" ]] || return 1
    is_safe_dhcpv6_unicast "$exp" || return 1
    return 0
}

# Validate comma-separated IPv6 DNS server addresses (rejects link-local, multicast, loopback, unspecified)
validate_and_normalize_dns6() {
    local raw="$1" item trimmed out=""
    local -a parts normalized=()
    IFS=',' read -ra parts <<< "$raw"
    (( ${#parts[@]} > 0 )) || return 1
    for item in "${parts[@]}"; do
        trimmed=$(trim_ws "$item")
        is_valid_ipv6 "$trimmed" || return 1
        is_safe_dhcpv6_unicast "$trimmed" || return 1
        normalized+=("${trimmed,,}")
    done
    for item in "${normalized[@]}"; do
        out+="${out:+, }${item}"
    done
    printf '%s\n' "$out"
}

validate_domain_search_list() {
    local raw="$1" item trimmed out=""
    local -a parts normalized=()
    IFS=',' read -ra parts <<< "$raw"
    (( ${#parts[@]} > 0 )) || return 1
    for item in "${parts[@]}"; do
        trimmed=$(trim_ws "$item")
        is_valid_domain "$trimmed" || return 1
        normalized+=("$trimmed")
    done
    for item in "${normalized[@]}"; do
        out+="${out:+, }${item}"
    done
    printf '%s\n' "$out"
}

# Validate RFC 8415 DUID (colon/hyphen-separated hex bytes, 3..128 bytes, rejects all-0/all-FF)
normalize_duid() {
    local raw hex i len out="" duid_type
    raw=$(trim_ws "$1")
    [[ "$raw" =~ ^[0-9A-Fa-f]{2}([:-][0-9A-Fa-f]{2}){2,127}$ ]] || return 1
    hex="${raw//[:-]/}"
    hex="${hex,,}"
    len=${#hex}
    (( len >= 6 && len <= 256 && (len % 2) == 0 )) || return 1

    # Reject all-zero or all-FF DUIDs
    [[ "$hex" =~ ^0+$ ]] && return 1
    [[ "$hex" =~ ^f+$ ]] && return 1

    # DUID type is first 2 bytes (RFC 8415: 1=LLT, 2=EN, 3=LL, 4=UUID)
    duid_type=$(( 16#${hex:0:4} ))
    (( duid_type >= 1 && duid_type <= 4 )) || return 1

    for (( i=0; i<len; i+=2 )); do
        out+="${out:+:}${hex:i:2}"
    done
    printf '%s\n' "$out"
}

# ----------------------------- IPv6 Kernel & Interface Checks -----------------

check_ipv6_kernel_enabled() {
    local iface="${1:-}" all_dis iface_dis
    if [ ! -d /proc/sys/net/ipv6 ]; then
        log_error "IPv6 stack is not available in the Linux kernel (/proc/sys/net/ipv6 missing)."
        return 1
    fi
    all_dis=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)
    if [[ "$all_dis" != "0" ]]; then
        log_error "IPv6 is globally disabled (net.ipv6.conf.all.disable_ipv6=${all_dis})."
        return 1
    fi
    if [ -n "$iface" ] && is_valid_interface_name "$iface"; then
        iface_dis=$(cat "/proc/sys/net/ipv6/conf/${iface}/disable_ipv6" 2>/dev/null || echo 1)
        if [[ "$iface_dis" != "0" ]]; then
            log_error "IPv6 is disabled on interface '${iface}' (net.ipv6.conf.${iface}.disable_ipv6=${iface_dis})."
            return 1
        fi
    fi
    return 0
}

interface_has_ipv6_link_local() {
    local iface="$1"
    ip -6 -o addr show dev "$iface" scope link 2>/dev/null | grep -qi 'inet6 fe80:'
}

interface_has_ipv6_in_subnet() {
    local LC_ALL=C
    local iface="$1" cidr="$2"
    local net="${cidr%/*}" pre="${cidr#*/}" net_start net_end ip exp
    net_start=$(ipv6_apply_mask "$net" "$pre") || return 1
    net_end=$(ipv6_subnet_end "$net" "$pre") || return 1

    while IFS= read -r ip; do
        exp=$(expand_ipv6 "$ip" 2>/dev/null) || continue
        if [[ ! "$exp" < "$net_start" && ! "$exp" > "$net_end" ]]; then
            return 0
        fi
    done < <(ip -6 -o addr show dev "$iface" 2>/dev/null | awk '{print $4}' | cut -d/ -f1)
    return 1
}

check_ipv6_sysctl_security() {
    local iface="${1:-}" val
    printf '%s\n' "  ${BOLD}IPv6 Kernel & Sysctl Security Checks:${RESET}"

    if [ ! -d /proc/sys/net/ipv6 ]; then
        log_error "Kernel IPv6 subsystem is disabled."
        return 1
    fi

    val=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo "unknown")
    if [[ "$val" == "0" ]]; then
        log_success "IPv6 kernel stack enabled (all.disable_ipv6=0)."
    else
        log_error "IPv6 disabled globally (all.disable_ipv6=${val})."
    fi

    val=$(cat /proc/sys/net/ipv6/conf/all/accept_redirects 2>/dev/null || echo "unknown")
    if [[ "$val" == "0" ]]; then
        log_success "ICMPv6 redirects disabled (all.accept_redirects=0)."
    else
        log_warn "ICMPv6 redirects enabled (all.accept_redirects=${val}); recommended: 0 (mitigates redirect spoofing)."
    fi

    val=$(cat /proc/sys/net/ipv6/conf/all/accept_source_route 2>/dev/null || echo "unknown")
    if [[ "$val" == "0" ]]; then
        log_success "IPv6 source routing disabled (all.accept_source_route=0)."
    else
        log_warn "IPv6 source routing enabled (all.accept_source_route=${val}); recommended: 0."
    fi

    val=$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || echo "unknown")
    log_info "IPv6 forwarding (all.forwarding=${val}) [1 required if host routes IA_PD prefixes]."

    if [ -n "$iface" ] && is_valid_interface "$iface"; then
        local ra_val
        ra_val=$(cat "/proc/sys/net/ipv6/conf/${iface}/accept_ra" 2>/dev/null || echo "unknown")
        if [[ "$ra_val" == "0" ]]; then
            log_success "Interface '${iface}' ignores untrusted RAs (accept_ra=0)."
        else
            log_warn "Interface '${iface}' accepts Router Advertisements (accept_ra=${ra_val}); set 0 on static DHCPv6 server links to prevent rogue RA attacks."
        fi
        if interface_has_ipv6_link_local "$iface"; then
            log_success "Interface '${iface}' has link-local IPv6 (fe80::) required for DHCPv6 multicast (ff02::1:2)."
        else
            log_error "Interface '${iface}' is MISSING a link-local IPv6 address (kea-dhcp6 cannot bind without fe80::)."
        fi
    fi

    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet radvd 2>/dev/null; then
            log_info "radvd is active: verify AdvManagedFlag (M=1) for stateful IA_NA or AdvOtherConfigFlag (O=1) for stateless DHCPv6."
        else
            log_info "Note: DHCPv6 does not distribute default gateways. Ensure your IPv6 router sends Router Advertisements (RA) with M/O flags."
        fi
    fi
}

list_network_interfaces_v6() {
    printf '%s\n' "  ${BOLD}Available OS Network Interfaces (IPv6):${RESET}"
    local path iface ip6_info ll_tag state
    for path in /sys/class/net/*; do
        iface=$(basename "$path")
        [[ "$iface" == "lo" ]] && continue
        state=$(cat "$path/operstate" 2>/dev/null || echo "unknown")
        ip6_info=$(ip -6 -o addr show dev "$iface" scope global 2>/dev/null | awk '{print $4}' | paste -sd ", " -)
        [ -z "$ip6_info" ] && ip6_info="no global/ULA IPv6"
        if interface_has_ipv6_link_local "$iface"; then
            ll_tag="fe80:OK"
        else
            ll_tag="NO-LL!"
        fi
        printf "    %-15s %-10s %-9s %s\n" "$iface" "[$state]" "[$ll_tag]" "$ip6_info"
    done
    echo ""
}

# ----------------------------- Kea DHCPv6 JSON & Validation Engine ------------

validate_kea6_config() {
    local candidate="$1"
    if ! jq empty "$candidate" >/dev/null 2>&1; then
        log_error "Candidate DHCPv6 configuration is not valid JSON."
        return 1
    fi
    if ! command -v kea-dhcp6 >/dev/null 2>&1; then
        log_error "kea-dhcp6 binary not found; cannot validate syntax."
        return 1
    fi
    local err_out err_line
    if ! err_out=$(kea-dhcp6 -t "$candidate" 2>&1); then
        log_error "kea-dhcp6 syntax validation failed:"
        while IFS= read -r err_line; do
            printf '    %s\n' "$(sanitize_terminal_text "$err_line")" >&2
        done <<< "$err_out"
        return 1
    fi
    if [[ "$candidate" == "$KEA6_CONF" ]]; then
        verify_daemon_can_read_config "$candidate" "$KEA6_USER" || return 1
    fi
    return 0
}

# Check overlap against all existing subnet6 prefixes and pd-pools
check_existing_subnet6_overlap() {
    local config_file="$1" new_cidr="$2" exclude_id="${3:-}" clean_tmp="" existing_cidr
    clean_tmp=$(make_temp_file) || return 2
    if ! normalize_kea_json "$config_file" "$clean_tmp"; then
        rm -f -- "$clean_tmp"
        return 2
    fi

    local jq_filter='
        .Dhcp6.subnet6[]?
        | (if ($excl != "" and (.id | tostring) == $excl) then empty else . end)
        | (.subnet // empty),
          ((.["pd-pools"] // [])[]? | "\(.prefix)/\(.["prefix-len"])")
    '
    while IFS= read -r existing_cidr; do
        [ -z "$existing_cidr" ] && continue
        if ipv6_cidrs_overlap "$new_cidr" "$existing_cidr"; then
            log_error "IPv6 prefix $new_cidr overlaps with existing configured prefix $existing_cidr."
            rm -f -- "$clean_tmp"
            return 1
        fi
    done < <(jq -r --arg excl "$exclude_id" "$jq_filter" "$clean_tmp" 2>/dev/null)

    rm -f -- "$clean_tmp"
    return 0
}

# Check DUID, MAC, IPv6 address, and static prefix collisions in subnet6
check_reservation6_conflicts() {
    local config_file="$1" subnet_id="$2" id_type="$3" id_val="$4" ip6="$5" pd_prefix="${6:-}" exclude_val="${7:-}"
    local clean_tmp="" dup
    clean_tmp=$(make_temp_file) || return 2
    if ! normalize_kea_json "$config_file" "$clean_tmp"; then
        rm -f -- "$clean_tmp"
        return 2
    fi

    dup=$(jq -r \
        --argjson sid "$subnet_id" \
        --arg id_type "$id_type" \
        --arg id_val "${id_val,,}" \
        --arg excl "${exclude_val,,}" \
        '.Dhcp6.subnet6[]? | select(.id == $sid) | (.reservations // [])[] |
         select((.[$id_type] // "" | ascii_downcase) != $excl) |
         select((.[$id_type] // "" | ascii_downcase) == $id_val) |
         ((.["ip-addresses"] // []) | join(",")) // "reserved"' "$clean_tmp" 2>/dev/null | head -n 1)

    if [ -n "$dup" ]; then
        log_error "${id_type} ${id_val} is already reserved in Subnet6 ID ${subnet_id} (${dup})."
        rm -f -- "$clean_tmp"
        return 1
    fi

    if [ -n "$ip6" ]; then
        local exp_ip6 existing_ip6 exp_exist
        exp_ip6=$(expand_ipv6 "$ip6") || { rm -f -- "$clean_tmp"; return 1; }
        while IFS= read -r existing_ip6; do
            [ -z "$existing_ip6" ] && continue
            exp_exist=$(expand_ipv6 "$existing_ip6" 2>/dev/null) || continue
            if [[ "$exp_exist" == "$exp_ip6" ]]; then
                log_error "IPv6 address ${ip6} is already reserved in Subnet6 ID ${subnet_id}."
                rm -f -- "$clean_tmp"
                return 1
            fi
        done < <(jq -r \
            --argjson sid "$subnet_id" \
            --arg id_type "$id_type" \
            --arg excl "${exclude_val,,}" \
            '.Dhcp6.subnet6[]? | select(.id == $sid) | (.reservations // [])[] |
             select((.[$id_type] // "" | ascii_downcase) != $excl) |
             (.["ip-addresses"] // [])[]' "$clean_tmp" 2>/dev/null)
    fi

    if [ -n "$pd_prefix" ]; then
        local existing_pd
        while IFS= read -r existing_pd; do
            [ -z "$existing_pd" ] && continue
            if ipv6_cidrs_overlap "$pd_prefix" "$existing_pd"; then
                log_error "Delegated prefix ${pd_prefix} overlaps existing reserved prefix ${existing_pd}."
                rm -f -- "$clean_tmp"
                return 1
            fi
        done < <(jq -r \
            --argjson sid "$subnet_id" \
            --arg id_type "$id_type" \
            --arg excl "${exclude_val,,}" \
            '.Dhcp6.subnet6[]? | select(.id == $sid) | (.reservations // [])[] |
             select((.[$id_type] // "" | ascii_downcase) != $excl) |
             (.prefixes // [])[]' "$clean_tmp" 2>/dev/null)
    fi

    rm -f -- "$clean_tmp"
    return 0
}

# RFC 8415 timers: renew < rebind < preferred <= valid <= max-valid
compute_kea6_timers() {
    local pref_lt="$1" renew_var="$2" rebind_var="$3"
    local renew=$(( pref_lt / 2 ))
    local rebind=$(( (pref_lt * 4) / 5 ))
    (( renew < 30 )) && renew=30
    (( rebind <= renew )) && rebind=$(( renew + 15 ))
    (( rebind >= pref_lt )) && rebind=$(( pref_lt - 1 ))
    printf -v "$renew_var" '%d' "$renew"
    printf -v "$rebind_var" '%d' "$rebind"
}

build_subnet6_json() {
    local id="$1" cidr="$2" iface="$3" pool_start="$4" pool_end="$5"
    local pd_prefix="$6" pd_len="$7" pd_del_len="$8"
    local dns6_list="$9" domain_search="${10}"
    local pref_lt="${11}" valid_lt="${12}" max_lt="${13}" rapid_commit="${14}"

    local renew_timer=0 rebind_timer=0
    compute_kea6_timers "$pref_lt" renew_timer rebind_timer

    jq -n \
        --argjson id "$id" \
        --arg subnet "$cidr" \
        --arg iface "$iface" \
        --arg pool "${pool_start} - ${pool_end}" \
        --arg pd_prefix "$pd_prefix" \
        --arg pd_len "${pd_len:-0}" \
        --arg pd_del_len "${pd_del_len:-0}" \
        --arg dns6 "$dns6_list" \
        --arg dsearch "$domain_search" \
        --argjson pref_lt "$pref_lt" \
        --argjson valid_lt "$valid_lt" \
        --argjson max_lt "$max_lt" \
        --argjson renew "$renew_timer" \
        --argjson rebind "$rebind_timer" \
        --argjson rapid "$rapid_commit" \
        '{
            id: $id,
            subnet: $subnet,
            pools: [ { pool: $pool } ],
            "preferred-lifetime": $pref_lt,
            "valid-lifetime": $valid_lt,
            "max-valid-lifetime": $max_lt,
            "renew-timer": $renew,
            "rebind-timer": $rebind,
            "rapid-commit": $rapid,
            "option-data": (
                (if ($dns6 | length) > 0 then [ { name: "dns-servers", data: $dns6 } ] else [] end)
                + (if ($dsearch | length) > 0 then [ { name: "domain-search", data: $dsearch } ] else [] end)
            )
        }
        + (if ($iface | length) > 0 then { interface: $iface } else {} end)
        + (if ($pd_prefix | length) > 0 then
            { "pd-pools": [ { prefix: $pd_prefix, "prefix-len": ($pd_len | tonumber), "delegated-len": ($pd_del_len | tonumber) } ] }
           else {} end)'
}

generate_full_kea6_config() {
    local output_file="$1" iface="$2" subnet_json="$3" pref_lt="$4" valid_lt="$5" max_lt="$6"
    local renew_timer=0 rebind_timer=0
    compute_kea6_timers "$pref_lt" renew_timer rebind_timer

    jq -n \
        --arg iface "$iface" \
        --arg lease6_file "$LEASE6_FILE" \
        --argjson subnet "$subnet_json" \
        --argjson pref_lt "$pref_lt" \
        --argjson valid_lt "$valid_lt" \
        --argjson max_lt "$max_lt" \
        --argjson renew "$renew_timer" \
        --argjson rebind "$rebind_timer" \
        '{
            Dhcp6: {
                "interfaces-config": {
                    interfaces: [ $iface ]
                },
                "lease-database": {
                    type: "memfile",
                    persist: true,
                    name: $lease6_file,
                    "lfc-interval": 3600
                },
                "expired-leases-processing": {
                    "reclaim-timer-wait-time": 10,
                    "flush-reclaimed-timer-wait-time": 25,
                    "hold-reclaimed-time": 3600,
                    "max-reclaim-leases": 100,
                    "max-reclaim-time": 250,
                    "unwarned-reclaim-cycles": 5
                },
                "renew-timer": $renew,
                "rebind-timer": $rebind,
                "preferred-lifetime": $pref_lt,
                "valid-lifetime": $valid_lt,
                "max-valid-lifetime": $max_lt,
                subnet6: [ $subnet ],
                loggers: [
                    {
                        name: "kea-dhcp6",
                        output_options: [
                            { output: "syslog" }
                        ],
                        severity: "INFO",
                        debuglevel: 0
                    }
                ]
            }
        }' > "$output_file"
}

append_subnet6_to_kea6_config() {
    local existing_file="$1" output_file="$2" iface="$3" cidr="$4"
    local pool_start="$5" pool_end="$6" pd_prefix="$7" pd_len="$8" pd_del_len="$9"
    local dns6_list="${10}" domain_search="${11}" pref_lt="${12}" valid_lt="${13}" max_lt="${14}" rapid_commit="${15}"

    local clean_tmp="" next_id subnet_json
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    next_id=$(jq -r '([.Dhcp6.subnet6[]?.id // 0] | max // 0) + 1' "$clean_tmp") || return 1
    subnet_json=$(build_subnet6_json "$next_id" "$cidr" "$iface" "$pool_start" "$pool_end" \
        "$pd_prefix" "$pd_len" "$pd_del_len" "$dns6_list" "$domain_search" \
        "$pref_lt" "$valid_lt" "$max_lt" "$rapid_commit") || return 1

    jq \
        --arg iface "$iface" \
        --argjson new_subnet "$subnet_json" \
        '
        .Dhcp6["interfaces-config"].interfaces = (
            ((.Dhcp6["interfaces-config"].interfaces // []) + [$iface]) | unique
        )
        | .Dhcp6.subnet6 = ((.Dhcp6.subnet6 // []) + [$new_subnet])
        ' "$clean_tmp" > "$output_file"
}

delete_subnet6_in_kea6_config() {
    local existing_file="$1" output_file="$2" target_id="$3"
    local clean_tmp=""
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    if ! jq -e --argjson id "$target_id" 'any(.Dhcp6.subnet6[]?; .id == $id)' "$clean_tmp" >/dev/null 2>&1; then
        log_error "Subnet6 ID $target_id not found in $existing_file."
        return 1
    fi

    jq --argjson id "$target_id" '.Dhcp6.subnet6 |= map(select(.id != $id))' "$clean_tmp" > "$output_file"
}

add_reservation6_in_kea6_config() {
    local existing_file="$1" output_file="$2" subnet_id="$3" id_type="$4" id_val="$5" ip6="$6" pd_prefix="$7" hostname="$8"
    local clean_tmp=""
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    if ! jq -e --argjson sid "$subnet_id" 'any(.Dhcp6.subnet6[]?; .id == $sid)' "$clean_tmp" >/dev/null 2>&1; then
        log_error "Subnet6 ID $subnet_id not found."
        return 1
    fi

    jq \
        --argjson sid "$subnet_id" \
        --arg id_type "$id_type" \
        --arg id_val "$id_val" \
        --arg ip6 "$ip6" \
        --arg pd "$pd_prefix" \
        --arg host "$hostname" \
        '
        .Dhcp6.subnet6 |= map(
            if .id == $sid then
                .reservations = ((.reservations // []) + [
                    { ($id_type): $id_val }
                    + (if ($ip6 | length) > 0 then { "ip-addresses": [ $ip6 ] } else {} end)
                    + (if ($pd | length) > 0 then { prefixes: [ $pd ] } else {} end)
                    + (if ($host | length) > 0 then { hostname: $host } else {} end)
                ])
            else
                .
            end
        )
        ' "$clean_tmp" > "$output_file"
}

delete_reservation6_in_kea6_config() {
    local existing_file="$1" output_file="$2" subnet_id="$3" id_type="$4" id_val="$5"
    local clean_tmp=""
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    if ! jq -e --argjson sid "$subnet_id" --arg id_type "$id_type" --arg id_val "${id_val,,}" \
        '.Dhcp6.subnet6[]? | select(.id == $sid) | any((.reservations // [])[]; (.[$id_type] // "" | ascii_downcase) == $id_val)' \
        "$clean_tmp" >/dev/null 2>&1; then
        log_error "Reservation (${id_type}=${id_val}) not found in Subnet6 ID ${subnet_id}."
        return 1
    fi

    jq \
        --argjson sid "$subnet_id" \
        --arg id_type "$id_type" \
        --arg id_val "${id_val,,}" \
        '
        .Dhcp6.subnet6 |= map(
            if .id == $sid then
                .reservations = ((.reservations // []) | map(
                    select((.[$id_type] // "" | ascii_downcase) != $id_val)
                ))
            else
                .
            end
        )
        ' "$clean_tmp" > "$output_file"
}

add_interface6_in_kea6_config() {
    local existing_file="$1" output_file="$2" iface="$3"
    local clean_tmp=""
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    jq --arg iface "$iface" \
        '.Dhcp6["interfaces-config"].interfaces = (((.Dhcp6["interfaces-config"].interfaces // []) + [$iface]) | unique)' \
        "$clean_tmp" > "$output_file"
}

remove_interface6_in_kea6_config() {
    local existing_file="$1" output_file="$2" iface="$3"
    local clean_tmp=""
    make_candidate_file "$output_file" clean_tmp || return 1
    normalize_kea_json "$existing_file" "$clean_tmp" || return 1

    if ! jq -e --arg iface "$iface" 'any(.Dhcp6["interfaces-config"].interfaces[]?; . == $iface)' "$clean_tmp" >/dev/null 2>&1; then
        log_error "Interface '${iface}' is not configured in Dhcp6 interfaces-config."
        return 1
    fi

    jq --arg iface "$iface" \
        '.Dhcp6["interfaces-config"].interfaces |= map(select(. != $iface))' \
        "$clean_tmp" > "$output_file"
}

restart_kea6_service() {
    if ! command -v systemctl >/dev/null 2>&1; then
        log_warn "systemctl not found; please restart kea-dhcp6 manually."
        return 0
    fi
    systemctl enable "$KEA6_SVC" >/dev/null 2>&1 || true
    if ! systemctl restart "$KEA6_SVC"; then
        log_error "Failed to restart systemd service: $KEA6_SVC"
        return 1
    fi
    sleep 1
    if ! systemctl is-active --quiet "$KEA6_SVC"; then
        log_error "Service $KEA6_SVC is not active after restart."
        return 1
    fi
    return 0
}

prepare_lease6_dir() {
    prepare_lease_dir_for "$LEASE6_FILE" "$KEA6_USER" "$KEA6_GROUP"
}

snapshot_existing_kea6_conf() {
    local tag="$1" ts backup_path
    if [ ! -f "$KEA6_CONF" ]; then
        log_error "DHCPv6 configuration file not found: $KEA6_CONF"
        return 1
    fi
    ts=$(date '+%Y%m%d-%H%M%S')
    backup_path="${BACKUP6_DIR}/kea-dhcp6.conf.${ts}.${tag}.bak"
    create_backup_file "$KEA6_CONF" "$backup_path" || {
        log_error "Failed to create DHCPv6 backup before modifying configuration."
        return 1
    }
    log_info "DHCPv6 backup saved: $backup_path"
    mutation_register_snapshot "$KEA6_CONF" "$backup_path" 1
}

commit_candidate6_tx() {
    local candidate="$1" success_msg="$2"
    chmod 640 -- "$candidate" || return 1
    chown "root:${KEA6_GROUP}" -- "$candidate" || {
        log_error "Failed to set group ${KEA6_GROUP} on ${candidate}; aborting."
        return 1
    }
    log_info "Validating updated DHCPv6 configuration with kea-dhcp6 -t..."
    validate_kea6_config "$candidate" || return 1
    verify_daemon_can_read_config "$candidate" "$KEA6_USER" || return 1
    log_success "DHCPv6 configuration syntax is valid."

    install_candidate_file "$candidate" "$KEA6_CONF" 1 || {
        log_error "Failed to atomically install $KEA6_CONF."
        return 1
    }

    prepare_lease6_dir || return 1

    log_info "Restarting service $KEA6_SVC..."
    if ! restart_kea6_service; then
        log_error "Service $KEA6_SVC restart failed! Triggering automatic rollback..."
        return 1
    fi

    audit_log "config6_commit" "$success_msg"
    log_success "$success_msg"
    return 0
}

run_tx6_with_recovery() {
    if ! with_mutation_lock "$@"; then
        log_warn "Attempting to restart $KEA6_SVC with restored configuration..."
        restart_kea6_service || log_error "Manual intervention required for $KEA6_SVC."
        return 1
    fi
    return 0
}

apply_kea6_config_tx() {
    local mode="$1" iface="$2" cidr="$3" pool_start="$4" pool_end="$5"
    local pd_prefix="$6" pd_len="$7" pd_del_len="$8" dns6_list="$9" domain_search="${10}"
    local pref_lt="${11}" valid_lt="${12}" max_lt="${13}" rapid_commit="${14}"

    local existed=0 backup_path="" candidate="" ts
    ts=$(date '+%Y%m%d-%H%M%S')

    if [ -f "$KEA6_CONF" ]; then
        existed=1
        backup_path="${BACKUP6_DIR}/kea-dhcp6.conf.${ts}.${mode}.bak"
        create_backup_file "$KEA6_CONF" "$backup_path" || return 1
        log_info "DHCPv6 backup saved: $backup_path"
    fi
    mutation_register_snapshot "$KEA6_CONF" "$backup_path" "$existed"

    prepare_lease6_dir || return 1
    make_candidate_file "$KEA6_CONF" candidate || return 1

    if [[ "$mode" == "append" && "$existed" == "1" ]]; then
        append_subnet6_to_kea6_config "$KEA6_CONF" "$candidate" "$iface" "$cidr" \
            "$pool_start" "$pool_end" "$pd_prefix" "$pd_len" "$pd_del_len" \
            "$dns6_list" "$domain_search" "$pref_lt" "$valid_lt" "$max_lt" "$rapid_commit" || return 1
    else
        local subnet_json
        subnet_json=$(build_subnet6_json 1 "$cidr" "$iface" "$pool_start" "$pool_end" \
            "$pd_prefix" "$pd_len" "$pd_del_len" "$dns6_list" "$domain_search" \
            "$pref_lt" "$valid_lt" "$max_lt" "$rapid_commit") || return 1
        generate_full_kea6_config "$candidate" "$iface" "$subnet_json" \
            "$pref_lt" "$valid_lt" "$max_lt" || return 1
    fi

    commit_candidate6_tx "$candidate" "Kea DHCPv6 configuration applied and $KEA6_SVC is active!"
}

delete_kea6_subnet_tx() {
    local target_id="$1" candidate=""
    snapshot_existing_kea6_conf "del-id${target_id}" || return 1
    make_candidate_file "$KEA6_CONF" candidate || return 1
    delete_subnet6_in_kea6_config "$KEA6_CONF" "$candidate" "$target_id" || return 1
    commit_candidate6_tx "$candidate" "DHCPv6 Subnet ID $target_id deleted and $KEA6_SVC is active!"
}

add_kea6_reservation_tx() {
    local subnet_id="$1" id_type="$2" id_val="$3" ip6="$4" pd_prefix="$5" hostname="$6" candidate=""
    snapshot_existing_kea6_conf "res-add-id${subnet_id}" || return 1
    make_candidate_file "$KEA6_CONF" candidate || return 1
    add_reservation6_in_kea6_config "$KEA6_CONF" "$candidate" "$subnet_id" "$id_type" "$id_val" "$ip6" "$pd_prefix" "$hostname" || return 1
    commit_candidate6_tx "$candidate" "DHCPv6 reservation (${id_type}=${id_val} -> ${ip6:-$pd_prefix}) added and $KEA6_SVC is active!"
}

delete_kea6_reservation_tx() {
    local subnet_id="$1" id_type="$2" id_val="$3" candidate=""
    snapshot_existing_kea6_conf "res-del-id${subnet_id}" || return 1
    make_candidate_file "$KEA6_CONF" candidate || return 1
    delete_reservation6_in_kea6_config "$KEA6_CONF" "$candidate" "$subnet_id" "$id_type" "$id_val" || return 1
    commit_candidate6_tx "$candidate" "DHCPv6 reservation (${id_type}=${id_val}) deleted and $KEA6_SVC is active!"
}

add_kea6_interface_tx() {
    local iface="$1" candidate=""
    snapshot_existing_kea6_conf "iface-add-${iface}" || return 1
    make_candidate_file "$KEA6_CONF" candidate || return 1
    add_interface6_in_kea6_config "$KEA6_CONF" "$candidate" "$iface" || return 1
    commit_candidate6_tx "$candidate" "DHCPv6 listening interface '${iface}' added and $KEA6_SVC is active!"
}

remove_kea6_interface_tx() {
    local iface="$1" candidate=""
    snapshot_existing_kea6_conf "iface-del-${iface}" || return 1
    make_candidate_file "$KEA6_CONF" candidate || return 1
    remove_interface6_in_kea6_config "$KEA6_CONF" "$candidate" "$iface" || return 1
    commit_candidate6_tx "$candidate" "DHCPv6 listening interface '${iface}' removed and $KEA6_SVC is active!"
}

rollback_kea6_config_tx() {
    local chosen_backup="$1" existed=0 pre_backup="" ts v_rc=0
    ts=$(date '+%Y%m%d-%H%M%S')

    log_info "Verifying DHCPv6 backup integrity and permissions before rollback..."
    verify_backup_integrity "$chosen_backup" || v_rc=$?
    if (( v_rc == 1 )); then
        log_error "Security error: DHCPv6 backup failed ownership, permission, or SHA-256 check! Rollback aborted."
        audit_log "rollback6_rejected" "Integrity check failed for $(basename "$chosen_backup")"
        return 1
    elif (( v_rc == 2 )); then
        log_warn "Selected backup has no SHA-256 sidecar (legacy snapshot); proceeding with syntax validation."
    else
        log_success "SHA-256 integrity verification passed."
    fi

    validate_kea6_config "$chosen_backup" || {
        log_error "Selected DHCPv6 backup failed validation; rollback aborted."
        return 1
    }

    if [ -f "$KEA6_CONF" ]; then
        existed=1
        pre_backup="${BACKUP6_DIR}/kea-dhcp6.conf.${ts}.pre-rollback.bak"
        create_backup_file "$KEA6_CONF" "$pre_backup" || return 1
        log_info "Pre-rollback snapshot saved: $pre_backup"
    fi
    mutation_register_snapshot "$KEA6_CONF" "$pre_backup" "$existed"

    local candidate=""
    make_candidate_file "$KEA6_CONF" candidate || return 1
    cp -p -- "$chosen_backup" "$candidate" || return 1
    install_candidate_file "$candidate" "$KEA6_CONF" 1 || return 1

    if ! restart_kea6_service; then
        log_error "Service $KEA6_SVC failed after rollback! Restoring pre-rollback config..."
        return 1
    fi

    audit_log "config6_rollback" "Rolled back $KEA6_CONF to $(basename "$chosen_backup")"
    log_success "DHCPv6 rollback succeeded and $KEA6_SVC is active."
    return 0
}

# ----------------------------- DHCPv6 Display & Interactive Workflows ---------

print_subnets6_table() {
    if [ ! -f "$KEA6_CONF" ]; then
        log_warn "DHCPv6 configuration file not found: $KEA6_CONF"
        return 1
    fi

    local clean_tmp count ifaces
    clean_tmp=$(make_temp_file) || return 1
    normalize_kea_json "$KEA6_CONF" "$clean_tmp" || { rm -f -- "$clean_tmp"; return 1; }

    count=$(jq -r '(.Dhcp6.subnet6 // []) | length' "$clean_tmp" 2>/dev/null || echo 0)
    if (( count == 0 )); then
        log_warn "No DHCPv6 subnets configured in $KEA6_CONF."
        rm -f -- "$clean_tmp"
        return 1
    fi

    ifaces=$(jq -r '(.Dhcp6["interfaces-config"].interfaces // []) | join(", ")' "$clean_tmp")
    log_info "DHCPv6 listening interfaces: ${ifaces:-(none)}"
    echo ""
    printf "    ${BOLD}%-4s %-24s %-10s %-28s %-18s %s${RESET}\n" "ID" "SUBNET6 (CIDR)" "IFACE" "PRIMARY IA_NA POOL" "PD-POOL" "RES"
    print_separator

    jq -r '
        .Dhcp6.subnet6[] |
        [
            (.id // "N/A" | tostring),
            (.subnet // "-"),
            (.interface // "*"),
            (.pools[0].pool // "-"),
            (if ((.["pd-pools"] // []) | length) > 0 then
                "\(.["pd-pools"][0].prefix)/\(.["pd-pools"][0]["prefix-len"])->/\(.["pd-pools"][0]["delegated-len"])"
             else "-" end),
            (((.reservations // []) | length) | tostring)
        ] | @tsv
    ' "$clean_tmp" | while IFS=$'\t' read -r sid scidr sif spool spd sres; do
        printf "    %-4s %-24s %-10s %-28s %-18s %s\n" \
            "$(sanitize_terminal_text "$sid")" "$(sanitize_terminal_text "$scidr")" \
            "$(sanitize_terminal_text "$sif")" "$(sanitize_terminal_text "${spool:0:28}")" \
            "$(sanitize_terminal_text "${spd:0:18}")" "$(sanitize_terminal_text "$sres")"
    done

    rm -f -- "$clean_tmp"
    return 0
}

print_reservations6_table() {
    local filter_sid="${1:-}"
    if [ ! -f "$KEA6_CONF" ]; then
        log_warn "DHCPv6 configuration file not found: $KEA6_CONF"
        return 1
    fi

    local clean_tmp total=0
    clean_tmp=$(make_temp_file) || return 1
    normalize_kea_json "$KEA6_CONF" "$clean_tmp" || { rm -f -- "$clean_tmp"; return 1; }

    total=$(jq -r --arg fsid "$filter_sid" '
        [.Dhcp6.subnet6[]? |
         select($fsid == "" or (.id | tostring) == $fsid) |
         (.reservations // [])[]] | length
    ' "$clean_tmp" 2>/dev/null || echo 0)

    if (( total == 0 )); then
        log_info "No DHCPv6 static reservations configured."
        rm -f -- "$clean_tmp"
        return 1
    fi

    printf "    ${BOLD}%-4s %-10s %-26s %-24s %-18s %s${RESET}\n" "SID" "ID-TYPE" "IDENTIFIER" "IPv6 ADDRESS" "DELEGATED PREFIX" "HOSTNAME"
    print_separator

    jq -r --arg fsid "$filter_sid" '
        .Dhcp6.subnet6[]? |
        select($fsid == "" or (.id | tostring) == $fsid) |
        .id as $sid |
        (.reservations // [])[] |
        (if has("duid") then ["duid", .duid]
         elif has("hw-address") then ["hw-address", .["hw-address"]]
         else ["other", "-"] end) as $ident |
        [
            ($sid | tostring),
            $ident[0],
            $ident[1],
            ((.["ip-addresses"] // []) | join(",") | if . == "" then "-" else . end),
            ((.prefixes // []) | join(",") | if . == "" then "-" else . end),
            (.hostname // "-")
        ] | @tsv
    ' "$clean_tmp" | while IFS=$'\t' read -r sid itype ival ip6 pd host; do
        printf "    %-4s %-10s %-26s %-24s %-18s %s\n" \
            "$(sanitize_terminal_text "$sid")" "$(sanitize_terminal_text "$itype")" \
            "$(sanitize_terminal_text "${ival:0:26}")" "$(sanitize_terminal_text "${ip6:0:24}")" \
            "$(sanitize_terminal_text "${pd:0:18}")" "$(sanitize_terminal_text "$host")"
    done

    rm -f -- "$clean_tmp"
    return 0
}

select_subnet6_id() {
    local result_var="$1" prompt_text="${2:-Enter Subnet6 ID (or 'c' to cancel): }"
    print_subnets6_table || return 1
    echo ""

    local clean_tmp __sel6_target_id
    clean_tmp=$(make_temp_file) || return 1
    normalize_kea_json "$KEA6_CONF" "$clean_tmp" || { rm -f -- "$clean_tmp"; return 1; }

    while true; do
        safe_read -p "  ${prompt_text}" __sel6_target_id
        if is_cancel "$__sel6_target_id"; then
            rm -f -- "$clean_tmp"; log_warn "Cancelled."; return 1
        fi
        if [[ "$__sel6_target_id" =~ ^[0-9]+$ ]] && \
           jq -e --argjson id "$__sel6_target_id" 'any(.Dhcp6.subnet6[]?; .id == $id)' "$clean_tmp" >/dev/null 2>&1; then
            rm -f -- "$clean_tmp"
            printf -v "$result_var" '%s' "$__sel6_target_id"
            return 0
        fi
        log_error "Subnet6 ID '$__sel6_target_id' not found."
    done
}

prompt_add_subnet6() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Add Kea DHCPv6 Subnet (IA_NA + Optional IA_PD)${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    ensure_runtime_tools_v6 || return 1
    check_ipv6_kernel_enabled || return 1

    local mode="replace"
    if [ -f "$KEA6_CONF" ]; then
        echo ""
        log_info "Existing DHCPv6 configuration found at: $KEA6_CONF"
        echo "    1) Replace entire DHCPv6 configuration"
        echo "    2) Append new DHCPv6 subnet to existing configuration"
        while true; do
            safe_read -p "  Choose mode [1/2] (default: 2): " mode_choice
            is_cancel "$mode_choice" && { log_warn "Cancelled."; return 0; }
            mode_choice="${mode_choice:-2}"
            case "$mode_choice" in
                1) mode="replace"; break ;;
                2) mode="append"; break ;;
                *) log_error "Please enter 1 or 2." ;;
            esac
        done
    fi

    echo ""
    list_network_interfaces_v6
    local iface
    while true; do
        safe_read -p "  Listening interface (e.g. eth0, ens18): " iface
        is_cancel "$iface" && { log_warn "Cancelled."; return 0; }
        if ! is_valid_interface "$iface"; then
            log_error "Invalid or non-existent OS interface (loopback 'lo' not allowed)."
            continue
        fi
        check_ipv6_kernel_enabled "$iface" || continue
        if ! interface_has_ipv6_link_local "$iface"; then
            log_error "Interface '${iface}' has NO IPv6 link-local (fe80::) address. Enable IPv6 on '${iface}' first."
            continue
        fi
        break
    done

    local cidr scope
    while true; do
        safe_read -p "  IPv6 subnet in CIDR format (e.g. fd00:10::/64): " cidr
        is_cancel "$cidr" && { log_warn "Cancelled."; return 0; }
        cidr=$(trim_ws "$cidr")
        if ! validate_ipv6_subnet "$cidr"; then
            log_error "Invalid IPv6 subnet. Must be aligned GUA/ULA prefix with length /16 through /126."
            continue
        fi
        scope=$(classify_ipv6_scope "${cidr%/*}")
        [[ "$scope" == "documentation" ]] && log_warn "Prefix ${cidr} is in the RFC 3849 documentation range (2001:db8::/32); use only for labs/testing."
        [[ "$scope" == "ula-reserved" ]] && log_warn "Prefix ${cidr} is in fc00::/8 (RFC 4193 recommends fd00::/8 for locally assigned ULA)."
        [[ "${cidr#*/}" != "64" ]] && log_warn "Non-/64 prefix length (/${cidr#*/}) chosen; /64 is standard for LAN segments."

        if [[ "$mode" == "append" && -f "$KEA6_CONF" ]]; then
            check_existing_subnet6_overlap "$KEA6_CONF" "$cidr"
            local ov_rc=$?
            (( ov_rc == 1 )) && continue
            (( ov_rc == 2 )) && return 1
        fi
        break
    done

    if ! interface_has_ipv6_in_subnet "$iface" "$cidr"; then
        log_warn "Interface '${iface}' has no global/ULA IPv6 address inside ${cidr} (required unless serving via DHCPv6 relay)."
    fi

    local base_net="${cidr%/*}"
    local def_start="${base_net%::}::100"
    local def_end="${base_net%::}::fff"
    if ! validate_ipv6_pool "$cidr" "$def_start" "$def_end" 2>/dev/null; then
        def_start=""; def_end=""
    fi

    local pool_start pool_end
    while true; do
        safe_read -p "  DHCPv6 IA_NA pool start IPv6${def_start:+ [$def_start]}: " pool_start
        is_cancel "$pool_start" && { log_warn "Cancelled."; return 0; }
        pool_start="${pool_start:-$def_start}"

        safe_read -p "  DHCPv6 IA_NA pool end IPv6  ${def_end:+ [$def_end]}: " pool_end
        is_cancel "$pool_end" && { log_warn "Cancelled."; return 0; }
        pool_end="${pool_end:-$def_end}"

        if validate_ipv6_pool "$cidr" "$pool_start" "$pool_end"; then
            break
        fi
        log_error "Invalid IPv6 pool range for ${cidr} (must exclude subnet-router anycast and satisfy start <= end)."
    done

    # Optional IA_PD (Prefix Delegation)
    local pd_prefix="" pd_len="" pd_del_len="" want_pd=""
    safe_read -p "  Configure Prefix Delegation (IA_PD pd-pools)? [y/N]: " want_pd
    is_cancel "$want_pd" && { log_warn "Cancelled."; return 0; }
    if [[ "${want_pd,,}" =~ ^(y|yes)$ ]]; then
        while true; do
            local pd_cidr
            safe_read -p "  Delegation pool prefix/len (e.g. fd00:10:100::/56): " pd_cidr
            is_cancel "$pd_cidr" && { log_warn "Cancelled."; return 0; }
            pd_cidr=$(trim_ws "$pd_cidr")
            if [[ "$pd_cidr" != */* ]]; then
                log_error "Use CIDR format (prefix/len), e.g. fd00:10:100::/56."
                continue
            fi
            pd_prefix="${pd_cidr%/*}"
            pd_len="${pd_cidr#*/}"
            safe_read -p "  Delegated prefix length per client (e.g. 64) [64]: " pd_del_len
            is_cancel "$pd_del_len" && { log_warn "Cancelled."; return 0; }
            pd_del_len="${pd_del_len:-64}"

            if ! validate_ipv6_pd_pool "$pd_prefix" "$pd_len" "$pd_del_len"; then
                log_error "Invalid PD pool: prefix must be aligned GUA/ULA with 16 <= prefix-len < delegated-len <= 128."
                continue
            fi
            if ipv6_cidrs_overlap "${pd_prefix}/${pd_len}" "$cidr"; then
                log_error "PD pool ${pd_prefix}/${pd_len} overlaps subnet ${cidr}."
                continue
            fi
            if [[ "$mode" == "append" && -f "$KEA6_CONF" ]]; then
                check_existing_subnet6_overlap "$KEA6_CONF" "${pd_prefix}/${pd_len}" || continue
            fi
            break
        done
    fi

    local dns6_raw dns6_norm=""
    while true; do
        safe_read -p "  IPv6 DNS server(s) comma-separated (Enter to skip, e.g. 2606:4700:4700::1111): " dns6_raw
        is_cancel "$dns6_raw" && { log_warn "Cancelled."; return 0; }
        [ -z "$dns6_raw" ] && break
        if dns6_norm=$(validate_and_normalize_dns6 "$dns6_raw"); then
            break
        fi
        log_error "Invalid IPv6 DNS list (link-local/multicast/loopback addresses are rejected)."
    done

    local dsearch_raw domain_search=""
    while true; do
        safe_read -p "  Domain search list comma-separated (optional, Enter to skip): " dsearch_raw
        is_cancel "$dsearch_raw" && { log_warn "Cancelled."; return 0; }
        [ -z "$dsearch_raw" ] && break
        if domain_search=$(validate_domain_search_list "$dsearch_raw"); then
            break
        fi
        log_error "Invalid domain search list."
    done

    local pref_lt valid_lt max_lt rapid_in rapid_commit="false"
    while true; do
        safe_read -p "  Preferred lifetime in seconds (60-31536000) [3600]: " pref_lt
        is_cancel "$pref_lt" && { log_warn "Cancelled."; return 0; }
        pref_lt="${pref_lt:-3600}"
        is_valid_lease_time "$pref_lt" && break
        log_error "Must be between 60 and 31536000 seconds."
    done

    while true; do
        local def_v=$(( pref_lt * 2 ))
        (( def_v > 31536000 )) && def_v=31536000
        safe_read -p "  Valid lifetime in seconds [${def_v}]: " valid_lt
        is_cancel "$valid_lt" && { log_warn "Cancelled."; return 0; }
        valid_lt="${valid_lt:-$def_v}"
        if is_valid_lease_time "$valid_lt" && (( valid_lt >= pref_lt )); then break; fi
        log_error "Valid lifetime must be >= preferred lifetime ($pref_lt)."
    done

    while true; do
        local def_m=$(( valid_lt * 2 ))
        (( def_m > 31536000 )) && def_m=31536000
        safe_read -p "  Max valid lifetime in seconds [${def_m}]: " max_lt
        is_cancel "$max_lt" && { log_warn "Cancelled."; return 0; }
        max_lt="${max_lt:-$def_m}"
        if is_valid_lease_time "$max_lt" && (( max_lt >= valid_lt )); then break; fi
        log_error "Max lifetime must be >= valid lifetime ($valid_lt)."
    done

    safe_read -p "  Enable rapid-commit (2-message exchange; keep 'N' for stricter security)? [y/N]: " rapid_in
    is_cancel "$rapid_in" && { log_warn "Cancelled."; return 0; }
    [[ "${rapid_in,,}" =~ ^(y|yes)$ ]] && rapid_commit="true"

    echo ""
    print_separator
    printf '%s\n' "  ${BOLD}New DHCPv6 Subnet Summary${RESET}"
    print_separator
    printf "    %-20s : %s\n" "Mode" "${mode^^}"
    printf "    %-20s : %s (bound per-subnet)\n" "Interface" "$iface"
    printf "    %-20s : %s (%s)\n" "Subnet6 (CIDR)" "$cidr" "$scope"
    printf "    %-20s : %s - %s\n" "IA_NA Pool" "$pool_start" "$pool_end"
    [ -n "$pd_prefix" ] && printf "    %-20s : %s/%s -> /%s\n" "IA_PD Pool" "$pd_prefix" "$pd_len" "$pd_del_len"
    printf "    %-20s : %s\n" "DNSv6 Servers" "${dns6_norm:-(none)}"
    printf "    %-20s : %s\n" "Domain Search" "${domain_search:-(none)}"
    printf "    %-20s : pref=%ss, valid=%ss, max=%ss\n" "Lifetimes" "$pref_lt" "$valid_lt" "$max_lt"
    printf "    %-20s : %s\n" "Rapid Commit" "$rapid_commit"
    print_separator

    safe_read -p "  Apply this DHCPv6 configuration now? [y/N]: " confirm
    [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled. No changes were made."; return 0; }

    run_tx6_with_recovery apply_kea6_config_tx \
        "$mode" "$iface" "$cidr" "$pool_start" "$pool_end" \
        "$pd_prefix" "$pd_len" "$pd_del_len" "$dns6_norm" "$domain_search" \
        "$pref_lt" "$valid_lt" "$max_lt" "$rapid_commit"
}

prompt_add_reservation6() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Add DHCPv6 Static Reservation (DUID / MAC -> IPv6)${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    ensure_runtime_tools_v6 || return 1
    local subnet_id=""
    select_subnet6_id subnet_id "Select Subnet6 ID for reservation (or 'c' to cancel): " || return 0

    local clean_tmp subnet_cidr
    clean_tmp=$(make_temp_file) || return 1
    normalize_kea_json "$KEA6_CONF" "$clean_tmp" || { rm -f -- "$clean_tmp"; return 1; }
    subnet_cidr=$(jq -r --argjson sid "$subnet_id" '.Dhcp6.subnet6[] | select(.id == $sid) | .subnet // ""' "$clean_tmp")
    rm -f -- "$clean_tmp"

    echo "    1) Match client by DUID (RFC 8415 standard, e.g. 00:01:00:01:...)"
    echo "    2) Match client by MAC address (hw-address, direct LAN segments)"
    local id_choice id_type="" id_raw id_norm=""
    while true; do
        safe_read -p "  Identifier type [1/2] (default: 1): " id_choice
        is_cancel "$id_choice" && { log_warn "Cancelled."; return 0; }
        id_choice="${id_choice:-1}"
        case "$id_choice" in
            1) id_type="duid"; break ;;
            2) id_type="hw-address"; break ;;
            *) log_error "Choose 1 or 2." ;;
        esac
    done

    while true; do
        if [[ "$id_type" == "duid" ]]; then
            safe_read -p "  Client DUID (hex bytes, e.g. 00:03:00:01:aa:bb:cc:dd:ee:ff): " id_raw
            is_cancel "$id_raw" && { log_warn "Cancelled."; return 0; }
            id_norm=$(normalize_duid "$id_raw") && break
            log_error "Invalid RFC 8415 DUID (3-128 hex bytes, valid type 1-4, non-zero)."
        else
            safe_read -p "  Client MAC address (e.g. aa:bb:cc:dd:ee:ff): " id_raw
            is_cancel "$id_raw" && { log_warn "Cancelled."; return 0; }
            id_norm=$(normalize_mac "$id_raw") && break
            log_error "Invalid unicast MAC address."
        fi
    done

    local res_ip6=""
    while true; do
        safe_read -p "  Static IPv6 address inside ${subnet_cidr}: " res_ip6
        is_cancel "$res_ip6" && { log_warn "Cancelled."; return 0; }
        if ! ipv6_is_usable_host_in_cidr "$res_ip6" "$subnet_cidr"; then
            log_error "${res_ip6} is not a usable host IPv6 address inside ${subnet_cidr}."
            continue
        fi
        check_reservation6_conflicts "$KEA6_CONF" "$subnet_id" "$id_type" "$id_norm" "$res_ip6" "" || continue
        break
    done

    local res_pd=""
    while true; do
        safe_read -p "  Optional static delegated prefix (e.g. fd00:10:101::/64, Enter to skip): " res_pd
        is_cancel "$res_pd" && { log_warn "Cancelled."; return 0; }
        [ -z "$res_pd" ] && break
        if ! validate_ipv6_subnet "$res_pd"; then
            log_error "Invalid IPv6 prefix."
            continue
        fi
        check_reservation6_conflicts "$KEA6_CONF" "$subnet_id" "$id_type" "$id_norm" "" "$res_pd" || continue
        break
    done

    local hostname=""
    while true; do
        safe_read -p "  Hostname (optional, Enter to skip): " hostname
        is_cancel "$hostname" && { log_warn "Cancelled."; return 0; }
        [ -z "$hostname" ] && break
        is_valid_hostname "$hostname" && break
        log_error "Invalid hostname."
    done

    safe_read -p "  Add DHCPv6 reservation (${id_type}=${id_norm} -> ${res_ip6})? [y/N]: " confirm
    [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }

    run_tx6_with_recovery add_kea6_reservation_tx "$subnet_id" "$id_type" "$id_norm" "${res_ip6,,}" "${res_pd,,}" "$hostname"
}

prompt_delete_reservation6() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Delete DHCPv6 Static Reservation${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    ensure_runtime_tools_v6 || return 1
    local subnet_id=""
    select_subnet6_id subnet_id "Select Subnet6 ID containing the reservation (or 'c' to cancel): " || return 0
    echo ""
    print_reservations6_table "$subnet_id" || return 0
    echo ""

    echo "    1) Delete by DUID"
    echo "    2) Delete by MAC address (hw-address)"
    local id_choice id_type="" id_raw id_norm=""
    while true; do
        safe_read -p "  Identifier type [1/2] (default: 1): " id_choice
        is_cancel "$id_choice" && { log_warn "Cancelled."; return 0; }
        id_choice="${id_choice:-1}"
        case "$id_choice" in
            1) id_type="duid"; break ;;
            2) id_type="hw-address"; break ;;
            *) log_error "Choose 1 or 2." ;;
        esac
    done

    while true; do
        safe_read -p "  Enter ${id_type} to delete: " id_raw
        is_cancel "$id_raw" && { log_warn "Cancelled."; return 0; }
        if [[ "$id_type" == "duid" ]]; then
            id_norm=$(normalize_duid "$id_raw") && break
            log_error "Invalid DUID format."
        else
            id_norm=$(normalize_mac "$id_raw") && break
            log_error "Invalid MAC format."
        fi
    done

    safe_read -p "  Confirm deletion of reservation (${id_type}=${id_norm}) in Subnet6 ID ${subnet_id}? [y/N]: " confirm
    [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }

    run_tx6_with_recovery delete_kea6_reservation_tx "$subnet_id" "$id_type" "$id_norm"
}

prompt_manage_interfaces6() {
    clear
    while true; do
        print_banner
        printf '%s\n' "  ${BOLD}DHCPv6 Listening Interfaces Management${RESET}"
        print_separator
        if [ -f "$KEA6_CONF" ] && command -v jq >/dev/null 2>&1; then
            local clean_tmp ifaces_str
            clean_tmp=$(make_temp_file) || clean_tmp=""
            if [ -n "$clean_tmp" ] && normalize_kea_json "$KEA6_CONF" "$clean_tmp" 2>/dev/null; then
                ifaces_str=$(jq -r '(.Dhcp6["interfaces-config"].interfaces // []) | join(", ")' "$clean_tmp")
                log_info "Configured Dhcp6 interfaces: ${ifaces_str:-(none)}"
            fi
            [ -n "$clean_tmp" ] && rm -f -- "$clean_tmp"
        else
            log_warn "DHCPv6 configuration file not found ($KEA6_CONF)."
        fi
        echo ""
        echo "    1) List OS IPv6 Interfaces & Link-Local Readiness"
        echo "    2) Add Listening Interface to Dhcp6"
        echo "    3) Remove Listening Interface from Dhcp6"
        echo "    0) Back to DHCPv6 Menu"
        print_separator

        safe_read -p "  Select an option [0-3]: " if6_opt
        case "$if6_opt" in
            1)
                clear; print_banner
                list_network_interfaces_v6
                pause_and_clear "Press [Enter] to return..."
                ;;
            2)
                ensure_runtime_tools_v6 || { pause_and_clear "Press [Enter] to return..."; continue; }
                list_network_interfaces_v6
                local new_if=""
                safe_read -p "  Interface to add to Dhcp6 (or 'c' to cancel): " new_if
                if ! is_cancel "$new_if"; then
                    if ! is_valid_interface "$new_if"; then
                        log_error "Invalid or non-existent OS interface."
                    elif ! check_ipv6_kernel_enabled "$new_if"; then
                        :
                    elif ! interface_has_ipv6_link_local "$new_if"; then
                        log_error "Interface '${new_if}' lacks link-local fe80:: address required by kea-dhcp6."
                    else
                        run_tx6_with_recovery add_kea6_interface_tx "$new_if"
                    fi
                fi
                pause_and_clear "Press [Enter] to return..."
                ;;
            3)
                ensure_runtime_tools_v6 || { pause_and_clear "Press [Enter] to return..."; continue; }
                local del_if=""
                safe_read -p "  Interface to remove from Dhcp6 (or 'c' to cancel): " del_if
                if ! is_cancel "$del_if" && [ -n "$del_if" ]; then
                    if [[ "$del_if" == "*" ]] || is_valid_interface_name "$del_if"; then
                        run_tx6_with_recovery remove_kea6_interface_tx "$del_if"
                    else
                        log_error "Invalid interface name."
                    fi
                fi
                pause_and_clear "Press [Enter] to return..."
                ;;
            0|b|back|c|cancel|q) clear; return 0 ;;
            *) log_error "Invalid option."; sleep 1; clear ;;
        esac
    done
}

# ----------------------------- DHCPv6 Lease Viewer ----------------------------

# Parses Kea memfile6 CSV (supports both IA_NA and IA_PD; sanitizes control/ANSI chars)
parse_leases6_tsv() {
    local mode="${1:-active}"
    [ -f "$LEASE6_FILE" ] || return 1

    local now
    now=$(date +%s)

    LC_ALL=C awk -F',' -v now="$now" -v mode="$mode" '
        function clean_field(s) {
            gsub(/^[ \t\r\n"]+|[ \t\r\n"]+$/, "", s)
            gsub(/\033\[[0-9;?]*[ -\/]*[@-~]/, "", s)
            gsub(/\033\][^\007\033]*(\007|\033\\)/, "", s)
            gsub(/[[:cntrl:]]/, "", s)
            return s
        }
        NR == 1 {
            c_addr=1; c_duid=2; c_vlt=3; c_exp=4; c_sid=5; c_type=7; c_plen=9; c_host=12; c_hw=13; c_state=14
            for (i=1; i<=NF; i++) {
                h = clean_field(tolower($i))
                if (h == "address")             c_addr = i
                else if (h == "duid")           c_duid = i
                else if (h == "valid_lifetime") c_vlt = i
                else if (h == "expire")         c_exp = i
                else if (h == "subnet_id")      c_sid = i
                else if (h == "lease_type")     c_type = i
                else if (h == "prefix_len")     c_plen = i
                else if (h == "hostname")       c_host = i
                else if (h == "hwaddr")         c_hw = i
                else if (h == "state")          c_state = i
            }
            next
        }
        {
            addr = clean_field($c_addr)
            if (addr == "") next
            duid  = clean_field($c_duid)
            vlt   = clean_field($c_vlt)
            exp_t = clean_field($c_exp)
            sid   = clean_field($c_sid)
            ltype = clean_field($c_type)
            plen  = clean_field($c_plen)
            host  = (c_host <= NF) ? clean_field($c_host) : ""
            hw    = (c_hw <= NF) ? clean_field($c_hw) : ""
            st    = (c_state <= NF) ? clean_field($c_state) : "0"
            if (st == "") st = "0"

            key = addr "/" plen
            if (!(key in seen)) {
                order[++n] = key
                seen[key] = 1
            }
            l_addr[key] = (ltype == "2" && plen != "" && plen != "128") ? (addr "/" plen) : addr
            l_type[key] = (ltype == "2") ? "IA_PD" : "IA_NA"
            l_duid[key] = duid
            l_hw[key]   = hw
            l_vlt[key]  = vlt + 0
            l_exp[key]  = exp_t + 0
            l_sid[key]  = sid
            l_host[key] = host
            l_st[key]   = st + 0
        }
        END {
            for (i=1; i<=n; i++) {
                k = order[i]
                status = "active"
                if (l_st[k] == 1) status = "declined"
                else if (l_st[k] == 2) status = "reclaimed"
                else if (l_vlt[k] <= 0 || l_exp[k] <= 0) status = "released"
                else if (l_exp[k] <= now) status = "expired"

                if (mode == "active" && status != "active") continue
                printf "%s\t%s\t%s\t%s\t%s\t%d\t%s\t%s\n", \
                    l_addr[k], l_type[k], (l_duid[k] != "" ? l_duid[k] : "-"), \
                    (l_hw[k] != "" ? l_hw[k] : "-"), (l_sid[k] != "" ? l_sid[k] : "-"), \
                    l_exp[k], (l_host[k] != "" ? l_host[k] : "-"), status
            }
        }
    ' "$LEASE6_FILE" | sort -t$'\t' -k5,5n -k1,1
}

print_leases6_table() {
    local mode="${1:-active}" query="${2:-}"
    local query_lc="${query,,}" now count=0
    if [ ! -f "$LEASE6_FILE" ]; then
        log_info "DHCPv6 lease file not found: $LEASE6_FILE"
        return 1
    fi

    now=$(date +%s)
    local -a rows=()
    local addr ltype duid hw sid exp host status
    while IFS=$'\t' read -r addr ltype duid hw sid exp host status; do
        [ -z "$addr" ] && continue
        if [ -n "$query_lc" ]; then
            if [[ "${addr,,}" != *"$query_lc"* && "${duid,,}" != *"$query_lc"* && "${hw,,}" != *"$query_lc"* && "${host,,}" != *"$query_lc"* ]]; then
                continue
            fi
        fi
        rows+=("${addr}"$'\t'"${ltype}"$'\t'"${duid}"$'\t'"${hw}"$'\t'"${sid}"$'\t'"${exp}"$'\t'"${host}"$'\t'"${status}")
        ((++count))
    done < <(parse_leases6_tsv "$mode")

    if (( count == 0 )); then
        log_info "No matching DHCPv6 leases found (Mode: ${mode})."
        return 1
    fi

    printf "    ${BOLD}%-3s %-26s %-6s %-22s %-5s %-18s %s${RESET}\n" "#" "IPv6 / PREFIX" "TYPE" "DUID (TRUNC)" "SID" "EXPIRES" "STATE"
    print_separator
    local idx=1 row rem_str st_badge
    for row in "${rows[@]}"; do
        IFS=$'\t' read -r addr ltype duid hw sid exp host status <<< "$row"
        rem_str=$(format_remaining_duration "$exp" "$now")
        case "$status" in
            active)   st_badge="${GREEN}${status}${RESET}" ;;
            expired)  st_badge="${YELLOW}${status}${RESET}" ;;
            declined) st_badge="${RED}${status}${RESET}" ;;
            *)        st_badge="${DIM}${status}${RESET}" ;;
        esac
        printf "    %-3d %-26s %-6s %-22s %-5s %-18s %s\n" \
            "$idx" "${addr:0:26}" "$ltype" "${duid:0:22}" "$sid" "$rem_str" "$st_badge"
        ((++idx))
    done
    return 0
}

# ----------------------------- DHCPv6 Firewall (UDP 547 + Link-Local Scope) ---

get_configured_kea6_interfaces() {
    [ -f "$KEA6_CONF" ] && command -v jq >/dev/null 2>&1 || return 1
    local clean_tmp entry dev
    clean_tmp=$(make_temp_file) || return 1
    normalize_kea_json "$KEA6_CONF" "$clean_tmp" 2>/dev/null || { rm -f -- "$clean_tmp"; return 1; }
    while IFS= read -r entry; do
        [ -z "$entry" ] || [[ "$entry" == "*" ]] && continue
        dev="${entry%%/*}"
        is_valid_interface_name "$dev" && printf '%s\n' "$dev"
    done < <(jq -r '.Dhcp6["interfaces-config"].interfaces[]? // empty' "$clean_tmp" 2>/dev/null | sort -u)
    rm -f -- "$clean_tmp"
}

check_firewall_dhcp6_status() {
    local fw
    fw=$(detect_firewall_backend)
    log_info "Detected active firewall (DHCPv6): ${BOLD}${fw}${RESET}"

    case "$fw" in
        firewalld)
            local zone services ports rich
            zone=$(firewall-cmd --get-default-zone 2>/dev/null || echo "public")
            services=$(firewall-cmd --zone="$zone" --list-services 2>/dev/null || true)
            ports=$(firewall-cmd --zone="$zone" --list-ports 2>/dev/null || true)
            rich=$(firewall-cmd --zone="$zone" --list-rich-rules 2>/dev/null || true)
            if grep -qw 'dhcpv6' <<< "$services" || grep -qE '(^| )547/udp( |$)' <<< "$ports" || grep -q '547' <<< "$rich"; then
                log_success "DHCPv6 server port (UDP 547 / service dhcpv6) is allowed in firewalld zone '${zone}'."
            else
                log_warn "UDP 547 (DHCPv6 server) is NOT allowed in firewalld zone '${zone}'."
            fi
            ;;
        ufw)
            local ufw_out
            ufw_out=$(ufw status 2>/dev/null || true)
            if echo "$ufw_out" | grep -qiE '(547/udp|547.*ALLOW|dhcpv6.*ALLOW)'; then
                log_success "UFW allows DHCPv6 server port (UDP 547)."
                echo "$ufw_out" | grep -iE '(547|546|dhcpv6)' | sed 's/^/    /' || true
            else
                log_warn "UFW is active and no ALLOW rule for UDP 547 was detected."
            fi
            ;;
        nftables)
            local nft_rules
            nft_rules=$(nft list ruleset 2>/dev/null || true)
            if echo "$nft_rules" | grep -qE 'udp dport.*(547|dhcpv6-server)'; then
                log_success "Found nftables rule referencing DHCPv6 UDP port 547."
                echo "$nft_rules" | grep -E 'udp dport.*(547|546|dhcpv6)' | sed 's/^/    /' | head -n 10
            else
                log_warn "nftables active, but no explicit UDP 547 allow rule was detected."
            fi
            ;;
        iptables)
            if command -v ip6tables >/dev/null 2>&1; then
                local ip6_in
                ip6_in=$(ip6tables -S INPUT 2>/dev/null || true)
                if echo "$ip6_in" | grep -qE '(-p udp|--protocol udp).*--dport 547.*ACCEPT'; then
                    log_success "ip6tables INPUT allows DHCPv6 UDP port 547."
                    echo "$ip6_in" | grep -E '547|546' | sed 's/^/    /'
                else
                    log_warn "No explicit ip6tables INPUT ACCEPT rule for UDP 547 found."
                fi
            else
                log_warn "ip6tables binary not found."
            fi
            ;;
        none)
            log_info "No active firewall enforcing IPv6 rules."
            ;;
    esac
}

firewall6_allow_dhcp() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Allow DHCPv6 Server Traffic (UDP 547 - Least Privilege)${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    local fw
    fw=$(detect_firewall_backend)
    log_info "Active firewall backend: ${BOLD}${fw}${RESET}"
    [[ "$fw" == "none" ]] && { log_warn "No active firewall detected."; return 0; }

    local -a kea6_ifaces=()
    mapfile -t kea6_ifaces < <(get_configured_kea6_interfaces 2>/dev/null || true)
    local def_iface=""
    (( ${#kea6_ifaces[@]} > 0 )) && def_iface="${kea6_ifaces[0]}"

    list_network_interfaces_v6
    local scope_iface="" iface_in=""
    while true; do
        safe_read -p "  Restrict UDP 547 to interface${def_iface:+ [$def_iface]} ('all' for any, 'c' to cancel): " iface_in
        is_cancel "$iface_in" && { log_warn "Cancelled."; return 0; }
        iface_in=$(trim_ws "$iface_in")
        if [ -z "$iface_in" ] && [ -n "$def_iface" ]; then
            scope_iface="$def_iface"; break
        elif [[ "${iface_in,,}" == "all" || "$iface_in" == "*" ]]; then
            scope_iface=""; log_warn "Exposing UDP 547 on ALL interfaces increases DHCPv6 attack surface."; break
        elif is_valid_interface "$iface_in"; then
            scope_iface="$iface_in"; break
        fi
        log_error "Invalid interface."
    done

    # Hardening: Direct DHCPv6 clients always originate from fe80::/10 (RFC 8415)
    local src_ll="yes" ll_in=""
    safe_read -p "  Restrict source to link-local fe80::/10 (recommended for direct LAN; 'n' if using DHCPv6 relays)? [Y/n]: " ll_in
    is_cancel "$ll_in" && { log_warn "Cancelled."; return 0; }
    [[ "${ll_in,,}" =~ ^(n|no)$ ]] && src_ll="no"

    case "$fw" in
        firewalld)
            local zone=""
            [ -n "$scope_iface" ] && zone=$(firewall-cmd --get-zone-of-interface="$scope_iface" 2>/dev/null || true)
            [[ -z "$zone" || "$zone" == "no zone" ]] && zone=$(firewall-cmd --get-default-zone 2>/dev/null || echo "public")
            safe_read -p "  Apply firewalld DHCPv6 UDP 547 rule in zone '${zone}'? [y/N]: " confirm
            [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }
            if [[ "$src_ll" == "yes" ]]; then
                firewall-cmd --permanent --zone="$zone" \
                    --add-rich-rule='rule family="ipv6" source address="fe80::/10" port port="547" protocol="udp" accept' >/dev/null && \
                firewall-cmd --reload >/dev/null
            else
                firewall-cmd --permanent --zone="$zone" --add-service=dhcpv6 >/dev/null && \
                firewall-cmd --reload >/dev/null
            fi && {
                audit_log "firewall6_allow" "firewalld zone=${zone} src_ll=${src_ll} port=547/udp"
                log_success "firewalld updated for DHCPv6 (UDP 547, fe80::/10=${src_ll}) in zone '${zone}'."
            } || { log_error "Failed to apply firewalld DHCPv6 rule."; return 1; }
            ;;
        ufw)
            local -a cmd=(ufw allow in)
            [ -n "$scope_iface" ] && cmd+=(on "$scope_iface")
            cmd+=(proto udp)
            [[ "$src_ll" == "yes" ]] && cmd+=(from fe80::/10) || cmd+=(from ::/0)
            cmd+=(to any port 547 comment 'Kea DHCPv6')
            log_info "Will run: ${cmd[*]}"
            safe_read -p "  Apply this UFW DHCPv6 rule? [y/N]: " confirm
            [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }
            if "${cmd[@]}"; then
                audit_log "firewall6_allow" "ufw iface=${scope_iface:-all} src_ll=${src_ll} port=547/udp"
                log_success "UFW DHCPv6 rule added."
            else
                log_error "Failed to add UFW DHCPv6 rule."
                return 1
            fi
            ;;
        nftables)
            if nft list chain inet filter input >/dev/null 2>&1; then
                local -a nft_args=()
                [ -n "$scope_iface" ] && nft_args+=(iifname "$scope_iface")
                [[ "$src_ll" == "yes" ]] && nft_args+=(ip6 saddr fe80::/10)
                safe_read -p "  Apply runtime nftables UDP 547 rule to inet filter input? [y/N]: " confirm
                [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }
                if nft add rule inet filter input "${nft_args[@]}" udp dport 547 accept comment '"Kea-DHCPv6"'; then
                    audit_log "firewall6_allow" "nftables iface=${scope_iface:-all} src_ll=${src_ll} dport=547"
                    log_success "Runtime nftables DHCPv6 rule added (remember to persist /etc/nftables.conf)."
                else
                    log_error "Failed to add nftables DHCPv6 rule."
                    return 1
                fi
            else
                log_warn "Custom nftables layout detected; add manually: ip6 saddr fe80::/10 udp dport 547 accept"
            fi
            ;;
        iptables)
            if ! command -v ip6tables >/dev/null 2>&1; then
                log_error "ip6tables command not found."
                return 1
            fi
            local -a ip6_args=()
            [ -n "$scope_iface" ] && ip6_args+=(-i "$scope_iface")
            [[ "$src_ll" == "yes" ]] && ip6_args+=(-s fe80::/10)
            safe_read -p "  Apply ip6tables INPUT ACCEPT rule for UDP 547? [y/N]: " confirm
            [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }
            if ! ip6tables -C INPUT "${ip6_args[@]}" -p udp --dport 547 -j ACCEPT 2>/dev/null; then
                ip6tables -I INPUT 1 "${ip6_args[@]}" -p udp --dport 547 -j ACCEPT || return 1
            fi
            audit_log "firewall6_allow" "ip6tables iface=${scope_iface:-all} src_ll=${src_ll} port=547/udp"
            log_success "ip6tables rule added for DHCPv6 UDP 547."
            ;;
    esac
    log_info "Reminder: Do not block ICMPv6 Neighbor Discovery (types 133-136) on LAN interfaces."
}

firewall6_remove_dhcp() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Remove DHCPv6 Server Firewall Rules (UDP 547)${RESET} ${DIM}(type 'c' to cancel)${RESET}"
    print_separator

    local fw
    fw=$(detect_firewall_backend)
    log_info "Active firewall backend: ${BOLD}${fw}${RESET}"
    [[ "$fw" == "none" ]] && { log_warn "No active firewall detected."; return 0; }

    safe_read -p "  Remove DHCPv6 UDP 547 allow rules from ${fw}? [y/N]: " confirm
    [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }

    case "$fw" in
        firewalld)
            local zone
            zone=$(firewall-cmd --get-default-zone 2>/dev/null || echo "public")
            firewall-cmd --permanent --zone="$zone" --remove-service=dhcpv6 >/dev/null 2>&1 || true
            firewall-cmd --permanent --zone="$zone" --remove-port=547/udp >/dev/null 2>&1 || true
            firewall-cmd --permanent --zone="$zone" \
                --remove-rich-rule='rule family="ipv6" source address="fe80::/10" port port="547" protocol="udp" accept' >/dev/null 2>&1 || true
            firewall-cmd --reload >/dev/null 2>&1 || true
            audit_log "firewall6_remove" "firewalld zone=${zone} removed dhcpv6/547"
            log_success "DHCPv6 rules removed from firewalld zone '${zone}'."
            ;;
        ufw)
            local rule_num
            while IFS= read -r rule_num; do
                [ -z "$rule_num" ] && continue
                ufw --force delete "$rule_num" >/dev/null 2>&1 || true
            done < <(ufw status numbered 2>/dev/null | grep -E '547(/udp)?|Kea DHCPv6' | sed -n 's/^\[[[:space:]]*\([0-9][0-9]*\)\].*/\1/p' | sort -rn)
            audit_log "firewall6_remove" "ufw removed 547/udp rules"
            log_success "Matching DHCPv6 UDP 547 rules removed from UFW."
            ;;
        nftables)
            if nft -a list chain inet filter input >/dev/null 2>&1; then
                local handle
                while IFS= read -r handle; do
                    [ -z "$handle" ] && continue
                    nft delete rule inet filter input handle "$handle" 2>/dev/null || true
                done < <(nft -a list chain inet filter input 2>/dev/null | grep -E 'udp dport 547|Kea-DHCPv6' | awk '{print $NF}')
                audit_log "firewall6_remove" "nftables removed inet filter input dport=547"
                log_success "Matching DHCPv6 UDP 547 rules removed from nftables inet filter input."
            else
                log_warn "Custom nftables layout detected; remove UDP 547 rules manually."
            fi
            ;;
        iptables)
            if command -v ip6tables >/dev/null 2>&1; then
                local rule_spec
                while IFS= read -r rule_spec; do
                    [ -z "$rule_spec" ] && continue
                    local -a tokens=()
                    read -ra tokens <<< "${rule_spec#-A }"
                    ip6tables -D "${tokens[@]}" 2>/dev/null || true
                done < <(ip6tables -S INPUT 2>/dev/null | grep -E -- '--dport 547\b')
                audit_log "firewall6_remove" "ip6tables removed INPUT dport=547"
                log_success "Matching DHCPv6 UDP 547 rules removed from ip6tables INPUT."
            fi
            ;;
    esac
}

firewall6_management_menu() {
    clear
    while true; do
        print_banner
        printf '%s\n' "  ${BOLD}DHCPv6 Firewall Management (UDP 547 + fe80::/10)${RESET}"
        print_separator
        echo "    1) Check DHCPv6 Firewall Status & UDP 547 Rules"
        echo "    2) Allow DHCPv6 Traffic (Least Privilege: UDP 547 + Interface + fe80::/10)"
        echo "    3) Remove DHCPv6 Rules (Close UDP 547)"
        echo "    0) Back to DHCPv6 Menu"
        print_separator

        safe_read -p "  Select an option [0-3]: " fw6_opt
        case "$fw6_opt" in
            1)
                clear; print_banner
                printf '%s\n' "  ${BOLD}DHCPv6 Firewall Status${RESET}"; print_separator
                check_firewall_dhcp6_status
                pause_and_clear "Press [Enter] to return..."
                ;;
            2) firewall6_allow_dhcp; pause_and_clear "Press [Enter] to return..." ;;
            3) firewall6_remove_dhcp; pause_and_clear "Press [Enter] to return..." ;;
            0|b|back|c|cancel|q) clear; return 0 ;;
            *) log_error "Invalid option."; sleep 1; clear ;;
        esac
    done
}

# ----------------------------- DHCPv6 Service Management ----------------------

service6_action() {
    local action="$1"
    clear
    print_banner
    printf '%s\n' "  ${BOLD}DHCPv6 Service Action: ${action^^} (${KEA6_SVC})${RESET}"
    print_separator

    if ! command -v systemctl >/dev/null 2>&1; then
        log_error "systemctl is not available on this system."
        return 1
    fi

    case "$action" in
        start|restart|reload)
            if [ -f "$KEA6_CONF" ]; then
                log_info "Validating DHCPv6 configuration ($KEA6_CONF) before ${action}..."
                if ! validate_kea6_config "$KEA6_CONF"; then
                    log_error "${action^} aborted: DHCPv6 configuration validation failed."
                    return 1
                fi
                log_success "DHCPv6 configuration syntax is valid."
            fi
            if systemctl "$action" "$KEA6_SVC"; then
                sleep 1
                if systemctl is-active --quiet "$KEA6_SVC" 2>/dev/null; then
                    audit_log "service6_${action}" "service=$KEA6_SVC"
                    log_success "Service '$KEA6_SVC' ${action} succeeded and is active."
                    return 0
                fi
            fi
            log_error "Service '$KEA6_SVC' failed to ${action}. Check: journalctl -u $KEA6_SVC -n 20 --no-pager"
            return 1
            ;;
        stop)
            safe_read -p "  Confirm stopping DHCPv6 service '$KEA6_SVC'? [y/N]: " confirm
            [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Cancelled."; return 0; }
            if systemctl stop "$KEA6_SVC"; then
                audit_log "service6_stop" "service=$KEA6_SVC"
                log_success "Service '$KEA6_SVC' stopped."
                return 0
            fi
            log_error "Failed to stop service '$KEA6_SVC'."
            return 1
            ;;
        enable|disable)
            if systemctl "$action" "$KEA6_SVC"; then
                audit_log "service6_${action}" "service=$KEA6_SVC"
                log_success "Service '$KEA6_SVC' ${action}d on boot."
                return 0
            fi
            log_error "Failed to ${action} service '$KEA6_SVC'."
            return 1
            ;;
    esac
}

service6_management_menu() {
    clear
    detect_kea_service_and_owner
    while true; do
        print_banner
        local svc6_active="unknown" svc6_enabled="unknown" a_badge e_badge
        if command -v systemctl >/dev/null 2>&1; then
            svc6_active=$(systemctl is-active "$KEA6_SVC" 2>/dev/null || true)
            svc6_enabled=$(systemctl is-enabled "$KEA6_SVC" 2>/dev/null || true)
            [ -z "$svc6_active" ] && svc6_active="unknown"
            [ -z "$svc6_enabled" ] && svc6_enabled="unknown"
        fi
        [[ "$svc6_active" == "active" ]] && a_badge="${GREEN}${svc6_active}${RESET}" || a_badge="${YELLOW}${svc6_active}${RESET}"
        [[ "$svc6_enabled" == "enabled" ]] && e_badge="${GREEN}${svc6_enabled}${RESET}" || e_badge="${YELLOW}${svc6_enabled}${RESET}"

        printf '%s\n' "  ${BOLD}DHCPv6 Service Management${RESET} ${DIM}(${KEA6_SVC})${RESET}"
        printf '%s\n' "  ${DIM}Status: ${a_badge}${DIM} | Boot: ${e_badge}${RESET}"
        print_separator
        echo "    1) Start Service (${KEA6_SVC})"
        echo "    2) Stop Service (${KEA6_SVC})"
        echo "    3) Restart Service (${KEA6_SVC})"
        echo "    4) Reload Service (${KEA6_SVC})"
        echo "    5) Enable Service on Boot"
        echo "    6) Disable Service on Boot"
        echo "    0) Back to DHCPv6 Menu"
        print_separator

        safe_read -p "  Select an option [0-6]: " s6_opt
        case "$s6_opt" in
            1) service6_action start; pause_and_clear "Press [Enter] to return..." ;;
            2) service6_action stop; pause_and_clear "Press [Enter] to return..." ;;
            3) service6_action restart; pause_and_clear "Press [Enter] to return..." ;;
            4) service6_action reload; pause_and_clear "Press [Enter] to return..." ;;
            5) service6_action enable; pause_and_clear "Press [Enter] to return..." ;;
            6) service6_action disable; pause_and_clear "Press [Enter] to return..." ;;
            0|b|back|c|cancel|q) clear; return 0 ;;
            *) log_error "Invalid option."; sleep 1; clear ;;
        esac
    done
}

# ----------------------------- DHCPv6 Diagnostics & Security Audit ------------

debug_and_validate_v6() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}DHCPv6 Validation, Sysctl Checks & Security Audit${RESET}"
    print_separator

    log_info "OS        : $DISTRO_NAME (Family: $DISTRO_FAMILY, PkgMgr: $PKG_MGR)"
    log_info "Service6  : $KEA6_SVC (User: $KEA6_USER, Group: $KEA6_GROUP)"
    log_info "Config6   : $KEA6_CONF"

    if [ -f "$KEA6_CONF" ]; then
        local perms mode_oct conf_dir conf_dir_mode
        perms=$(stat -c '%a %U:%G' -- "$KEA6_CONF" 2>/dev/null || echo "unknown")
        mode_oct=$(stat -c '%a' -- "$KEA6_CONF" 2>/dev/null || echo "")
        log_info "Perms     : $perms"
        if [[ "$mode_oct" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode_oct & 0027) != 0 )); then
            log_warn "DHCPv6 config permissions ($mode_oct) are overly permissive; recommended: 640 (root:${KEA_GROUP})."
        fi
        conf_dir=$(dirname "$KEA6_CONF")
        conf_dir_mode=$(stat -c '%a' -- "$conf_dir" 2>/dev/null || echo "")
        if [[ "$conf_dir_mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$conf_dir_mode & 0027) != 0 )); then
            log_warn "Config directory ($conf_dir) permissions ($conf_dir_mode) should be 750."
        fi
        if validate_kea6_config "$KEA6_CONF"; then
            log_success "kea-dhcp6 -t passed."
        fi

        if command -v jq >/dev/null 2>&1; then
            local clean_tmp
            clean_tmp=$(make_temp_file) || clean_tmp=""
            if [ -n "$clean_tmp" ] && normalize_kea_json "$KEA6_CONF" "$clean_tmp" 2>/dev/null; then
                if jq -e 'any(.Dhcp6["interfaces-config"].interfaces[]?; . == "*")' "$clean_tmp" >/dev/null 2>&1; then
                    log_warn "Security notice: wildcard '*' is configured in Dhcp6 interfaces-config; bind explicit LAN interfaces."
                fi
                if jq -e 'any(.Dhcp6.subnet6[]?; .["rapid-commit"] == true)' "$clean_tmp" >/dev/null 2>&1; then
                    log_warn "Security notice: rapid-commit is enabled on one or more subnet6 entries (higher spoof/exhaustion risk)."
                fi
                local unbound
                unbound=$(jq -r '[.Dhcp6.subnet6[]? | select((.interface // "") == "")] | length' "$clean_tmp" 2>/dev/null || echo 0)
                if (( unbound > 0 )); then
                    log_warn "Security notice: ${unbound} subnet6 entry/entries lack explicit per-subnet 'interface' binding."
                fi
            fi
            [ -n "$clean_tmp" ] && rm -f -- "$clean_tmp"
        fi
    else
        log_warn "DHCPv6 config file does not exist yet ($KEA6_CONF)."
    fi

    print_separator
    local first_iface=""
    first_iface=$(get_configured_kea6_interfaces 2>/dev/null | head -n 1 || true)
    check_ipv6_sysctl_security "$first_iface"

    print_separator
    printf '%s\n' "  ${BOLD}DHCPv6 Storage, Backup & Systemd Hardening Audit:${RESET}"
    local lease6_dir lease6_mode bkp6_mode
    lease6_dir=$(dirname "$LEASE6_FILE")
    if [ -d "$lease6_dir" ]; then
        lease6_mode=$(stat -c '%a' -- "$lease6_dir" 2>/dev/null || echo "")
        if [[ "$lease6_mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$lease6_mode & 0007) != 0 )); then
            log_warn "LeaseDir6 : ${lease6_dir} (mode ${lease6_mode}) is world-accessible; recommended: 770 or 750."
        else
            log_success "LeaseDir6 : ${lease6_dir} (mode ${lease6_mode:-unknown})"
        fi
    fi
    if [ -f "$LEASE6_FILE" ]; then
        local lease6_owner
        lease6_owner=$(stat -c '%U:%G' -- "$LEASE6_FILE" 2>/dev/null || echo "unknown")
        if [[ "$lease6_owner" != "${KEA6_USER}:${KEA6_GROUP}" ]]; then
            log_warn "LeaseFile6: ${LEASE6_FILE} owned by ${lease6_owner}; expected ${KEA6_USER}:${KEA6_GROUP}."
        else
            log_success "LeaseFile6: ${LEASE6_FILE} (owner ${lease6_owner})"
        fi
    fi

    if [ -d "$BACKUP6_DIR" ]; then
        bkp6_mode=$(stat -c '%a' -- "$BACKUP6_DIR" 2>/dev/null || echo "")
        if [[ "$bkp6_mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$bkp6_mode & 0077) != 0 )); then
            log_warn "BackupDir6: ${BACKUP6_DIR} (mode ${bkp6_mode}) should be restricted to 700."
        else
            log_success "BackupDir6: ${BACKUP6_DIR} (mode ${bkp6_mode:-unknown})"
        fi

        local bkp_file b_ok=0 b_legacy=0 b_bad=0 v_rc=0
        while IFS= read -r bkp_file; do
            [ -f "$bkp_file" ] || continue
            v_rc=0
            verify_backup_integrity "$bkp_file" || v_rc=$?
            case "$v_rc" in
                0) ((++b_ok)) ;;
                2) ((++b_legacy)) ;;
                *) ((++b_bad)) ;;
            esac
        done < <(find "$BACKUP6_DIR" -maxdepth 1 -type f -name 'kea-dhcp6.conf.*.bak' 2>/dev/null)
        if (( b_bad > 0 )); then
            log_warn "Backups6  : ${b_ok} verified, ${b_legacy} legacy, ${b_bad} FAILED integrity/permission check!"
        else
            log_info "Backups6  : ${b_ok} SHA-256 verified, ${b_legacy} legacy."
        fi
    fi

    if command -v systemctl >/dev/null 2>&1; then
        local s_nnp s_ps
        s_nnp=$(systemctl show -p NoNewPrivileges --value "$KEA6_SVC" 2>/dev/null || echo "unknown")
        s_ps=$(systemctl show -p ProtectSystem --value "$KEA6_SVC" 2>/dev/null || echo "unknown")
        log_info "Systemd6  : NoNewPrivileges=${s_nnp:-no}, ProtectSystem=${s_ps:-no}"
        print_separator
        printf '%s\n' "  ${BOLD}DHCPv6 Service Status:${RESET}"
        systemctl status "$KEA6_SVC" --no-pager -l 2>&1 | sed 's/^/  /' | head -n 15
    fi

    print_separator
    printf '%s\n' "  ${BOLD}UDP6 Port 547 Listener:${RESET}"
    if command -v ss >/dev/null 2>&1; then
        ss -ulnp -6 2>/dev/null | grep -E '(:547\b|kea-dhcp6)' | sed 's/^/    /' || log_warn "Nothing listening on UDP6 port 547."
    fi

    print_separator
    check_firewall_dhcp6_status

    print_separator
    printf '%s\n' "  ${BOLD}Recent DHCPv6 Logs (last 10 entries):${RESET}"
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -u "$KEA6_SVC" -n 10 --no-pager 2>/dev/null | sed 's/^/  /'
    fi
}

prompt_rollback_v6() {
    clear
    print_banner
    printf '%s\n' "  ${BOLD}Rollback Kea DHCPv6 Configuration${RESET}"
    print_separator

    if [ -L "$BACKUP6_DIR" ]; then
        log_error "Security error: DHCPv6 backup directory cannot be a symlink ($BACKUP6_DIR)."
        return 1
    fi
    if [ ! -d "$BACKUP6_DIR" ]; then
        log_warn "No DHCPv6 backup directory found ($BACKUP6_DIR)."
        return 0
    fi

    local -a backups=() backup_tags=()
    local f v_rc=0
    while IFS= read -r f; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        v_rc=0
        verify_backup_integrity "$f" || v_rc=$?
        if (( v_rc == 0 )); then
            backups+=("$f"); backup_tags+=("${GREEN}[SHA-256 OK]${RESET}")
        elif (( v_rc == 2 )); then
            backups+=("$f"); backup_tags+=("${YELLOW}[legacy/no-sha256]${RESET}")
        else
            log_warn "Skipping untrusted or tampered DHCPv6 backup: $(basename "$f")"
        fi
    done < <(find "$BACKUP6_DIR" -maxdepth 1 -type f -name 'kea-dhcp6.conf.*.bak' -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2-)

    (( ${#backups[@]} == 0 )) && { log_warn "No valid DHCPv6 backups available in $BACKUP6_DIR."; return 0; }

    local i=1 idx=0 b
    for b in "${backups[@]}"; do
        printf "    %2d) %-45s %s\n" "$i" "$(basename "$b")" "${backup_tags[$idx]}"
        ((++i)); ((++idx))
    done
    echo ""

    local choice
    while true; do
        safe_read -p "  Select DHCPv6 backup number to restore (or 'c' to cancel): " choice
        is_cancel "$choice" && { log_warn "Cancelled."; return 0; }
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#backups[@]} )); then break; fi
        log_error "Invalid selection."
    done

    local selected="${backups[$((choice - 1))]}"
    safe_read -p "  Confirm rollback to $(basename "$selected")? [y/N]: " confirm
    [[ ! "${confirm,,}" =~ ^(y|yes)$ ]] && { log_warn "Rollback cancelled."; return 0; }

    run_tx6_with_recovery rollback_kea6_config_tx "$selected"
}

dhcpv6_management_menu() {
    clear
    detect_kea_service_and_owner
    while true; do
        print_banner
        local svc6_state
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$KEA6_SVC" 2>/dev/null; then
            svc6_state="${GREEN}active${RESET}"
        else
            svc6_state="${YELLOW}inactive${RESET}"
        fi
        printf '%s\n' "  ${BOLD}DHCPv6 Management Hub${RESET} ${DIM}(Service: ${KEA6_SVC} | ${svc6_state}${DIM})${RESET}"
        print_separator
        echo "    1) Install / Verify kea-dhcp6 & Dependencies"
        echo "    2) Add DHCPv6 Subnet (IA_NA + Optional IA_PD)"
        echo "    3) List Configured DHCPv6 Subnets"
        echo "    4) Delete DHCPv6 Subnet (by ID)"
        echo "    5) Manage Static Reservations (List / Add / Delete DUID & MAC)"
        echo "    6) Manage Listening Interfaces (View / Add / Remove)"
        echo "    7) View / Search DHCPv6 Leases (IA_NA & IA_PD)"
        echo "    8) DHCPv6 Validation, Sysctl Checks & Security Audit"
        echo "    9) DHCPv6 Firewall Management (UDP 547 + fe80::/10)"
        echo "   10) DHCPv6 Service Management (Start / Stop / Restart / Reload / Boot)"
        echo "   11) Rollback DHCPv6 Configuration (SHA-256 Verified)"
        echo "    0) Back to Main Menu"
        print_separator

        safe_read -p "  Select an option [0-11]: " v6_opt
        case "$v6_opt" in
            1) install_dependencies_v6; pause_and_clear "Press [Enter] to return to DHCPv6 Menu..." ;;
            2) prompt_add_subnet6; pause_and_clear "Press [Enter] to return to DHCPv6 Menu..." ;;
            3)
                clear; print_banner
                printf '%s\n' "  ${BOLD}Configured DHCPv6 Subnets${RESET}"; print_separator
                print_subnets6_table || true
                pause_and_clear "Press [Enter] to return to DHCPv6 Menu..."
                ;;
            4)
                clear; print_banner
                printf '%s\n' "  ${BOLD}Delete DHCPv6 Subnet${RESET}"; print_separator
                local del_sid=""
                if select_subnet6_id del_sid "Enter Subnet6 ID to delete (or 'c' to cancel): "; then
                    safe_read -p "  Confirm deletion of Subnet6 ID ${del_sid}? [y/N]: " del_c
                    [[ "${del_c,,}" =~ ^(y|yes)$ ]] && run_tx6_with_recovery delete_kea6_subnet_tx "$del_sid"
                fi
                pause_and_clear "Press [Enter] to return to DHCPv6 Menu..."
                ;;
            5)
                clear; print_banner
                printf '%s\n' "  ${BOLD}DHCPv6 Static Reservations${RESET}"; print_separator
                print_reservations6_table || true
                echo ""
                echo "    1) Add Reservation (DUID / MAC -> IPv6 / Prefix)"
                echo "    2) Delete Reservation"
                echo "    0) Back"
                safe_read -p "  Select [0-2]: " r6_opt
                case "$r6_opt" in
                    1) prompt_add_reservation6; pause_and_clear "Press [Enter] to return to DHCPv6 Menu..." ;;
                    2) prompt_delete_reservation6; pause_and_clear "Press [Enter] to return to DHCPv6 Menu..." ;;
                    *) clear ;;
                esac
                ;;
            6) prompt_manage_interfaces6 ;;
            7)
                clear; print_banner
                printf '%s\n' "  ${BOLD}DHCPv6 Leases (${LEASE6_FILE})${RESET}"; print_separator
                local l6_q=""
                safe_read -p "  Optional filter (IPv6 / DUID / MAC / Hostname, Enter for all active): " l6_q
                if ! is_cancel "$l6_q"; then
                    print_leases6_table "active" "$l6_q" || true
                fi
                pause_and_clear "Press [Enter] to return to DHCPv6 Menu..."
                ;;
            8) debug_and_validate_v6; pause_and_clear "Press [Enter] to return to DHCPv6 Menu..." ;;
            9) firewall6_management_menu ;;
            10) service6_management_menu ;;
            11) prompt_rollback_v6; pause_and_clear "Press [Enter] to return to DHCPv6 Menu..." ;;
            0|b|back|c|cancel|q) clear; return 0 ;;
            *) log_error "Invalid option."; sleep 1; clear ;;
        esac
    done
}

# ----------------------------- IP Tools Menu (DHCPv4) -------------------------

ip_tools_menu() {
    clear
    while true; do
        print_banner
        printf '%s\n' "  ${BOLD}IP Tools & Calculators (DHCPv4)${RESET}"
        print_separator
        echo "    1) Subnet Calculator (IP + mask -> network/broadcast/hosts)"
        echo "    2) Pool Utilization Report"
        echo "    3) Suggest Next Free IP in a Configured Subnet"
        echo "    0) Back to Main Menu"
        print_separator

        safe_read -p "  Select an option [0-3]: " ip_opt
        case "$ip_opt" in
            1)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}Subnet Calculator${RESET} ${DIM}(type 'c' to cancel)${RESET}"
                print_separator
                local ip mask
                safe_read -p "  IP address or CIDR (e.g. 192.168.10.5/24): " ip
                is_cancel "$ip" && { pause_and_clear "Press [Enter] to return..."; continue; }
                ip=$(trim_ws "$ip")
                if [[ "$ip" == */* ]]; then
                    mask="${ip#*/}"
                    ip="${ip%/*}"
                    calc_ipv4_subnet "$ip" "/$mask" || true
                else
                    safe_read -p "  Netmask or CIDR prefix (e.g. /24 or 255.255.255.0): " mask
                    is_cancel "$mask" && { pause_and_clear "Press [Enter] to return..."; continue; }
                    mask=$(trim_ws "$mask")
                    [ -z "$mask" ] && mask="/24"
                    calc_ipv4_subnet "$ip" "$mask" || true
                fi
                pause_and_clear "Press [Enter] to return to IP Tools..."
                ;;
            2)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}DHCPv4 Pool Utilization Report${RESET}"
                print_separator
                print_pool_utilization || true
                pause_and_clear "Press [Enter] to return to IP Tools..."
                ;;
            3)
                clear
                print_banner
                printf '%s\n' "  ${BOLD}Suggest Next Free IP${RESET} ${DIM}(type 'c' to cancel)${RESET}"
                print_separator
                ensure_runtime_tools || { pause_and_clear "Press [Enter] to return..."; continue; }
                local sid
                if select_subnet_id sid "Select Subnet ID (or 'c' to cancel): "; then
                    echo ""
                    local suggested
                    if suggested=$(suggest_next_free_ip "$sid"); then
                        log_success "Suggested next free out-of-pool IP in Subnet ID ${sid}: ${BOLD}${suggested}${RESET}"
                    fi
                fi
                pause_and_clear "Press [Enter] to return to IP Tools..."
                ;;
            0|b|back|c|cancel|q)
                clear
                return 0
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                clear
                ;;
        esac
    done
}

# ----------------------------- Main Menu Loop ---------------------------------

main_menu() {
    clear
    while true; do
        print_banner
        local svc_state svc6_state
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$KEA_SVC" 2>/dev/null; then
            svc_state="${GREEN}active${RESET}"
        else
            svc_state="${YELLOW}inactive${RESET}"
        fi
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$KEA6_SVC" 2>/dev/null; then
            svc6_state="${GREEN}active${RESET}"
        else
            svc6_state="${YELLOW}inactive${RESET}"
        fi

        printf '%s\n' "  ${DIM}OS: ${DISTRO_NAME} | DHCPv4: ${KEA_SVC} (${svc_state}${DIM}) | DHCPv6: ${KEA6_SVC} (${svc6_state}${DIM})${RESET}"
        print_separator
        echo "    1) Install / Verify ISC Kea DHCPv4 & Dependencies"
        echo "    2) Manage DHCPv4 Subnets (Add / Edit / Delete)"
        echo "    3) Manage DHCPv4 Static Host Reservations (MAC -> IP CRUD)"
        echo "    4) Manage DHCPv4 Listening Interfaces (View / Add / Remove)"
        echo "    5) DHCPv4 Lease Viewer, Search & Pool Utilization"
        echo "    6) Validate DHCPv4 Config & Service Diagnostics"
        echo "    7) Rollback DHCPv4 Configuration from Backup"
        echo "    8) DHCPv4 Service Management (Start / Stop / Restart / Reload / Enable / Disable)"
        echo "    9) DHCPv4 Firewall Management (Check & Configure UDP 67)"
        echo "   10) Manage DHCPv6 (Subnets, IA_PD, Reservations, Leases, Firewall, Service & Audit)"
        echo "   11) IP Tools & Calculators (Subnet / Pool / Next-Free IP)"
        echo "    0) Exit"
        print_separator

        safe_read -p "  Select an option [0-11]: " opt
        case "$opt" in
            1) install_dependencies; pause_and_clear "Press [Enter] to return to the main menu..." ;;
            2) subnet_management_menu ;;
            3) reservations_management_menu ;;
            4) interface_management_menu ;;
            5) lease_viewer_menu ;;
            6) debug_and_validate; pause_and_clear "Press [Enter] to return to the main menu..." ;;
            7) prompt_rollback; pause_and_clear "Press [Enter] to return to the main menu..." ;;
            8) service_management_menu ;;
            9) firewall_management_menu ;;
            10) dhcpv6_management_menu ;;
            11) ip_tools_menu ;;
            0|q|quit|exit)
                echo ""
                log_info "Goodbye!"
                exit 0
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                clear
                ;;
        esac
    done
}

# ----------------------------- Entry Point ------------------------------------

check_bash_version
check_root
validate_runtime_paths
init_temp_workspace
setup_signal_traps
detect_environment
main_menu