#!/bin/bash

# ==============================================================================
# DHCP SERVER INTERACTIVE SETUP SCRIPT
# Features: Auto-detection, Interactive Config, Rollback, Debug/Validation,
#           Cancel at any prompt, Automatic Screen Clearing, Append/Replace
# ==============================================================================

# Reminder: This script are still in development and some feature maybe not included or build yet

# Model that help building this script: GPT-6 Luna, DeepSeek V4.1 Flash, SubQ Savant 1.4, Crux Alpha Stealth Model, Beam 1.0 Contributor, Glyph Cluster


# ----------------------------- Security Environment Hardening -----------------
unset CDPATH ENV BASH_ENV GLOBIGNORE LD_PRELOAD LD_LIBRARY_PATH \
      PYTHONPATH PYTHONSTARTUP PYTHONHOME PERL5OPT RUBYOPT TMPDIR 2>/dev/null || true
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
IFS=$' \t\n'
umask 027
hash -r 2>/dev/null || true

# ----------------------------- UI Colors & Formatting -------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
RESET='\033[0m'

DHCPD_CONF_OVERRIDE="${DHCPD_CONF_OVERRIDE:-${DHCPD_CONF:-}}"
DHCPD_CONF="${DHCPD_CONF_OVERRIDE:-/etc/dhcp/dhcpd.conf}"
AUDIT_LOG_PATH="${DHCP_SETUP_AUDIT_LOG:-/var/log/dhcp-setup.log}"
DHCPD_LEASE_FILE="${DHCPD_LEASE_FILE:-}"
SCRIPT_TMP_DIR=""

# ----------------------------- Helper Functions -------------------------------

print_banner() {
    echo -e "${CYAN}${BOLD}╔═══════════════════════════════════════════════════════════════════╗${RESET}"
    echo -e "${CYAN}${BOLD}║              DHCP SERVER INTERACTIVE SETUP TOOL                   ║${RESET}"
    echo -e "${CYAN}${BOLD}╚═══════════════════════════════════════════════════════════════════╝${RESET}"
    echo ""
}

print_separator() {
    echo -e "${DIM}─────────────────────────────────────────────────────────────────────${RESET}"
}

log_info()    { echo -e "  ${BLUE}${BOLD}[INFO]${RESET}    $1"; }
log_success() { echo -e "  ${GREEN}${BOLD}[OK]${RESET}      $1"; }
log_warn()    { echo -e "  ${YELLOW}${BOLD}[WARN]${RESET}    $1"; }
log_error()   { echo -e "  ${RED}${BOLD}[ERROR]${RESET}   $1"; }

# Check if input indicates user wants to cancel
is_cancel() {
    local val="${1,,}"
    [[ "$val" =~ ^(c|cancel|q|quit|exit)$ ]]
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
                log_warn "EOF input (Ctrl+D) ignored. Use the exit menu option or press Ctrl+C to quit."
                continue
            fi
            return "$__sr_rc"
        fi
    done
}

# ----------------------------- Interrupt & Signal Protection ------------------

INTERRUPT_WINDOW="${DHCP_INTERRUPT_WINDOW:-5}"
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
        log_warn "Exit confirmation received during an active transaction; rolling back DHCP configuration..."
        mutation_restore_changed || true
        mutation_cleanup_candidates
        MUTATION_ACTIVE=0
        mutation_release_lock
    else
        log_warn "Exit confirmation received (second Ctrl+C). Stopping script safely..."
    fi
    cleanup_on_exit 2>/dev/null || true
    trap - INT TERM HUP QUIT EXIT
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
        log_warn "WARNING: A DHCP configuration transaction is active (automatic rollback will run if terminated)."
    fi

    log_info "Press ${BOLD}Ctrl+C${RESET} again within ${BOLD}${INTERRUPT_WINDOW} seconds${RESET} to exit, or continue input to keep running."
}

setup_signal_traps() {
    trap 'handle_interrupt_signal INT'  INT
    trap 'handle_interrupt_signal TERM' TERM
    trap 'handle_interrupt_signal HUP'  HUP
    trap 'handle_interrupt_signal QUIT' QUIT
    trap 'cleanup_on_exit' EXIT
}

cleanup_on_exit() {
    if [ -n "${SCRIPT_TMP_DIR:-}" ] && [ -d "${SCRIPT_TMP_DIR:-}" ] && [ ! -L "${SCRIPT_TMP_DIR:-}" ]; then
        rm -rf -- "$SCRIPT_TMP_DIR"
    fi
    SCRIPT_TMP_DIR=""
}

trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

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

audit_log() {
    local action="$1" detail="${2:-}"
    local log_dir actor ts safe_action safe_detail
    log_dir=$(dirname "$AUDIT_LOG_PATH")
    [ -L "$log_dir" ] && return 1
    [ -L "$AUDIT_LOG_PATH" ] && return 1
    mkdir -p -- "$log_dir" 2>/dev/null || return 1
    actor="${SUDO_USER:-root}"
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
    return 0
}

# --- BUG FIX helpers: IPv4 validation & correct broadcast computation ---------

# Returns 0 if $1 is a syntactically valid IPv4 address (0-255 per octet)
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

# Returns 0 if $1 is a usable contiguous DHCP netmask (/1 through /30).
is_valid_netmask() {
    is_valid_ipv4 "$1" || return 1
    local mask prefix=0 bit_seen_zero=0 i
    mask=$(ipv4_to_int "$1") || return 1
    for ((i=31; i>=0; i--)); do
        if (( (mask >> i) & 1 )); then
            (( bit_seen_zero == 0 )) || return 1
            prefix=$((prefix + 1))
        else
            bit_seen_zero=1
        fi
    done
    (( prefix >= 1 && prefix <= 30 ))
}

# Computes broadcast address from an aligned network + netmask.
compute_broadcast() {
    local net="$1" msk="$2" net_int mask_int bcast_int
    is_valid_ipv4 "$net" && is_valid_ipv4 "$msk" || { echo ""; return 1; }
    net_int=$(ipv4_to_int "$net") || { echo ""; return 1; }
    mask_int=$(ipv4_to_int "$msk") || { echo ""; return 1; }
    bcast_int=$(( net_int | (~mask_int & 0xFFFFFFFF) ))
    int_to_ipv4 "$bcast_int"
}

subnet_network_valid() {
    local network mask network_int mask_int
    network="$1"; mask="$2"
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

# Calculate subnet details from an IP + mask (CIDR or dotted netmask).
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
    echo -e "  ${BOLD}IPv4 Subnet Calculation${RESET}"
    print_separator
    printf "    %-22s : %s\n" "Input IP" "$ip"
    printf "    %-22s : %s\n" "Netmask (dotted)" "$netmask"
    printf "    %-22s : /%s\n" "Prefix length" "$prefix"
    printf "    %-22s : %s\n" "Network address" "$(int_to_ipv4 "$net_int")"
    printf "    %-22s : %s\n" "Broadcast address" "$(int_to_ipv4 "$bcast_int")"
    printf "    %-22s : %s\n" "First usable host" "$(int_to_ipv4 "$first")"
    printf "    %-22s : %s\n" "Last usable host" "$(int_to_ipv4 "$last")"
    printf "    %-22s : %s\n" "Total addresses" "$total_hosts"
    printf "    %-22s : %s\n" "Usable hosts" "$usable_hosts"
    print_separator
    return 0
}

# parse mask or cidr helper (needed by calc_ipv4_subnet)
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

is_valid_lease_time() {
    [[ "$1" =~ ^[1-9][0-9]{0,9}$ ]]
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

is_valid_interface_name() {
    [[ "$1" =~ ^[A-Za-z0-9_.:-]+$ ]]
}

is_valid_interface() {
    local iface="$1"
    is_valid_interface_name "$iface" && [ -e "/sys/class/net/$iface" ]
}

has_required_directive() {
    local directive="$1" config_file="$2" pattern
    case "$directive" in
        authoritative) pattern='^[[:space:]]*authoritative[[:space:]]*;' ;;
        subnet) pattern='^[[:space:]]*subnet[[:space:]]+[0-9.]+[[:space:]]+netmask[[:space:]]+[0-9.]+' ;;
        default-lease-time|max-lease-time) pattern="^[[:space:]]*${directive}[[:space:]]+[0-9]+[[:space:]]*;" ;;
        *) return 2 ;;
    esac
    grep -qE "$pattern" "$config_file" 2>/dev/null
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

make_candidate_file() {
    local target="$1" result_var="$2" dir tmp
    dir=$(dirname "$target")
    mkdir -p "$dir" || return 1
    tmp=$(mktemp "${dir}/.dhcp-setup.XXXXXX") || return 1
    mutation_register_candidate "$tmp"
    printf -v "$result_var" '%s' "$tmp"
}

install_candidate_file() {
    local candidate="$1" target="$2"
    if [ -L "$target" ]; then
        log_error "Refusing to overwrite symlink target: $target"
        return 1
    fi
    mkdir -p "$(dirname "$target")" || return 1
    chmod 644 "$candidate" || return 1
    # Enforce least-privilege ceiling: never allow world write or group/other write
    chmod go-w,o-rwx -- "$candidate" || return 1
    mv -f "$candidate" "$target" || return 1
    mutation_unregister_candidate "$candidate"
    mutation_mark_changed "$target" || true
    return 0
}

create_backup_file() {
    local source="$1" backup="$2" dir tmp sha_file sha_tmp digest
    dir=$(dirname "$backup")
    if [ -L "$source" ] || [ ! -f "$source" ]; then
        log_error "Refusing to back up missing or symlink source: $source"
        return 1
    fi
    if [ -L "$backup" ]; then
        log_error "Refusing to write backup to symlink: $backup"
        return 1
    fi
    mkdir -p "$dir" || return 1
    tmp=$(mktemp "${dir}/.dhcp-setup-backup.XXXXXX") || return 1
    mutation_register_candidate "$tmp"
    if ! cp -p "$source" "$tmp" || ! chmod 600 -- "$tmp"; then
        rm -f "$tmp"
        mutation_unregister_candidate "$tmp"
        return 1
    fi
    if ! mv -f "$tmp" "$backup"; then
        rm -f "$tmp"
        mutation_unregister_candidate "$tmp"
        return 1
    fi
    mutation_unregister_candidate "$tmp"

    # Write SHA-256 integrity sidecar for tamper detection
    sha_file="${backup}.sha256"
    if [ ! -L "$sha_file" ] && digest=$(compute_sha256 "$backup"); then
        sha_tmp=$(mktemp "${dir}/.dhcp-setup-sha.XXXXXX") || return 0
        mutation_register_candidate "$sha_tmp"
        if printf '%s  %s\n' "$digest" "$(basename "$backup")" > "$sha_tmp" && chmod 600 -- "$sha_tmp"; then
            mv -f "$sha_tmp" "$sha_file" 2>/dev/null || rm -f "$sha_tmp"
        else
            rm -f "$sha_tmp"
        fi
        mutation_unregister_candidate "$sha_tmp"
    fi
    return 0
}

restore_config_file() {
    local target="$1" backup="$2" existed="$3" restore_tmp
    if [[ "$existed" == 1 ]]; then
        make_candidate_file "$target" restore_tmp || return 1
        cp -p "$backup" "$restore_tmp" || { rm -f "$restore_tmp"; return 1; }
        install_candidate_file "$restore_tmp" "$target" || { rm -f "$restore_tmp"; return 1; }
    else
        rm -f "$target"
    fi
}

MUTATION_LOCK_PATH="${DHCP_SETUP_LOCK_PATH:-/run/lock/dhcp-setup.lock}"
MUTATION_LOCK_FD=""
MUTATION_ACTIVE=0
MUTATION_CANDIDATES=()
MUTATION_TARGETS=()
MUTATION_BACKUPS=()
MUTATION_EXISTED=()
MUTATION_CHANGED=()
MUTATION_OLD_INT=""
MUTATION_OLD_TERM=""

mutation_register_candidate() {
    [ "$MUTATION_ACTIVE" -eq 1 ] && MUTATION_CANDIDATES+=("$1")
}

mutation_unregister_candidate() {
    local candidate="$1" kept=()
    for candidate_path in "${MUTATION_CANDIDATES[@]}"; do
        [ "$candidate_path" == "$candidate" ] || kept+=("$candidate_path")
    done
    MUTATION_CANDIDATES=("${kept[@]}")
}

mutation_register_snapshot() {
    local target="$1" backup="$2" existed="$3" index
    for index in "${!MUTATION_TARGETS[@]}"; do
        [ "${MUTATION_TARGETS[$index]}" == "$target" ] && return 0
    done
    MUTATION_TARGETS+=("$target")
    MUTATION_BACKUPS+=("$backup")
    MUTATION_EXISTED+=("$existed")
    MUTATION_CHANGED+=(0)
}

mutation_mark_changed() {
    local target="$1" index
    for index in "${!MUTATION_TARGETS[@]}"; do
        if [ "${MUTATION_TARGETS[$index]}" == "$target" ]; then
            MUTATION_CHANGED[$index]=1
            return 0
        fi
    done
    return 1
}

mutation_forget_changed() {
    local target="$1" index
    for index in "${!MUTATION_TARGETS[@]}"; do
        [ "${MUTATION_TARGETS[$index]}" == "$target" ] && MUTATION_CHANGED[$index]=0
    done
}

mutation_restore_changed() {
    local index failed=0
    for index in "${!MUTATION_TARGETS[@]}"; do
        if [ "${MUTATION_CHANGED[$index]}" -eq 1 ]; then
            if [ "${MUTATION_EXISTED[$index]}" -eq 1 ] && [ ! -f "${MUTATION_BACKUPS[$index]}" ]; then
                log_error "Recovery snapshot for ${MUTATION_TARGETS[$index]} is missing."
                failed=1
                continue
            fi
            restore_config_file "${MUTATION_TARGETS[$index]}" "${MUTATION_BACKUPS[$index]}" "${MUTATION_EXISTED[$index]}" || {
                log_error "Could not recover ${MUTATION_TARGETS[$index]} from ${MUTATION_BACKUPS[$index]:-(previously absent)}."
                failed=1
            }
            [ "$failed" -eq 1 ] || MUTATION_CHANGED[$index]=0
        fi
    done
    return "$failed"
}

mutation_cleanup_candidates() {
    local candidate
    for candidate in "${MUTATION_CANDIDATES[@]}"; do
        [ -n "$candidate" ] && rm -f "$candidate" "${candidate}.new"
    done
    MUTATION_CANDIDATES=()
}

mutation_restore_traps() {
    if [ -n "$MUTATION_OLD_INT" ]; then eval "$MUTATION_OLD_INT"; else trap - INT; fi
    if [ -n "$MUTATION_OLD_TERM" ]; then eval "$MUTATION_OLD_TERM"; else trap - TERM; fi
}

mutation_signal() {
    local signal="$1" status=130
    [ "$signal" == TERM ] && status=143
    log_warn "Received SIG${signal}; recovering the active DHCP setup operation."
    mutation_restore_changed || true
    mutation_cleanup_candidates
    mutation_restore_traps
    if [ -n "$MUTATION_LOCK_FD" ]; then
        flock -u "$MUTATION_LOCK_FD" 2>/dev/null || true
        eval "exec ${MUTATION_LOCK_FD}>&-"
    fi
    exit "$status"
}

with_mutation_lock() {
    local action_rc=0 cleanup_rc=0
    mkdir -p "$(dirname "$MUTATION_LOCK_PATH")" || { log_error "Could not create mutation lock directory."; return 1; }
    exec {MUTATION_LOCK_FD}>"$MUTATION_LOCK_PATH" || { log_error "Could not open DHCP mutation lock."; return 1; }
    if ! flock -n "$MUTATION_LOCK_FD"; then
        eval "exec ${MUTATION_LOCK_FD}>&-"
        MUTATION_LOCK_FD=""
        log_error "Another DHCP configuration or rollback operation is already running."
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
    if [ "$action_rc" -ne 0 ]; then mutation_restore_changed || cleanup_rc=1; fi
    mutation_cleanup_candidates
    setup_signal_traps
    MUTATION_ACTIVE=0
    flock -u "$MUTATION_LOCK_FD" 2>/dev/null || cleanup_rc=1
    eval "exec ${MUTATION_LOCK_FD}>&-"
    MUTATION_LOCK_FD=""
    (( cleanup_rc == 0 )) || return 1
    return "$action_rc"
}

# Pause and clear screen before returning to main menu
pause_and_clear() {
    echo ""
    safe_read -p "  Press [Enter] to return to the main menu..." _
    clear
}

# ----------------------------- Root Check -------------------------------------

check_root() {
    if [ "$EUID" -ne 0 ]; then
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

validate_safe_abs_path() {
    local label="$1" path="$2"
    [ -n "$path" ] || return 1
    [[ "$path" == /* && "$path" != "/" ]] || return 1
    [[ "$path" != *$'\n'* && "$path" != *$'\t'* ]] || return 1
    [[ "$path" != *".."* ]] || return 1
    return 0
}

check_path_symlink_safety() {
    local label="$1" path="$2" parent
    parent=$(dirname "$path")
    [ -L "$path" ] && { log_error "Security error: ${label} cannot be a symlink (${path})."; return 1; }
    [ -L "$parent" ] && { log_error "Security error: parent of ${label} cannot be a symlink (${parent})."; return 1; }
    return 0
}

validate_runtime_paths() {
    local p
    for p in "$DHCPD_CONF" "$MUTATION_LOCK_PATH" "$AUDIT_LOG_PATH"; do
        validate_safe_abs_path "path" "$p" || { log_error "Invalid path: $p"; exit 1; }
        check_path_symlink_safety "path" "$p" || exit 1
    done
    if [ -n "${IFACE_CONFIG_FILE:-}" ]; then
        validate_safe_abs_path "IFACE_CONFIG_FILE" "$IFACE_CONFIG_FILE" || { log_error "Invalid interface config path."; exit 1; }
        check_path_symlink_safety "IFACE_CONFIG_FILE" "$IFACE_CONFIG_FILE" || exit 1
    fi
}

# ----------------------------- Package Manager Detection ----------------------

PKG_MGR=""
DISTRO_NAME="Unknown"
DISTRO_FAMILY=""
DHCP_PKG=""
DHCP_SERVICE=""
IFACE_CONFIG_FILE=""
IFACE_VAR=""

resolve_distro_family() {
    local os_id="${1,,}" os_like="${2,,}"
    case " ${os_id} " in
        *" debian "*|*" ubuntu "*|*" raspbian "*|*" linuxmint "*|*" kali "*)
            printf 'debian\n'
            ;;
        *" rhel "*|*" rocky "*|*" almalinux "*|*" centos "*|*" ol "*|*" fedora "*)
            printf 'redhat\n'
            ;;
        *)
            case " ${os_like} " in
                *" debian "*|*" ubuntu "*) printf 'debian\n' ;;
                *" rhel "*|*" fedora "*) printf 'redhat\n' ;;
                *) return 1 ;;
            esac
            ;;
    esac
}

select_package_manager_for_family() {
    case "$1" in
        debian)
            command -v apt >/dev/null 2>&1 || return 1
            PKG_MGR="apt"
            ;;
        redhat)
            if command -v dnf >/dev/null 2>&1; then
                PKG_MGR="dnf"
            elif command -v yum >/dev/null 2>&1; then
                PKG_MGR="yum"
            else
                return 1
            fi
            ;;
        *)
            return 1
            ;;
    esac
}

select_package_manager_fallback() {
    if command -v apt >/dev/null 2>&1; then
        PKG_MGR="apt"
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
    elif command -v yum >/dev/null 2>&1; then
        PKG_MGR="yum"
    elif command -v pacman >/dev/null 2>&1; then
        PKG_MGR="pacman"
    elif command -v zypper >/dev/null 2>&1; then
        PKG_MGR="zypper"
    else
        return 1
    fi
}

select_dhcpd_conf_path() {
    local package_manager="$1" distro_family="${2:-}"
    if [ -n "$DHCPD_CONF_OVERRIDE" ]; then
        DHCPD_CONF="$DHCPD_CONF_OVERRIDE"
    elif [[ "$distro_family" == "redhat" ]]; then
        DHCPD_CONF="/etc/dhcp/dhcpd.conf"
    elif [[ "$package_manager" == "pacman" || "$package_manager" == "zypper" ]]; then
        DHCPD_CONF="/etc/dhcpd.conf"
    else
        DHCPD_CONF="/etc/dhcp/dhcpd.conf"
    fi
}

map_dhcp_platform() {
    local package_manager="$1" distro_family="$2"
    case "$package_manager" in
        apt)
            DHCP_PKG="isc-dhcp-server"
            DHCP_SERVICE="isc-dhcp-server"
            IFACE_CONFIG_FILE="/etc/default/isc-dhcp-server"
            IFACE_VAR="INTERFACESv4"
            ;;
        dnf|yum)
            DHCP_PKG="dhcp-server"
            DHCP_SERVICE="dhcpd"
            IFACE_CONFIG_FILE="/etc/sysconfig/dhcpd"
            IFACE_VAR="DHCPDARGS"
            ;;
        pacman)
            DHCP_PKG="dhcp"
            DHCP_SERVICE="dhcpd4"
            IFACE_CONFIG_FILE="/etc/conf.d/dhcpd4"
            IFACE_VAR="DHCPD4_ARGS"
            ;;
        zypper)
            DHCP_PKG="dhcp-server"
            DHCP_SERVICE="dhcpd"
            IFACE_CONFIG_FILE="/etc/sysconfig/dhcpd"
            IFACE_VAR="DHCPD_INTERFACE"
            ;;
        *)
            return 1
            ;;
    esac
    select_dhcpd_conf_path "$package_manager" "$distro_family"
}

detect_package_manager() {
    echo -e "${BLUE}${BOLD}  Detecting System Distribution & Package Manager...${RESET}"

    local os_id="" os_like="" os_name=""
    local os_release_file="/etc/os-release"
    if [ -L "$os_release_file" ]; then
        os_release_file=$(readlink -f -- "$os_release_file" 2>/dev/null) || os_release_file=""
    fi
    if [ -n "$os_release_file" ] && [ -r "$os_release_file" ] && [ -f "$os_release_file" ]; then
        # Safely parse os-release without sourcing it
        os_id=$(grep -E '^ID=' "$os_release_file" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")
        os_like=$(grep -E '^ID_LIKE=' "$os_release_file" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")
        os_name=$(grep -E '^PRETTY_NAME=' "$os_release_file" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")
        [ -z "$os_name" ] && os_name=$(grep -E '^NAME=' "$os_release_file" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")
        DISTRO_NAME="${os_name:-Unknown}"
    fi

    if ! DISTRO_FAMILY=$(resolve_distro_family "$os_id" "$os_like"); then
        DISTRO_FAMILY=""
    fi
    if [ -n "$DISTRO_FAMILY" ]; then
        select_package_manager_for_family "$DISTRO_FAMILY" || {
            log_error "No supported package manager found for ${DISTRO_FAMILY} family."
            exit 1
        }
    elif ! select_package_manager_fallback; then
        log_error "No supported package manager found (apt, dnf, yum, pacman, zypper)."
        exit 1
    elif [[ "$PKG_MGR" == "dnf" || "$PKG_MGR" == "yum" ]]; then
        DISTRO_FAMILY="redhat"
    elif [[ "$PKG_MGR" == "apt" ]]; then
        DISTRO_FAMILY="debian"
    fi

    map_dhcp_platform "$PKG_MGR" "$DISTRO_FAMILY" || {
        log_error "No DHCP platform mapping exists for package manager ${PKG_MGR}."
        exit 1
    }

    select_dhcpd_conf_path "$PKG_MGR" "$DISTRO_FAMILY"

    if [ -z "${DHCPD_LEASE_FILE}" ]; then
        if [[ "$DISTRO_FAMILY" == "debian" ]]; then
            DHCPD_LEASE_FILE="/var/lib/dhcp/dhcpd.leases"
        else
            DHCPD_LEASE_FILE="/var/lib/dhcpd/dhcpd.leases"
        fi
    fi

    log_success "OS Detected:      ${GREEN}${DISTRO_NAME}${RESET}"
    log_success "Package Manager:  ${GREEN}${PKG_MGR}${RESET}"
    log_success "DHCP Package:     ${CYAN}${DHCP_PKG}${RESET}"
    log_success "DHCP Service:     ${CYAN}${DHCP_SERVICE}${RESET}"
}

# ==============================================================================
# MENU OPTION 1: Install DHCP Server
# ==============================================================================

install_dhcp() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Option 1] Install DHCP Server ($DHCP_PKG)${RESET}"
    print_separator
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' to return to the main menu.${RESET}\n"

    read -p "  Proceed with installing $DHCP_PKG via $PKG_MGR? [Y/n/c]: " confirm
    if is_cancel "$confirm" || [[ "$confirm" =~ ^[Nn]$ ]]; then
        log_warn "Installation cancelled by user."
        return
    fi

    local install_rc=0
    case "$PKG_MGR" in
        apt)
            apt update && apt install -y "$DHCP_PKG" || install_rc=$?
            ;;
        dnf)
            dnf install -y "$DHCP_PKG" || install_rc=$?
            ;;
        yum)
            yum install -y "$DHCP_PKG" || install_rc=$?
            ;;
        pacman)
            pacman -Sy --noconfirm "$DHCP_PKG" || install_rc=$?
            ;;
        zypper)
            zypper install -y "$DHCP_PKG" || install_rc=$?
            ;;
    esac

    if [ $install_rc -eq 0 ]; then
        log_success "DHCP Server ($DHCP_PKG) installed successfully!"
    else
        log_error "Installation failed. Check the output above for details."
    fi
}

# ==============================================================================
# MENU OPTION 2: Detect Network Interfaces
# ==============================================================================

detect_interfaces() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Option 2] Detected Network Interfaces${RESET}"
    print_separator

    # Collect non-loopback interfaces
    local ifaces=()
    if command -v ip >/dev/null 2>&1; then
        mapfile -t ifaces < <(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | sed 's/@.*$//' | grep -v '^lo$')
    fi
    # Fallback to /sys/class/net
    if [ ${#ifaces[@]} -eq 0 ]; then
        for iface_path in /sys/class/net/*; do
            [ -e "$iface_path" ] || continue
            [ "${iface_path##*/}" == "lo" ] || ifaces+=("${iface_path##*/}")
        done
    fi

    if [ ${#ifaces[@]} -eq 0 ]; then
        log_warn "No network interfaces detected (besides loopback)."
        return
    fi

    echo ""
    printf "  ${BOLD}%-5s %-16s %-8s %-20s${RESET}\n" "#" "INTERFACE" "STATE" "IP ADDRESS"
    print_separator

    for i in "${!ifaces[@]}"; do
        local iface="${ifaces[$i]}"
        local state="DOWN"
        local ip_addr="N/A"
        # BUG FIX: never embed raw \033 codes inside %s arguments - printf does
        # NOT interpret escapes in substituted values (unlike echo -e), so they
        # printed literally. Colors are applied via the format string instead.
        local state_color="$RESET" ip_color="$RESET"

        # Detect link state (store plain text + pick a color)
        if ip link show "$iface" 2>/dev/null | grep -q "state UP"; then
            state="UP";       state_color="$GREEN"
        elif ip link show "$iface" 2>/dev/null | grep -q "state UNKNOWN"; then
            state="UNKNOWN";  state_color="$YELLOW"
        else
            state="DOWN";     state_color="$RED"
        fi

        # Detect IP address (plain text; color chosen separately)
        local detected_ip
        detected_ip=$(ip -4 addr show "$iface" 2>/dev/null | grep -oP 'inet \K[\d.]+' | head -1)
        if [ -n "$detected_ip" ]; then
            ip_addr="$detected_ip"; ip_color="$GREEN"
        fi

        printf "  ${CYAN}%-5s${RESET} %-16s ${state_color}%-8s${RESET} ${ip_color}%-20s${RESET}\n" \
            "[$((i+1))]" "$iface" "$state" "$ip_addr"
    done

    echo ""
    log_info "Total interfaces found: ${BOLD}${#ifaces[@]}${RESET}"
    log_info "Use option ${CYAN}3 (Configure DHCP Server)${RESET} to bind an interface."
}

# ==============================================================================
# MENU OPTION 3: Configure DHCP Server (Full Interactive)
# ==============================================================================

configure_dhcp() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Option 3] DHCP Server Configuration Wizard${RESET}"
    print_separator
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' at ANY prompt to abort and return to the menu.${RESET}\n"

    # ------ Step 1: Interface Selection ------
    echo -e "${CYAN}${BOLD}  [Step 1/4] Select Network Interface${RESET}"

    local ifaces=()
    if command -v ip >/dev/null 2>&1; then
        mapfile -t ifaces < <(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | sed 's/@.*$//' | grep -v '^lo$')
    fi
    if [ ${#ifaces[@]} -eq 0 ]; then
        for iface_path in /sys/class/net/*; do
            [ -e "$iface_path" ] || continue
            [ "${iface_path##*/}" == "lo" ] || ifaces+=("${iface_path##*/}")
        done
    fi

    if [ ${#ifaces[@]} -gt 0 ]; then
        echo -e "  Detected interfaces:"
        for i in "${!ifaces[@]}"; do
            local iface="${ifaces[$i]}"
            local state_info=""
            if ip link show "$iface" 2>/dev/null | grep -q "state UP"; then
                state_info="${GREEN}(UP)${RESET}"
            else
                state_info="${RED}(DOWN)${RESET}"
            fi
            echo -e "    ${CYAN}[$((i+1))]${RESET} $iface $state_info"
        done
    else
        log_warn "No interfaces auto-detected."
    fi

    echo ""
    echo -e "  ${DIM}Pick one or more interfaces. Use numbers separated by spaces or commas${RESET}"
    echo -e "  ${DIM}(e.g. '1' or '1 3' or '1,2,3'), or type names directly (e.g. 'ens37 ens38').${RESET}"
    read -p "  Enter interface(s) to bind [${ifaces[0]:-eth0}] (or 'c' to cancel): " iface_input
    if is_cancel "$iface_input"; then
        log_warn "Configuration cancelled by user. No changes were made."
        return
    fi

    # ---- MULTI-SELECT (new): resolve numbers and/or names into a list ----
    local selected_ifaces="" sel_tok resolved valid_selection
    if [ -z "$iface_input" ]; then
        selected_ifaces="${ifaces[0]:-eth0}"
    else
        while true; do
            selected_ifaces=""
            valid_selection=1
            for sel_tok in ${iface_input//,/ }; do
                resolved=""
                if [[ "$sel_tok" =~ ^[0-9]+$ ]]; then
                    if (( ${#sel_tok} > 3 )) || (( 10#$sel_tok < 1 || 10#$sel_tok > ${#ifaces[@]} )); then
                        valid_selection=0
                        break
                    fi
                    resolved="${ifaces[$((10#$sel_tok-1))]}"
                else
                    resolved="$sel_tok"
                    is_valid_interface_name "$resolved" && is_valid_interface "$resolved" || { valid_selection=0; break; }
                fi
                case " $selected_ifaces " in
                    *" $resolved "*) ;;
                    *) selected_ifaces+="${selected_ifaces:+ }$resolved" ;;
                esac
            done
            if (( valid_selection )) && [ -n "$selected_ifaces" ]; then break; fi
            log_error "Invalid interface selection. Choose detected interface numbers or existing interface names."
            read -p "  Enter interface(s) to bind [${ifaces[0]:-eth0}] (or 'c' to cancel): " iface_input
            if is_cancel "$iface_input"; then
                log_warn "Configuration cancelled by user. No changes were made."
                return
            fi
            if [ -z "$iface_input" ]; then
                selected_ifaces="${ifaces[0]:-eth0}"
                break
            fi
        done
    fi
    if ! is_valid_interface "${selected_ifaces%% *}"; then
        log_error "No valid network interface was selected."
        return
    fi
    for sel_tok in $selected_ifaces; do
        is_valid_interface "$sel_tok" || { log_error "Unknown network interface: $sel_tok"; return; }
    done

    log_success "Selected interface(s): ${GREEN}${selected_ifaces}${RESET}"

    # ------ Subnet & Configuration Mode Detection ------
    local config_mode="replace"
    if [ -s "$DHCPD_CONF" ]; then
        echo -e "\n${YELLOW}${BOLD}  [Attention] Existing Configuration Detected${RESET}"
        log_info "The file $DHCPD_CONF contains existing configuration."
        while true; do
            read -p "  Do you want to (A)dd a new subnet or (R)eplace the entire config? [A/r/c]: " mode_choice
            if is_cancel "$mode_choice"; then
                log_warn "Configuration cancelled by user."
                return
            elif [[ -z "$mode_choice" || "$mode_choice" =~ ^[Aa]$ ]]; then
                config_mode="append"
                break
            elif [[ "$mode_choice" =~ ^[Rr]$ ]]; then
                echo -e "\n${RED}${BOLD}  --- SAFETY WARNING ---${RESET}"
                read -p "  Are you sure you want to OVERWRITE the existing configuration? [y/N]: " overwrite_confirm
                if [[ "$overwrite_confirm" =~ ^[Yy]$ ]]; then
                    config_mode="replace"
                    break
                fi
                log_warn "Replacement cancelled."
                return
            else
                log_error "Choose A to append, R to replace, or c to cancel."
            fi
        done
    fi

    # ------ Step 2: Global Settings ------
    local global_domain="lab.local"
    local global_dns="192.168.1.1"
    local default_lease="600"
    local max_lease="7200"

    if [ "$config_mode" == "replace" ]; then
        echo -e "\n${CYAN}${BOLD}  [Step 2/4] Global DHCP Settings${RESET}"

        while true; do
            read -p "  Domain Name [$global_domain] (or 'c' to cancel): " input
            if is_cancel "$input"; then return; fi
            [ -n "$input" ] && global_domain="$input"
            is_valid_domain "$global_domain" && break
            log_error "Enter a valid domain name."
        done

        while true; do
            read -p "  Primary DNS Server [$global_dns] (or 'c' to cancel): " input
            if is_cancel "$input"; then return; fi
            [ -n "$input" ] && global_dns="$input"
            is_valid_ipv4 "$global_dns" && break
            log_error "Enter a valid IPv4 DNS address."
        done

        while true; do
            read -p "  Default Lease Time in seconds [$default_lease] (or 'c' to cancel): " input
            if is_cancel "$input"; then return; fi
            [ -n "$input" ] && default_lease="$input"
            is_valid_lease_time "$default_lease" && break
            log_error "Lease time must be a positive integer (up to 10 digits)."
        done

        while true; do
            read -p "  Max Lease Time in seconds [$max_lease] (or 'c' to cancel): " input
            if is_cancel "$input"; then return; fi
            [ -n "$input" ] && max_lease="$input"
            if is_valid_lease_time "$max_lease" && (( 10#$max_lease >= 10#$default_lease )); then break; fi
            log_error "Max lease time must be an integer at least as large as the default lease time."
        done

        log_success "Global settings captured."
    else
        echo -e "\n${CYAN}${BOLD}  [Step 2/4] Global DHCP Settings (Skipped)${RESET}"
        log_info "Appending new subnets. Existing global settings in dhcpd.conf will be preserved."
    fi

    # ------ Step 3: Subnet Configuration ------
    echo -e "\n${CYAN}${BOLD}  [Step 3/4] Subnet Configuration${RESET}"

    local subnets=()
    local add_more="y"
    local subnet_count=1

    while [[ "$add_more" =~ ^[Yy]$ ]]; do
        echo -e "\n  ${YELLOW}${BOLD}--- Subnet #$subnet_count ---${RESET} ${DIM}(type 'c' to cancel configuration)${RESET}"

        local def_net="192.168.$((30 + (subnet_count-1)*10)).0"
        local def_mask="255.255.255.0"
        local def_start="192.168.$((30 + (subnet_count-1)*10)).100"
        local def_end="192.168.$((30 + (subnet_count-1)*10)).200"
        local def_gw="192.168.$((30 + (subnet_count-1)*10)).1"
        local defaults

        local sub_net sub_mask r_start r_end gw s_dns s_dom

        # --- BUG FIX: validate every IP input; loop until valid or cancel ---
        while true; do
            read -p "  Subnet Network IP [$def_net]: " sub_net
            if is_cancel "$sub_net"; then return; fi
            [ -z "$sub_net" ] && sub_net="$def_net"
            if is_valid_ipv4 "$sub_net"; then break; fi
            log_error "Invalid IPv4 address: '$sub_net'. Try again."
        done

        while true; do
            read -p "  Subnet Netmask [$def_mask]: " sub_mask
            if is_cancel "$sub_mask"; then return; fi
            [ -z "$sub_mask" ] && sub_mask="$def_mask"
            if is_valid_netmask "$sub_mask"; then break; fi
            log_error "Invalid netmask: '$sub_mask' (must be contiguous, e.g. 255.255.255.0)."
        done

        if ! subnet_network_valid "$sub_net" "$sub_mask"; then
            log_error "Subnet address must be aligned to a usable network mask."
            continue
        fi

        defaults=$(default_subnet_values "$sub_net" "$sub_mask") || continue
        IFS='|' read -r def_start def_end def_gw <<< "$defaults"

        # BUG FIX #3: refuse a subnet that is already declared in dhcpd.conf
        if [ -f "$DHCPD_CONF" ] && grep -qE "^[[:space:]]*subnet ${sub_net//./\\.} netmask " "$DHCPD_CONF"; then
            log_error "Subnet $sub_net is already declared in $DHCPD_CONF."
            log_info  "Use option 10 (Add Subnet to Existing Config) to extend it, or pick another network."
            continue
        fi

        local bcast
        bcast=$(compute_broadcast "$sub_net" "$sub_mask")

        while true; do
            read -p "  DHCP Range Start [$def_start]: " r_start
            if is_cancel "$r_start"; then return; fi
            [ -z "$r_start" ] && r_start="$def_start"
            if ! is_valid_ipv4 "$r_start"; then log_error "Invalid IP."; continue; fi

            read -p "  DHCP Range End   [$def_end]: " r_end
            if is_cancel "$r_end"; then return; fi
            [ -z "$r_end" ] && r_end="$def_end"
            if ! is_valid_ipv4 "$r_end"; then log_error "Invalid IP."; continue; fi

            if ! validate_subnet_pool "$sub_net" "$sub_mask" "$r_start" "$r_end"; then
                log_error "Range must be ordered and inside the usable hosts of $sub_net/$sub_mask."
                continue
            fi
            break
        done

        while true; do
            read -p "  Router / Gateway IP [$def_gw]: " gw
            if is_cancel "$gw"; then return; fi
            [ -z "$gw" ] && gw="$def_gw"
            if validate_subnet_gateway "$sub_net" "$sub_mask" "$r_start" "$r_end" "$gw"; then break; fi
            log_error "Gateway must be a usable host inside the subnet and outside the DHCP range."
        done

        while true; do
            read -p "  Subnet DNS Server [$global_dns]: " s_dns
            if is_cancel "$s_dns"; then return; fi
            [ -z "$s_dns" ] && s_dns="$global_dns"
            if is_valid_ipv4 "$s_dns"; then break; fi
            log_error "Invalid IPv4 address."
        done

        while true; do
            read -p "  Subnet Domain Name [$global_domain]: " s_dom
            if is_cancel "$s_dom"; then return; fi
            [ -z "$s_dom" ] && s_dom="$global_domain"
            is_valid_domain "$s_dom" && break
            log_error "Enter a valid domain name."
        done

        subnets+=("SUBNET=$sub_net|NETMASK=$sub_mask|RANGE_START=$r_start|RANGE_END=$r_end|ROUTER=$gw|DNS=$s_dns|DOMAIN=$s_dom|BCAST=$bcast")

        log_success "Subnet #$subnet_count captured."
        subnet_count=$((subnet_count + 1))

        read -p "  Add another subnet? [y/N/c]: " add_more
        if is_cancel "$add_more"; then return; fi
    done

    # ------ Step 4: Review & Confirm ------
    echo -e "\n${CYAN}${BOLD}  [Step 4/4] Configuration Review${RESET}"
    echo -e "${YELLOW}${BOLD}  ════════════════════════════════════════════════════════════════${RESET}"
    
    if [ "$config_mode" == "replace" ]; then
        echo -e "  ${BOLD}Config Mode:${RESET}    ${RED}REPLACE existing configuration${RESET}"
    else
        echo -e "  ${BOLD}Config Mode:${RESET}    ${GREEN}APPEND to existing configuration${RESET}"
    fi
    
    echo -e "  ${BOLD}Interface(s):${RESET}   $selected_ifaces"
    
    if [ "$config_mode" == "replace" ]; then
        echo -e "  ${BOLD}Domain Name:${RESET}    $global_domain"
        echo -e "  ${BOLD}Primary DNS:${RESET}    $global_dns"
        echo -e "  ${BOLD}Default Lease:${RESET}  $default_lease sec"
        echo -e "  ${BOLD}Max Lease:${RESET}      $max_lease sec"
    fi
    
    echo -e "  ${BOLD}New Subnets:${RESET}    ${#subnets[@]}"
    echo ""

    for idx in "${!subnets[@]}"; do
        # BUG FIX: read all 8 fields; previously only 7 were read so
        # "BCAST=..." leaked into the Domain display.
        IFS='|' read -r s_net s_mask r_start r_end router dns domain bcast <<< "${subnets[$idx]}"
        s_net="${s_net#*=}"; s_mask="${s_mask#*=}"; r_start="${r_start#*=}"
        r_end="${r_end#*=}"; router="${router#*=}"; dns="${dns#*=}"; domain="${domain#*=}"
        bcast="${bcast#*=}"
        echo -e "  ${CYAN}[Subnet $((idx+1))]${RESET}"
        echo -e "    Network:    $s_net / $s_mask"
        echo -e "    Range:      $r_start - $r_end"
        echo -e "    Gateway:    $router"
        echo -e "    DNS:        $dns"
        echo -e "    Broadcast:  $bcast"
        echo -e "    Domain:     $domain"
    done

    echo -e "${YELLOW}${BOLD}  ════════════════════════════════════════════════════════════════${RESET}"
    echo ""

    read -p "  Apply this configuration? [y/N/c]: " confirm
    if is_cancel "$confirm" || [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        log_warn "Configuration cancelled. No changes were made."
        return
    fi

    # ------ Apply: Backup, Stage, Validate & Install ------
    log_info "Creating backups before applying changes..."
    local timestamp dhcpd_existed=0 iface_existed=0 dhcpd_backup="" iface_backup=""
    local dhcpd_candidate="" iface_candidate="" iface_var="$IFACE_VAR"
    timestamp="$(date +%Y%m%d%H%M%S)_$$"

    if [ -f "$DHCPD_CONF" ]; then
        dhcpd_existed=1
        dhcpd_backup="${DHCPD_CONF}.bak.${timestamp}"
    fi
    if [ -n "$IFACE_CONFIG_FILE" ] && [ -f "$IFACE_CONFIG_FILE" ]; then
        iface_existed=1
        iface_backup="${IFACE_CONFIG_FILE}.bak.${timestamp}"
    fi
    mutation_register_snapshot "$DHCPD_CONF" "$dhcpd_backup" "$dhcpd_existed"
    if [ -n "$IFACE_CONFIG_FILE" ]; then
        mutation_register_snapshot "$IFACE_CONFIG_FILE" "$iface_backup" "$iface_existed"
    fi
    if [ "$dhcpd_existed" -eq 1 ]; then
        create_backup_file "$DHCPD_CONF" "$dhcpd_backup" || { log_error "Could not back up $DHCPD_CONF"; return 1; }
        log_success "Backed up ${DHCPD_CONF} → ${dhcpd_backup}"
    fi
    if [ "$iface_existed" -eq 1 ]; then
        create_backup_file "$IFACE_CONFIG_FILE" "$iface_backup" || { log_error "Could not back up $IFACE_CONFIG_FILE"; return 1; }
        log_success "Backed up ${IFACE_CONFIG_FILE} → ${iface_backup}"
    fi

    if ! make_candidate_file "$DHCPD_CONF" dhcpd_candidate; then
        log_error "Could not create a staged DHCP configuration."
        return 1
    fi
    if [[ "$config_mode" == "append" && -f "$DHCPD_CONF" ]]; then
        cp -p "$DHCPD_CONF" "$dhcpd_candidate" || { rm -f "$dhcpd_candidate"; log_error "Could not stage existing DHCP configuration."; return 1; }
    fi

    if [ -n "$IFACE_CONFIG_FILE" ]; then
        if ! make_candidate_file "$IFACE_CONFIG_FILE" iface_candidate; then
            rm -f "$dhcpd_candidate"
            log_error "Could not create a staged interface configuration."
            return 1
        fi
        if [ -f "$IFACE_CONFIG_FILE" ]; then
            cp -p "$IFACE_CONFIG_FILE" "$iface_candidate" || { rm -f "$dhcpd_candidate" "$iface_candidate"; log_error "Could not stage interface configuration."; return 1; }
        fi
        mutation_register_candidate "${iface_candidate}.new"
        if ! awk -v key="$iface_var" -v value="$selected_ifaces" '
            BEGIN { found=0 }
            index($0, key "=") == 1 { if (!found++) print key "=\"" value "\""; next }
            { print }
            END { if (!found) print key "=\"" value "\"" }
        ' "$iface_candidate" > "${iface_candidate}.new"; then
            rm -f "$dhcpd_candidate" "$iface_candidate" "${iface_candidate}.new"
            log_error "Could not render staged interface configuration."
            return 1
        fi
        mv -f "${iface_candidate}.new" "$iface_candidate" || { rm -f "$dhcpd_candidate" "$iface_candidate" "${iface_candidate}.new"; log_error "Could not prepare staged interface configuration."; return 1; }
    fi

    if [[ "$config_mode" == "replace" ]]; then
        if ! cat > "$dhcpd_candidate" <<EOF
# ==============================================================================
# DHCP Server Configuration
# Generated by dhcp-setup.sh on $(date)
# ==============================================================================

# Global Settings
option domain-name "${global_domain}";
option domain-name-servers ${global_dns};

default-lease-time ${default_lease};
max-lease-time ${max_lease};

authoritative;
ddns-update-style none;

EOF
        then
            rm -f "$dhcpd_candidate" "$iface_candidate"
            log_error "Could not write staged DHCP configuration."
            return 1
        fi
    else
        if ! cat >> "$dhcpd_candidate" <<EOF

# ==============================================================================
# Appended by dhcp-setup.sh on $(date)
# ==============================================================================

EOF
        then
            rm -f "$dhcpd_candidate" "$iface_candidate"
            log_error "Could not append staged DHCP configuration."
            return 1
        fi
    fi

    for idx in "${!subnets[@]}"; do
        IFS='|' read -r s_net s_mask r_start r_end router dns domain bcast <<< "${subnets[$idx]}"
        s_net="${s_net#*=}"; s_mask="${s_mask#*=}"; r_start="${r_start#*=}"
        r_end="${r_end#*=}"; router="${router#*=}"; dns="${dns#*=}"; domain="${domain#*=}"
        bcast="${bcast#*=}"
        if [ -z "$bcast" ]; then
            rm -f "$dhcpd_candidate" "$iface_candidate"
            log_error "Internal error: broadcast for $s_net is empty; no live files were changed."
            return 1
        fi
        if ! cat >> "$dhcpd_candidate" <<EOF
# Subnet #$((idx+1)): $s_net/$s_mask
subnet $s_net netmask $s_mask {
    range $r_start $r_end;
    option routers $router;
    option subnet-mask $s_mask;
    option broadcast-address $bcast;
    option domain-name-servers $dns;
    option domain-name "$domain";
}

EOF
        then
            rm -f "$dhcpd_candidate" "$iface_candidate"
            log_error "Could not append staged subnet configuration."
            return 1
        fi
    done

    if command -v dhcpd >/dev/null 2>&1; then
        log_info "Running syntax check against staged configuration..."
        if ! dhcpd -t -cf "$dhcpd_candidate" 2>&1; then
            rm -f "$dhcpd_candidate" "$iface_candidate"
            log_error "Syntax check failed; existing configuration and interface binding were not changed."
            return 1
        fi
        log_success "Syntax check ${GREEN}PASSED${RESET}."
    else
        log_warn "dhcpd binary not found — skipping syntax check. Install the DHCP server first."
    fi

    if ! install_candidate_file "$dhcpd_candidate" "$DHCPD_CONF"; then
        rm -f "$dhcpd_candidate" "$iface_candidate"
        log_error "Could not install DHCP configuration; no interface change was applied."
        return 1
    fi
    if [ -n "$IFACE_CONFIG_FILE" ] && ! install_candidate_file "$iface_candidate" "$IFACE_CONFIG_FILE"; then
        log_error "Interface install failed; recovering both prior configurations."
        return 1
    fi

    if [ "$config_mode" == "replace" ]; then
        log_success "Configuration written to ${GREEN}${DHCPD_CONF}${RESET}"
    else
        log_success "New subnets appended to ${GREEN}${DHCPD_CONF}${RESET}"
    fi
    audit_log "configure_dhcp" "mode=${config_mode} interfaces=${selected_ifaces} subnets=${#subnets[@]}" || true
    if [ -n "$IFACE_CONFIG_FILE" ]; then
        log_success "Updated interface binding in ${IFACE_CONFIG_FILE}"
    fi

    # ------ Restart Service ------
    read -p "  Restart DHCP service now? [Y/n/c]: " restart_confirm
    if is_cancel "$restart_confirm" || [[ "$restart_confirm" =~ ^[Nn]$ ]]; then
        log_info "Service restart skipped. Remember to restart manually."
    else
        systemctl enable "$DHCP_SERVICE" 2>/dev/null
        if systemctl restart "$DHCP_SERVICE" 2>&1; then
            log_success "DHCP service (${DHCP_SERVICE}) restarted successfully!"
        else
            log_error "Service restart failed; recovering prior DHCP and interface configuration."
            return 1
        fi
    fi
}

# ==============================================================================
# MENU OPTION 4: Debug DHCP Configuration
# ==============================================================================

debug_dhcp() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Option 4] DHCP Configuration Debug & Validation${RESET}"
    print_separator

    local pass_count=0
    local fail_count=0
    local skip_count=0

    # --- Check 1: dhcpd.conf exists ---
    echo -e "\n  ${BOLD}[Check 1] Configuration File Existence${RESET}"
    if [ -f "$DHCPD_CONF" ]; then
        log_success "${DHCPD_CONF} exists."
        pass_count=$((pass_count + 1))
    else
        log_error "${DHCPD_CONF} does not exist. Run option 3 to configure."
        fail_count=$((fail_count + 1))
        echo ""
        echo -e "  ${BOLD}Result: ${RED}$fail_count FAILED${RESET}, ${GREEN}$pass_count PASSED${RESET}"
        return
    fi

    # --- Check 2: Syntax validation ---
    echo -e "\n  ${BOLD}[Check 2] Syntax Validation (dhcpd -t)${RESET}"
    if command -v dhcpd >/dev/null 2>&1; then
        local syntax_output
        syntax_output=$(dhcpd -t -cf "$DHCPD_CONF" 2>&1)
        local syntax_rc=$?
        if [ $syntax_rc -eq 0 ]; then
            log_success "Syntax check PASSED."
            pass_count=$((pass_count + 1))
        else
            log_error "Syntax check FAILED:"
            echo -e "${RED}$syntax_output${RESET}" | sed 's/^/    /'
            fail_count=$((fail_count + 1))
        fi
    else
        log_warn "dhcpd binary not found — syntax check skipped."
        log_warn "Install DHCP server first (option 1)."
        skip_count=$((skip_count + 1))
    fi

    # --- Check 3: Required directives ---
    echo -e "\n  ${BOLD}[Check 3] Required Directives${RESET}"
    local missing_directives=0
    for directive in "default-lease-time" "max-lease-time" "authoritative" "subnet"; do
        if has_required_directive "$directive" "$DHCPD_CONF"; then
            log_success "Found directive: ${CYAN}$directive${RESET}"
        else
            log_error "Missing directive: ${RED}$directive${RESET}"
            missing_directives=$((missing_directives + 1))
        fi
    done
    if [ $missing_directives -eq 0 ]; then
        pass_count=$((pass_count + 1))
    else
        fail_count=$((fail_count + 1))
    fi

    # --- Check 4: Interface binding ---
    echo -e "\n  ${BOLD}[Check 4] Interface Binding${RESET}"
    if [ -n "$IFACE_CONFIG_FILE" ] && [ -f "$IFACE_CONFIG_FILE" ]; then
        local bound_iface
        bound_iface=$(grep "^${IFACE_VAR}=" "$IFACE_CONFIG_FILE" 2>/dev/null | head -1)
        if [ -n "$bound_iface" ]; then
            log_success "Interface binding: ${GREEN}$bound_iface${RESET}"
            pass_count=$((pass_count + 1))
        else
            log_warn "No interface binding found in $IFACE_CONFIG_FILE"
            fail_count=$((fail_count + 1))
        fi
    else
        log_warn "Interface config file not found at $IFACE_CONFIG_FILE"
        skip_count=$((skip_count + 1))
    fi

    # --- Check 5: Service status ---
    echo -e "\n  ${BOLD}[Check 5] Service Status${RESET}"
    if systemctl is-active "$DHCP_SERVICE" >/dev/null 2>&1; then
        log_success "Service ${GREEN}${DHCP_SERVICE}${RESET} is ${GREEN}running${RESET}."
        pass_count=$((pass_count + 1))
    else
        log_error "Service ${RED}${DHCP_SERVICE}${RESET} is ${RED}not running${RESET}."
        fail_count=$((fail_count + 1))
    fi

    # --- Show configuration contents ---
    echo -e "\n  ${BOLD}[Info] Current Configuration File Contents:${RESET}"
    print_separator
    if [ -f "$DHCPD_CONF" ]; then
        cat -n "$DHCPD_CONF" | sed 's/^/  /'
    fi
    print_separator

    # --- Show recent journal logs ---
    echo -e "\n  ${BOLD}[Info] Recent DHCP Journal Logs (last 20 lines):${RESET}"
    print_separator
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -u "$DHCP_SERVICE" --no-pager -n 20 2>/dev/null | sed 's/^/  /' || log_warn "No journal logs available."
    else
        log_warn "journalctl not available on this system."
    fi
    print_separator

    # --- Final Verdict ---
    echo ""
    echo -e "  ${BOLD}═══════════════════════════════════════════${RESET}"
    if [ "$fail_count" -gt 0 ]; then
        echo -e "  ${RED}${BOLD}  VERDICT: $fail_count CHECK(S) FAILED${RESET}, ${GREEN}$pass_count PASSED${RESET}, ${YELLOW}$skip_count SKIPPED${RESET}"
        echo -e "  ${YELLOW}  Tip: Use option 5 (Rollback) if you need to restore a previous config.${RESET}"
    elif [ "$skip_count" -gt 0 ]; then
        echo -e "  ${YELLOW}${BOLD}  VERDICT: PASSED WITH WARNINGS${RESET} (${pass_count} passed, ${skip_count} skipped)"
    else
        echo -e "  ${GREEN}${BOLD}  VERDICT: ALL CHECKS PASSED ✓ ($pass_count passed)${RESET}"
    fi
    echo -e "  ${BOLD}═══════════════════════════════════════════${RESET}"
}

# ==============================================================================
# MENU OPTION 5: Rollback Configuration
# ==============================================================================

rollback_config() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Option 5] Rollback DHCP Configuration${RESET}"
    print_separator
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' to return to the main menu.${RESET}\n"

    # Find all backup files
    local backups=()

    # Scan dhcpd.conf backups
    for f in "${DHCPD_CONF}".bak.* "${DHCPD_CONF}".pre-rollback.*; do
        [ -f "$f" ] && backups+=("$f")
    done

    # Scan interface config backups
    if [ -n "$IFACE_CONFIG_FILE" ]; then
        for f in "${IFACE_CONFIG_FILE}".bak.* "${IFACE_CONFIG_FILE}".pre-rollback.*; do
            [ -f "$f" ] && backups+=("$f")
        done
    fi

    if [ ${#backups[@]} -eq 0 ]; then
        log_warn "No backup files found. Nothing to rollback."
        return
    fi

    # Sort backup files by their timestamp suffix (newest first)
    local backup timestamp_suffix
    local backup_entries=()
    for backup in "${backups[@]}"; do
        timestamp_suffix="${backup##*.bak.}"
        [[ "$timestamp_suffix" == "$backup" ]] && timestamp_suffix="${backup##*.pre-rollback.}"
        backup_entries+=("${timestamp_suffix}|${backup}")
    done
    mapfile -t backups_sorted < <(printf '%s\n' "${backup_entries[@]}" | sort -r | cut -d'|' -f2-)

    echo -e "  Available backups (newest first):"
    echo ""
    for i in "${!backups_sorted[@]}"; do
        local bak="${backups_sorted[$i]}"
        local ts
        ts=$(echo "$bak" | grep -oP '\d{14}$' || echo "unknown")
        local formatted_ts="$ts"
        if [ ${#ts} -eq 14 ]; then
            formatted_ts="${ts:0:4}-${ts:4:2}-${ts:6:2} ${ts:8:2}:${ts:10:2}:${ts:12:2}"
        fi
        local size
        size=$(du -h "$bak" 2>/dev/null | awk '{print $1}')
        echo -e "    ${CYAN}[$((i+1))]${RESET} $bak"
        echo -e "        ${DIM}Created: $formatted_ts | Size: $size${RESET}"
    done

    echo ""
    read -p "  Select backup to restore (number), or 'c'/'q' to cancel: " selection

    if is_cancel "$selection" || [ -z "$selection" ]; then
        log_info "Rollback cancelled."
        return
    fi

    if ! [[ "$selection" =~ ^[0-9]+$ ]] || [ "$selection" -lt 1 ] || [ "$selection" -gt "${#backups_sorted[@]}" ]; then
        log_error "Invalid selection."
        return
    fi

    local selected_backup="${backups_sorted[$((selection-1))]}"

    # Determine the restore target
    local restore_target=""
    if [[ "$selected_backup" == "${DHCPD_CONF}.bak."* || "$selected_backup" == "${DHCPD_CONF}.pre-rollback."* ]]; then
        restore_target="$DHCPD_CONF"
    elif [[ -n "$IFACE_CONFIG_FILE" && ( "$selected_backup" == "${IFACE_CONFIG_FILE}.bak."* || "$selected_backup" == "${IFACE_CONFIG_FILE}.pre-rollback."* ) ]]; then
        restore_target="$IFACE_CONFIG_FILE"
    else
        log_error "Cannot determine restore target for: $selected_backup"
        return
    fi

    echo ""
    log_info "Will restore:"
    echo -e "    ${BOLD}Source:${RESET}  $selected_backup"
    echo -e "    ${BOLD}Target:${RESET}  $restore_target"
    echo ""

    read -p "  Confirm rollback? [y/N/c]: " confirm
    if is_cancel "$confirm" || [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        log_info "Rollback cancelled."
        return
    fi

    local target_existed=0 safety_backup="" safety_timestamp rollback_candidate
    if [ -f "$restore_target" ]; then
        target_existed=1
        safety_timestamp="$(date +%Y%m%d%H%M%S)_$$"
        safety_backup="${restore_target}.pre-rollback.${safety_timestamp}"
    fi
    mutation_register_snapshot "$restore_target" "$safety_backup" "$target_existed"
    if [ "$target_existed" -eq 1 ]; then
        if ! create_backup_file "$restore_target" "$safety_backup"; then
            log_error "Could not create a safety backup; rollback was not applied."
            return 1
        fi
        log_info "Safety backup of current config: ${safety_backup}"
    fi

    if [ ! -f "$selected_backup" ] || ! make_candidate_file "$restore_target" rollback_candidate || ! cp -p "$selected_backup" "$rollback_candidate"; then
        rm -f "${rollback_candidate:-}"
        log_error "Could not stage the selected backup; rollback was not applied."
        return 1
    fi
    if [[ "$restore_target" == "$DHCPD_CONF" ]] && command -v dhcpd >/dev/null 2>&1; then
        if ! dhcpd -t -cf "$rollback_candidate" 2>&1; then
            rm -f "$rollback_candidate"
            log_error "Selected DHCP backup failed syntax validation; current configuration was not changed."
            return 1
        fi
    elif [[ "$restore_target" == "$DHCPD_CONF" ]]; then
        log_warn "dhcpd binary not found — skipping rollback syntax check."
    fi
    if ! install_candidate_file "$rollback_candidate" "$restore_target"; then
        log_error "Could not restore $restore_target from $selected_backup; recovering current state."
        return 1
    fi
    log_success "Restored ${GREEN}${restore_target}${RESET} from backup."

    read -p "  Restart DHCP service now? [Y/n/c]: " restart_confirm
    if is_cancel "$restart_confirm" || [[ "$restart_confirm" =~ ^[Nn]$ ]]; then
        log_info "Service restart skipped."
        mutation_forget_changed "$restore_target"
    elif systemctl restart "$DHCP_SERVICE" 2>&1; then
        log_success "DHCP service restarted successfully after rollback."
        mutation_forget_changed "$restore_target"
    else
        log_error "Failed to restart service; restoring the pre-rollback configuration."
        if restore_config_file "$restore_target" "$safety_backup" "$target_existed"; then
            mutation_forget_changed "$restore_target"
            if systemctl restart "$DHCP_SERVICE" 2>&1; then
                log_info "Service restarted with the pre-rollback configuration."
            else
                log_error "Service also failed to restart with the pre-rollback configuration."
            fi
        else
            log_error "Could not restore pre-rollback state; safety backup: ${safety_backup:-absent target}."
            return 1
        fi
        return 1
    fi
}

# ==============================================================================
# MENU OPTION 6: Show Current Configuration
# ==============================================================================

show_current_config() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Option 6] Current DHCP Configuration${RESET}"
    print_separator

    if [ -f "$DHCPD_CONF" ]; then
        echo ""
        echo -e "  ${BOLD}File: ${CYAN}${DHCPD_CONF}${RESET}"
        echo -e "  ${BOLD}Size: ${CYAN}$(du -h "$DHCPD_CONF" 2>/dev/null | awk '{print $1}')${RESET}"
        echo -e "  ${BOLD}Modified: ${CYAN}$(stat -c '%y' "$DHCPD_CONF" 2>/dev/null | cut -d'.' -f1 || stat -f '%Sm' "$DHCPD_CONF" 2>/dev/null)${RESET}"
        print_separator
        cat -n "$DHCPD_CONF" | sed 's/^/  /'
        print_separator
    else
        log_warn "${DHCPD_CONF} does not exist."
        log_info "Use option 3 to create a configuration."
    fi

    if [ -n "$IFACE_CONFIG_FILE" ] && [ -f "$IFACE_CONFIG_FILE" ]; then
        echo ""
        echo -e "  ${BOLD}Interface Config: ${CYAN}${IFACE_CONFIG_FILE}${RESET}"
        print_separator
        cat -n "$IFACE_CONFIG_FILE" | sed 's/^/  /'
        print_separator
    fi
}

# ==============================================================================
# MENU OPTION 7: Restart DHCP Service
# ==============================================================================

restart_dhcp_service() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Option 7] Restart DHCP Service${RESET}"
    print_separator
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' to return to the main menu.${RESET}\n"

    read -p "  Restart $DHCP_SERVICE now? [Y/n/c]: " confirm
    if is_cancel "$confirm" || [[ "$confirm" =~ ^[Nn]$ ]]; then
        log_info "Restart cancelled."
        return
    fi

    log_info "Enabling and restarting ${DHCP_SERVICE}..."

    systemctl enable "$DHCP_SERVICE" 2>/dev/null

    if systemctl restart "$DHCP_SERVICE" 2>&1; then
        log_success "Service ${GREEN}${DHCP_SERVICE}${RESET} restarted successfully!"
        echo ""
        systemctl status "$DHCP_SERVICE" --no-pager 2>/dev/null | sed 's/^/  /'
    else
        log_error "Failed to restart ${DHCP_SERVICE}."
        log_info "Running quick diagnostics..."
        echo ""
        systemctl status "$DHCP_SERVICE" --no-pager 2>/dev/null | sed 's/^/  /'
        echo ""
        log_info "Use option 4 (Debug) for full diagnostics."
    fi
}

dhcp_server_status() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Option 8] DHCP Service Status${RESET}"
    print_separator
    echo ""
    systemctl status "$DHCP_SERVICE" --no-pager 2>/dev/null | sed 's/^/  /'
}

# ==============================================================================
# MENU OPTION 9: Detect Existing DHCP Configuration
# ==============================================================================

# Scans dhcpd.conf and reports every subnet declaration found, plus service state.
detect_existing_config() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Option 9] Detect Existing DHCP Configuration${RESET}"
    print_separator

    if [ ! -f "$DHCPD_CONF" ]; then
        log_warn "No DHCP configuration file at ${DHCPD_CONF}."
        log_info "This system has no existing dhcpd configuration."
        log_info "Use option 3 to create one."
        return 1
    fi

    log_success "Configuration file found: ${GREEN}${DHCPD_CONF}${RESET}"
    echo ""

    # --- Extract subnet declarations ---
    local subnets_found=()
    mapfile -t subnets_found < <(grep -E '^[[:space:]]*subnet[[:space:]]+[0-9.]+[[:space:]]+netmask[[:space:]]+[0-9.]+' "$DHCPD_CONF" | sed 's/^[[:space:]]*//')

    if [ ${#subnets_found[@]} -eq 0 ]; then
        log_warn "File exists but contains no subnet declarations."
    else
        echo -e "  ${BOLD}Found ${CYAN}${#subnets_found[@]}${RESET} ${BOLD}subnet declaration(s):${RESET}"
        print_separator

        local i=0
        for line in "${subnets_found[@]}"; do
            i=$((i+1))
            # Extract the network + netmask from this declaration line
            local s_net s_mask
            s_net=$(echo "$line"  | awk '{print $2}')
            s_mask=$(echo "$line" | awk '{print $4}')

            echo ""
            echo -e "  ${CYAN}[Subnet $i]${RESET} $s_net / $s_mask"
            echo -e "      Declaration : ${DIM}$line${RESET}"

            # Find the closing brace of THIS subnet block and scan inside it
            local block
            block=$(awk -v net="$s_net" '
                !inblock {
                    line=$0
                    sub(/#.*/, "", line)
                    if (line ~ /^[[:space:]]*subnet[[:space:]]/) {
                        sub(/^[[:space:]]+/, "", line)
                        n=split(line, fields, /[[:space:]]+/)
                        if (fields[2] == net) inblock=1
                    }
                }
                inblock {
                    print
                    line=$0
                    sub(/#.*/, "", line)
                    opens=gsub(/{/, "{", line)
                    closes=gsub(/}/, "}", line)
                    depth += opens - closes
                    if (opens > 0) started=1
                    if (started && depth <= 0) exit
                }
            ' "$DHCPD_CONF")

            local r_start r_end router dns
            r_start=$(echo "$block" | grep -oP 'range\s+\K[0-9.]+' | head -1)
            r_end=$(echo "$block"   | grep -oP 'range\s+[0-9.]+\s+\K[0-9.]+' | head -1)
            router=$(echo "$block"  | grep -oP 'option\s+routers\s+\K[0-9.]+' | head -1)
            dns=$(echo "$block"     | grep -oP 'option\s+domain-name-servers\s+\K[0-9.]+' | head -1)

            [ -n "$r_start" ] && echo -e "      Range       : ${GREEN}$r_start - $r_end${RESET}" || echo -e "      Range       : ${YELLOW}(none declared)${RESET}"
            [ -n "$router" ]  && echo -e "      Gateway     : $router"
            [ -n "$dns" ]     && echo -e "      DNS         : $dns"
        done
        echo ""
    fi

    # --- Global settings summary ---
    print_separator
    echo -e "  ${BOLD}Global settings:${RESET}"
    grep -E '^\s*(option domain-name|option domain-name-servers|default-lease-time|max-lease-time|authoritative)' "$DHCPD_CONF" \
        | sed 's/^[[:space:]]*/      /' || echo -e "      ${DIM}(none found)${RESET}"

    # --- Service status ---
    print_separator
    echo -e "  ${BOLD}Service (${DHCP_SERVICE}):${RESET}"
    if systemctl is-active "$DHCP_SERVICE" >/dev/null 2>&1; then
        log_success "running"
    else
        log_warn "not running"
    fi
    return 0
}

# ==============================================================================
# MENU OPTION 10: Add Subnet(s) to an EXISTING Configuration
# ==============================================================================

# Interactive loop that appends one or more NEW subnets to dhcpd.conf without
# touching global settings or existing subnets.
add_subnet_to_existing() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Option 10] Add Subnet(s) to Existing Configuration${RESET}"
    print_separator
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' at ANY prompt to abort.${RESET}\n"

    if [ ! -f "$DHCPD_CONF" ]; then
        log_error "${DHCPD_CONF} does not exist yet."
        log_info  "Use option 3 (Configure DHCP Server) to create the initial configuration first."
        return 1
    fi

    # Show what's already there so the user can avoid duplicates
    log_info "Currently declared subnets:"
    if grep -qE '^[[:space:]]*subnet[[:space:]]' "$DHCPD_CONF"; then
        grep -E '^[[:space:]]*subnet[[:space:]]' "$DHCPD_CONF" | sed 's/^[[:space:]]*/      /'
    else
        echo -e "      ${DIM}(none — file exists but has no subnets)${RESET}"
    fi
    echo ""

    local new_subnets=()
    local count=1
    local add_more="y"

    while [[ "$add_more" =~ ^[Yy]$ ]]; do
        echo -e "\n  ${YELLOW}${BOLD}--- New Subnet #$count ---${RESET} ${DIM}(type 'c' to cancel)${RESET}"

        local def_net="192.168.$((30 + count*10)).0"
        local def_mask="255.255.255.0"
        local def_gw="192.168.$((30 + count*10)).1"

        local sub_net sub_mask r_start r_end gw s_dns s_dom bcast defaults def_start def_end

        while true; do
            read -p "  Subnet Network IP [$def_net]: " sub_net
            if is_cancel "$sub_net"; then log_warn "Cancelled. Nothing was changed."; return 1; fi
            [ -z "$sub_net" ] && sub_net="$def_net"
            is_valid_ipv4 "$sub_net" && break
            log_error "Invalid IPv4 address."
        done

        # Duplicate check against BOTH the file and what we've queued this session
        if grep -qE "^[[:space:]]*subnet ${sub_net//./\\.} netmask " "$DHCPD_CONF"; then
            log_error "Subnet $sub_net already exists in dhcpd.conf — skipping."
            continue
        fi
        local dup=0 s
        for s in "${new_subnets[@]:-}"; do
            [[ "$s" == SUBNET=$sub_net\|* ]] && dup=1 && break
        done
        if [ $dup -eq 1 ]; then
            log_error "Subnet $sub_net was already queued in this session — skipping."
            continue
        fi

        while true; do
            read -p "  Subnet Netmask [$def_mask]: " sub_mask
            if is_cancel "$sub_mask"; then log_warn "Cancelled."; return 1; fi
            [ -z "$sub_mask" ] && sub_mask="$def_mask"
            is_valid_netmask "$sub_mask" && break
            log_error "Invalid netmask."
        done

        if ! subnet_network_valid "$sub_net" "$sub_mask"; then
            log_error "Subnet address must be aligned to a usable network mask."
            continue
        fi
        bcast=$(compute_broadcast "$sub_net" "$sub_mask")
        defaults=$(default_subnet_values "$sub_net" "$sub_mask") || continue
        IFS='|' read -r def_start def_end def_gw <<< "$defaults"

        while true; do
            read -p "  DHCP Range Start [$def_start]: " r_start
            if is_cancel "$r_start"; then log_warn "Cancelled."; return 1; fi
            [ -z "$r_start" ] && r_start="$def_start"
            if ! is_valid_ipv4 "$r_start"; then log_error "Invalid IP."; continue; fi

            read -p "  DHCP Range End   [$def_end]: " r_end
            if is_cancel "$r_end"; then log_warn "Cancelled."; return 1; fi
            [ -z "$r_end" ] && r_end="$def_end"
            if ! is_valid_ipv4 "$r_end"; then log_error "Invalid IP."; continue; fi

            if ! validate_subnet_pool "$sub_net" "$sub_mask" "$r_start" "$r_end"; then
                log_error "Range must be ordered and inside the usable hosts of $sub_net/$sub_mask."
                continue
            fi
            break
        done

        while true; do
            read -p "  Router / Gateway IP [$def_gw]: " gw
            if is_cancel "$gw"; then log_warn "Cancelled."; return 1; fi
            [ -z "$gw" ] && gw="$def_gw"
            validate_subnet_gateway "$sub_net" "$sub_mask" "$r_start" "$r_end" "$gw" && break
            log_error "Gateway must be a usable host inside the subnet and outside the DHCP range."
        done

        local global_dns
        global_dns=$(grep -oP 'option\s+domain-name-servers\s+\K[0-9.]+' "$DHCPD_CONF" | head -1)
        [ -z "$global_dns" ] && global_dns="8.8.8.8"

        while true; do
            read -p "  Subnet DNS Server [$global_dns]: " s_dns
            if is_cancel "$s_dns"; then log_warn "Cancelled."; return 1; fi
            [ -z "$s_dns" ] && s_dns="$global_dns"
            is_valid_ipv4 "$s_dns" && break
            log_error "Invalid IPv4 address."
        done

        local global_domain
        global_domain=$(grep -oP 'option\s+domain-name\s+"\K[^"]+' "$DHCPD_CONF" | head -1)
        [ -z "$global_domain" ] && global_domain="lab.local"

        while true; do
            read -p "  Subnet Domain Name [$global_domain]: " s_dom
            if is_cancel "$s_dom"; then log_warn "Cancelled."; return 1; fi
            [ -z "$s_dom" ] && s_dom="$global_domain"
            is_valid_domain "$s_dom" && break
            log_error "Enter a valid domain name."
        done

        new_subnets+=("SUBNET=$sub_net|NETMASK=$sub_mask|RANGE_START=$r_start|RANGE_END=$r_end|ROUTER=$gw|DNS=$s_dns|DOMAIN=$s_dom|BCAST=$bcast")
        log_success "Subnet #$count ($sub_net/$sub_mask) queued."
        count=$((count + 1))

        read -p "  Add another subnet? [y/N/c]: " add_more
        if is_cancel "$add_more"; then log_warn "Cancelled."; return 1; fi
    done

    if [ ${#new_subnets[@]} -eq 0 ]; then
        log_warn "No subnets were queued. Nothing to do."
        return 0
    fi

    # --- Review ---
    echo ""
    echo -e "${CYAN}${BOLD}  Review — ${#new_subnets[@]} subnet(s) to append to ${DHCPD_CONF}:${RESET}"
    print_separator
    for idx in "${!new_subnets[@]}"; do
        IFS='|' read -r a b c d e f _ _ <<< "${new_subnets[$idx]}"
        echo -e "  ${CYAN}[Subnet $((idx+1))]${RESET} ${a#SUBNET=} / ${b#NETMASK=}"
        echo -e "      Range: ${c#RANGE_START=} - ${d#RANGE_END=}   GW: ${e#ROUTER=}   DNS: ${f#DNS=}"
    done
    print_separator
    echo ""

    read -p "  Apply these changes? [y/N/c]: " confirm
    if is_cancel "$confirm" || [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        log_warn "Cancelled. No changes were made."
        return 1
    fi

    # --- Backup, stage, verify, install ---
    local ts dhcpd_candidate dhcpd_backup
    ts="$(date +%Y%m%d%H%M%S)_$$"
    dhcpd_backup="${DHCPD_CONF}.bak.${ts}"
    mutation_register_snapshot "$DHCPD_CONF" "$dhcpd_backup" 1
    if ! create_backup_file "$DHCPD_CONF" "$dhcpd_backup"; then
        log_error "Could not back up $DHCPD_CONF; no changes were made."
        return 1
    fi
    log_success "Backed up ${DHCPD_CONF} -> ${dhcpd_backup}"
    if ! make_candidate_file "$DHCPD_CONF" dhcpd_candidate; then
        log_error "Could not create staged DHCP configuration."
        return 1
    fi
    if ! cp -p "$DHCPD_CONF" "$dhcpd_candidate"; then
        rm -f "$dhcpd_candidate"
        log_error "Could not stage existing DHCP configuration."
        return 1
    fi

    if ! cat >> "$dhcpd_candidate" <<EOF

# ==============================================================================
# Subnet(s) appended by add-subnet wizard on $(date '+%Y-%m-%d %H:%M:%S')
# ==============================================================================

EOF
    then
        rm -f "$dhcpd_candidate"
        log_error "Could not append staged DHCP header."
        return 1
    fi

    for idx in "${!new_subnets[@]}"; do
        IFS='|' read -r s_net s_mask r_start r_end router dns domain bcast <<< "${new_subnets[$idx]}"
        s_net="${s_net#*=}"; s_mask="${s_mask#*=}"; r_start="${r_start#*=}"
        r_end="${r_end#*=}"; router="${router#*=}"; dns="${dns#*=}"; domain="${domain#*=}"
        bcast="${bcast#*=}"
        if [ -z "$bcast" ]; then
            rm -f "$dhcpd_candidate"
            log_error "Internal error: broadcast for $s_net is empty; live configuration was not changed."
            return 1
        fi
        if ! cat >> "$dhcpd_candidate" <<EOF
# Appended subnet #$((idx+1)): $s_net/$s_mask
subnet $s_net netmask $s_mask {
    range $r_start $r_end;
    option routers $router;
    option subnet-mask $s_mask;
    option broadcast-address $bcast;
    option domain-name-servers $dns;
    option domain-name "$domain";
}

EOF
        then
            rm -f "$dhcpd_candidate"
            log_error "Could not append staged subnet configuration."
            return 1
        fi
    done

    if command -v dhcpd >/dev/null 2>&1; then
        log_info "Running syntax check..."
        if ! dhcpd -t -cf "$dhcpd_candidate" 2>&1; then
            rm -f "$dhcpd_candidate"
            log_error "Syntax check FAILED; existing configuration was not changed."
            return 1
        fi
        log_success "Syntax check PASSED."
    else
        log_warn "dhcpd binary not found — skipping syntax check."
    fi

    if ! install_candidate_file "$dhcpd_candidate" "$DHCPD_CONF"; then
        log_error "Could not install staged DHCP configuration; restoring prior configuration."
        return 1
    fi
    log_success "${#new_subnets[@]} subnet(s) appended to ${GREEN}${DHCPD_CONF}${RESET}"

    read -p "  Restart DHCP service now? [Y/n/c]: " restart_confirm
    if is_cancel "$restart_confirm" || [[ "$restart_confirm" =~ ^[Nn]$ ]]; then
        log_info "Restart skipped. Remember to restart manually."
    else
        if systemctl restart "$DHCP_SERVICE" 2>&1; then
            log_success "DHCP service restarted successfully!"
        else
            log_error "Service restart failed; restoring prior DHCP configuration."
            return 1
        fi
    fi
}

# ==============================================================================
# MENU OPTION 11: IPv4 Subnet Calculator
# ==============================================================================

subnet_calculator() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Option 11] IPv4 Subnet Calculator${RESET}"
    print_separator
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' to return to the main menu.${RESET}\n"

    local ip mask
    while true; do
        read -p "  IP Address [192.168.1.10]: " ip
        if is_cancel "$ip"; then return; fi
        [ -z "$ip" ] && ip="192.168.1.10"
        is_valid_ipv4 "$ip" && break
        log_error "Invalid IPv4 address."
    done

    while true; do
        read -p "  Netmask or CIDR [255.255.255.0 or /24]: " mask
        if is_cancel "$mask"; then return; fi
        [ -z "$mask" ] && mask="255.255.255.0"
        calc_ipv4_subnet "$ip" "$mask" && break
        log_error "Invalid mask/CIDR. Try again."
    done
}

# ==============================================================================
# MENU OPTION 12: DHCP Service Management
# ==============================================================================

service_management_menu() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Service Management] DHCP Service Control${RESET}"
    print_separator

    while true; do
        echo ""
        if command -v systemctl >/dev/null 2>&1; then
            local svc_state
            if systemctl is-active --quiet "$DHCP_SERVICE" 2>/dev/null; then
                svc_state="${GREEN}active (running)${RESET}"
            else
                svc_state="${RED}inactive${RESET}"
            fi
            echo -e "  Service: ${CYAN}${DHCP_SERVICE}${RESET}  Status: ${svc_state}"
        fi
        print_separator
        echo -e "  ${CYAN}1${RESET}) Start service"
        echo -e "  ${CYAN}2${RESET}) Stop service"
        echo -e "  ${CYAN}3${RESET}) Restart service"
        echo -e "  ${CYAN}4${RESET}) Reload service"
        echo -e "  ${CYAN}5${RESET}) Enable on boot"
        echo -e "  ${CYAN}6${RESET}) Disable on boot"
        echo -e "  ${CYAN}0${RESET}) Back to main menu"
        print_separator
        safe_read -p "  Select [0-6]: " svc_choice
        case "$svc_choice" in
            1)
                systemctl start "$DHCP_SERVICE" 2>&1 && log_success "Service started." || log_error "Failed to start service."
                pause_and_clear
                ;;
            2)
                systemctl stop "$DHCP_SERVICE" 2>&1 && log_success "Service stopped." || log_error "Failed to stop service."
                pause_and_clear
                ;;
            3)
                systemctl restart "$DHCP_SERVICE" 2>&1 && log_success "Service restarted." || log_error "Failed to restart service."
                pause_and_clear
                ;;
            4)
                systemctl reload "$DHCP_SERVICE" 2>&1 && log_success "Service reloaded." || log_error "Failed to reload service."
                pause_and_clear
                ;;
            5)
                systemctl enable "$DHCP_SERVICE" 2>&1 && log_success "Service enabled on boot." || log_error "Failed to enable service."
                pause_and_clear
                ;;
            6)
                systemctl disable "$DHCP_SERVICE" 2>&1 && log_success "Service disabled on boot." || log_error "Failed to disable service."
                pause_and_clear
                ;;
            0|q|Q|c|C)
                clear
                return 0
                ;;
            *)
                log_error "Invalid choice."
                sleep 1
                clear
                ;;
        esac
    done
}

# ==============================================================================
# MENU OPTION 13: Host Reservations CRUD
# ==============================================================================

list_host_reservations() {
    if [ ! -f "$DHCPD_CONF" ]; then
        log_warn "No configuration file found."
        return 1
    fi
    echo ""
    print_separator
    echo -e "  ${BOLD}Host Reservations in ${DHCPD_CONF}${RESET}"
    print_separator
    local in_host=0 name="" mac="" ip=""
    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*host[[:space:]]+([^[:space:]{]+) ]]; then
            name="${BASH_REMATCH[1]}"
            in_host=1
            mac=""
            ip=""
        elif (( in_host == 1 )); then
            if [[ "$line" =~ hardware[[:space:]]+ethernet[[:space:]]+([0-9A-Fa-f:]+) ]]; then
                mac="${BASH_REMATCH[1]}"
            fi
            if [[ "$line" =~ fixed-address[[:space:]]+([0-9.]+) ]]; then
                ip="${BASH_REMATCH[1]}"
            fi
            if [[ "$line" == *"}"* ]]; then
                printf "  %-20s %-20s %s\n" "$name" "${mac:-N/A}" "${ip:-N/A}"
                in_host=0
            fi
        fi
    done < "$DHCPD_CONF"
    print_separator
}

add_host_reservation() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Add Host Reservation]${RESET}"
    print_separator

    local hostname mac ip
    while true; do
        read -p "  Hostname: " hostname
        if is_cancel "$hostname"; then return; fi
        [ -n "$hostname" ] && break
        log_error "Hostname cannot be empty."
    done

    while true; do
        read -p "  MAC address (aa:bb:cc:dd:ee:ff): " mac
        if is_cancel "$mac"; then return; fi
        [ -n "$mac" ] && break
        log_error "MAC cannot be empty."
    done

    while true; do
        read -p "  Fixed IP address: " ip
        if is_cancel "$ip"; then return; fi
        if is_valid_ipv4 "$ip"; then break; fi
        log_error "Invalid IPv4 address."
    done

    if [ ! -f "$DHCPD_CONF" ]; then
        log_error "Configuration file does not exist. Create one first (option 3)."
        return 1
    fi

    with_mutation_lock _add_host_reservation_tx "$hostname" "$mac" "$ip" || true
}

_add_host_reservation_tx() {
    local hostname="$1" mac="$2" ip="$3"
    local ts candidate backup
    ts="$(date +%Y%m%d%H%M%S)_$$"
    backup="${DHCPD_CONF}.bak.${ts}"
    mutation_register_snapshot "$DHCPD_CONF" "$backup" 1
    create_backup_file "$DHCPD_CONF" "$backup" || { log_error "Could not back up config."; return 1; }

    make_candidate_file "$DHCPD_CONF" candidate || return 1
    cp -p "$DHCPD_CONF" "$candidate" || { rm -f "$candidate"; return 1; }

    cat >> "$candidate" <<EOF

# Host reservation added by dhcp-setup.sh on $(date)
host ${hostname} {
    hardware ethernet ${mac};
    fixed-address ${ip};
}
EOF

    if command -v dhcpd >/dev/null 2>&1; then
        if ! dhcpd -t -cf "$candidate" 2>&1; then
            rm -f "$candidate"
            log_error "Syntax check failed; no changes applied."
            return 1
        fi
        log_success "Syntax check PASSED."
    fi

    install_candidate_file "$candidate" "$DHCPD_CONF" || { rm -f "$candidate"; return 1; }
    log_success "Host reservation '${hostname}' added."
    audit_log "add_host_reservation" "host=${hostname} mac=${mac} ip=${ip}" || true
}

delete_host_reservation() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Delete Host Reservation]${RESET}"
    print_separator
    list_host_reservations

    local target
    safe_read -p "  Enter hostname to delete (or 'c' to cancel): " target
    if is_cancel "$target"; then return; fi
    [ -z "$target" ] && { log_warn "Cancelled."; return; }

    if [ ! -f "$DHCPD_CONF" ]; then
        log_error "Configuration file does not exist."
        return 1
    fi

    with_mutation_lock _delete_host_reservation_tx "$target" || true
}

_delete_host_reservation_tx() {
    local target="$1"
    local ts candidate backup
    ts="$(date +%Y%m%d%H%M%S)_$$"
    backup="${DHCPD_CONF}.bak.${ts}"
    mutation_register_snapshot "$DHCPD_CONF" "$backup" 1
    create_backup_file "$DHCPD_CONF" "$backup" || { log_error "Could not back up config."; return 1; }

    make_candidate_file "$DHCPD_CONF" candidate || return 1
    # Remove the host block for target
    awk -v host="$target" '
        BEGIN { inblock=0; depth=0 }
        {
            line=$0
            if (!inblock && line ~ /^[[:space:]]*host[[:space:]]+/) {
                # extract name
                n=split(line, f, /[[:space:]]+/)
                # f[1] may be empty due leading spaces; find host keyword
                for (i=1;i<=n;i++) if (f[i]=="host") { name=f[i+1]; break }
                if (name == host) { inblock=1; depth=0 }
            }
            if (inblock) {
                # track braces
                o=gsub(/{/, "{")
                c=gsub(/}/, "}")
                depth += o - c
                if (depth <= 0 && o+c>0) { inblock=0 }
                next
            }
            print
        }
    ' "$DHCPD_CONF" > "$candidate"

    if command -v dhcpd >/dev/null 2>&1; then
        if ! dhcpd -t -cf "$candidate" 2>&1; then
            rm -f "$candidate"
            log_error "Syntax check failed; no changes applied."
            return 1
        fi
    fi

    install_candidate_file "$candidate" "$DHCPD_CONF" || { rm -f "$candidate"; return 1; }
    log_success "Host reservation '${target}' deleted."
    audit_log "delete_host_reservation" "host=${target}" || true
}

host_reservations_menu() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Host Reservations] Manage Static Host Entries${RESET}"
    print_separator

    while true; do
        echo ""
        echo -e "  ${CYAN}1${RESET}) List reservations"
        echo -e "  ${CYAN}2${RESET}) Add reservation"
        echo -e "  ${CYAN}3${RESET}) Delete reservation"
        echo -e "  ${CYAN}0${RESET}) Back to main menu"
        print_separator
        safe_read -p "  Select [0-3]: " hr_choice
        case "$hr_choice" in
            1) list_host_reservations; pause_and_clear ;;
            2) add_host_reservation; pause_and_clear ;;
            3) delete_host_reservation; pause_and_clear ;;
            0|q|Q|c|C) clear; return 0 ;;
            *) log_error "Invalid choice."; sleep 1; clear ;;
        esac
    done
}

# ==============================================================================
# MENU OPTION 14: Lease Viewer
# ==============================================================================

view_leases() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Lease Viewer] Active DHCP Leases${RESET}"
    print_separator

    local lease_file="${DHCPD_LEASE_FILE}"
    if [ ! -f "$lease_file" ]; then
        log_warn "Lease file not found: ${lease_file}"
        log_info "The DHCP server may not have issued any leases yet."
        return 1
    fi

    echo -e "  ${BOLD}Lease file:${RESET} ${CYAN}${lease_file}${RESET}"
    print_separator
    printf "  ${BOLD}%-16s %-20s %-18s %s${RESET}\n" "IP ADDRESS" "ENDS" "MAC ADDRESS" "HOSTNAME"
    print_separator

    local ip="" ends="" mac="" host="" in_lease=0
    while IFS= read -r line; do
        if [[ "$line" =~ ^lease[[:space:]]+([0-9.]+)[[:space:]]*\{ ]]; then
            ip="${BASH_REMATCH[1]}"
            in_lease=1
            ends=""
            mac=""
            host=""
        elif (( in_lease == 1 )); then
            if [[ "$line" =~ ^[[:space:]]*ends[[:space:]] ]]; then
                ends=$(echo "$line" | sed -E 's/^[[:space:]]*ends[[:space:]]+//; s/;$//')
            fi
            if [[ "$line" =~ hardware[[:space:]]+ethernet[[:space:]]+([0-9A-Fa-f:]+) ]]; then
                mac="${BASH_REMATCH[1]}"
            fi
            if [[ "$line" =~ client-hostname[[:space:]]+\"([^\"]+)\" ]]; then
                host="${BASH_REMATCH[1]}"
            fi
            if [[ "$line" == "}" ]]; then
                printf "  %-16s %-20s %-18s %s\n" "$ip" "${ends:-N/A}" "${mac:-N/A}" "${host:-N/A}"
                in_lease=0
            fi
        fi
    done < "$lease_file"
    print_separator
}

# ==============================================================================
# MAIN MENU LOOP
# ==============================================================================

main() {
    check_bash_version
    check_root
    setup_signal_traps
    clear
    print_banner
    detect_package_manager
    validate_runtime_paths
    echo ""
    safe_read -p "  Press [Enter] to continue to the main menu..." _
    clear

    while true; do
        print_banner
        echo -e "  ${BOLD}System:${RESET} ${GREEN}${DISTRO_NAME}${RESET} (${PKG_MGR}) | ${BOLD}DHCP Package:${RESET} ${CYAN}${DHCP_PKG}${RESET} | ${BOLD}Service:${RESET} ${CYAN}${DHCP_SERVICE}${RESET}"
        print_separator
        echo -e "  ${BOLD}DHCP Server Management Menu${RESET}"
        print_separator
        echo -e "  ${CYAN}1${RESET}) Install DHCP Server"
        echo -e "  ${CYAN}2${RESET}) Detect Network Interfaces"
        echo -e "  ${CYAN}3${RESET}) Configure DHCP Server"
        echo -e "  ${CYAN}4${RESET}) Debug DHCP Configuration"
        echo -e "  ${CYAN}5${RESET}) Rollback Configuration"
        echo -e "  ${CYAN}6${RESET}) Show Current Configuration"
        echo -e "  ${CYAN}7${RESET}) Restart DHCP Service"
        echo -e "  ${CYAN}8${RESET}) DHCP Service Status"
        echo -e "  ${CYAN}9${RESET}) Detect Existing DHCP Configuration"
        echo -e "  ${CYAN}10${RESET}) Add Subnet(s) to Existing Config"
        echo -e "  ${CYAN}11${RESET}) IPv4 Subnet Calculator"
        echo -e "  ${CYAN}12${RESET}) DHCP Service Management"
        echo -e "  ${CYAN}13${RESET}) Manage Host Reservations"
        echo -e "  ${CYAN}14${RESET}) View DHCP Leases"
        echo -e "  ${RED}0${RESET}) Exit ${DIM}(or type 'c' / 'q')${RESET}"
        print_separator
        safe_read -p "  Enter your choice [0-14]: " choice

        case $choice in
            1)
                install_dhcp
                pause_and_clear
                ;;
            2)
                detect_interfaces
                pause_and_clear
                ;;
            3)
                with_mutation_lock configure_dhcp || true
                pause_and_clear
                ;;
            4)
                debug_dhcp
                pause_and_clear
                ;;
            5)
                with_mutation_lock rollback_config || true
                pause_and_clear
                ;;
            6)
                show_current_config
                pause_and_clear
                ;;
            7)
                restart_dhcp_service
                pause_and_clear
                ;;
            8)
                dhcp_server_status
                pause_and_clear
                ;;
            9)
                detect_existing_config
                pause_and_clear
                ;;
            10)
                with_mutation_lock add_subnet_to_existing || true
                pause_and_clear
                ;;
            11)
                subnet_calculator
                pause_and_clear
                ;;
            12)
                service_management_menu
                pause_and_clear
                ;;
            13)
                host_reservations_menu
                pause_and_clear
                ;;
            14)
                view_leases
                pause_and_clear
                ;;
            0|q|Q|c|C|exit|quit)
                echo ""
                log_info "Exiting DHCP Setup Tool. Goodbye!"
                exit 0
                ;;
            *)
                log_error "Invalid choice. Please enter a number between 0-14."
                sleep 1.2
                clear
                ;;
        esac
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main
fi
