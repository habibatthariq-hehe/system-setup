#!/bin/bash

# ==============================================================================
# BIND9 DNS SERVER & RESOLVER SETUP TOOL
# Supported Distribution Families:
#   * Debian family        (Debian, Ubuntu, Raspbian, Linux Mint, Kali) -> apt-get
#   * RedHat family        (RHEL, Rocky, AlmaLinux, CentOS, Fedora, Oracle) -> dnf
#   * SUSE/openSUSE family (SLES, openSUSE Leap/Tumbleweed/MicroOS) -> zypper
#
# Features:
#   * Hardened Internet Resolve-Only Mode (caching forwarder with trusted ACL,
#     version/identity hiding, cache-snooping protection, optional RRL & DoT)
#   * Service Management menu (start, stop, restart, reload, enable, disable)
#   * Authoritative Local LAN Forward & Reverse (PTR) Zone management
#     (including Setup New Zone inside Manage Existing Zones)
#   * Full record management (A, AAAA, CNAME, MX, TXT, SRV, NS, PTR) + PTR sync
#   * Consistency audit (A<->PTR mismatches, duplicates, CNAME conflicts),
#     verify-after-change via dig @127.0.0.1, and validate-all-zones doctor
#   * Automated syntax validation (named-checkconf, named-checkzone)
#   * Transactional backup & automatic/manual rollback with flock concurrency lock
#   * Atomic config & zone file writes (temp file + serial bump + validate + rename)
#   * ACL-aware firewall inspection & management (firewalld, ufw, nftables, iptables)
#   * Real-time DNS resolution & DNSSEC testing (dig / nslookup / host)
#   * Clean interactive navigation (pause + clear screen, showing active menu only)
# ==============================================================================

SCRIPT_VERSION="3.3.0"

set -euo pipefail

# ----------------------------- UI Colors & Formatting -------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
RESET='\033[0m'

BACKUP_DIR="/var/backups/dns-setup"
MANIFEST="/var/lib/dns-setup-manifest"

# Transactional backup/rollback state
TXN_ID=""
TXN_ACTIVE=0
_TXN_SNAPSHOT_FILES=()
_TXN_BACKUP_FOR=()
_TXN_COMMITTED=0
_BACKUP_SEQ=0

# Log file (opt-in via --log[=PATH] or DNS_SETUP_LOG env var). Empty = off.
LOG_FILE="${DNS_SETUP_LOG:-}"
LOG_TIMESTAMPS=1
CLI_ORIG_ARGS=()

# Environment globals (populated by detect_environment)
PKG_MANAGER=""
DISTRO_FAMILY=""
DISTRO_NAME=""
BIND_PKGS=()
BIND_SERVICE=""
BIND_USER=""
BIND_GROUP=""
BIND_CONF_DIR=""
BIND_OPTIONS_FILE=""
BIND_MASTER_CONF=""
ZONES_DB_DIR=""
NAMED_LOCAL_FILE=""

# Firewall backend detected lazily by detect_firewall_backend():
# "firewalld" | "ufw" | "nftables" | "iptables" | "none"
FIREWALL_BACKEND=""

# Temp files pending atomic install (cleaned up by EXIT trap)
_owned_tmp_files=()

# Concurrency lock state
_DNS_LOCK_FD=""
_DNS_LOCK_HELD=0

# Upstream / ACL selection globals
UPSTREAM_SERVERS=()
DNS_PROVIDER_NAME=""
DNS_SUPPORTS_DOT=0
CUSTOM_ACL_BLOCK=""
CUSTOM_ACL_ENTRIES=()
CUSTOM_RRL_BLOCK=""
CUSTOM_ACL_IS_OPEN=0

# ----------------------------- UI & Logging Helpers ---------------------------

print_banner() {
    echo -e "${CYAN}${BOLD}╔═══════════════════════════════════════════════════════════════════╗${RESET}"
    echo -e "${CYAN}${BOLD}║                BIND9 DNS SERVER & RESOLVER TOOL                   ║${RESET}"
    echo -e "${CYAN}${BOLD}╚═══════════════════════════════════════════════════════════════════╝${RESET}"
    echo ""
}

print_separator() {
    echo -e "${DIM}─────────────────────────────────────────────────────────────────────${RESET}"
}

log_info()    { echo -e "  ${BLUE}${BOLD}[INFO]${RESET}    $1"; _log_append "INFO" "$1"; }
log_success() { echo -e "  ${GREEN}${BOLD}[OK]${RESET}      $1"; _log_append "OK" "$1"; }
log_warn()    { echo -e "  ${YELLOW}${BOLD}[WARN]${RESET}    $1"; _log_append "WARN" "$1"; }
log_error()   { echo -e "  ${RED}${BOLD}[ERROR]${RESET}   $1"; _log_append "ERROR" "$1"; }

# Append a plain-text log entry to $LOG_FILE (never fails under set -e).
_log_append() {
    local level="$1" msg="$2"
    [ -n "${LOG_FILE:-}" ] || return 0
    [ ! -L "$LOG_FILE" ] || return 0
    local ts=""
    if [ "${LOG_TIMESTAMPS:-1}" = "1" ]; then
        ts="$(date '+%Y-%m-%d %H:%M:%S') "
    fi
    { printf '%s[%s] %s\n' "$ts" "$level" "$msg" >> "$LOG_FILE"; } 2>/dev/null || true
    return 0
}

# enable_logging PATH [TIMESTAMPS]
#   Validates PATH against symlink attacks, sets restrictive permissions,
#   and writes a run header recording the actual CLI arguments.
enable_logging() {
    local path="$1" stamps="${2:-1}"
    if [ -L "$path" ]; then
        echo -e "  ${RED}${BOLD}[ERROR]${RESET}   Refusing to write log to symlink: ${path}" >&2
        LOG_FILE=""
        return 1
    fi
    local parent_dir=""
    parent_dir="$(dirname "$path")"
    if [ -L "$parent_dir" ] && [ "$parent_dir" != "/var/run" ] && [ "$parent_dir" != "/var/lock" ]; then
        echo -e "  ${YELLOW}${BOLD}[WARN]${RESET}    Log parent directory is a symlink: ${parent_dir}" >&2
    fi
    mkdir -p "$parent_dir" 2>/dev/null || true
    if [ ! -e "$path" ]; then
        ( umask 077 && : > "$path" ) 2>/dev/null || {
            echo -e "  ${RED}${BOLD}[ERROR]${RESET}   Unable to create log file: ${path}" >&2
            LOG_FILE=""
            return 1
        }
    else
        chmod 600 "$path" 2>/dev/null || true
    fi
    LOG_FILE="$path"
    LOG_TIMESTAMPS="$stamps"
    {
        printf '=== dns-setup.sh v%s — %s ===\n' "$SCRIPT_VERSION" "$(date '+%Y-%m-%d %H:%M:%S %z')"
        printf 'args: %s %s\n' "${0:-dns-setup.sh}" "${CLI_ORIG_ARGS[*]:-(interactive)}"
    } >> "$LOG_FILE" 2>/dev/null || true
    return 0
}

is_cancel() {
    local val="${1:-}"
    [[ "$val" =~ ^(c|cancel|C|CANCEL|q|quit|Q|QUIT|exit|EXIT)$ ]]
}

_trim_ws() {
    local s="${1:-}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# ----------------------------- Prompt & Screen Helpers ------------------------
# All prompts use `read -r` so backslashes are never mangled by the shell.

_READ_EOF=0
IN_INTERACTIVE_MENU=0

_read_prompt() {
    local prompt_text="$1" var_name="$2"
    local _rp_input=""
    _READ_EOF=0
    printf '%s' "$prompt_text"
    if ! read -r _rp_input; then
        _READ_EOF=1
        [ -t 0 ] || printf '\n'
        printf -v "$var_name" '%s' ""
        return 1
    fi
    [ -t 0 ] || printf '\n'
    printf -v "$var_name" '%s' "$_rp_input"
    return 0
}

clear_screen() {
    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] || return 0
    clear 2>/dev/null || true
    return 0
}

press_enter_to_continue() {
    local msg="${1:-Press [Enter] to continue... }"
    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] || return 0
    [ "${_READ_EOF:-0}" -eq 1 ] && return 0
    echo ""
    local _ack=""
    _read_prompt "  ${msg}" _ack || true
    return 0
}

pause_and_clear() {
    local msg="${1:-Press [Enter] to continue... }"
    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] || return 0
    [ "${_READ_EOF:-0}" -eq 1 ] && return 0
    press_enter_to_continue "$msg"
    clear_screen
    return 0
}

# Wait inside an empty/status sub-menu until user chooses 0/b/back/c (interactive mode only).
_wait_submenu_exit() {
    local title="$1"
    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] || return 0
    while true; do
        echo ""
        print_separator
        echo -e "${BOLD}  Sub-menu: ${title}${RESET}"
        echo "    0) Back to Main Menu"
        echo ""
        local back_choice=""
        if ! prompt_choice "  Choose an option [0, or 'c' to back]: " back_choice; then
            return 0
        fi
        case "$back_choice" in
            0|b|B|back|BACK)
                return 0
                ;;
            *)
                log_error "Invalid option: ${back_choice}"
                pause_and_clear
                print_banner
                echo -e "${BOLD}  ${title}${RESET}"
                ;;
        esac
    done
}

# Keep user inside a sub-menu after executing a main menu action until they choose to exit.
_run_submenu_loop() {
    local title="$1" rerun_label="$2" fn="$3"
    shift 3

    while true; do
        clear_screen
        print_banner
        "$fn" "$@" || true
        [ "${_READ_EOF:-0}" -eq 1 ] && return 0

        pause_and_clear

        while true; do
            clear_screen
            print_banner
            print_separator
            echo -e "${BOLD}  Sub-menu: ${title}${RESET}"
            print_separator
            echo "    1) ${rerun_label}"
            echo "    0) Back to Main Menu"
            echo ""
            local sub_choice=""
            if ! prompt_choice "  Choose an option [0-1, or 'c' to back]: " sub_choice; then
                return 0
            fi
            case "$sub_choice" in
                1)
                    break
                    ;;
                0|b|B|back|BACK)
                    return 0
                    ;;
                "")
                    continue
                    ;;
                *)
                    log_error "Invalid option: ${sub_choice}"
                    pause_and_clear
                    ;;
            esac
        done
    done
}

prompt_value() {
    local prompt_text="$1" var_name="$2" default_val="${3:-}"
    local _pv_input=""
    if ! _read_prompt "$prompt_text" _pv_input; then
        printf -v "$var_name" '%s' ""
        return 1
    fi
    if is_cancel "$_pv_input"; then
        printf -v "$var_name" '%s' ""
        return 1
    fi
    if [ -z "$_pv_input" ] && [ -n "$default_val" ]; then
        _pv_input="$default_val"
    fi
    printf -v "$var_name" '%s' "$_pv_input"
    return 0
}

prompt_validated() {
    local prompt_text="$1" var_name="$2" validator="$3" err_msg="$4"
    local default_val="${5:-}" reprompt_text="${6:-$prompt_text}"
    local _pvd_value=""
    if ! prompt_value "$prompt_text" _pvd_value "$default_val"; then
        printf -v "$var_name" '%s' ""
        return 1
    fi
    while ! "$validator" "$_pvd_value"; do
        log_error "$err_msg"
        local _pvd_next=""
        if ! prompt_value "$reprompt_text" _pvd_next "$default_val"; then
            printf -v "$var_name" '%s' ""
            return 1
        fi
        _pvd_value="$_pvd_next"
    done
    printf -v "$var_name" '%s' "$_pvd_value"
    return 0
}

prompt_yes_no() {
    local prompt_text="$1" var_name="$2" default_ans="${3:-yes}"
    local _yn_input=""
    if ! _read_prompt "$prompt_text" _yn_input; then
        printf -v "$var_name" '%s' ""
        return 1
    fi
    if is_cancel "$_yn_input"; then
        printf -v "$var_name" '%s' ""
        return 1
    fi
    if [ -z "$_yn_input" ]; then
        if [ "$default_ans" = "no" ]; then
            printf -v "$var_name" '%s' "n"
        else
            printf -v "$var_name" '%s' "y"
        fi
        return 0
    fi
    if [[ "$_yn_input" =~ ^(y|Y|yes|Yes|YES)$ ]]; then
        printf -v "$var_name" '%s' "y"
    elif [[ "$_yn_input" =~ ^(n|N|no|No|NO)$ ]]; then
        printf -v "$var_name" '%s' "n"
    else
        log_warn "Unrecognized answer '${_yn_input}'; treating as 'no'."
        printf -v "$var_name" '%s' "n"
    fi
    return 0
}

prompt_choice() {
    local prompt_text="$1" var_name="$2"
    local _pc_input=""
    if ! _read_prompt "$prompt_text" _pc_input; then
        printf -v "$var_name" '%s' ""
        return 1
    fi
    if is_cancel "$_pc_input"; then
        printf -v "$var_name" '%s' ""
        return 1
    fi
    printf -v "$var_name" '%s' "$_pc_input"
    return 0
}

# ----------------------------- Strict Validators ------------------------------
# All numeric checks reject leading zeros (preventing Bash octal parsing bugs)
# and force base-10 arithmetic (10#).

is_valid_ipv4() {
    local ip="${1:-}"
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o
    for o in "${BASH_REMATCH[@]:1}"; do
        [[ "$o" =~ ^0[0-9]+$ ]] && return 1
        (( 10#$o <= 255 )) || return 1
    done
    return 0
}

is_valid_octet() {
    local val="${1:-}"
    [[ "$val" =~ ^[0-9]{1,3}$ ]] || return 1
    [[ "$val" =~ ^0[0-9]+$ ]] && return 1
    (( 10#$val >= 0 && 10#$val <= 255 ))
}

is_positive_int() {
    local val="${1:-}"
    [[ "$val" =~ ^[0-9]+$ ]] || return 1
    [[ "$val" =~ ^0[0-9]*$ ]] && return 1
    (( 10#$val >= 1 ))
}

is_valid_uint16() {
    local val="${1:-}"
    [[ "$val" =~ ^[0-9]{1,5}$ ]] || return 1
    [[ "$val" =~ ^0[0-9]+$ ]] && return 1
    (( 10#$val >= 0 && 10#$val <= 65535 ))
}

is_valid_zone_name() {
    local z="${1:-}"
    z="${z%.}"
    [ -n "$z" ] || return 1
    [ "${#z}" -le 253 ] || return 1
    if [[ "$z" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
        [[ ! "$z" =~ ^[0-9]+$ ]] && return 0
        return 1
    fi
    [[ "$z" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] && \
    [[ ! "$z" =~ ^[0-9.]+$ ]]
}

is_valid_hostname_label() {
    local h="${1:-}"
    [[ "$h" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]
}

# Strict SOA admin email validator (blocks whitespace, semicolons, parentheses,
# quotes, directives like $INCLUDE, consecutive dots, and invalid labels).
is_valid_soa_email() {
    local e="${1:-}"
    [ -n "$e" ] || return 1
    [ "${#e}" -le 254 ] || return 1
    # Must be user@domain (single @, no whitespace/metacharacters)
    [[ "$e" =~ ^[A-Za-z0-9_+]([A-Za-z0-9._+-]*[A-Za-z0-9_+-])?@[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*\.?$ ]] || return 1
    case "$e" in *..*) return 1 ;; esac
    return 0
}

# Format user@domain into RFC 1035 SOA RNAME (escape dots in local-part, strip trailing dot).
format_soa_email() {
    local e="$1"
    local local_part="${e%@*}"
    local domain_part="${e#*@}"
    domain_part="${domain_part%.}"
    local_part="${local_part//./\\.}"
    printf '%s.%s' "$local_part" "$domain_part"
}

is_valid_record_owner() {
    local o="${1:-}"
    [ -n "$o" ] || return 1
    [ "${#o}" -le 253 ] || return 1
    if [[ "$o" == *. || "$o" == *..* ]]; then
        return 1
    fi
    local label='[A-Za-z0-9_]([A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?'
    local re_apex='^@$'
    local re_wild='^\*$'
    local re_wild_sub="^\*\.(${label})(\.(${label}))*$"
    local re_name="^(${label})(\.(${label}))*$"

    [[ "$o" =~ $re_apex ]] && return 0
    [[ "$o" =~ $re_wild ]] && return 0
    [[ "$o" =~ $re_wild_sub ]] && return 0
    [[ "$o" =~ $re_name ]] && return 0
    return 1
}

is_valid_srv_owner() {
    local h="${1:-}"
    [ -n "$h" ] || return 1
    [ "${#h}" -le 253 ] || return 1
    [[ "$h" =~ ^_[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\._[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

# Escape ERE metacharacters for literal matching in `grep -E`.
_ere_escape() {
    local s="$1" out="" c="" i
    for (( i=0; i<${#s}; i++ )); do
        c="${s:i:1}"
        case "$c" in
            '.'|$'\\'|'*'|'+'|'?'|'('|')'|'['|']'|'{'|'}'|'^'|'$'|'|')
                out+="\\$c" ;;
            *)
                out+="$c" ;;
        esac
    done
    printf '%s' "$out"
}

is_valid_ipv6() {
    local ip="${1:-}"
    [ -n "$ip" ] || return 1
    case "$ip" in
        *%*|*:::*|*[!0-9a-fA-F:]*) return 1 ;;
    esac
    local tmp="$ip" dbl=0
    while [[ "$tmp" == *"::"* ]]; do
        dbl=$((dbl+1))
        tmp="${tmp#*::}"
        [ "$dbl" -gt 1 ] && return 1
    done
    local left="" right="" groups=0 g=""
    if [ "$dbl" -eq 1 ]; then
        left="${ip%%::*}"
        right="${ip#*::}"
        case "$left" in *:|*::) return 1 ;; esac
        case "$right" in :*|*::) return 1 ;; esac
        if [ -n "$left" ]; then
            local IFS=':'
            for g in $left; do
                [[ "$g" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
                groups=$((groups+1))
            done
            unset IFS
        fi
        if [ -n "$right" ]; then
            local IFS=':'
            for g in $right; do
                [[ "$g" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
                groups=$((groups+1))
            done
            unset IFS
        fi
        [ "$groups" -lt 8 ] || return 1
        return 0
    fi
    case "$ip" in :*|*:) return 1 ;; esac
    local IFS=':'
    for g in $ip; do
        [[ "$g" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
        groups=$((groups+1))
    done
    unset IFS
    [ "$groups" -eq 8 ] || return 1
    return 0
}

is_valid_ip() {
    is_valid_ipv4 "$1" || is_valid_ipv6 "$1"
}

is_valid_ipv4_cidr() {
    local entry="${1:-}" addr pfx
    if [[ "$entry" != */* ]]; then
        is_valid_ipv4 "$entry"
        return $?
    fi
    addr="${entry%%/*}"
    pfx="${entry#*/}"
    is_valid_ipv4 "$addr" || return 1
    [[ "$pfx" =~ ^[0-9]{1,2}$ ]] || return 1
    [[ "$pfx" =~ ^0[0-9]+$ ]] && return 1
    (( 10#$pfx <= 32 )) || return 1
    return 0
}

is_valid_ipv6_cidr() {
    local entry="${1:-}" addr pfx
    if [[ "$entry" != */* ]]; then
        is_valid_ipv6 "$entry"
        return $?
    fi
    addr="${entry%%/*}"
    pfx="${entry#*/}"
    is_valid_ipv6 "$addr" || return 1
    [[ "$pfx" =~ ^[0-9]{1,3}$ ]] || return 1
    [[ "$pfx" =~ ^0[0-9]+$ ]] && return 1
    (( 10#$pfx <= 128 )) || return 1
    return 0
}

is_valid_acl_entry() {
    local e="${1:-}"
    [ -n "$e" ] || return 1
    case "$e" in
        any) return 0 ;;
    esac
    is_valid_ipv4_cidr "$e" || is_valid_ipv6_cidr "$e"
}

is_valid_dns_target() {
    local t="${1:-}"
    t="${t%.}"
    [ -n "$t" ] || return 1
    [ "${#t}" -le 253 ] || return 1
    [[ "$t" =~ ^[A-Za-z0-9_]([A-Za-z0-9_.-]*[A-Za-z0-9_])?$ ]] || return 1
    case "$t" in *..*) return 1 ;; esac
    return 0
}

is_valid_mx_rdata() {
    local p="" target="" extra=""
    read -r p target extra <<< "${1:-}"
    [ -z "${extra:-}" ] || return 1
    is_valid_uint16 "$p" || return 1
    is_valid_dns_target "$target"
}

is_valid_srv_rdata() {
    local pri="" wgt="" port="" target="" extra=""
    read -r pri wgt port target extra <<< "${1:-}"
    [ -z "${extra:-}" ] || return 1
    is_valid_uint16 "$pri" || return 1
    is_valid_uint16 "$wgt" || return 1
    is_valid_uint16 "$port" || return 1
    is_valid_dns_target "$target"
}

# TXT RDATA: rejects double quotes, backslashes (prevents closing-quote escape),
# and control characters. Strings >255 chars are auto-chunked by _format_txt_rdata.
is_valid_txt_rdata() {
    local val="${1:-}"
    [ -n "$val" ] || return 1
    [ "${#val}" -le 2048 ] || return 1
    case "$val" in
        *'"'*|*'\\'*) return 1 ;;
    esac
    # Reject ASCII control characters
    if [[ "$val" =~ [[:cntrl:]] ]]; then
        return 1
    fi
    return 0
}

# Splits TXT strings exceeding 255 characters into BIND-compliant quoted chunks.
_format_txt_rdata() {
    local val="$1" out="" chunk=""
    while [ "${#val}" -gt 255 ]; do
        chunk="${val:0:255}"
        val="${val:255}"
        out+="\"${chunk}\" "
    done
    out+="\"${val}\""
    printf '%s' "$out"
}

ensure_fqdn_dot() {
    local t="$1"
    case "$t" in
        *.) printf '%s' "$t" ;;
        *)  printf '%s.' "$t" ;;
    esac
}

# ----------------------------- Environment & Distro Detection -----------------

check_privileges() {
    if [ "${SKIP_ROOT_CHECK:-false}" = "true" ]; then
        return 0
    fi
    if [ "$(id -u)" -ne 0 ]; then
        log_error "This script requires root privileges. Please run with sudo."
        exit 1
    fi
}

_os_release_value() {
    local key="$1"
    local os_rel="${OS_RELEASE_FILE:-/etc/os-release}"
    [ -r "$os_rel" ] || return 0
    local line=""
    line="$(grep -E "^${key}=" "$os_rel" 2>/dev/null | head -n 1 | cut -d= -f2- || true)"
    line="${line%\"}"; line="${line#\"}"
    line="${line%\'}"; line="${line#\'}"
    printf '%s' "$line"
}

# Dynamically detect the actual systemd service unit and user/group for BIND9.
_resolve_bind_identity() {
    case "$DISTRO_FAMILY" in
        debian)
            # Modern Debian (11+) and Ubuntu (20.04+) use named.service with bind9.service as alias.
            if command -v systemctl &>/dev/null && systemctl list-unit-files named.service 2>/dev/null | grep -q '^named\.service'; then
                BIND_SERVICE="named"
            else
                BIND_SERVICE="bind9"
            fi
            if id -u bind &>/dev/null; then
                BIND_USER="bind"
                BIND_GROUP="bind"
            elif id -u named &>/dev/null; then
                BIND_USER="named"
                BIND_GROUP="named"
            else
                BIND_USER="bind"
                BIND_GROUP="bind"
            fi
            ;;
        redhat|suse)
            BIND_SERVICE="named"
            BIND_USER="named"
            BIND_GROUP="named"
            ;;
    esac
}

detect_environment() {
    check_privileges

    local os_id="" os_like=""
    os_id="$(_os_release_value ID | tr '[:upper:]' '[:lower:]')"
    os_like="$(_os_release_value ID_LIKE | tr '[:upper:]' '[:lower:]')"
    DISTRO_NAME="$(_os_release_value PRETTY_NAME)"
    [ -z "$DISTRO_NAME" ] && DISTRO_NAME="${os_id:-unknown}"

    local family=""
    case " ${os_id} ${os_like} " in
        *" debian "*|*" ubuntu "*|*" raspbian "*|*" linuxmint "*|*" kali "*)
            family="debian" ;;
        *" rhel "*|*" rocky "*|*" centos "*|*" fedora "*|*" almalinux "*|*" oracle "*|*" alma "*)
            family="redhat" ;;
        *" sles "*|*" sled "*|*" suse "*|*" opensuse "*|*" opensuse-leap "*|*" opensuse-tumbleweed "*|*" opensuse-microos "*)
            family="suse" ;;
    esac

    # Fallback ONLY to the three supported package managers when /etc/os-release is absent
    if [ -z "$family" ] && [ ! -r "${OS_RELEASE_FILE:-/etc/os-release}" ]; then
        if command -v apt-get &>/dev/null; then
            family="debian"
        elif command -v dnf &>/dev/null; then
            family="redhat"
        elif command -v zypper &>/dev/null; then
            family="suse"
        fi
    fi

    case "$family" in
        debian)
            PKG_MANAGER="apt-get"
            DISTRO_FAMILY="debian"
            BIND_PKGS=(bind9 bind9-utils dnsutils)
            BIND_CONF_DIR="/etc/bind"
            BIND_OPTIONS_FILE="/etc/bind/named.conf.options"
            BIND_MASTER_CONF="/etc/bind/named.conf"
            ZONES_DB_DIR="/etc/bind/zones"
            NAMED_LOCAL_FILE="/etc/bind/named.conf.local"
            ;;
        redhat)
            PKG_MANAGER="dnf"
            DISTRO_FAMILY="redhat"
            BIND_PKGS=(bind bind-utils)
            BIND_CONF_DIR="/etc"
            BIND_OPTIONS_FILE="/etc/named.conf"
            BIND_MASTER_CONF="/etc/named.conf"
            ZONES_DB_DIR="/var/named"
            NAMED_LOCAL_FILE="/etc/named.conf.local"
            ;;
        suse)
            PKG_MANAGER="zypper"
            DISTRO_FAMILY="suse"
            BIND_PKGS=(bind bind-utils)
            BIND_CONF_DIR="/etc"
            BIND_OPTIONS_FILE="/etc/named.conf"
            BIND_MASTER_CONF="/etc/named.conf"
            ZONES_DB_DIR="/var/lib/named"
            NAMED_LOCAL_FILE="/etc/named.conf.local"
            ;;
        *)
            log_error "Unsupported distribution (ID='${os_id}', ID_LIKE='${os_like}')."
            log_error "Only Debian, RedHat, and SUSE/openSUSE distribution families are supported."
            exit 1
            ;;
    esac

    _resolve_bind_identity
    mkdir -p "$(dirname "$MANIFEST")" 2>/dev/null || true
}

# Check if FILE contains an active (uncommented) include for INCLUDE_PATH.
_has_active_include() {
    local file="$1" include_path="$2"
    [ -f "$file" ] || return 1
    local path_esc=""
    path_esc="$(_ere_escape "$include_path")"
    grep -Eq "^[[:space:]]*include[[:space:]]+\"${path_esc}\"[[:space:]]*;" "$file" 2>/dev/null
}

# Check whether BIND9 supports DNS-over-TLS (`tls ephemeral;`), introduced in BIND 9.18.
_bind_supports_dot() {
    command -v named &>/dev/null || return 1
    local ver="" major="" minor=""
    ver="$(named -v 2>/dev/null | grep -Eo '[0-9]+\.[0-9]+' | head -n1 || true)"
    [ -n "$ver" ] || return 1
    major="${ver%%.*}"
    minor="${ver#*.}"
    [[ "$major" =~ ^[0-9]+$ ]] && [[ "$minor" =~ ^[0-9]+$ ]] || return 1
    if (( 10#$major > 9 )) || (( 10#$major == 9 && 10#$minor >= 18 )); then
        return 0
    fi
    return 1
}

# Warn if another service (e.g., systemd-resolved or dnsmasq) is occupying port 53.
check_port53_conflicts() {
    local listeners=""
    if command -v ss &>/dev/null; then
        listeners="$(ss -tulnp 2>/dev/null | grep -E ':(53)[[:space:]]' | grep -v 'named' || true)"
    elif command -v netstat &>/dev/null; then
        listeners="$(netstat -tulnp 2>/dev/null | grep -E ':(53)[[:space:]]' | grep -v 'named' || true)"
    fi
    if [ -n "$listeners" ]; then
        log_warn "Another process is currently listening on port 53:"
        printf '%s\n' "$listeners" | sed 's/^/    /'
        if printf '%s\n' "$listeners" | grep -q 'systemd-resolve'; then
            log_warn "systemd-resolved stub listener detected (127.0.0.53:53)."
            log_warn "If BIND9 fails to bind on localhost/any, disable DNSStubListener in /etc/systemd/resolved.conf."
        fi
    fi
    return 0
}

# Ensure named.conf.local exists and is included by /etc/named.conf on RedHat & SUSE.
ensure_named_local_file() {
    local include_path="$NAMED_LOCAL_FILE"

    if [ ! -f "$NAMED_LOCAL_FILE" ]; then
        mkdir -p "$(dirname "$NAMED_LOCAL_FILE")" 2>/dev/null || true
        backup_file "$NAMED_LOCAL_FILE"
        local empty_tmp=""
        make_tmp_for "$NAMED_LOCAL_FILE" empty_tmp || {
            log_error "Failed to create temporary file for ${NAMED_LOCAL_FILE}."
            return 1
        }
        printf '// Managed local zones - dns-setup.sh\n' > "$empty_tmp" || {
            log_error "Failed to initialize ${NAMED_LOCAL_FILE}."
            return 1
        }
        atomic_install "$empty_tmp" "$NAMED_LOCAL_FILE" || {
            log_error "Failed to install ${NAMED_LOCAL_FILE}."
            return 1
        }
        fixup_config_file "$NAMED_LOCAL_FILE"
        log_info "Created ${NAMED_LOCAL_FILE}."
    fi

    if [ "$DISTRO_FAMILY" = "redhat" ] || [ "$DISTRO_FAMILY" = "suse" ]; then
        local master_conf="${BIND_CONFIG_FILE:-$BIND_MASTER_CONF}"
        if [ ! -f "$master_conf" ]; then
            log_warn "Master config ${master_conf} not found; cannot ensure include of ${include_path}."
            return 0
        fi
        if ! _has_active_include "$master_conf" "$include_path"; then
            backup_file "$master_conf"
            append_include_atomic "$master_conf" "$include_path" || return 1
            fixup_config_file "$master_conf"
            log_success "Added include for ${include_path} to ${master_conf}."
        fi
    fi
    return 0
}

# Apply least-privilege ownership, mode (0640), and SELinux label for BIND config files.
# Never forces named_zone_t on configuration files.
fixup_config_file() {
    local f="$1"
    [ -f "$f" ] || return 0
    _resolve_bind_identity
    if ! chown "root:${BIND_GROUP}" "$f" 2>/dev/null; then
        chown "${BIND_USER}:${BIND_GROUP}" "$f" 2>/dev/null || true
    fi
    chmod 640 "$f" 2>/dev/null || true

    if command -v restorecon &>/dev/null; then
        restorecon "$f" 2>/dev/null || true
    fi
}

# Apply least-privilege ownership (root:<bind_group>, mode 0640) and SELinux zone context.
fixup_zone_file() {
    local f="$1"
    [ -f "$f" ] || return 0
    _resolve_bind_identity
    if ! chown "root:${BIND_GROUP}" "$f" 2>/dev/null; then
        chown "${BIND_USER}:${BIND_GROUP}" "$f" 2>/dev/null || true
    fi
    chmod 640 "$f" 2>/dev/null || true

    if command -v restorecon &>/dev/null; then
        restorecon "$f" 2>/dev/null || true
    fi
    if [ "$DISTRO_FAMILY" = "redhat" ] && command -v getenforce &>/dev/null && \
       [ "$(getenforce 2>/dev/null || echo Disabled)" != "Disabled" ] && \
       command -v chcon &>/dev/null; then
        chcon -t named_zone_t "$f" 2>/dev/null || true
    fi
}

# Determine whether a path is a zone DB file or a BIND config file and apply proper fixup.
fixup_managed_file() {
    local f="$1"
    local base=""
    base="$(basename "$f")"
    if [[ "$f" == "${ZONES_DB_DIR}/"* ]] || [[ "$base" == db.* ]]; then
        fixup_zone_file "$f"
    else
        fixup_config_file "$f"
    fi
}

# ----------------------------- Concurrency Lock -------------------------------
# Lock is ALWAYS enforced unless explicitly bypassed via DNS_SETUP_SKIP_LOCK=true.
# SKIP_ROOT_CHECK=true still acquires a user-writable lock to prevent races.

acquire_lock() {
    [ "${DNS_SETUP_SKIP_LOCK:-false}" = "true" ] && return 0
    [ "${_DNS_LOCK_HELD:-0}" = "1" ] && return 0
    local lockfile="${DNS_SETUP_LOCK_FILE:-}"
    if [ -z "$lockfile" ]; then
        if [ -d /run/lock ] && [ -w /run/lock ]; then
            lockfile="/run/lock/dns-setup.lock"
        elif [ -d /var/lock ] && [ -w /var/lock ]; then
            lockfile="/var/lock/dns-setup.lock"
        else
            lockfile="${TMPDIR:-/tmp}/dns-setup-$(id -u).lock"
        fi
    fi
    mkdir -p "$(dirname "$lockfile")" 2>/dev/null || true
    exec {_DNS_LOCK_FD}>"$lockfile" 2>/dev/null || {
        log_error "Unable to open lock file: ${lockfile}"
        return 1
    }
    if ! flock -n "$_DNS_LOCK_FD" 2>/dev/null; then
        log_error "Another dns-setup operation is already running (lock: ${lockfile})."
        log_error "Wait for it to finish and retry; the lock releases automatically when that run ends."
        exec {_DNS_LOCK_FD}>&- 2>/dev/null || true
        _DNS_LOCK_FD=""
        return 1
    fi
    _DNS_LOCK_HELD=1
    return 0
}

release_lock() {
    if [ "${_DNS_LOCK_HELD:-0}" = "1" ] && [ -n "${_DNS_LOCK_FD:-}" ]; then
        flock -u "$_DNS_LOCK_FD" 2>/dev/null || true
        exec {_DNS_LOCK_FD}>&- 2>/dev/null || true
    fi
    _DNS_LOCK_FD=""
    _DNS_LOCK_HELD=0
    return 0
}

# ----------------------------- Transactional Backup & Rollback ----------------

txn_begin() {
    acquire_lock || return 1
    TXN_ID="$(date '+%Y%m%d_%H%M%S')_$$"
    TXN_ACTIVE=1
    _TXN_COMMITTED=0
    _TXN_SNAPSHOT_FILES=()
    _TXN_BACKUP_FOR=()
    return 0
}

txn_commit() {
    _TXN_COMMITTED=1
    TXN_ACTIVE=0
    _cleanup_txn_snapshots
    release_lock
    return 0
}

# Use ONLY when cancelling BEFORE any files have been modified.
txn_abort_quiet() {
    _TXN_COMMITTED=1
    TXN_ACTIVE=0
    _cleanup_txn_snapshots
    release_lock
    return 0
}

# Explicit rollback for in-process failures (works in both CLI and interactive menu).
txn_rollback() {
    if [ "${TXN_ACTIVE:-0}" = "1" ] && [ "${_TXN_COMMITTED:-0}" != "1" ]; then
        if [ "${#_TXN_BACKUP_FOR[@]}" -gt 0 ]; then
            log_warn "Rolling back uncommitted changes from transaction ${TXN_ID}..."
            _restore_txn_snapshots || true
        fi
    fi
    _TXN_COMMITTED=1
    TXN_ACTIVE=0
    _cleanup_txn_snapshots
    _cleanup_tmp_files
    release_lock
    return 0
}

_txn_is_tracked() {
    local orig="$1" existing=""
    for existing in "${_TXN_BACKUP_FOR[@]:-}"; do
        [ "$existing" = "$orig" ] && return 0
    done
    return 1
}

_txn_snapshot_for() {
    local orig="$1"
    [ "${TXN_ACTIVE:-0}" = "1" ] || return 0
    _txn_is_tracked "$orig" && return 0

    mkdir -p "$BACKUP_DIR" 2>/dev/null || true
    chmod 700 "$BACKUP_DIR" 2>/dev/null || true
    local snap_dir="${BACKUP_DIR}/.txn-${TXN_ID}"
    mkdir -p "$snap_dir" 2>/dev/null || true
    chmod 700 "$snap_dir" 2>/dev/null || true

    _TXN_BACKUP_FOR+=("$orig")
    local enc=""
    enc="$(printf '%s' "$orig" | sed 's#/#__#g')"
    local snap_path="${snap_dir}/${enc}.snap"
    if [ -f "$orig" ]; then
        cp -p "$orig" "$snap_path" 2>/dev/null || cp "$orig" "$snap_path" 2>/dev/null || true
        _TXN_SNAPSHOT_FILES+=("$snap_path")
    else
        : > "${snap_path}.absent" 2>/dev/null || true
        _TXN_SNAPSHOT_FILES+=("${snap_path}.absent")
    fi
    return 0
}

_restore_txn_snapshots() {
    [ "${TXN_ACTIVE:-0}" = "1" ] || return 0
    [ "${_TXN_COMMITTED:-0}" = "1" ] && return 0
    [ -n "${TXN_ID:-}" ] || return 0
    local snap_dir="${BACKUP_DIR}/.txn-${TXN_ID}"
    [ -d "$snap_dir" ] || return 0

    local orig="" snap=""
    for orig in "${_TXN_BACKUP_FOR[@]:-}"; do
        [ -n "$orig" ] || continue
        snap="${snap_dir}/$(printf '%s' "$orig" | sed 's#/#__#g').snap"
        if [ -f "${snap}.absent" ]; then
            rm -f "$orig" 2>/dev/null || true
            log_info "Rollback removed newly created file: ${orig}"
        elif [ -f "$snap" ]; then
            local rtmp=""
            if make_tmp_for "$orig" rtmp && cp -p "$snap" "$rtmp" 2>/dev/null && atomic_install "$rtmp" "$orig"; then
                fixup_managed_file "$orig"
                log_info "Rollback restored: ${orig}"
            else
                cp -p "$snap" "$orig" 2>/dev/null || true
                fixup_managed_file "$orig"
                log_info "Rollback restored (fallback): ${orig}"
            fi
        fi
    done
    return 0
}

_cleanup_txn_snapshots() {
    [ -n "${TXN_ID:-}" ] || return 0
    rm -rf "${BACKUP_DIR}/.txn-${TXN_ID}" 2>/dev/null || true
    return 0
}

# Back up FILE once per transaction with collision-free naming and mode 0600.
backup_file() {
    local file="$1"
    mkdir -p "$BACKUP_DIR" "$(dirname "$MANIFEST")" 2>/dev/null || true
    chmod 700 "$BACKUP_DIR" 2>/dev/null || true
    if [ ! -e "$MANIFEST" ]; then
        ( umask 077 && : > "$MANIFEST" ) 2>/dev/null || true
    fi

    # Deduplicate within an active transaction: preserve the original pre-transaction state.
    if [ "${TXN_ACTIVE:-0}" = "1" ] && _txn_is_tracked "$file"; then
        return 0
    fi

    _txn_snapshot_for "$file"

    if [ -f "$file" ]; then
        local timestamp safe_name backup_path
        timestamp="$(date +%Y%m%d_%H%M%S)"
        _BACKUP_SEQ=$((_BACKUP_SEQ + 1))
        safe_name="$(printf '%s' "${file#/}" | tr '/' '_')"
        backup_path="${BACKUP_DIR}/${safe_name}.bak_${timestamp}_$$_${_BACKUP_SEQ}"
        ( umask 077 && cp -p "$file" "$backup_path" ) || cp "$file" "$backup_path" || return 1
        chmod 600 "$backup_path" 2>/dev/null || true
        if [ "${TXN_ACTIVE:-0}" = "1" ] && [ -n "${TXN_ID:-}" ]; then
            echo "${TXN_ID}|${file}|${backup_path}" >> "$MANIFEST"
        else
            echo "${file}|${backup_path}" >> "$MANIFEST"
        fi
        log_info "Backed up ${file} to ${backup_path}"
    else
        if [ "${TXN_ACTIVE:-0}" = "1" ] && [ -n "${TXN_ID:-}" ]; then
            if ! grep -qF "${TXN_ID}|${file}|ABSENT" "$MANIFEST" 2>/dev/null; then
                echo "${TXN_ID}|${file}|ABSENT" >> "$MANIFEST"
            fi
        fi
    fi
    return 0
}

read_manifest_entries() {
    [ -s "$MANIFEST" ] || return 0
    local f1="" f2="" f3=""
    while IFS='|' read -r f1 f2 f3 || [ -n "$f1" ]; do
        [ -n "$f1" ] || continue
        if [ -n "${f3:-}" ]; then
            if [ "$f3" = "ABSENT" ]; then
                printf '%s|%s|%s\n' "$f1" "$f2" "ABSENT"
            elif [ -f "$f3" ]; then
                printf '%s|%s|%s\n' "$f1" "$f2" "$f3"
            fi
        else
            [ -f "$f2" ] && printf '|%s|%s\n' "$f1" "$f2"
        fi
    done < "$MANIFEST"
    return 0
}

# ----------------------------- Atomic File Writes & Traps ---------------------

_cleanup_tmp_files() {
    local f
    for f in "${_owned_tmp_files[@]:-}"; do
        [ -n "$f" ] && rm -f "$f" 2>/dev/null || true
    done
    _owned_tmp_files=()
}

_on_exit_restore() {
    local rc=$?
    if [ "${TXN_ACTIVE:-0}" = "1" ] && [ "${_TXN_COMMITTED:-0}" != "1" ] && [ "$rc" -ne 0 ]; then
        _restore_txn_snapshots || true
    fi
    _cleanup_txn_snapshots || true
    _cleanup_tmp_files || true
    release_lock || true
    return "$rc"
}

_on_signal_exit() {
    local sig_rc="$1"
    echo "" >&2
    log_warn "Interrupted by signal; cleaning up and rolling back uncommitted changes..."
    exit "$sig_rc"
}

trap _on_exit_restore EXIT
trap '_on_signal_exit 130' INT
trap '_on_signal_exit 143' TERM

# Creates a unique temp file next to TARGET and registers it for cleanup.
# Must NOT be invoked inside $(...) command substitution.
make_tmp_for() {
    local target="$1" result_var="$2"
    local dir _mt_tmp
    dir="$(dirname "$target")"
    mkdir -p "$dir" 2>/dev/null || true
    _mt_tmp="$(mktemp "${dir}/.dns-setup.XXXXXX")" || return 1
    chmod 640 "$_mt_tmp" 2>/dev/null || true
    _owned_tmp_files+=("$_mt_tmp")
    printf -v "$result_var" '%s' "$_mt_tmp"
    return 0
}

atomic_install() {
    local tmp="$1" target="$2"
    local dir
    dir="$(dirname "$target")"
    mkdir -p "$dir" 2>/dev/null || true
    if [ -f "$target" ]; then
        chmod --reference="$target" "$tmp" 2>/dev/null || chmod 640 "$tmp" 2>/dev/null || true
        chown --reference="$target" "$tmp" 2>/dev/null || true
    else
        chmod 640 "$tmp" 2>/dev/null || true
    fi
    if ! mv -f "$tmp" "$target"; then
        log_error "Failed to install ${target}."
        return 1
    fi
    local kept=() f
    for f in "${_owned_tmp_files[@]:-}"; do
        [ "$f" != "$tmp" ] && kept+=("$f")
    done
    _owned_tmp_files=()
    [ "${#kept[@]}" -gt 0 ] && _owned_tmp_files+=("${kept[@]}")
    return 0
}

append_include_atomic() {
    local master="$1" include_path="$2"
    if _has_active_include "$master" "$include_path"; then
        return 0
    fi
    local tmp=""
    make_tmp_for "$master" tmp || return 1
    cat "$master" > "$tmp" || return 1
    printf '\ninclude "%s";\n' "$include_path" >> "$tmp" || return 1
    atomic_install "$tmp" "$master"
}

# Preserve distro/admin includes and path directives from an existing master
# /etc/named.conf (RedHat & SUSE families) into the generated template.
preserve_master_named_conf() {
    local orig_master="$1" tmp_conf="$2"
    [ -n "$orig_master" ] && [ -n "$tmp_conf" ] || return 0
    [ -f "$orig_master" ] && [ -f "$tmp_conf" ] || return 0

    local inc_ctx="" inc_line="" inc_path="" preserved_opt_inc=""
    while IFS=$'\t' read -r inc_ctx inc_line; do
        [ -n "$inc_line" ] || continue
        inc_path="$(printf '%s' "$inc_line" | sed -E 's/.*include[[:space:]]+"([^"]+)".*/\1/' 2>/dev/null)" || inc_path=""
        [ -n "$inc_path" ] || continue

        # Skip SUSE's auto-generated forwarders drop-in to avoid duplicate `forwarders {}` blocks.
        if [ "$inc_path" = "/etc/named.d/forwarders.conf" ]; then
            log_info "Skipping ${inc_path} (forwarders are now managed directly in options {})."
            continue
        fi
        if grep -qF "include \"${inc_path}\"" "$tmp_conf" 2>/dev/null; then
            continue
        fi
        case "$inc_ctx" in
            OPT)
                preserved_opt_inc+="    $(printf '%s' "$inc_line" | sed 's/^[[:space:]]*//' 2>/dev/null)"$'\n'
                log_info "Preserved in-options include from $(basename "$orig_master"): ${inc_path}"
                ;;
            TOP)
                printf '\n%s\n' "$inc_line" >> "$tmp_conf" 2>/dev/null || true
                log_info "Preserved top-level include from $(basename "$orig_master"): ${inc_path}"
                ;;
            *)
                log_warn "Include ${inc_path} is nested in a non-options block in $(basename "$orig_master"); merge manually if required."
                ;;
        esac
    done < <(awk '
        BEGIN { depth = 0; in_options = 0 }
        {
            line = $0
            work = line
            gsub(/\/\*.*\*\//, "", work)
            sub(/\/\/.*/, "", work)
            sub(/#.*/, "", work)

            is_inc = (work ~ /^[[:space:]]*include[[:space:]]+"[^"]+"[[:space:]]*;/)
            if (is_inc) {
                if (depth == 0) {
                    ctx = "TOP"
                } else if (in_options == 1) {
                    ctx = "OPT"
                } else {
                    ctx = "OTHER"
                }
                print ctx "\t" line
            }

            if (work ~ /^[[:space:]]*options[[:space:]]*\{/) {
                in_options = 1
            }

            opens  = gsub(/\{/, "{", work)
            closes = gsub(/\}/, "}", work)
            depth += opens - closes
            if (depth <= 0) {
                depth = 0
                in_options = 0
            }
        }
    ' "$orig_master" 2>/dev/null || true)

    local preserved_opts="" opt_line="" opt_kw=""
    while IFS= read -r opt_line; do
        [ -n "$opt_line" ] || continue
        opt_kw="$(printf '%s' "$opt_line" | awk '{print $1}' 2>/dev/null)" || opt_kw=""
        [ -n "$opt_kw" ] || continue
        if grep -qE "^[[:space:]]*${opt_kw}([[:space:]]|;|$)" "$tmp_conf" 2>/dev/null; then
            continue
        fi
        preserved_opts+="    $(printf '%s' "$opt_line" | sed 's/^[[:space:]]*//' 2>/dev/null)"$'\n'
    done < <(grep -E '^[[:space:]]*(managed-keys-directory|secroots-file|recursing-file|bindkeys-file|key-directory)[[:space:]]' "$orig_master" 2>/dev/null || true)

    if [ -n "$preserved_opt_inc" ]; then
        preserved_opts+="$preserved_opt_inc"
    fi

    local tmp_out=""
    if make_tmp_for "$tmp_conf" tmp_out && \
       DNS_SETUP_PRESERVED_OPTS="$preserved_opts" awk '
           index($0, "__DNS_SETUP_PRESERVED_OPTIONS__") > 0 {
               printf "%s", ENVIRON["DNS_SETUP_PRESERVED_OPTS"]
               next
           }
           { print }
       ' "$tmp_conf" > "$tmp_out" 2>/dev/null; then
        atomic_install "$tmp_out" "$tmp_conf" || true
    else
        log_warn "Could not inject preserved distro options into $(basename "$tmp_conf"); continuing with generated config."
    fi

    return 0
}

# ----------------------------- Firewall Detection & Management ----------------

detect_firewall_backend() {
    if [ -n "${FIREWALL_BACKEND:-}" ]; then
        printf '%s' "$FIREWALL_BACKEND"
        return 0
    fi
    local backend="none"
    # Prefer whichever firewall daemon/tool is actively filtering first.
    if command -v firewall-cmd &>/dev/null && systemctl is-active --quiet firewalld 2>/dev/null; then
        backend="firewalld"
    elif command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -qi "^Status: active"; then
        backend="ufw"
    elif command -v nft &>/dev/null && [ -n "$(nft list tables 2>/dev/null || true)" ]; then
        backend="nftables"
    elif command -v firewall-cmd &>/dev/null; then
        backend="firewalld"
    elif command -v ufw &>/dev/null; then
        backend="ufw"
    elif command -v nft &>/dev/null; then
        backend="nftables"
    elif command -v iptables &>/dev/null; then
        backend="iptables"
    fi
    FIREWALL_BACKEND="$backend"
    printf '%s' "$backend"
}

# Returns 0 if port 53 (BOTH udp and tcp) is allowed by the active firewall.
firewall_port53_open() {
    local backend
    backend="$(detect_firewall_backend)"
    case "$backend" in
        firewalld)
            if ! systemctl is-active --quiet firewalld 2>/dev/null; then
                return 0
            fi
            firewall-cmd --query-service=dns &>/dev/null && return 0
            if firewall-cmd --query-port=53/udp &>/dev/null && \
               firewall-cmd --query-port=53/tcp &>/dev/null; then
                return 0
            fi
            # Check rich rules referencing dns service or port 53
            if firewall-cmd --list-rich-rules 2>/dev/null | grep -Eq '(service name="dns"|port="53").*accept'; then
                return 0
            fi
            return 1
            ;;
        ufw)
            local ufw_out=""
            ufw_out="$(ufw status 2>/dev/null || true)"
            if ! printf '%s\n' "$ufw_out" | grep -qi "^Status: active"; then
                return 0
            fi
            # Check for ALLOW rules covering both UDP and TCP on port 53
            local allow_lines=""
            allow_lines="$(printf '%s\n' "$ufw_out" | grep -E '[[:space:]]ALLOW([[:space:]]|$)' || true)"
            if printf '%s\n' "$allow_lines" | grep -Eq '^(53|53 \(v6\)|DNS|Bind9)[[:space:]]'; then
                return 0
            fi
            if printf '%s\n' "$allow_lines" | grep -Eq '^53/udp([[:space:]]|$)' && \
               printf '%s\n' "$allow_lines" | grep -Eq '^53/tcp([[:space:]]|$)'; then
                return 0
            fi
            return 1
            ;;
        nftables)
            local ruleset=""
            ruleset="$(nft list ruleset 2>/dev/null || true)"
            [ -n "$ruleset" ] || return 0
            # If no input hook drops packets by default, port 53 is not blocked by policy.
            if ! printf '%s\n' "$ruleset" | grep -Eq 'hook input.*policy (drop|reject)'; then
                return 0
            fi
            if printf '%s\n' "$ruleset" | grep -Eq '(udp|meta l4proto.*udp).*dport[[:space:]]+\{?[[:space:]]*53.*accept' && \
               printf '%s\n' "$ruleset" | grep -Eq '(tcp|meta l4proto.*tcp).*dport[[:space:]]+\{?[[:space:]]*53.*accept'; then
                return 0
            fi
            return 1
            ;;
        iptables)
            local rules=""
            rules="$(iptables -S INPUT 2>/dev/null || true)"
            [ -n "$rules" ] || return 0
            # Only flag as blocked if default INPUT policy is DROP/REJECT and rules lack 53/udp + 53/tcp ACCEPT.
            if ! printf '%s\n' "$rules" | grep -Eq '^-P INPUT (DROP|REJECT)'; then
                return 0
            fi
            if printf '%s\n' "$rules" | grep -Eq -- '-p udp.*--dport 53.*-j ACCEPT' && \
               printf '%s\n' "$rules" | grep -Eq -- '-p tcp.*--dport 53.*-j ACCEPT'; then
                return 0
            fi
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

warn_firewall_port53() {
    local backend
    backend="$(detect_firewall_backend)"
    [ "$backend" = "none" ] && return 0
    firewall_port53_open && return 0

    log_warn "Firewall (${backend}) appears to block DNS port 53 (UDP and/or TCP)."
    case "$backend" in
        firewalld)
            log_warn "  Allow for trusted subnet: firewall-cmd --permanent --add-rich-rule='rule family=\"ipv4\" source address=\"<CIDR>\" service name=\"dns\" accept' && firewall-cmd --reload"
            log_warn "  Or allow globally:        firewall-cmd --permanent --add-service=dns && firewall-cmd --reload"
            ;;
        ufw)
            log_warn "  Allow for trusted subnet: ufw allow from <CIDR> to any port 53 proto udp && ufw allow from <CIDR> to any port 53 proto tcp"
            log_warn "  Or allow globally:        ufw allow 53/udp && ufw allow 53/tcp"
            ;;
        nftables)
            log_warn "  Allow in nftables input chain: tcp dport 53 accept; udp dport 53 accept;"
            ;;
        iptables)
            log_warn "  Allow with: iptables -I INPUT -p udp --dport 53 -j ACCEPT && iptables -I INPUT -p tcp --dport 53 -j ACCEPT"
            ;;
    esac
    return 1
}

# offer_open_firewall_port53 [ACL_MODE] [CIDR1 CIDR2 ...]
#   ACL_MODE: "localhost" (skip), "restricted" (scope rules to CIDRs), "open" (allow any)
offer_open_firewall_port53() {
    local acl_mode="${1:-open}"
    shift || true
    local -a cidrs=("$@")

    # Never open firewall for a localhost-only resolver
    if [ "$acl_mode" = "localhost" ]; then
        log_info "Localhost-only mode selected; firewall port 53 left closed to external hosts."
        return 0
    fi

    local backend
    backend="$(detect_firewall_backend)"
    [ "$backend" = "none" ] && return 0
    firewall_port53_open && return 0

    log_warn "DNS port 53 (UDP/TCP) appears blocked by ${backend}."
    local scope_desc="all sources"
    if [ "$acl_mode" = "restricted" ] && [ "${#cidrs[@]}" -gt 0 ]; then
        scope_desc="only the configured ACL subnets (${cidrs[*]})"
    fi

    local ans=""
    if ! prompt_yes_no "  Open port 53 (udp+tcp) in ${backend} for ${scope_desc}? [Y/n/c]: " ans "yes"; then
        log_warn "Skipped (cancelled). Remote clients may not reach this DNS server."
        return 0
    fi
    if [ "$ans" != "y" ]; then
        log_warn "Skipped. Remote clients may not reach this DNS server."
        return 0
    fi

    case "$backend" in
        firewalld)
            if [ "$acl_mode" = "restricted" ] && [ "${#cidrs[@]}" -gt 0 ]; then
                local c="" fam="" fw_ok=1
                for c in "${cidrs[@]}"; do
                    case "$c" in 127.0.0.1|::1|127.0.0.0/8) continue ;; esac
                    if [[ "$c" == *:* ]]; then fam="ipv6"; else fam="ipv4"; fi
                    if ! firewall-cmd --permanent --add-rich-rule="rule family=\"${fam}\" source address=\"${c}\" service name=\"dns\" accept" &>/dev/null; then
                        fw_ok=0
                    fi
                done
                if [ "$fw_ok" -eq 1 ] && firewall-cmd --reload &>/dev/null; then
                    log_success "Opened DNS service (port 53) in firewalld for configured ACL subnets."
                else
                    log_error "Failed to apply restricted firewalld rules. Configure manually."
                fi
            else
                if firewall-cmd --permanent --add-service=dns &>/dev/null && firewall-cmd --reload &>/dev/null; then
                    log_success "Opened DNS service (port 53) in firewalld."
                else
                    log_error "Failed to open port 53 in firewalld. Run manually:"
                    log_error "  firewall-cmd --permanent --add-service=dns && firewall-cmd --reload"
                fi
            fi
            ;;
        ufw)
            if [ "$acl_mode" = "restricted" ] && [ "${#cidrs[@]}" -gt 0 ]; then
                local c="" ufw_ok=1
                for c in "${cidrs[@]}"; do
                    case "$c" in 127.0.0.1|::1|127.0.0.0/8) continue ;; esac
                    if ! ufw allow from "$c" to any port 53 proto udp &>/dev/null || \
                       ! ufw allow from "$c" to any port 53 proto tcp &>/dev/null; then
                        ufw_ok=0
                    fi
                done
                if [ "$ufw_ok" -eq 1 ]; then
                    log_success "Opened port 53 (udp+tcp) in ufw for configured ACL subnets."
                else
                    log_error "Some ufw rules failed to apply. Inspect with 'ufw status'."
                fi
            else
                if ufw allow 53/udp &>/dev/null && ufw allow 53/tcp &>/dev/null; then
                    log_success "Opened port 53 (udp+tcp) in ufw."
                else
                    log_error "Failed to open port 53 in ufw. Run manually: ufw allow 53/udp && ufw allow 53/tcp"
                fi
            fi
            ;;
        nftables)
            log_warn "nftables backend detected. Add rules to your input chain manually, e.g.:"
            log_warn "  nft add rule inet filter input udp dport 53 accept"
            log_warn "  nft add rule inet filter input tcp dport 53 accept"
            ;;
        iptables)
            log_warn "iptables backend detected. Add rules manually, e.g.:"
            log_warn "  iptables -I INPUT -p udp --dport 53 -j ACCEPT"
            log_warn "  iptables -I INPUT -p tcp --dport 53 -j ACCEPT"
            log_warn "  (Persist rules using your distribution's iptables-save mechanism.)"
            ;;
    esac
    return 0
}

# ----------------------------- Package Installation ---------------------------

install_bind9() {
    print_separator
    echo -e "${BOLD}  INSTALL BIND9${RESET}"
    print_separator
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' to return to the menu.${RESET}\n"
    local confirm=""
    if ! prompt_yes_no "  Proceed with installing BIND9 (${BIND_PKGS[*]:-}) via ${PKG_MANAGER}? [Y/n/c]: " confirm "yes"; then
        log_warn "Installation cancelled by user."
        return 1
    fi
    if [ "$confirm" != "y" ]; then
        log_warn "Installation cancelled by user."
        return 1
    fi

    log_info "Installing BIND9 using ${PKG_MANAGER}..."
    local install_rc=0
    case "$PKG_MANAGER" in
        apt-get)
            DEBIAN_FRONTEND=noninteractive apt-get update -y && \
            DEBIAN_FRONTEND=noninteractive apt-get install -y "${BIND_PKGS[@]}" || install_rc=$?
            ;;
        dnf)
            dnf install -y "${BIND_PKGS[@]}" || install_rc=$?
            ;;
        zypper)
            zypper --non-interactive refresh && \
            zypper --non-interactive install --no-recommends "${BIND_PKGS[@]}" || install_rc=$?
            ;;
        *)
            log_error "Unsupported package manager: ${PKG_MANAGER}"
            return 1
            ;;
    esac

    if [ "$install_rc" -eq 0 ]; then
        _resolve_bind_identity
        log_success "BIND9 installed successfully (service: ${BIND_SERVICE}, user: ${BIND_USER})."
        return 0
    else
        log_error "Failed to install BIND9 (exit code ${install_rc})."
        return 1
    fi
}

# ----------------------------- Upstream DNS & ACL Selectors -------------------

select_upstream_dns() {
    while true; do
        UPSTREAM_SERVERS=()
        DNS_PROVIDER_NAME=""
        DNS_SUPPORTS_DOT=0

        echo ""
        echo -e "${BOLD}  Select upstream Internet DNS servers to forward to:${RESET}"
        echo "    1) Cloudflare DNS       (1.1.1.1, 1.0.0.1) [Fast & Privacy-focused, DoT-capable]"
        echo "    2) Google Public DNS    (8.8.8.8, 8.8.4.4) [High Reliability, DoT-capable]"
        echo "    3) Quad9 DNS            (9.9.9.9, 149.112.112.112) [Malware Blocking, DoT-capable]"
        echo "    4) OpenDNS / Cisco      (208.67.222.222, 208.67.220.220)"
        echo "    5) Custom Upstream IPs  (Specify your own DNS servers)"
        echo "    0) Cancel"
        echo ""
        local dns_choice=""
        if ! prompt_choice "  Choose an option [0-5, default: 1, or 'c' to cancel]: " dns_choice; then
            log_warn "Upstream DNS selection cancelled."
            return 1
        fi
        case "$dns_choice" in
            0|b|B|back|BACK)
                log_warn "Upstream DNS selection cancelled."
                return 1
                ;;
            2)
                UPSTREAM_SERVERS=("8.8.8.8" "8.8.4.4")
                DNS_PROVIDER_NAME="Google Public DNS"
                DNS_SUPPORTS_DOT=1
                return 0
                ;;
            3)
                UPSTREAM_SERVERS=("9.9.9.9" "149.112.112.112")
                DNS_PROVIDER_NAME="Quad9 DNS"
                DNS_SUPPORTS_DOT=1
                return 0
                ;;
            4)
                UPSTREAM_SERVERS=("208.67.222.222" "208.67.220.220")
                DNS_PROVIDER_NAME="OpenDNS"
                DNS_SUPPORTS_DOT=0
                return 0
                ;;
            5)
                DNS_PROVIDER_NAME="Custom DNS"
                DNS_SUPPORTS_DOT=0
                echo ""
                local custom_dns1="" custom_dns2="" custom_cancelled=0
                if ! prompt_validated "  Enter primary DNS IP (or 'c' to back): " custom_dns1 \
                        is_valid_ip "Invalid IP address (IPv4 or IPv6 expected)."; then
                    [ "${_READ_EOF:-0}" -eq 1 ] && return 1
                    log_warn "Custom DNS entry cancelled; returning to upstream DNS sub-menu."
                    pause_and_clear
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    continue
                fi
                if ! prompt_value "  Enter secondary DNS IP (optional, press Enter to skip, or 'c' to back): " custom_dns2; then
                    [ "${_READ_EOF:-0}" -eq 1 ] && return 1
                    log_warn "Custom DNS entry cancelled; returning to upstream DNS sub-menu."
                    pause_and_clear
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    continue
                fi
                while [ -n "$custom_dns2" ] && ! is_valid_ip "$custom_dns2"; do
                    log_error "Invalid IP address (IPv4 or IPv6 expected, or press Enter to skip)."
                    if ! prompt_value "  Enter secondary DNS IP (optional, press Enter to skip, or 'c' to back): " custom_dns2; then
                        [ "${_READ_EOF:-0}" -eq 1 ] && return 1
                        custom_cancelled=1
                        break
                    fi
                done
                if [ "$custom_cancelled" -eq 1 ]; then
                    log_warn "Custom DNS entry cancelled; returning to upstream DNS sub-menu."
                    pause_and_clear
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    continue
                fi
                UPSTREAM_SERVERS=("$custom_dns1")
                [ -n "$custom_dns2" ] && UPSTREAM_SERVERS+=("$custom_dns2")
                return 0
                ;;
            1|"")
                UPSTREAM_SERVERS=("1.1.1.1" "1.0.0.1")
                DNS_PROVIDER_NAME="Cloudflare DNS"
                DNS_SUPPORTS_DOT=1
                return 0
                ;;
            *)
                log_error "Invalid choice: ${dns_choice}"
                pause_and_clear
                [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                ;;
        esac
    done
}

select_custom_acl() {
    CUSTOM_ACL_BLOCK=""
    CUSTOM_ACL_ENTRIES=()
    CUSTOM_RRL_BLOCK=""
    CUSTOM_ACL_IS_OPEN=0

    echo ""
    echo -e "${BOLD}  Custom query, cache & recursion ACL${RESET}"
    echo "    Enter allowed client addresses/networks, one per line."
    echo "    IPv4: 192.168.1.5  or  10.0.0.0/8"
    echo "    IPv6: ::1  or  2001:db8::/32"
    echo "    The BIND token 'any' is also accepted (open resolver)."
    echo "    Press Enter on an empty line when done, or type 'c' to cancel."

    local ce="" trimmed=""
    while true; do
        if ! prompt_value "    ACL entry (IP/CIDR, or Enter to finish): " ce; then
            log_warn "Custom ACL selection cancelled."
            return 1
        fi
        trimmed="$(_trim_ws "$ce")"
        if [ -z "$trimmed" ]; then
            break
        fi
        if ! is_valid_acl_entry "$trimmed"; then
            log_error "Invalid ACL entry '${trimmed}'. Use IPv4/IPv6 address or CIDR (e.g. 192.168.1.5, 10.0.0.0/8, ::1), or 'any'."
            continue
        fi
        CUSTOM_ACL_ENTRIES+=("$trimmed")
        log_success "Added ACL entry: ${trimmed}"
    done

    if [ "${#CUSTOM_ACL_ENTRIES[@]}" -eq 0 ]; then
        log_warn "No custom ACL entries provided; nothing to configure."
        return 1
    fi

    local block="" e=""
    for e in "${CUSTOM_ACL_ENTRIES[@]}"; do
        block+="    ${e};"$'\n'
        case "$e" in
            any|0.0.0.0/0|::/0) CUSTOM_ACL_IS_OPEN=1 ;;
        esac
    done
    CUSTOM_ACL_BLOCK="$block"

    if [ "$CUSTOM_ACL_IS_OPEN" -eq 1 ]; then
        log_warn "WARNING: Your custom ACL permits ALL clients (OPEN recursive resolver)."
        log_warn "Open resolvers can be abused for DNS amplification DDoS attacks."
        local open_confirm=""
        if ! prompt_yes_no "  Continue with this open resolver? [y/N/c]: " open_confirm "no"; then
            log_warn "Custom ACL cancelled by user. No changes made."
            return 1
        fi
        if [ "$open_confirm" != "y" ]; then
            log_warn "Custom ACL cancelled by user. No changes made."
            return 1
        fi

        local rrl_ans=""
        if ! prompt_yes_no "  Enable Response Rate Limiting (RRL) to mitigate amplification attacks? [Y/n/c]: " rrl_ans "yes"; then
            log_warn "Custom ACL cancelled by user. No changes made."
            return 1
        fi
        if [ "$rrl_ans" = "y" ]; then
            CUSTOM_RRL_BLOCK='    rate-limit {
        responses-per-second 5;
        window 5;
        slip 2;
    };'
            log_success "Response Rate Limiting (RRL) will be enabled."
        else
            log_warn "RRL skipped. Open resolver remains unthrottled (higher amplification risk)."
        fi
    fi

    return 0
}

# ----------------------------- Internet Resolve Mode Setup --------------------

setup_internet_resolve_bind9() {
    txn_begin || return 1
    log_info "Configuring BIND9 in hardened Internet Resolve-Only mode (Forwarder)..."
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' at any prompt to abort.${RESET}\n"

    if ! command -v named &>/dev/null; then
        log_warn "BIND9 is not installed. Installing now..."
        if ! install_bind9; then
            txn_abort_quiet
            return 1
        fi
    fi

    if ! select_upstream_dns; then
        txn_abort_quiet
        return 1
    fi

    # Optional DNS-over-TLS for DoT-capable public presets on BIND 9.18+
    local use_dot=0
    if [ "$DNS_SUPPORTS_DOT" -eq 1 ] && _bind_supports_dot; then
        local dot_ans=""
        if ! prompt_yes_no "  Encrypt upstream queries with DNS-over-TLS (DoT, port 853)? [y/N/c]: " dot_ans "no"; then
            log_warn "Configuration cancelled by user. No changes made."
            txn_abort_quiet
            return 1
        fi
        [ "$dot_ans" = "y" ] && use_dot=1
    fi

    local acl_block="" rrl_options_block="" fw_mode="restricted"
    local -a fw_cidrs=()
    local listen_v4="any;" listen_v6="any;"

    while true; do
        acl_block=""
        rrl_options_block=""
        fw_mode="restricted"
        fw_cidrs=()
        listen_v4="any;"
        listen_v6="any;"

        echo ""
        echo -e "${BOLD}  Network Access Control (ACL) for DNS queries, cache & recursion:${RESET}"
        echo "    1) Localhost and private LAN subnets (RFC1918 + ::1, fc00::/7, fe80::/10) [Recommended]"
        echo "    2) Any client (0.0.0.0/0 - Open recursive resolver)"
        echo "    3) Localhost only (127.0.0.1, ::1)"
        echo "    4) Custom address list (enter your own IPv4/IPv6 IPs or CIDR subnets)"
        echo "    0) Cancel"
        echo ""
        local acl_choice=""
        if ! prompt_choice "  Choose an option [0-4, default: 1, or 'c' to cancel]: " acl_choice; then
            log_warn "Configuration cancelled by user. No changes made."
            txn_abort_quiet
            return 1
        fi

        case "$acl_choice" in
            0|b|B|back|BACK)
                log_warn "Configuration cancelled by user. No changes made."
                txn_abort_quiet
                return 1
                ;;
            2)
                log_warn "WARNING: 'any' creates an OPEN recursive resolver."
                log_warn "Anyone on the internet can abuse this server for DNS amplification attacks."
                local open_confirm=""
                if ! prompt_yes_no "  Continue with open resolver? [y/N/c]: " open_confirm "no"; then
                    if [ "${_READ_EOF:-0}" -eq 1 ]; then
                        txn_abort_quiet
                        return 1
                    fi
                    log_info "Returning to ACL sub-menu."
                    pause_and_clear
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    continue
                fi
                if [ "$open_confirm" != "y" ]; then
                    log_info "Open resolver declined; returning to ACL sub-menu."
                    pause_and_clear
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    continue
                fi
                acl_block="    any;"$'\n'
                fw_mode="open"

                local rrl_ans=""
                if ! prompt_yes_no "  Enable Response Rate Limiting (RRL) to mitigate amplification attacks? [Y/n/c]: " rrl_ans "yes"; then
                    if [ "${_READ_EOF:-0}" -eq 1 ]; then
                        txn_abort_quiet
                        return 1
                    fi
                    log_info "Returning to ACL sub-menu."
                    pause_and_clear
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    continue
                fi
                if [ "$rrl_ans" = "y" ]; then
                    rrl_options_block='    rate-limit {
        responses-per-second 5;
        window 5;
        slip 2;
    };'
                    log_success "Response Rate Limiting (RRL) will be enabled."
                else
                    log_warn "RRL skipped. Open resolver remains unthrottled."
                fi
                break
                ;;
            4)
                if ! select_custom_acl; then
                    if [ "${_READ_EOF:-0}" -eq 1 ]; then
                        txn_abort_quiet
                        return 1
                    fi
                    log_info "Returning to ACL sub-menu."
                    pause_and_clear
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    continue
                fi
                acl_block="$CUSTOM_ACL_BLOCK"
                rrl_options_block="$CUSTOM_RRL_BLOCK"
                if [ "$CUSTOM_ACL_IS_OPEN" -eq 1 ]; then
                    fw_mode="open"
                else
                    fw_mode="restricted"
                    fw_cidrs=("${CUSTOM_ACL_ENTRIES[@]}")
                fi
                break
                ;;
            3)
                acl_block=$'    127.0.0.1;\n    ::1;\n'
                listen_v4="127.0.0.1;"
                listen_v6="::1;"
                fw_mode="localhost"
                break
                ;;
            1|"")
                acl_block=$'    127.0.0.1;\n    192.168.0.0/16;\n    10.0.0.0/8;\n    172.16.0.0/12;\n    ::1;\n    fc00::/7;\n    fe80::/10;\n'
                fw_mode="restricted"
                fw_cidrs=("192.168.0.0/16" "10.0.0.0/8" "172.16.0.0/12" "fc00::/7" "fe80::/10")
                break
                ;;
            *)
                log_error "Invalid choice: ${acl_choice}"
                pause_and_clear
                [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                ;;
        esac
    done

    # Allow restricting listen-on interfaces for LAN/Custom ACLs to avoid binding on public IPs.
    if [ "$fw_mode" != "localhost" ]; then
        while true; do
            echo ""
            echo -e "${BOLD}  Interface Binding (listen-on):${RESET}"
            echo "    1) All interfaces (any) [default]"
            echo "    2) Specific IPv4 address + loopback (recommended on dual-homed servers)"
            echo "    0) Cancel"
            echo ""
            local bind_choice=""
            if ! prompt_choice "  Choose an option [0-2, default: 1, or 'c' to cancel]: " bind_choice; then
                log_warn "Configuration cancelled by user. No changes made."
                txn_abort_quiet
                return 1
            fi
            case "$bind_choice" in
                0|b|B|back|BACK)
                    log_warn "Configuration cancelled by user. No changes made."
                    txn_abort_quiet
                    return 1
                    ;;
                1|"")
                    break
                    ;;
                2)
                    local bind_ip=""
                    if ! prompt_validated "  Enter local IPv4 address to bind (e.g. 192.168.1.10, or 'c' to back): " bind_ip \
                            is_valid_ipv4 "Invalid IPv4 address."; then
                        if [ "${_READ_EOF:-0}" -eq 1 ]; then
                            txn_abort_quiet
                            return 1
                        fi
                        log_info "Returning to Interface Binding sub-menu."
                        pause_and_clear
                        [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                        continue
                    fi
                    listen_v4="127.0.0.1; ${bind_ip};"
                    listen_v6="::1;"
                    break
                    ;;
                *)
                    log_error "Invalid choice: ${bind_choice}"
                    pause_and_clear
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    ;;
            esac
        done
    fi

    # Format forwarders block
    local forwarders_header="    forwarders {"
    if [ "$use_dot" -eq 1 ]; then
        forwarders_header="    forwarders port 853 tls ephemeral {"
    fi
    local forwarders_text="" s=""
    for s in "${UPSTREAM_SERVERS[@]}"; do
        forwarders_text+="        ${s};"$'\n'
    done

    mkdir -p "$BIND_CONF_DIR"
    backup_file "$BIND_OPTIONS_FILE" || { txn_rollback; return 1; }

    local bind_tmp=""
    if ! make_tmp_for "$BIND_OPTIONS_FILE" bind_tmp; then
        log_error "Failed to create temporary file for ${BIND_OPTIONS_FILE}."
        txn_rollback
        return 1
    fi

    if [ "$DISTRO_FAMILY" = "debian" ]; then
        cat <<EOF > "$bind_tmp"
// Generated by dns-setup.sh v${SCRIPT_VERSION} - Hardened Internet Resolve-Only Mode
acl "trusted_clients" {
${acl_block}};

options {
    directory "/var/cache/bind";

    // Security & Privacy Hardening
    version "not currently available";
    hostname none;
    server-id none;
    minimal-responses yes;
    qname-minimization relaxed;
    max-cache-size 25%;

    // Enable recursion and forward ONLY to public Internet DNS
    recursion yes;
    forward only;

${forwarders_header}
${forwarders_text}    };

    allow-query       { trusted_clients; };
    allow-recursion   { trusted_clients; };
    allow-query-cache { trusted_clients; };
    allow-transfer    { none; };

    listen-on    { ${listen_v4} };
    listen-on-v6 { ${listen_v6} };

    dnssec-validation auto;
${rrl_options_block}
};
EOF
    elif [ "$DISTRO_FAMILY" = "redhat" ]; then
        cat <<EOF > "$bind_tmp"
// Generated by dns-setup.sh v${SCRIPT_VERSION} - Hardened Internet Resolve-Only Mode
acl "trusted_clients" {
${acl_block}};

options {
    directory "/var/named";
    dump-file "/var/named/data/cache_dump.db";
    statistics-file "/var/named/data/named_stats.txt";
    memstatistics-file "/var/named/data/named_mem_stats.txt";

    // Security & Privacy Hardening
    version "not currently available";
    hostname none;
    server-id none;
    minimal-responses yes;
    qname-minimization relaxed;
    max-cache-size 25%;

    // Enable recursion and forward ONLY to public Internet DNS
    recursion yes;
    forward only;

${forwarders_header}
${forwarders_text}    };

    allow-query       { trusted_clients; };
    allow-recursion   { trusted_clients; };
    allow-query-cache { trusted_clients; };
    allow-transfer    { none; };

    listen-on port 53    { ${listen_v4} };
    listen-on-v6 port 53 { ${listen_v6} };

    dnssec-validation auto;
${rrl_options_block}
/* __DNS_SETUP_PRESERVED_OPTIONS__ */
};

include "/etc/named.rfc1912.zones";
EOF
        if [ -f "$NAMED_LOCAL_FILE" ]; then
            _has_active_include "$bind_tmp" "$NAMED_LOCAL_FILE" || \
                printf '\ninclude "%s";\n' "$NAMED_LOCAL_FILE" >> "$bind_tmp"
        fi
        preserve_master_named_conf "$BIND_OPTIONS_FILE" "$bind_tmp" || true
    else
        # SUSE / openSUSE family
        cat <<EOF > "$bind_tmp"
// Generated by dns-setup.sh v${SCRIPT_VERSION} - Hardened Internet Resolve-Only Mode
acl "trusted_clients" {
${acl_block}};

options {
    directory "/var/lib/named";

    // Security & Privacy Hardening
    version "not currently available";
    hostname none;
    server-id none;
    minimal-responses yes;
    qname-minimization relaxed;
    max-cache-size 25%;

    // Enable recursion and forward ONLY to public Internet DNS
    recursion yes;
    forward only;

${forwarders_header}
${forwarders_text}    };

    allow-query       { trusted_clients; };
    allow-recursion   { trusted_clients; };
    allow-query-cache { trusted_clients; };
    allow-transfer    { none; };

    listen-on port 53    { ${listen_v4} };
    listen-on-v6 port 53 { ${listen_v6} };

    dnssec-validation auto;
${rrl_options_block}
/* __DNS_SETUP_PRESERVED_OPTIONS__ */
};
EOF
        if [ -f "$NAMED_LOCAL_FILE" ]; then
            _has_active_include "$bind_tmp" "$NAMED_LOCAL_FILE" || \
                printf '\ninclude "%s";\n' "$NAMED_LOCAL_FILE" >> "$bind_tmp"
        fi
        preserve_master_named_conf "$BIND_OPTIONS_FILE" "$bind_tmp" || true
    fi

    # Validate TEMP config before going live
    log_info "Validating BIND9 configuration with named-checkconf..."
    if command -v named-checkconf &>/dev/null; then
        local check_out=""
        if ! check_out="$(named-checkconf "$bind_tmp" 2>&1)"; then
            log_error "BIND9 configuration validation failed! Live config unchanged:"
            printf '%s\n' "$check_out" | sed 's/^/    /'
            txn_rollback
            return 1
        fi
        log_success "Configuration syntax verified successfully."
    fi

    if ! atomic_install "$bind_tmp" "$BIND_OPTIONS_FILE"; then
        txn_rollback
        return 1
    fi
    fixup_config_file "$BIND_OPTIONS_FILE"

    # Full master config validation (important on Debian where options is included by named.conf)
    if command -v named-checkconf &>/dev/null; then
        local full_check=""
        if ! full_check="$(named-checkconf 2>&1)"; then
            log_error "Full BIND9 configuration check failed! Rolling back..."
            printf '%s\n' "$full_check" | sed 's/^/    /'
            txn_rollback
            return 1
        fi
    fi

    check_port53_conflicts

    log_info "Enabling and restarting ${BIND_SERVICE}..."
    systemctl enable "$BIND_SERVICE" &>/dev/null || true
    if ! systemctl restart "$BIND_SERVICE" 2>/dev/null; then
        log_error "BIND9 failed to restart. Inspect with: journalctl -u ${BIND_SERVICE} -n 30"
        txn_rollback
        systemctl restart "$BIND_SERVICE" 2>/dev/null || true
        return 1
    fi

    if systemctl is-active --quiet "$BIND_SERVICE"; then
        local dot_label=""
        [ "$use_dot" -eq 1 ] && dot_label=" [DNS-over-TLS]"
        log_success "BIND9 is running in Hardened Resolve-Only mode using ${DNS_PROVIDER_NAME} (${UPSTREAM_SERVERS[*]})${dot_label}."
        offer_open_firewall_port53 "$fw_mode" "${fw_cidrs[@]}"
        txn_commit
        return 0
    else
        log_error "BIND9 is not active after restart. Run 'journalctl -u ${BIND_SERVICE} -n 30' for details."
        txn_rollback
        systemctl restart "$BIND_SERVICE" 2>/dev/null || true
        return 1
    fi
}

configure_internet_resolve_mode() {
    print_separator
    echo -e "${BOLD}  INTERNET RESOLVE-ONLY MODE SETUP${RESET}"
    echo -e "  Configures BIND9 as a hardened caching forwarder to public Internet DNS."
    print_separator

    local res=0
    setup_internet_resolve_bind9 || res=$?

    if [ "$res" -eq 0 ]; then
        test_dns_resolution
    fi
    return "$res"
}

# ----------------------------- Verification & Testing -------------------------

test_dns_resolution() {
    print_separator
    echo -e "${BOLD}  Testing Local DNS Resolution (127.0.0.1)...${RESET}"
    print_separator

    local test_domains=("google.com" "cloudflare.com" "github.com")
    local success_count=0

    for domain in "${test_domains[@]}"; do
        if command -v dig &>/dev/null; then
            local out="" rc=0 ans="" reason=""
            out="$(dig @127.0.0.1 "$domain" +short +time=2 +tries=2 2>/dev/null)" || rc=$?
            ans="$(awk '
                /^[[:space:]]*;;/ { next }
                /^[[:space:]]*$/ { next }
                { print; exit }
            ' <<< "$out")" || true
            if [ -n "$ans" ]; then
                log_success "Resolved ${domain} -> ${ans} (via 127.0.0.1)"
                success_count=$((success_count+1))
            else
                reason="$(grep -E 'communications error|connection refused|timed out|no servers could be reached|SERVFAIL|REFUSED|status:|ANSWER: 0' <<< "$out" | head -n1 | sed -E 's/^[[:space:]]*;;[[:space:]]*//')" || true
                if [ -n "$reason" ]; then
                    log_error "Failed to resolve ${domain} via 127.0.0.1: ${reason}"
                else
                    log_error "Failed to resolve ${domain} via 127.0.0.1 (no answer; dig exit ${rc})."
                fi
            fi
        elif command -v nslookup &>/dev/null; then
            if nslookup "$domain" 127.0.0.1 &>/dev/null; then
                log_success "Resolved ${domain} successfully via 127.0.0.1"
                success_count=$((success_count+1))
            else
                log_error "Failed to resolve ${domain} via 127.0.0.1"
            fi
        elif command -v host &>/dev/null; then
            if host "$domain" 127.0.0.1 &>/dev/null; then
                log_success "Resolved ${domain} successfully via 127.0.0.1"
                success_count=$((success_count+1))
            else
                log_error "Failed to resolve ${domain} via 127.0.0.1"
            fi
        else
            log_warn "Neither 'dig', 'nslookup', nor 'host' found. Install dnsutils/bind-utils to test."
            return 0
        fi
    done

    # Verify DNSSEC validation when dig is available and basic resolution works
    if [ "$success_count" -gt 0 ] && command -v dig &>/dev/null; then
        local dnssec_flags=""
        dnssec_flags="$(dig @127.0.0.1 cloudflare.com +dnssec +time=2 +tries=1 2>/dev/null | grep -E 'flags:.*\bad\b' || true)"
        if [ -n "$dnssec_flags" ]; then
            log_success "DNSSEC validation verified (AD flag present)."
        else
            log_info "DNSSEC AD flag not observed (upstream or domain may not return AD)."
        fi
    fi

    if [ "$success_count" -gt 0 ]; then
        log_success "DNS resolution is working properly!"
        return 0
    else
        log_warn "DNS queries to 127.0.0.1 returned no answers. Verify ACL includes 127.0.0.1, service status, and firewall."
        return 1
    fi
}

# ----------------------------- Service Management -----------------------------

_service_unit_exists() {
    local svc="${1:-$BIND_SERVICE}"
    [ -n "$svc" ] || return 1
    command -v systemctl &>/dev/null || return 1
    if systemctl cat "${svc}.service" &>/dev/null; then
        return 0
    fi
    if systemctl list-unit-files "${svc}.service" 2>/dev/null | grep -Eq "^${svc}\.service([[:space:]]|$)"; then
        return 0
    fi
    local st_rc=0
    systemctl status "${svc}.service" &>/dev/null || st_rc=$?
    [ "$st_rc" -eq 0 ] || [ "$st_rc" -eq 3 ]
}

_service_active_label() {
    local svc="${1:-$BIND_SERVICE}"
    if ! command -v systemctl &>/dev/null; then
        echo -e "${YELLOW}UNKNOWN (systemctl unavailable)${RESET}"
        return 0
    fi
    if ! _service_unit_exists "$svc"; then
        echo -e "${RED}NOT INSTALLED${RESET}"
        return 0
    fi
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
        echo -e "${GREEN}${BOLD}ACTIVE (RUNNING)${RESET}"
    else
        local st=""
        st="$(systemctl is-active "$svc" 2>/dev/null | head -n1 || true)"
        st="${st:-inactive}"
        echo -e "${RED}${st^^}${RESET}"
    fi
}

_service_enabled_label() {
    local svc="${1:-$BIND_SERVICE}"
    if ! command -v systemctl &>/dev/null; then
        echo -e "${YELLOW}UNKNOWN${RESET}"
        return 0
    fi
    if ! _service_unit_exists "$svc"; then
        echo -e "${RED}NOT INSTALLED${RESET}"
        return 0
    fi
    local en=""
    en="$(systemctl is-enabled "$svc" 2>/dev/null | head -n1 || true)"
    case "$en" in
        enabled|enabled-runtime)
            echo -e "${GREEN}${BOLD}${en^^}${RESET}"
            ;;
        disabled)
            echo -e "${YELLOW}${en^^}${RESET}"
            ;;
        "")
            echo -e "${DIM}UNKNOWN${RESET}"
            ;;
        *)
            echo -e "${CYAN}${en^^}${RESET}"
            ;;
    esac
}

_run_service_action() {
    local action="$1" svc="${BIND_SERVICE:-named}"

    print_separator
    echo -e "${BOLD}  Service Management — ${action^^} (${svc})${RESET}"
    print_separator

    if ! command -v systemctl &>/dev/null; then
        log_error "systemctl command not found on this system."
        return 1
    fi
    if ! _service_unit_exists "$svc"; then
        log_error "Service '${svc}' is not installed. Run 'Install BIND9' (menu option 1) first."
        return 1
    fi

    # Pre-flight syntax check before start / restart / reload
    case "$action" in
        start|restart|reload)
            if command -v named-checkconf &>/dev/null; then
                local chk_out=""
                log_info "Validating BIND9 configuration with named-checkconf..."
                if ! chk_out="$(named-checkconf 2>&1)"; then
                    log_error "Configuration check failed! Aborting '${action}' to protect the service:"
                    printf '%s\n' "$chk_out" | sed 's/^/    /'
                    return 1
                fi
                log_success "Configuration syntax verified."
            fi
            ;;
    esac

    if [ "$action" = "reload" ] && ! systemctl is-active --quiet "$svc" 2>/dev/null; then
        log_warn "Service '${svc}' is currently not running; reload requires an active service."
        log_info "Use 'Start service' or 'Restart service' instead."
        return 1
    fi

    local out="" rc=0
    log_info "Executing: systemctl ${action} ${svc}..."
    out="$(systemctl "$action" "$svc" 2>&1)" || rc=$?
    if [ -n "$out" ]; then
        printf '%s\n' "$out" | sed 's/^/    /'
    fi

    if [ "$rc" -ne 0 ]; then
        log_error "Failed to ${action} ${svc} (exit code ${rc})."
        case "$action" in
            start|restart|reload)
                log_info "Inspect logs with: journalctl -u ${svc} -n 30"
                ;;
        esac
        return 1
    fi

    case "$action" in
        start|restart)
            if systemctl is-active --quiet "$svc" 2>/dev/null; then
                log_success "Service '${svc}' is now ACTIVE (running)."
            else
                log_warn "Command succeeded, but '${svc}' does not appear active."
            fi
            ;;
        stop)
            if ! systemctl is-active --quiet "$svc" 2>/dev/null; then
                log_success "Service '${svc}' has been STOPPED."
            else
                log_warn "Command succeeded, but '${svc}' still appears active."
            fi
            ;;
        reload)
            if systemctl is-active --quiet "$svc" 2>/dev/null; then
                log_success "Service '${svc}' configuration reloaded successfully."
            else
                log_warn "Reload command finished, but '${svc}' is no longer active."
            fi
            ;;
        enable)
            log_success "Service '${svc}' enabled at boot."
            ;;
        disable)
            log_success "Service '${svc}' disabled at boot."
            ;;
    esac
    return 0
}

service_management_menu() {
    _resolve_bind_identity
    local svc="${BIND_SERVICE:-named}"

    while true; do
        clear_screen
        print_banner
        print_separator
        echo -e "${BOLD}  Service Management (${svc})${RESET}"
        print_separator
        echo -e "    Active State : $(_service_active_label "$svc")"
        echo -e "    Boot State   : $(_service_enabled_label "$svc")"
        print_separator
        echo "    1) Start service"
        echo "    2) Stop service"
        echo "    3) Restart service"
        echo "    4) Reload service"
        echo "    5) Enable service"
        echo "    6) Disable service"
        echo "    0) Back to Main Menu"
        echo ""

        local svc_choice=""
        if ! prompt_choice "  Choose an option [0-6, or 'c' to back]: " svc_choice; then
            return 0
        fi

        case "$svc_choice" in
            0|b|B|back|BACK)
                return 0
                ;;
            "")
                continue
                ;;
            1)
                clear_screen; print_banner
                _run_service_action "start" || true
                pause_and_clear
                ;;
            2)
                clear_screen; print_banner
                _run_service_action "stop" || true
                pause_and_clear
                ;;
            3)
                clear_screen; print_banner
                _run_service_action "restart" || true
                pause_and_clear
                ;;
            4)
                clear_screen; print_banner
                _run_service_action "reload" || true
                pause_and_clear
                ;;
            5)
                clear_screen; print_banner
                _run_service_action "enable" || true
                pause_and_clear
                ;;
            6)
                clear_screen; print_banner
                _run_service_action "disable" || true
                pause_and_clear
                ;;
            *)
                log_error "Invalid option: ${svc_choice}"
                pause_and_clear
                ;;
        esac

        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
    done
}

# ----------------------------- Status & Config Views --------------------------

_status_service_line() {
    local svc="$1" label="$2"
    [ -n "$svc" ] || return 0
    echo -n "  ${label} (${svc}): "
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
        echo -e "${GREEN}${BOLD}ACTIVE (RUNNING)${RESET}"
    else
        echo -e "${RED}INACTIVE${RESET}"
    fi
}

_status_port53_and_firewall() {
    echo ""
    echo -e "${BOLD}  Active Port 53 Listeners:${RESET}"
    if command -v ss &>/dev/null; then
        ss -tulnp 2>/dev/null | grep ':53 ' || echo "  (No process listening on port 53)"
    elif command -v netstat &>/dev/null; then
        netstat -tulnp 2>/dev/null | grep ':53 ' || echo "  (No process listening on port 53)"
    fi

    echo ""
    echo -n "  Firewall port 53: "
    local fw_backend=""
    fw_backend="$(detect_firewall_backend)"
    if [ "$fw_backend" = "none" ]; then
        echo "no firewall backend detected"
    elif firewall_port53_open; then
        echo "open (${fw_backend})"
    else
        echo -e "${RED}BLOCKED (${fw_backend})${RESET}"
        warn_firewall_port53 || true
    fi
    return 0
}

show_status_config() {
    local mode="${1:-basic}" svc="${2:-}"
    print_separator
    case "$mode" in
        basic)
            echo -e "${BOLD}  DNS Services Status:${RESET}"
            print_separator
            _status_service_line "${BIND_SERVICE:-}" "BIND9"
            _status_port53_and_firewall
            ;;
        detailed)
            [ -n "$svc" ] || svc="${BIND_SERVICE:-named}"
            echo -e "${BOLD}  Detailed Service Status (${svc}):${RESET}"
            print_separator
            systemctl status "${svc}.service" --no-pager 2>/dev/null || \
                systemctl status "${svc}" --no-pager 2>/dev/null || true
            ;;
        full)
            echo -e "${BOLD}  DNS Services Status & Configuration:${RESET}"
            print_separator
            _status_service_line "${BIND_SERVICE:-}" "BIND9"
            _status_port53_and_firewall
            echo ""
            show_current_config "noheader"
            ;;
        *)
            log_error "show_status_config: unknown mode '${mode}' (basic|detailed|full)"
            return 1
            ;;
    esac
    return 0
}

show_service_status() { show_status_config basic; }
bind9_status() { show_status_config detailed "${BIND_SERVICE:-named}"; }

show_current_config() {
    local header_mode="${1:-header}"
    if [ "$header_mode" != "noheader" ]; then
        print_separator
        echo -e "${BOLD}  Current DNS Configuration${RESET}"
        print_separator
    fi

    echo -e "${BOLD}  Environment / Detection:${RESET}"
    echo "    Distro        : ${DISTRO_NAME:-unknown}"
    echo "    Distro family : ${DISTRO_FAMILY:-unknown}"
    echo "    Package mgr   : ${PKG_MANAGER:-unknown}"
    echo "    Hostname      : $(hostname 2>/dev/null || echo unknown)"
    echo "    BIND service  : ${BIND_SERVICE:-unknown}"
    echo "    BIND user/grp : ${BIND_USER:-unknown}:${BIND_GROUP:-unknown}"
    echo "    BIND options  : ${BIND_OPTIONS_FILE:-unknown}"
    echo "    Local zones   : ${NAMED_LOCAL_FILE:-unknown}"
    echo "    Zone DB dir   : ${ZONES_DB_DIR:-unknown}"
    echo -n "    Firewall      : "
    local fw_backend_cfg=""
    fw_backend_cfg="$(detect_firewall_backend)"
    if [ "$fw_backend_cfg" = "none" ]; then
        echo "none detected"
    elif firewall_port53_open; then
        echo "${fw_backend_cfg} (port 53 open)"
    else
        echo "${fw_backend_cfg} (port 53 BLOCKED)"
    fi

    echo ""
    echo -e "${BOLD}  Installed Binaries:${RESET}"
    if command -v named &>/dev/null; then
        echo "    named           : $(command -v named)"
        command -v named-checkconf &>/dev/null && echo "    named-checkconf : $(command -v named-checkconf)"
        command -v named-checkzone &>/dev/null && echo "    named-checkzone : $(command -v named-checkzone)"
    else
        echo "    named           : not installed"
    fi

    echo ""
    echo -e "${BOLD}  Service State:${RESET}"
    if [ -n "${BIND_SERVICE:-}" ]; then
        if _service_unit_exists "$BIND_SERVICE"; then
            local state="inactive" enabled="disabled"
            systemctl is-active --quiet "$BIND_SERVICE" 2>/dev/null && state="active"
            enabled="$(systemctl is-enabled "$BIND_SERVICE" 2>/dev/null | head -n1 || echo disabled)"
            [ -z "$enabled" ] && enabled="disabled"
            echo "    ${BIND_SERVICE}: ${state}, ${enabled}"
        else
            echo "    ${BIND_SERVICE}: not installed (no unit file)"
        fi
    fi

    echo ""
    echo -e "${BOLD}  BIND9 Configuration (${BIND_OPTIONS_FILE:-n/a}):${RESET}"
    if [ -n "${BIND_OPTIONS_FILE:-}" ] && [ -f "$BIND_OPTIONS_FILE" ]; then
        if grep -q "Generated by dns-setup.sh" "$BIND_OPTIONS_FILE" 2>/dev/null; then
            echo "    Managed by    : dns-setup.sh"
        fi
        local fwd_mode=""
        grep -qE '^[[:space:]]*forward[[:space:]]+only' "$BIND_OPTIONS_FILE" 2>/dev/null && fwd_mode="forward only"
        grep -qE '^[[:space:]]*forward[[:space:]]+first' "$BIND_OPTIONS_FILE" 2>/dev/null && fwd_mode="forward first"
        [ -n "$fwd_mode" ] && echo "    Forward mode  : ${fwd_mode}"
        if grep -qE '^[[:space:]]*recursion[[:space:]]+yes' "$BIND_OPTIONS_FILE" 2>/dev/null; then
            echo "    Recursion     : yes"
        elif grep -qE '^[[:space:]]*recursion[[:space:]]+no' "$BIND_OPTIONS_FILE" 2>/dev/null; then
            echo "    Recursion     : no"
        fi
        local upstreams=""
        upstreams="$(awk '
            /forwarders[^{]*\{/ {in_fwd=1; next}
            in_fwd && /^[[:space:]]*\};/ {in_fwd=0}
            in_fwd {gsub(/[;[:space:]]/, "", $0); if ($0 != "") print $0}
        ' "$BIND_OPTIONS_FILE" 2>/dev/null | tr '\n' ' ')" || true
        [ -n "$upstreams" ] && echo "    Upstream DNS  : ${upstreams}"

        local stmt=""
        for stmt in allow-query allow-recursion allow-query-cache; do
            local acl_val=""
            acl_val="$(awk -v s="$stmt" '
                BEGIN {in_acl=0; buf=""}
                !in_acl && $0 ~ "^[[:space:]]*" s "[[:space:]]*\\{" {
                    line=$0
                    sub(/^.*\{/, "", line)
                    if (line ~ /\};/) { sub(/\};.*$/, "", line); print line; exit }
                    buf=line " "; in_acl=1; next
                }
                in_acl && /\};/ { sub(/\};.*$/, ""); buf = buf $0; print buf; exit }
                in_acl {buf = buf $0 " "}
            ' "$BIND_OPTIONS_FILE" 2>/dev/null | tr -s ' \t' ' ' | sed 's/^ *//;s/ *$//')" || true
            [ -n "$acl_val" ] && printf '    %-18s: %s\n' "$stmt" "$acl_val"
        done

        echo "    Active includes:"
        local inc_lines=""
        inc_lines="$(grep -E '^[[:space:]]*include[[:space:]]+"' "$BIND_OPTIONS_FILE" 2>/dev/null || true)"
        if [ -n "$inc_lines" ]; then
            printf '%s\n' "$inc_lines" | sed 's/^/      /'
        else
            echo "      (none)"
        fi
    else
        echo "    (no BIND options file found)"
    fi

    echo ""
    echo -e "${BOLD}  Local LAN Zones (${NAMED_LOCAL_FILE:-n/a}):${RESET}"
    local master_conf="${BIND_CONFIG_FILE:-$BIND_MASTER_CONF}"
    if [ "$DISTRO_FAMILY" != "debian" ] && [ -n "${NAMED_LOCAL_FILE:-}" ]; then
        if _has_active_include "$master_conf" "$NAMED_LOCAL_FILE"; then
            echo "    Included from ${master_conf}: yes"
        else
            echo "    Included from ${master_conf}: no (zones in this file will not load)"
        fi
    fi
    if [ -n "${NAMED_LOCAL_FILE:-}" ] && [ -f "$NAMED_LOCAL_FILE" ]; then
        if grep -qE '^[[:space:]]*zone[[:space:]]+"' "$NAMED_LOCAL_FILE" 2>/dev/null; then
            echo "    Registered zones:"
            grep -E '^[[:space:]]*zone[[:space:]]+"' "$NAMED_LOCAL_FILE" 2>/dev/null \
                | sed -E 's/^[[:space:]]*zone[[:space:]]+"([^"]+)".*/      - \1/' | sort -u
            echo "    Zone files:"
            local zf=""
            while IFS= read -r zf; do
                zf="$(printf '%s' "$zf" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
                [ -z "$zf" ] && continue
                if [ -f "$zf" ]; then
                    echo "      [exists]  ${zf}"
                else
                    echo "      [MISSING] ${zf}"
                fi
            done < <(grep -E '^[[:space:]]*file[[:space:]]+"' "$NAMED_LOCAL_FILE" 2>/dev/null \
                | sed -E 's/^[[:space:]]*file[[:space:]]+"([^"]+)".*/\1/' | sort -u)
        else
            echo "    (no zones registered yet)"
        fi
        if [ -n "${ZONES_DB_DIR:-}" ] && [ -d "$ZONES_DB_DIR" ]; then
            local db_count=0
            db_count="$(find "$ZONES_DB_DIR" -maxdepth 1 -type f -name 'db.*' 2>/dev/null | wc -l | tr -d ' ')"
            echo "    Zone DB files in ${ZONES_DB_DIR}: ${db_count}"
        fi
    else
        echo "    (local zones file not found — none created yet)"
    fi

    echo ""
    echo -e "${BOLD}  Backups Managed by dns-setup.sh:${RESET}"
    if [ -s "$MANIFEST" ]; then
        local bcount=0 etxn="" eorig="" eback=""
        while IFS='|' read -r etxn eorig eback; do
            [ -n "$eorig" ] || continue
            bcount=$((bcount+1))
            if [ -n "$etxn" ]; then
                echo "    ${bcount}) [${etxn}] ${eorig} -> ${eback}"
            else
                echo "    ${bcount}) ${eorig} -> ${eback}"
            fi
        done <<< "$(read_manifest_entries)"
        [ "$bcount" -eq 0 ] && echo "    (manifest exists but no valid backup files remain)"
    else
        echo "    (none — no manifest at ${MANIFEST})"
    fi
    echo "    Backup dir: ${BACKUP_DIR}"
    print_separator
}

# ----------------------------- Manual Rollback --------------------------------

list_backup_transactions() {
    local entries=""
    entries="$(read_manifest_entries)"
    [ -n "$entries" ] || return 0
    local order="" etxn="" eorig="" eback=""
    declare -A _txn_counts=()
    while IFS='|' read -r etxn eorig eback; do
        local _t="$etxn"
        [ -z "$_t" ] && _t="legacy-${eorig}-${eback}"
        if [ -z "${_txn_counts[$_t]+set}" ]; then
            order="${order} ${_t}"
            _txn_counts["$_t"]=1
        else
            _txn_counts["$_t"]=$(( ${_txn_counts["$_t"]} + 1 ))
        fi
    done <<< "$entries"
    local -a _list=()
    read -ra _list <<< "$order"
    local _i=0 _disp=0 _t=""
    for ((_i=${#_list[@]}-1; _i>=0; _i--)); do
        _t="${_list[$_i]}"
        _disp=$((_disp+1))
        printf '%s|%s|%s\n' "$_disp" "$_t" "${_txn_counts[$_t]}"
    done
    return 0
}

restore_transaction() {
    local want_txn="$1"
    local entries=""
    entries="$(read_manifest_entries)"
    local etxn="" eorig="" eback="" restored=0 failed=0
    while IFS='|' read -r etxn eorig eback; do
        local this_txn="$etxn"
        [ -z "$this_txn" ] && this_txn="legacy-${eorig}-${eback}"
        [ "$this_txn" = "$want_txn" ] || continue
        if [ "$eback" = "ABSENT" ]; then
            if rm -f "$eorig" 2>/dev/null; then
                log_success "Removed newly created file ${eorig}."
                restored=$((restored+1))
            else
                log_error "Failed to remove newly created file ${eorig}."
                failed=1
            fi
            continue
        fi
        local rtmp=""
        if ! make_tmp_for "$eorig" rtmp; then
            log_error "Failed to restore ${eorig} (temp creation failed)."
            failed=1
            continue
        fi
        if ! cp -p "$eback" "$rtmp" 2>/dev/null && ! cp "$eback" "$rtmp" 2>/dev/null; then
            log_error "Failed to copy backup ${eback} for ${eorig}."
            failed=1
            continue
        fi
        if ! atomic_install "$rtmp" "$eorig"; then
            failed=1
            continue
        fi
        fixup_managed_file "$eorig"
        log_success "Restored ${eorig} from ${eback}"
        restored=$((restored+1))
    done <<< "$entries"
    [ "$failed" -eq 0 ] && [ "$restored" -gt 0 ] && return 0
    return 1
}

rollback_config() {
    while true; do
        clear_screen
        [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
        print_separator
        echo -e "${BOLD}  DNS Configuration Rollback${RESET}"
        print_separator

        if [ ! -s "$MANIFEST" ]; then
            log_warn "No backups found in manifest (${MANIFEST})."
            _wait_submenu_exit "DNS Configuration Rollback"
            return 0
        fi

        local txn_list=""
        txn_list="$(list_backup_transactions)"
        if [ -z "$txn_list" ]; then
            log_warn "No valid backup files found."
            _wait_submenu_exit "DNS Configuration Rollback"
            return 0
        fi

        echo "  Available backup sets (newest first):"
        local idx="" txn="" cnt=""
        while IFS='|' read -r idx txn cnt; do
            if [ "${txn#legacy-}" != "$txn" ]; then
                echo "    ${idx}) legacy backup (${cnt} file)"
            else
                echo "    ${idx}) transaction ${txn} (${cnt} file(s))"
            fi
        done <<< "$txn_list"

        if [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ]; then
            echo "    0) Back to Main Menu"
        else
            echo "    0) Exit"
        fi
        echo ""
        local total_backups=""
        total_backups="$(printf '%s\n' "$txn_list" | wc -l | tr -d ' ')"
        local restore_idx=""
        if ! prompt_choice "  Choose an option [0-${total_backups}, or 'c' to back]: " restore_idx; then
            log_info "Exiting rollback sub-menu."
            return 0
        fi
        case "$restore_idx" in
            0|b|B|back|BACK)
                log_info "Exiting rollback sub-menu."
                return 0
                ;;
            "")
                continue
                ;;
        esac

        local chosen_txn=""
        while IFS='|' read -r idx txn cnt; do
            if [ "$idx" = "$restore_idx" ]; then
                chosen_txn="$txn"
                break
            fi
        done <<< "$txn_list"

        if [ -z "$chosen_txn" ]; then
            log_error "Invalid selection: ${restore_idx}"
            pause_and_clear
            continue
        fi

        if ! acquire_lock; then
            pause_and_clear
            continue
        fi

        if ! restore_transaction "$chosen_txn"; then
            log_error "Rollback of transaction ${chosen_txn} was incomplete (see above)."
            release_lock
            pause_and_clear
            continue
        fi

        # Validate restored configuration BEFORE restarting BIND9
        if command -v named-checkconf &>/dev/null; then
            local chk_out=""
            log_info "Validating restored configuration with named-checkconf..."
            if ! chk_out="$(named-checkconf 2>&1)"; then
                log_error "Restored configuration failed named-checkconf! Refusing to restart ${BIND_SERVICE}:"
                printf '%s\n' "$chk_out" | sed 's/^/    /'
                log_warn "Inspect the configuration or restore an earlier backup set."
                release_lock
                pause_and_clear
                continue
            fi
            log_success "Restored configuration syntax verified."
        fi

        local restart_svc=""
        if ! prompt_yes_no "  Restart ${BIND_SERVICE} now? [Y/n/c]: " restart_svc "yes"; then
            release_lock
            [ "${_READ_EOF:-0}" -eq 1 ] && return 0
            log_warn "Service restart cancelled."
            pause_and_clear
            continue
        fi
        if [ "$restart_svc" = "y" ]; then
            if _service_unit_exists "$BIND_SERVICE"; then
                if systemctl restart "$BIND_SERVICE" 2>/dev/null; then
                    log_success "Restarted ${BIND_SERVICE}."
                else
                    log_error "Failed to restart ${BIND_SERVICE}. Run 'journalctl -u ${BIND_SERVICE} -n 30'."
                fi
            fi
        fi

        release_lock
        pause_and_clear
    done
}

# ----------------------------- Zone File & Serial Helpers ---------------------

# Removes `zone "<ZONE_NAME>" { ... };` using brace counting via a registered temp file.
remove_zone_block() {
    local file="$1" zname="$2"
    [ -f "$file" ] || return 1
    local tmp=""
    make_tmp_for "$file" tmp || return 1
    awk -v want="$zname" '
    BEGIN { skipping=0; depth=0; started=0 }
    {
        line=$0
        if (!skipping) {
            if (match(line, /^[[:space:]]*zone[[:space:]]+"[^"]+"[[:space:]]*[{]/)) {
                q1=index(line, "\"")
                rest=substr(line, q1+1)
                q2=index(rest, "\"")
                name=substr(rest, 1, q2-1)
                if (name == want) {
                    skipping=1; depth=0; started=0
                    d=0; st=0; n=length(line)
                    for (i=1; i<=n; i++) {
                        ch=substr(line, i, 1)
                        if (ch=="{") { d++; st=1 } else if (ch=="}") { d-- }
                    }
                    depth=d; started=st
                    if (started && depth<=0) { skipping=0; depth=0; started=0 }
                    next
                }
            }
            print line
        } else {
            n=length(line)
            for (i=1; i<=n; i++) {
                ch=substr(line, i, 1)
                if (ch=="{") { depth++; started=1 } else if (ch=="}") { depth-- }
            }
            if (started && depth<=0) { skipping=0; depth=0; started=0 }
        }
    }
    ' "$file" > "$tmp" || return 1
    atomic_install "$tmp" "$file"
}

# Read current SOA serial from a zone DB file (case-insensitive "; Serial", empty if absent).
_read_zone_serial() {
    local zf="$1"
    [ -f "$zf" ] || return 0
    grep -iE '^[[:space:]]*[0-9]+[[:space:]]*;[[:space:]]*Serial' "$zf" 2>/dev/null \
        | head -n 1 | awk '{print $1}' || true
}

# Generates a monotonically increasing 32-bit SOA serial (YYYYMMDDNN).
new_zone_serial() {
    local cur="${1:-}"
    local base=""
    base="$(date +%Y%m%d)01"
    if [ -n "$cur" ] && [[ "$cur" =~ ^[0-9]+$ ]]; then
        if (( 10#$base <= 10#$cur )); then
            if (( 10#$cur < 4294967295 )); then
                printf '%s' "$(( 10#$cur + 1 ))"
            else
                printf '1'
            fi
            return 0
        fi
    fi
    printf '%s' "$base"
    return 0
}

# Bumps the SOA serial in-place on a staging/temp zone file BEFORE validation & install.
_bump_zone_serial_file() {
    local zf="$1"
    [ -f "$zf" ] || return 0
    local cur="" newser="" btmp=""
    cur="$(_read_zone_serial "$zf")"
    newser="$(new_zone_serial "$cur")"
    make_tmp_for "$zf" btmp || return 1
    awk -v ns="$newser" '
        !done && tolower($0) ~ /^[[:space:]]*[0-9]+[[:space:]]*;[[:space:]]*serial/ {
            sub(/^[[:space:]]*[0-9]+/, "                         " ns); done=1
        }
        { print }
    ' "$zf" > "$btmp" || return 1
    atomic_install "$btmp" "$zf"
}

list_registered_zones() {
    [ -n "${NAMED_LOCAL_FILE:-}" ] && [ -f "$NAMED_LOCAL_FILE" ] || return 0
    awk '
        /^[[:space:]]*zone[[:space:]]+"/ {
            name=$0; sub(/^[[:space:]]*zone[[:space:]]+"/, "", name); sub(/".*$/, "", name); cur=name
            next
        }
        cur != "" && /^[[:space:]]*file[[:space:]]+"/ {
            f=$0; sub(/^[[:space:]]*file[[:space:]]+"/, "", f); sub(/".*$/, "", f)
            print cur "\t" f
            cur=""
        }
    ' "$NAMED_LOCAL_FILE" 2>/dev/null || true
    return 0
}

zone_file_for() {
    local want="$1" name="" file=""
    while IFS=$'\t' read -r name file; do
        [ "$name" = "$want" ] && { printf '%s' "$file"; return 0; }
    done <<< "$(list_registered_zones)"
    return 1
}

is_reverse_zone_name() {
    case "$1" in *.in-addr.arpa) return 0 ;; *) return 1 ;; esac
}

reverse_zone_for_ip() {
    local o1="" o2="" o3="" o4=""
    IFS='.' read -r o1 o2 o3 o4 <<< "$1"
    printf '%s.%s.%s.in-addr.arpa' "$o3" "$o2" "$o1"
}

reverse_file_for_ip() {
    local o1="" o2="" o3="" o4=""
    IFS='.' read -r o1 o2 o3 o4 <<< "$1"
    printf '%s/db.%s.%s.%s' "${ZONES_DB_DIR}" "$o1" "$o2" "$o3"
}

_reload_bind9_for_zones() {
    if command -v named-checkconf &>/dev/null; then
        local chk_out=""
        if ! chk_out="$(named-checkconf 2>&1)"; then
            log_error "BIND9 configuration validation failed (named-checkconf):"
            printf '%s\n' "$chk_out" | sed 's/^/    /'
            return 1
        fi
    fi
    if ! systemctl reload "$BIND_SERVICE" 2>/dev/null; then
        if ! systemctl restart "$BIND_SERVICE" 2>/dev/null; then
            log_error "Failed to reload/restart ${BIND_SERVICE}. Inspect with: journalctl -u ${BIND_SERVICE} -n 30"
            return 1
        fi
    fi
    if ! systemctl is-active --quiet "$BIND_SERVICE"; then
        log_error "${BIND_SERVICE} is not active after reload/restart."
        return 1
    fi
    return 0
}

# Lists A, AAAA, CNAME, MX, TXT, SRV, PTR records (case-insensitive, supports explicit TTL & omitted IN).
_zone_records_from_file() {
    local zf="$1"
    [ -f "$zf" ] || return 0
    awk '
        function strip_comment(s,    out, i, c, in_q, esc) {
            out=""; in_q=0; esc=0
            for (i=1; i<=length(s); i++) {
                c=substr(s, i, 1)
                if (esc) { out=out c; esc=0; continue }
                if (c=="\\" && in_q) { out=out c; esc=1; continue }
                if (c=="\"") { in_q=!in_q; out=out c; continue }
                if (c==";" && !in_q) break
                out=out c
            }
            return out
        }
        function update_paren(s,    i, c, in_q, esc) {
            in_q=0; esc=0
            for (i=1; i<=length(s); i++) {
                c=substr(s, i, 1)
                if (esc) { esc=0; continue }
                if (c=="\\" && in_q) { esc=1; continue }
                if (c=="\"") { in_q=!in_q; continue }
                if (!in_q) {
                    if (c=="(") paren_depth++
                    else if (c==")" && paren_depth>0) paren_depth--
                }
            }
        }
        BEGIN { paren_depth=0; last_owner="" }
        {
            raw=$0
            clean=strip_comment(raw)
            if (paren_depth>0) { update_paren(clean); next }
            tmp=clean
            sub(/^[[:space:]]+/, "", tmp)
            sub(/[[:space:]]+$/, "", tmp)
            if (tmp=="") next
            if (substr(tmp, 1, 1)=="$") { last_owner=""; next }

            leading_ws = (clean ~ /^[[:space:]]/)
            n = split(clean, tok, /[[:space:]]+/)
            idx = 1
            if (tok[1]=="") { idx=2 }
            if (idx > n) next

            if (leading_ws) {
                owner = last_owner
                if (owner=="") { update_paren(clean); next }
            } else {
                owner = tok[idx++]
                last_owner = owner
            }

            ttl=""; cls=""
            for (k=0; k<2 && idx<=n; k++) {
                tl=tolower(tok[idx])
                if (cls=="" && (tl=="in" || tl=="ch" || tl=="hs")) { cls=tl; idx++ }
                else if (ttl=="" && tok[idx] ~ /^[0-9]+[smhdwSMHDW]?$/) { ttl=tok[idx]; idx++ }
                else break
            }
            if (cls=="") cls="in"
            if (cls!="in" || idx>n) { update_paren(clean); next }

            rtype=toupper(tok[idx])
            if (rtype=="SOA") { last_owner=""; update_paren(clean); next }
            if (rtype ~ /^(A|AAAA|CNAME|MX|TXT|SRV|PTR)$/) {
                rdata=""
                for (j=idx+1; j<=n; j++) {
                    if (tok[j]=="") continue
                    rdata = (rdata=="" ? tok[j] : rdata " " tok[j])
                }
                print rtype "\t" owner "\t" rdata
            }
            update_paren(clean)
        }
    ' "$zf" 2>/dev/null || true
    return 0
}

# Match records in a zone file literally (case-insensitive owner & type).
# Supports explicit TTL (either order with IN), omitted IN class, inline `;` comments
# (quote-aware), multi-line SOA skipping, and RFC 1035 omitted-owner continuation lines.
# Output lines: <line_number>\t<owner>\t<rdata>\t<raw_line>
_zone_match_records() {
    local zf="$1" want_owner="${2:-}" want_type="${3:-}"
    [ -f "$zf" ] || return 0
    ZONE_WANT_OWNER="$want_owner" ZONE_WANT_TYPE="$want_type" awk '
        function strip_comment(s,    out, i, c, in_q, esc) {
            out=""; in_q=0; esc=0
            for (i=1; i<=length(s); i++) {
                c=substr(s, i, 1)
                if (esc) { out=out c; esc=0; continue }
                if (c=="\\" && in_q) { out=out c; esc=1; continue }
                if (c=="\"") { in_q=!in_q; out=out c; continue }
                if (c==";" && !in_q) break
                out=out c
            }
            return out
        }
        function update_paren(s,    i, c, in_q, esc) {
            in_q=0; esc=0
            for (i=1; i<=length(s); i++) {
                c=substr(s, i, 1)
                if (esc) { esc=0; continue }
                if (c=="\\" && in_q) { esc=1; continue }
                if (c=="\"") { in_q=!in_q; continue }
                if (!in_q) {
                    if (c=="(") paren_depth++
                    else if (c==")" && paren_depth>0) paren_depth--
                }
            }
        }
        BEGIN {
            paren_depth=0
            last_owner=""
            wo=tolower(ENVIRON["ZONE_WANT_OWNER"])
            wt=toupper(ENVIRON["ZONE_WANT_TYPE"])
        }
        {
            raw=$0
            clean=strip_comment(raw)
            if (paren_depth>0) { update_paren(clean); next }
            tmp=clean
            sub(/^[[:space:]]+/, "", tmp)
            sub(/[[:space:]]+$/, "", tmp)
            if (tmp=="") next
            if (substr(tmp, 1, 1)=="$") { last_owner=""; next }

            leading_ws = (clean ~ /^[[:space:]]/)
            n = split(clean, tok, /[[:space:]]+/)
            idx = 1
            if (tok[1]=="") { idx=2 }
            if (idx > n) next

            if (leading_ws) {
                owner = last_owner
                if (owner=="") { update_paren(clean); next }
            } else {
                owner = tok[idx++]
                last_owner = owner
            }

            ttl=""; cls=""
            for (k=0; k<2 && idx<=n; k++) {
                tl=tolower(tok[idx])
                if (cls=="" && (tl=="in" || tl=="ch" || tl=="hs")) { cls=tl; idx++ }
                else if (ttl=="" && tok[idx] ~ /^[0-9]+[smhdwSMHDW]?$/) { ttl=tok[idx]; idx++ }
                else break
            }
            if (cls=="") cls="in"
            if (cls!="in" || idx>n) { update_paren(clean); next }

            rtype=toupper(tok[idx])
            if (rtype=="SOA") { last_owner=""; update_paren(clean); next }

            if ((wo=="" || tolower(owner)==wo) && (wt=="" || rtype==wt)) {
                rdata=""
                for (j=idx+1; j<=n; j++) {
                    if (tok[j]=="") continue
                    rdata = (rdata=="" ? tok[j] : rdata " " tok[j])
                }
                print NR "\t" owner "\t" rdata "\t" raw
            }
            update_paren(clean)
        }
    ' "$zf" 2>/dev/null || true
    return 0
}

# Count total records of a given type (e.g. NS) in a zone file.
_zone_count_type() {
    local zf="$1" rtype="$2"
    local cnt=0
    cnt="$(_zone_match_records "$zf" "" "$rtype" | awk 'END { print NR+0 }')"
    printf '%s' "${cnt:-0}"
}

# Delete specific 1-indexed line numbers from SRC into DST.
# Preserves RFC 1035 owner inheritance if an explicit-owner line is removed
# and the next kept non-comment/non-directive line omits its owner name.
_zone_delete_lines() {
    local src="$1" dst="$2" csv_lines="$3"
    [ -f "$src" ] || return 1
    DEL_LINES="$csv_lines" awk '
        function strip_comment(s,    out, i, c, in_q, esc) {
            out=""; in_q=0; esc=0
            for (i=1; i<=length(s); i++) {
                c=substr(s, i, 1)
                if (esc) { out=out c; esc=0; continue }
                if (c=="\\" && in_q) { out=out c; esc=1; continue }
                if (c=="\"") { in_q=!in_q; out=out c; continue }
                if (c==";" && !in_q) break
                out=out c
            }
            return out
        }
        function update_paren(s,    i, c, in_q, esc) {
            in_q=0; esc=0
            for (i=1; i<=length(s); i++) {
                c=substr(s, i, 1)
                if (esc) { esc=0; continue }
                if (c=="\\" && in_q) { esc=1; continue }
                if (c=="\"") { in_q=!in_q; continue }
                if (!in_q) {
                    if (c=="(") paren_depth++
                    else if (c==")" && paren_depth>0) paren_depth--
                }
            }
        }
        BEGIN {
            paren_depth=0
            pending_owner=""
            cnt=split(ENVIRON["DEL_LINES"], arr, ",")
            for (i=1; i<=cnt; i++) {
                if (arr[i] != "") del[arr[i]+0] = 1
            }
        }
        {
            raw=$0
            clean=strip_comment(raw)
            trimmed=clean
            sub(/^[[:space:]]+/, "", trimmed)
            sub(/[[:space:]]+$/, "", trimmed)
            is_blank_or_comment = (trimmed == "")
            is_directive = (!is_blank_or_comment && substr(trimmed, 1, 1) == "$")
            leading_ws = (clean ~ /^[[:space:]]/)

            if (NR in del) {
                if (paren_depth == 0 && !is_blank_or_comment && !is_directive && !leading_ws) {
                    split(trimmed, t, /[[:space:]]+/)
                    if (t[1] != "") pending_owner = t[1]
                }
                if (paren_depth > 0 || index(clean, "(") || index(clean, ")")) {
                    update_paren(clean)
                }
                next
            }

            if (paren_depth == 0 && !is_blank_or_comment) {
                if (is_directive) {
                    pending_owner = ""
                } else if (leading_ws && pending_owner != "") {
                    sub(/^[[:space:]]+/, pending_owner "\t", raw)
                    pending_owner = ""
                } else if (!leading_ws) {
                    pending_owner = ""
                }
            }

            print raw
            update_paren(clean)
        }
    ' "$src" > "$dst"
}

# Validate temp zone file (after bumping serial), install atomically, and fix permissions.
_zone_install_editedtmp() {
    local tmp="$1" zone="$2" file="$3"
    _bump_zone_serial_file "$tmp" || return 1
    if command -v named-checkzone &>/dev/null; then
        local zout=""
        if ! zout="$(named-checkzone "$zone" "$tmp" 2>&1)"; then
            log_error "Zone validation failed for '${zone}'; no changes installed:"
            printf '%s\n' "$zout" | sed 's/^/    /'
            return 1
        fi
    fi
    atomic_install "$tmp" "$file" || return 1
    fixup_zone_file "$file"
    return 0
}

# Sync a single PTR record for HOST.FORWARD_ZONE -> IP (skips @ apex and * wildcards).
zone_ptr_sync() {
    local fwd_zone="$1" host="$2" ip="$3" rev_zone_arg="${4:-}"
    case "$host" in
        @|\*|\*.*) return 0 ;;
    esac
    is_valid_ipv4 "$ip" || return 0

    local rev_zone="" rev_file=""
    if [ -n "$rev_zone_arg" ]; then
        rev_zone="$rev_zone_arg"
        rev_file="$(zone_file_for "$rev_zone" 2>/dev/null || true)"
    else
        rev_zone="$(reverse_zone_for_ip "$ip")"
        rev_file="$(zone_file_for "$rev_zone" 2>/dev/null || true)"
        [ -n "$rev_file" ] || rev_file="$(reverse_file_for_ip "$ip")"
    fi
    zone_file_for "$rev_zone" >/dev/null 2>&1 || return 0
    [ -n "$rev_file" ] && [ -f "$rev_file" ] || return 0

    local last_octet=""
    IFS='.' read -r _ _ _ last_octet <<< "$ip"
    backup_file "$rev_file" || return 1

    local rtmp="" rtmp_new="" host_esc="" zone_esc=""
    make_tmp_for "$rev_file" rtmp || return 1
    make_tmp_for "$rev_file" rtmp_new || return 1
    cp "$rev_file" "$rtmp" || return 1

    host_esc="$(_ere_escape "$host")"
    zone_esc="$(_ere_escape "$fwd_zone")"
    grep -viE "^[[:space:]]*${last_octet}[[:space:]]+IN[[:space:]]+PTR[[:space:]]+${host_esc}\.${zone_esc}\.[[:space:]]*$" "$rtmp" > "$rtmp_new" 2>/dev/null || {
        local grc=$?
        if [ "$grc" -eq 1 ]; then
            : > "$rtmp_new"
        else
            cp "$rtmp" "$rtmp_new"
        fi
    }
    echo "${last_octet}    IN      PTR     ${host}.${fwd_zone}." >> "$rtmp_new"

    if ! _zone_install_editedtmp "$rtmp_new" "$rev_zone" "$rev_file"; then
        log_warn "Reverse zone check failed for ${rev_zone}; PTR sync skipped."
        return 1
    fi
    log_success "PTR synced: ${ip} -> ${host}.${fwd_zone}."
    return 0
}

# Remove matching PTR record when an A record is deleted (case-insensitive, TTL/comment-aware).
zone_ptr_remove() {
    local fwd_zone="$1" host="$2" ip="$3"
    case "$host" in
        @|\*|\*.*) return 0 ;;
    esac
    is_valid_ipv4 "$ip" || return 0

    local rev_zone="" rev_file=""
    rev_zone="$(reverse_zone_for_ip "$ip")"
    rev_file="$(zone_file_for "$rev_zone" 2>/dev/null || true)"
    [ -n "$rev_file" ] && [ -f "$rev_file" ] || return 0

    local last_octet=""
    IFS='.' read -r _ _ _ last_octet <<< "$ip"
    local want_target=""
    want_target="$(printf '%s.%s.' "$host" "${fwd_zone%.}" | tr '[:upper:]' '[:lower:]')"

    local del_csv="" _ln="" _own="" _rd="" _raw="" _rd_lc=""
    while IFS=$'\t' read -r _ln _own _rd _raw; do
        [ -n "$_ln" ] || continue
        _rd_lc="$(printf '%s' "$_rd" | tr '[:upper:]' '[:lower:]')"
        if [ "$_rd_lc" = "$want_target" ]; then
            del_csv="${del_csv:+${del_csv},}${_ln}"
        fi
    done <<< "$(_zone_match_records "$rev_file" "$last_octet" "PTR")"

    [ -n "$del_csv" ] || return 0

    backup_file "$rev_file" || return 1
    local rtmp=""
    make_tmp_for "$rev_file" rtmp || return 1
    if ! _zone_delete_lines "$rev_file" "$rtmp" "$del_csv"; then
        return 1
    fi

    if _zone_install_editedtmp "$rtmp" "$rev_zone" "$rev_file"; then
        log_success "Removed matching PTR record: ${ip} -> ${host}.${fwd_zone}."
    fi
    return 0
}

# Add a PTR record directly to a reverse (*.in-addr.arpa) zone: <last-octet> PTR <target>.
# Assumes a /24 reverse zone (single-octet owners), matching zone_ptr_sync/Remove PTR.
_zone_add_ptr_record() {
    local sel_zone="$1" sel_file="$2"
    txn_begin || return 0
    local ptr_octet="" ptr_target=""
    if ! prompt_validated "  Last octet for the PTR record (0-255, or 'c' to cancel): " ptr_octet \
            is_valid_octet "Invalid octet (0-255 expected, no leading zeros)."; then
        txn_abort_quiet
        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
        log_info "Add PTR record cancelled."
        return 0
    fi
    if ! prompt_validated "  PTR target hostname (e.g. mail-01.corp.local, or 'c' to cancel): " ptr_target \
            is_valid_dns_target "Invalid target hostname."; then
        txn_abort_quiet
        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
        log_info "Add PTR record cancelled."
        return 0
    fi
    ptr_target="${ptr_target%.}"
    backup_file "$sel_file" || { txn_rollback; return 0; }
    local ptmp="" ptmp_new="" ptr_target_esc=""
    if ! make_tmp_for "$sel_file" ptmp || ! make_tmp_for "$sel_file" ptmp_new || ! cp "$sel_file" "$ptmp"; then
        txn_rollback
        return 0
    fi
    ptr_target_esc="$(_ere_escape "$ptr_target")"
    grep -viE "^[[:space:]]*${ptr_octet}[[:space:]]+IN[[:space:]]+PTR[[:space:]]+${ptr_target_esc}\.?[[:space:]]*$" "$ptmp" > "$ptmp_new" 2>/dev/null || {
        local grc=$?
        if [ "$grc" -eq 1 ]; then : > "$ptmp_new"; else cp "$ptmp" "$ptmp_new"; fi
    }
    echo "${ptr_octet}    IN      PTR     ${ptr_target}." >> "$ptmp_new"
    if ! _zone_install_editedtmp "$ptmp_new" "$sel_zone" "$sel_file"; then
        txn_rollback
        return 0
    fi
    log_success "Added PTR record: ${ptr_octet}.${sel_zone} -> ${ptr_target}."
    if ! _reload_bind9_for_zones; then
        txn_rollback
        return 0
    fi
    txn_commit
    _verify_ptr_record "$sel_zone" "$ptr_octet" "$ptr_target" || true
    return 0
}

# Remove PTR record(s) for a last octet from a reverse (*.in-addr.arpa) zone.
_zone_remove_ptr_record() {
    local sel_zone="$1" sel_file="$2"
    txn_begin || return 0
    local del_octet=""
    if ! prompt_validated "  Last octet to remove (0-255, or 'c' to cancel): " del_octet \
            is_valid_octet "Invalid octet (0-255 expected, no leading zeros)."; then
        txn_abort_quiet
        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
        log_info "Remove PTR record cancelled."
        return 0
    fi
    local ptr_matches="" ptr_del_csv="" _ln="" _own="" _rd="" _raw=""
    ptr_matches="$(_zone_match_records "$sel_file" "$del_octet" "PTR")"
    if [ -z "$ptr_matches" ]; then
        log_warn "No PTR record for octet ${del_octet} found; nothing removed."
        txn_abort_quiet
        return 0
    fi
    while IFS=$'\t' read -r _ln _own _rd _raw; do
        [ -n "$_ln" ] || continue
        ptr_del_csv="${ptr_del_csv:+${ptr_del_csv},}${_ln}"
    done <<< "$ptr_matches"
    backup_file "$sel_file" || { txn_rollback; return 0; }
    local rtmp2=""
    if ! make_tmp_for "$sel_file" rtmp2; then
        txn_rollback
        return 0
    fi
    if ! _zone_delete_lines "$sel_file" "$rtmp2" "$ptr_del_csv"; then
        log_error "Failed to update reverse zone file."
        txn_rollback
        return 0
    fi
    if ! _zone_install_editedtmp "$rtmp2" "$sel_zone" "$sel_file"; then
        txn_rollback
        return 0
    fi
    log_success "Removed PTR record(s) for octet ${del_octet}."
    if ! _reload_bind9_for_zones; then
        txn_rollback
        return 0
    fi
    txn_commit
    return 0
}

# ----------------------------- Verify After Change ------------------------------
# Confirm the running server (127.0.0.1) actually answers as expected after a
# reload. Non-fatal: a mismatch warns (file may be correct but not yet loaded).

_norm_name() {
    printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | sed 's/\.$//'
}

_verify_dns_answer() {
    local qname="$1" qtype="$2" expected="$3"
    if ! command -v dig &>/dev/null; then
        log_warn "Verify skipped for ${qname} ${qtype}: 'dig' not found (install dnsutils/bind-utils)."
        return 0
    fi
    local exp_norm="" out="" line="" attempt=1
    exp_norm="$(_norm_name "$expected")"
    while [ "$attempt" -le 3 ]; do
        out="$(dig @127.0.0.1 "$qname" "$qtype" +short +time=2 +tries=1 2>/dev/null || true)"
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            if [ "$(_norm_name "$line")" = "$exp_norm" ]; then
                log_success "Verified via 127.0.0.1: ${qname} ${qtype} -> ${expected}"
                return 0
            fi
        done <<< "$out"
        [ "$attempt" -lt 3 ] && sleep 1
        attempt=$((attempt+1))
    done
    local got=""
    got="$(printf '%s' "$out" | head -n 1)"
    log_warn "Verify FAILED: ${qname} ${qtype} expected '${expected}', got '${got:-<no answer>}' via 127.0.0.1. Check: journalctl -u ${BIND_SERVICE} -n 30"
    return 1
}

# Normalize a record owner to an FQDN (no trailing dot) within ZONE.
_owner_fqdn() {
    local owner_lc="" zone_lc=""
    owner_lc="$(_norm_name "$1")"
    zone_lc="$(_norm_name "$2")"
    if [ "$owner_lc" = "@" ]; then
        printf '%s' "$zone_lc"
    else
        case "$owner_lc" in
            *"$zone_lc") printf '%s' "$owner_lc" ;;
            *)           printf '%s.%s' "$owner_lc" "$zone_lc" ;;
        esac
    fi
}

_verify_record() {
    local rhost="$1" rzone="$2" rtype="$3" rexpected="$4"
    _verify_dns_answer "$(_owner_fqdn "$rhost" "$rzone")" "$rtype" "$rexpected"
}

_verify_ptr_record() {
    local rev_zone="$1" octet="$2" target="$3"
    _verify_dns_answer "${octet}.${rev_zone}" PTR "$target"
}

_list_contains() {
    local list_str="${1:-}" needle="${2:-}" w=""
    for w in $list_str; do
        [ "$w" = "$needle" ] && return 0
    done
    return 1
}

# ----------------------------- Consistency Audit --------------------------------
# Read-only cross-check of all registered zones: A records without PTR,
# PTRs without a matching A, duplicate records/IPs, and CNAME conflicts.

audit_zones_bind9() {
    print_separator
    echo -e "${BOLD}  Consistency Audit — forward/reverse zones${RESET}"
    print_separator

    local zones_list=""
    zones_list="$(list_registered_zones)"
    if [ -z "$zones_list" ]; then
        log_warn "No zones registered yet; nothing to audit."
        return 0
    fi

    local -a _anames=() _afiles=()
    local zname="" zfile=""
    declare -A rev_registered=()
    local missing_files=0
    while IFS=$'\t' read -r zname zfile; do
        [ -n "$zname" ] || continue
        [ -n "$zfile" ] || zfile="${ZONES_DB_DIR}/db.${zname}"
        _anames+=("$zname"); _afiles+=("$zfile")
        is_reverse_zone_name "$zname" && rev_registered["$(_norm_name "$zname")"]=1
        if [ ! -f "$zfile" ]; then
            log_error "Missing zone file for '${zname}': ${zfile}"
            missing_files=$((missing_files+1))
        fi
    done <<< "$zones_list"

    declare -A a_ips_by_host=() hosts_by_ip=() ptrs_by_ip=() seen_rec=() cname_owner=() owner_types=()
    local missing_ptr=0 orphan_ptr=0 dup_rec=0 dup_ip=0 cname_conf=0 skipped=0
    local zi=0 rtype="" owner="" rdata="" owner_lc="" rdata_lc="" fqdn="" ip="" target=""
    local r1="" r2="" r3="" rbase=""
    for (( zi=0; zi<${#_anames[@]}; zi++ )); do
        zname="${_anames[$zi]}"; zfile="${_afiles[$zi]}"
        [ -f "$zfile" ] || continue
        while IFS=$'\t' read -r rtype owner rdata; do
            [ -n "$rtype" ] || continue
            owner_lc="$(_norm_name "$owner")"
            rdata_lc="$(_norm_name "$rdata")"
            local dupkey="${zname}|${owner_lc}|${rtype}|${rdata_lc}"
            if [ -n "${seen_rec[$dupkey]:-}" ]; then
                log_warn "Duplicate record in ${zname}: ${owner} ${rtype} ${rdata}"
                dup_rec=$((dup_rec+1))
            else
                seen_rec["$dupkey"]=1
            fi
            owner_types["${zname}|${owner_lc}"]="${owner_types["${zname}|${owner_lc}"]:-} ${rtype}"
            [ "$rtype" = "CNAME" ] && cname_owner["${zname}|${owner_lc}"]=1

            if is_reverse_zone_name "$zname"; then
                [ "$rtype" = "PTR" ] || continue
                if ! is_valid_octet "$owner_lc"; then
                    skipped=$((skipped+1))
                    continue
                fi
                rbase="${zname%.in-addr.arpa}"
                IFS='.' read -r r3 r2 r1 <<< "$rbase"
                if ! is_valid_octet "$r1" || ! is_valid_octet "$r2" || ! is_valid_octet "$r3"; then
                    skipped=$((skipped+1))
                    continue
                fi
                ip="${r1}.${r2}.${r3}.${owner_lc}"
                target="$(_norm_name "${rdata%%[[:space:]]*}")"
                _list_contains "${ptrs_by_ip[$ip]:-}" "$target" || ptrs_by_ip["$ip"]="${ptrs_by_ip[$ip]:-} ${target}"
            else
                [ "$rtype" = "A" ] || continue
                case "$owner_lc" in @|\*|\*.*) skipped=$((skipped+1)); continue ;; esac
                ip="${rdata%%[[:space:]]*}"
                is_valid_ipv4 "$ip" || continue
                fqdn="$(_owner_fqdn "$owner_lc" "$zname")"
                _list_contains "${a_ips_by_host[$fqdn]:-}" "$ip" || a_ips_by_host["$fqdn"]="${a_ips_by_host[$fqdn]:-} ${ip}"
                _list_contains "${hosts_by_ip[$ip]:-}" "$fqdn" || hosts_by_ip["$ip"]="${hosts_by_ip[$ip]:-} ${fqdn}"
            fi
        done <<< "$(_zone_records_from_file "$zfile")"
    done

    local checked_a=0 checked_ptr=0
    local host="" rev_zone=""
    for host in "${!a_ips_by_host[@]}"; do
        for ip in ${a_ips_by_host[$host]}; do
            checked_a=$((checked_a+1))
            rev_zone="$(reverse_zone_for_ip "$ip")"
            [ -n "${rev_registered[$rev_zone]:-}" ] || continue
            if ! _list_contains "${ptrs_by_ip[$ip]:-}" "$host"; then
                log_warn "A record without PTR: ${host} -> ${ip} (no PTR in ${rev_zone})"
                missing_ptr=$((missing_ptr+1))
            fi
        done
    done

    for ip in "${!ptrs_by_ip[@]}"; do
        for target in ${ptrs_by_ip[$ip]}; do
            checked_ptr=$((checked_ptr+1))
            if [ -z "${a_ips_by_host[$target]:-}" ]; then
                log_warn "PTR without A record: ${ip} -> ${target}"
                orphan_ptr=$((orphan_ptr+1))
            elif ! _list_contains "${a_ips_by_host[$target]}" "$ip"; then
                log_warn "PTR/A mismatch: ${ip} -> ${target}, but ${target} has A ${a_ips_by_host[$target]}"
                orphan_ptr=$((orphan_ptr+1))
            fi
        done
    done

    for ip in "${!hosts_by_ip[@]}"; do
        local n_hosts=0
        # shellcheck disable=SC2086 # intentional word splitting of host list
        set -- ${hosts_by_ip[$ip]}
        n_hosts=$#
        if [ "$n_hosts" -gt 1 ]; then
            log_warn "Multiple hosts share ${ip}:${hosts_by_ip[$ip]} (ok for virtual hosting, check if unintended)"
            dup_ip=$((dup_ip+1))
        fi
    done

    local okey="" distinct_types=0
    for okey in "${!cname_owner[@]}"; do
        # shellcheck disable=SC2086 # intentional word splitting of type list
        distinct_types="$(printf '%s\n' ${owner_types[$okey]} | sort -u | wc -l | tr -d ' ')"
        if [ "$distinct_types" -gt 1 ]; then
            log_warn "CNAME conflict at ${okey//|/ }: CNAME coexists with other record types"
            cname_conf=$((cname_conf+1))
        fi
    done

    echo ""
    log_info "Checked ${checked_a} A record(s), ${checked_ptr} PTR record(s); skipped ${skipped} (apex/wildcard/non-/24)."
    local issues=$((missing_files + missing_ptr + orphan_ptr + dup_rec + cname_conf))
    if [ "$issues" -gt 0 ]; then
        log_warn "Audit found ${issues} issue(s) (missing-file=${missing_files} missing-PTR=${missing_ptr} orphan/mismatched-PTR=${orphan_ptr} duplicate-record=${dup_rec} CNAME-conflict=${cname_conf}; duplicate-IP notes=${dup_ip})."
        return 1
    fi
    log_success "Audit clean: no A/PTR mismatches, duplicates, or CNAME conflicts (duplicate-IP notes=${dup_ip})."
    return 0
}

# ----------------------------- Validate-All Doctor ------------------------------
# named-checkconf + named-checkzone for every registered zone + service/firewall.

validate_bind9_zones() {
    print_separator
    echo -e "${BOLD}  Doctor — validate BIND9 config & all zones${RESET}"
    print_separator

    local fails=0
    if command -v named-checkconf &>/dev/null; then
        local cc_out=""
        if cc_out="$(named-checkconf 2>&1)"; then
            log_success "named-checkconf: OK"
        else
            log_error "named-checkconf: FAILED"
            printf '%s\n' "$cc_out" | sed 's/^/    /'
            fails=$((fails+1))
        fi
    else
        log_warn "named-checkconf not found (BIND9 not installed?)."
        fails=$((fails+1))
    fi

    if command -v systemctl &>/dev/null && systemctl is-active --quiet "${BIND_SERVICE}" 2>/dev/null; then
        log_success "Service ${BIND_SERVICE}: active"
    else
        log_error "Service ${BIND_SERVICE}: NOT active"
        fails=$((fails+1))
    fi

    if ! warn_firewall_port53; then
        fails=$((fails+1))
    fi

    local zones_list="" zname="" zfile="" serial="" zout=""
    zones_list="$(list_registered_zones)"
    if [ -z "$zones_list" ]; then
        log_info "No zones registered yet."
    else
        while IFS=$'\t' read -r zname zfile; do
            [ -n "$zname" ] || continue
            [ -n "$zfile" ] || zfile="${ZONES_DB_DIR}/db.${zname}"
            if [ ! -f "$zfile" ]; then
                log_error "Zone '${zname}': MISSING file ${zfile}"
                fails=$((fails+1))
                continue
            fi
            serial="$(_read_zone_serial "$zfile")"
            if ! command -v named-checkzone &>/dev/null; then
                log_warn "Zone '${zname}': named-checkzone not found, skipped (serial ${serial:-?})"
                continue
            fi
            if zout="$(named-checkzone "$zname" "$zfile" 2>&1)"; then
                log_success "Zone '${zname}': OK (serial ${serial:-?}, ${zfile})"
            else
                log_error "Zone '${zname}': FAILED (serial ${serial:-?}, ${zfile})"
                printf '%s\n' "$zout" | sed 's/^/    /'
                fails=$((fails+1))
            fi
        done <<< "$zones_list"
    fi

    echo ""
    if [ "$fails" -gt 0 ]; then
        log_error "Doctor found ${fails} problem(s)."
        return 1
    fi
    log_success "Doctor: all checks passed."
    return 0
}

# ----------------------------- Local LAN Zone Setup ---------------------------

setup_local_zone_bind9() {
    txn_begin || return 1
    print_separator
    echo -e "${BOLD}  SETUP NEW ZONE (BIND9)${RESET}"
    print_separator
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' at any prompt to abort.${RESET}\n"

    if ! command -v named &>/dev/null; then
        log_warn "BIND9 is not installed. Installing now..."
        if ! install_bind9; then
            txn_abort_quiet
            return 1
        fi
    fi

    if ! ensure_named_local_file; then
        txn_rollback
        return 1
    fi

    echo ""
    local zone_name=""
    if ! prompt_validated "  Enter the zone/domain name (e.g. corp.local, internal.lan, or 'c' to cancel): " zone_name \
            is_valid_zone_name "Invalid zone name format." \
            "" "  Enter the zone/domain name (or 'c' to cancel): "; then
        log_warn "Zone setup cancelled."
        txn_abort_quiet
        return 1
    fi
    # Canonicalize BEFORE duplicate check
    zone_name="${zone_name%.}"

    if grep -qE "^[[:space:]]*zone[[:space:]]+\"$(_ere_escape "$zone_name")\"" "$NAMED_LOCAL_FILE" 2>/dev/null; then
        log_warn "Zone '${zone_name}' already exists in ${NAMED_LOCAL_FILE}."
        local overwrite=""
        if ! prompt_yes_no "  Overwrite its zone file entries? [y/N/c]: " overwrite "no"; then
            log_warn "Zone setup cancelled."
            txn_abort_quiet
            return 1
        fi
        if [ "$overwrite" != "y" ]; then
            log_info "Aborted. No changes made."
            txn_abort_quiet
            return 0
        fi
    fi

    local host_name="" server_ip="" admin_email=""
    if ! prompt_validated "  Enter this server's hostname [default: ns1, or 'c' to cancel]: " host_name \
            is_valid_hostname_label "Invalid hostname label (letters/digits/hyphens only, no dots or spaces)." \
            "ns1"; then
        log_warn "Zone setup cancelled."
        txn_abort_quiet
        return 1
    fi

    if ! prompt_validated "  Enter this server's LAN IP (e.g. 192.168.10.1, or 'c' to cancel): " server_ip \
            is_valid_ipv4 "Invalid IPv4 address." \
            "" "  Enter this server's LAN IP (or 'c' to cancel): "; then
        log_warn "Zone setup cancelled."
        txn_abort_quiet
        return 1
    fi

    if ! prompt_validated "  Enter admin email for SOA [default: admin@${zone_name}, or 'c' to cancel]: " admin_email \
            is_valid_soa_email "Invalid email format (use e.g. admin@${zone_name}; no spaces or special characters)." \
            "admin@${zone_name}"; then
        log_warn "Zone setup cancelled."
        txn_abort_quiet
        return 1
    fi
    local admin_email_soa=""
    admin_email_soa="$(format_soa_email "$admin_email")"

    local zone_file="${ZONES_DB_DIR}/db.${zone_name}"
    local prev_serial="" serial=""
    prev_serial="$(_read_zone_serial "$zone_file")"
    serial="$(new_zone_serial "$prev_serial")"

    local want_reverse=""
    if ! prompt_yes_no "  Also set up a reverse (PTR) zone for this /24 subnet? [y/N/c]: " want_reverse "no"; then
        log_warn "Reverse zone skipped/cancelled."
        want_reverse="n"
    fi

    local o1="" o2="" o3="" o4="" reverse_zone="" reverse_file=""
    if [ "$want_reverse" = "y" ]; then
        IFS='.' read -r o1 o2 o3 o4 <<< "$server_ip"
        reverse_zone="${o3}.${o2}.${o1}.in-addr.arpa"
        reverse_file="${ZONES_DB_DIR}/db.${o1}.${o2}.${o3}"
    fi

    mkdir -p "$ZONES_DB_DIR"

    # Register zone(s) in named.conf.local atomically
    backup_file "$NAMED_LOCAL_FILE" || { txn_rollback; return 1; }
    local local_tmp=""
    if ! make_tmp_for "$NAMED_LOCAL_FILE" local_tmp || ! cp "$NAMED_LOCAL_FILE" "$local_tmp"; then
        log_error "Failed to stage ${NAMED_LOCAL_FILE}."
        txn_rollback
        return 1
    fi

    remove_zone_block "$local_tmp" "$zone_name" || {
        log_error "Failed to update existing zone block for '${zone_name}'."
        txn_rollback
        return 1
    }

    cat <<EOF >> "$local_tmp"

// LAN zone: ${zone_name} - added by dns-setup.sh
zone "${zone_name}" {
    type master;
    file "${zone_file}";
    allow-update { none; };
};
EOF

    if [ -n "$reverse_zone" ]; then
        # Clean up any pre-existing reverse zone block to prevent duplicate zone errors
        remove_zone_block "$local_tmp" "$reverse_zone" || {
            log_error "Failed to update existing reverse zone block for '${reverse_zone}'."
            txn_rollback
            return 1
        }
        cat <<EOF >> "$local_tmp"

// Reverse zone for ${o1}.${o2}.${o3}.0/24 - added by dns-setup.sh
zone "${reverse_zone}" {
    type master;
    file "${reverse_file}";
    allow-update { none; };
};
EOF
    fi

    if ! atomic_install "$local_tmp" "$NAMED_LOCAL_FILE"; then
        txn_rollback
        return 1
    fi
    fixup_config_file "$NAMED_LOCAL_FILE"
    log_success "Registered zone '${zone_name}' in ${NAMED_LOCAL_FILE}."
    [ -n "$reverse_zone" ] && log_success "Registered reverse zone '${reverse_zone}'."

    # Build forward zone DB atomically
    backup_file "$zone_file" || { txn_rollback; return 1; }
    local zone_tmp=""
    if ! make_tmp_for "$zone_file" zone_tmp; then
        log_error "Failed to create temporary zone file."
        txn_rollback
        return 1
    fi
    cat <<EOF > "$zone_tmp"
\$TTL    604800
@       IN      SOA     ${host_name}.${zone_name}. ${admin_email_soa}. (
                         ${serial}     ; Serial
                         3600          ; Refresh
                         900           ; Retry
                         604800        ; Expire
                         86400 )       ; Negative Cache TTL
;
@       IN      NS      ${host_name}.${zone_name}.
${host_name}    IN      A       ${server_ip}
EOF

    local ptr_tmp=""
    if [ -n "$reverse_file" ]; then
        if ! make_tmp_for "$reverse_file" ptr_tmp; then
            log_error "Failed to create temporary PTR file."
            txn_rollback
            return 1
        fi
        : > "$ptr_tmp"
    fi

    echo ""
    echo -e "${BOLD}  Add additional host A records for this zone (e.g. web-01, mail-srv)${RESET}"
    echo "  Press Enter with empty hostname or 'c' to finish."
    local rec_host="" rec_ip=""
    while true; do
        if ! prompt_value "  Hostname (e.g. web-01) [Enter to finish, or 'c' to stop]: " rec_host; then
            break
        fi
        [ -z "$rec_host" ] && break
        local rec_host_bad=0
        while ! is_valid_hostname_label "$rec_host"; do
            log_error "Invalid hostname label (letters/digits/hyphens only, no dots or spaces)."
            if ! prompt_value "  Hostname (e.g. web-01) [Enter to finish, or 'c' to stop]: " rec_host; then
                rec_host_bad=1
                break
            fi
            if [ -z "$rec_host" ]; then rec_host_bad=1; break; fi
        done
        [ "$rec_host_bad" -eq 1 ] && break

        if ! prompt_validated "  IPv4 address for ${rec_host}.${zone_name} (or 'c' to cancel this record): " rec_ip \
                is_valid_ipv4 "Invalid IPv4 address."; then
            log_warn "Record cancelled."
            continue
        fi
        echo "${rec_host}    IN      A       ${rec_ip}" >> "$zone_tmp"
        log_success "Added A record: ${rec_host}.${zone_name} -> ${rec_ip}"

        if [ -n "$reverse_file" ] && [ -n "$ptr_tmp" ]; then
            local r1="" r2="" r3="" r4=""
            IFS='.' read -r r1 r2 r3 r4 <<< "$rec_ip"
            if [ "$r1" = "$o1" ] && [ "$r2" = "$o2" ] && [ "$r3" = "$o3" ]; then
                echo "${r4}    IN      PTR     ${rec_host}.${zone_name}." >> "$ptr_tmp"
            else
                log_info "Skipping PTR for ${rec_ip} (outside ${o1}.${o2}.${o3}.0/24 reverse zone)."
            fi
        fi
    done

    if command -v named-checkzone &>/dev/null; then
        local zone_check_out=""
        if zone_check_out="$(named-checkzone "$zone_name" "$zone_tmp" 2>&1)"; then
            log_success "Forward zone file syntax OK."
        else
            log_error "Zone file syntax check failed; rolling back:"
            printf '%s\n' "$zone_check_out" | sed 's/^/    /'
            txn_rollback
            return 1
        fi
    fi

    if ! atomic_install "$zone_tmp" "$zone_file"; then
        txn_rollback
        return 1
    fi
    fixup_zone_file "$zone_file"
    log_success "Created zone file ${zone_file}."

    if [ -n "$reverse_file" ]; then
        backup_file "$reverse_file" || { txn_rollback; return 1; }
        local rev_tmp="" rev_prev_serial="" rev_serial=""
        if ! make_tmp_for "$reverse_file" rev_tmp; then
            log_error "Failed to create temporary reverse zone file."
            txn_rollback
            return 1
        fi
        rev_prev_serial="$(_read_zone_serial "$reverse_file")"
        rev_serial="$(new_zone_serial "$rev_prev_serial")"
        {
            echo "\$TTL    604800"
            echo "@       IN      SOA     ${host_name}.${zone_name}. ${admin_email_soa}. ("
            echo "                         ${rev_serial}     ; Serial"
            echo "                         3600          ; Refresh"
            echo "                         900           ; Retry"
            echo "                         604800        ; Expire"
            echo "                         86400 )       ; Negative Cache TTL"
            echo ";"
            echo "@       IN      NS      ${host_name}.${zone_name}."
            echo "${o4}    IN      PTR     ${host_name}.${zone_name}."
            [ -n "$ptr_tmp" ] && [ -s "$ptr_tmp" ] && cat "$ptr_tmp"
        } > "$rev_tmp"

        if command -v named-checkzone &>/dev/null; then
            local rev_check_out=""
            if rev_check_out="$(named-checkzone "$reverse_zone" "$rev_tmp" 2>&1)"; then
                log_success "Reverse zone file syntax OK."
            else
                log_error "Reverse zone syntax check failed; rolling back:"
                printf '%s\n' "$rev_check_out" | sed 's/^/    /'
                txn_rollback
                return 1
            fi
        fi

        if ! atomic_install "$rev_tmp" "$reverse_file"; then
            txn_rollback
            return 1
        fi
        fixup_zone_file "$reverse_file"
        log_success "Created reverse zone file ${reverse_file}."
    fi

    log_info "Validating BIND9 configuration and reloading ${BIND_SERVICE}..."
    if ! _reload_bind9_for_zones; then
        txn_rollback
        systemctl reload "$BIND_SERVICE" 2>/dev/null || systemctl restart "$BIND_SERVICE" 2>/dev/null || true
        return 1
    fi

    log_success "Local zone '${zone_name}' is now active on BIND9 (${BIND_SERVICE})."
    _verify_record "$host_name" "$zone_name" A "$server_ip" || true
    if [ -n "$reverse_zone" ]; then
        _verify_ptr_record "$reverse_zone" "${server_ip##*.}" "${host_name}.${zone_name}" || true
    fi
    offer_open_firewall_port53 "restricted" "192.168.0.0/16" "10.0.0.0/8" "172.16.0.0/12"
    txn_commit
    return 0
}

# ----------------------------- Zone Management --------------------------------

manage_zones_bind9() {
    if ! command -v named &>/dev/null; then
        clear_screen
        [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
        log_warn "BIND9 is not installed. Installing now..."
        if ! install_bind9; then
            pause_and_clear
            return 1
        fi
        pause_and_clear
    fi
    if ! ensure_named_local_file; then
        pause_and_clear
        return 1
    fi

    # Outer sub-menu: Setup New Zone + Registered Zones list
    while true; do
        clear_screen
        [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
        print_separator
        echo -e "${BOLD}  Manage Existing Zones${RESET}"
        print_separator
        echo "    1) Setup New Zone"
        print_separator
        echo -e "${BOLD}  Registered Zones:${RESET}"

        local zones_list=""
        zones_list="$(list_registered_zones)"
        local idx=1 zname="" zfile=""
        local -a _znames=() _zfiles=()
        if [ -z "$zones_list" ]; then
            echo "    (no zones registered yet — choose option 1 to create one)"
        else
            while IFS=$'\t' read -r zname zfile; do
                [ -n "$zname" ] || continue
                idx=$((idx+1))
                _znames+=("$zname"); _zfiles+=("$zfile")
                if is_reverse_zone_name "$zname"; then
                    echo "    ${idx}) ${zname}  (reverse)  -> ${zfile:-?}"
                else
                    echo "    ${idx}) ${zname}  -> ${zfile:-?}"
                fi
            done <<< "$zones_list"
        fi

        echo ""
        if [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ]; then
            echo "    0) Back to Main Menu"
        else
            echo "    0) Exit"
        fi
        echo ""
        local max_opt=$((1 + ${#_znames[@]}))
        local choice=""
        if ! prompt_choice "  Choose an option [0-${max_opt}, or 'c' to back]: " choice; then
            log_info "Exiting zone management."
            return 0
        fi
        case "$choice" in
            0|b|B|back|BACK)
                log_info "Exiting zone management."
                return 0
                ;;
            "")
                continue
                ;;
            1)
                clear_screen
                [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                setup_local_zone_bind9 || true
                [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                pause_and_clear
                continue
                ;;
        esac
        if ! is_positive_int "$choice" || (( 10#$choice < 2 || 10#$choice > max_opt )); then
            log_error "Invalid selection: ${choice}"
            pause_and_clear
            continue
        fi
        local z_arr_idx=$((10#$choice - 2))
        local sel_zone="${_znames[$z_arr_idx]}"
        local sel_file="${_zfiles[$z_arr_idx]}"
        [ -n "$sel_file" ] || sel_file="${ZONES_DB_DIR}/db.${sel_zone}"
        if [ ! -f "$sel_file" ]; then
            log_error "Zone file for '${sel_zone}' not found at ${sel_file}."
            pause_and_clear
            continue
        fi

        # Inner sub-menu: Actions for selected zone
        while true; do
            clear_screen
            [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
            local action="" _act_max="10"
            print_separator
            echo -e "${BOLD}  Zone '${sel_zone}' (${sel_file})${RESET}"
            print_separator
            echo "    1) List records"
            if is_reverse_zone_name "$sel_zone"; then
                echo "    2) Add PTR record"
                echo "    3) Remove PTR record"
                _act_max="3"
            else
                echo "    2) Add A record"
                echo "    3) Remove A record (with optional PTR cleanup)"
                echo "    4) Sync PTR records (from A records in this file)"
                echo "    5) Add AAAA record (IPv6)"
                echo "    6) Add CNAME record"
                echo "    7) Add MX record"
                echo "    8) Add TXT record"
                echo "    9) Add SRV record"
                echo "   10) Remove record (any type)"
            fi
            echo "    0) Back to Zone List"
            echo ""
            if ! prompt_choice "  Choose an option [0-${_act_max}, or 'c' to back]: " action; then
                [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                log_info "Returning to zone list."
                break
            fi

            case "$action" in
                0|b|B|back|BACK)
                    log_info "Returning to zone list."
                    break
                    ;;
                "")
                    continue
                    ;;
                1)
                    clear_screen
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    print_separator
                    echo -e "${BOLD}  Records in ${sel_zone}:${RESET}"
                    print_separator
                    local rec_out=""
                    rec_out="$(_zone_match_records "$sel_file" "" "" | awk -F'\t' '$0 != "" { print "    " $4 }')"
                    if [ -n "$rec_out" ]; then
                        printf '%s\n' "$rec_out"
                    else
                        echo "    (none)"
                    fi
                    pause_and_clear
                    ;;
                2)
                    clear_screen
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    print_separator
                    if is_reverse_zone_name "$sel_zone"; then
                        echo -e "${BOLD}  Add PTR Record — ${sel_zone}${RESET}"
                        print_separator
                        _zone_add_ptr_record "$sel_zone" "$sel_file"
                        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                        pause_and_clear
                        continue
                    fi
                    echo -e "${BOLD}  Add A Record — ${sel_zone}${RESET}"
                    print_separator
                    txn_begin || { pause_and_clear; continue; }
                    local new_host="" new_ip="" new_host_esc="" new_ip_esc=""
                    if ! prompt_validated "  Record owner (e.g. mail-01, *, @, _dmarc; or 'c' to cancel): " new_host \
                            is_valid_record_owner "Invalid owner. Allowed: hostname, '*' wildcard, '@' apex, _service label, or dotted multi-label."; then
                        txn_abort_quiet
                        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                        log_info "Add A record cancelled."
                        pause_and_clear
                        continue
                    fi
                    new_host_esc="$(_ere_escape "$new_host")"
                    if [ -n "$(_zone_match_records "$sel_file" "$new_host" "CNAME")" ]; then
                        log_warn "'${new_host}' is a CNAME alias; remove the CNAME before adding an A record."
                        txn_abort_quiet
                        pause_and_clear
                        continue
                    fi
                    if ! prompt_validated "  IPv4 for ${new_host}.${sel_zone} (or 'c' to cancel): " new_ip \
                            is_valid_ipv4 "Invalid IPv4 address."; then
                        txn_abort_quiet
                        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                        log_info "Add A record cancelled."
                        pause_and_clear
                        continue
                    fi
                    backup_file "$sel_file" || { txn_rollback; pause_and_clear; continue; }
                    local ztmp="" ztmp_new=""
                    if ! make_tmp_for "$sel_file" ztmp || ! make_tmp_for "$sel_file" ztmp_new || ! cp "$sel_file" "$ztmp"; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    new_ip_esc="$(_ere_escape "$new_ip")"
                    grep -viE "^[[:space:]]*${new_host_esc}[[:space:]]+IN[[:space:]]+A[[:space:]]+${new_ip_esc}[[:space:]]*$" "$ztmp" > "$ztmp_new" 2>/dev/null || {
                        local grc=$?
                        if [ "$grc" -eq 1 ]; then : > "$ztmp_new"; else cp "$ztmp" "$ztmp_new"; fi
                    }
                    echo "${new_host}    IN      A       ${new_ip}" >> "$ztmp_new"
                    if ! _zone_install_editedtmp "$ztmp_new" "$sel_zone" "$sel_file"; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    log_success "Added A record: ${new_host}.${sel_zone} -> ${new_ip}"
                    zone_ptr_sync "$sel_zone" "$new_host" "$new_ip" || true
                    if ! _reload_bind9_for_zones; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    txn_commit
                    _verify_record "$new_host" "$sel_zone" A "$new_ip" || true
                    case "$new_host" in
                        @|\*|\*.*) ;;
                        *)
                            local _vo4=""
                            IFS='.' read -r _ _ _ _vo4 <<< "$new_ip"
                            _verify_ptr_record "$(reverse_zone_for_ip "$new_ip")" "$_vo4" "${new_host}.${sel_zone}" || true
                            ;;
                    esac
                    pause_and_clear
                    ;;
                3)
                    clear_screen
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    print_separator
                    if is_reverse_zone_name "$sel_zone"; then
                        echo -e "${BOLD}  Remove PTR Record — ${sel_zone}${RESET}"
                        print_separator
                        _zone_remove_ptr_record "$sel_zone" "$sel_file"
                        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                        pause_and_clear
                        continue
                    fi
                    echo -e "${BOLD}  Remove A Record — ${sel_zone}${RESET}"
                    print_separator
                    txn_begin || { pause_and_clear; continue; }
                    local del_host=""
                    if ! prompt_validated "  Record owner to remove (e.g. web-01, *, @; or 'c' to cancel): " del_host \
                            is_valid_record_owner "Invalid owner."; then
                        txn_abort_quiet
                        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                        log_info "Remove A record cancelled."
                        pause_and_clear
                        continue
                    fi

                    local matches=""
                    matches="$(_zone_match_records "$sel_file" "$del_host" "A")"
                    if [ -z "$matches" ]; then
                        log_warn "No A record for '${del_host}' found in ${sel_zone}; nothing removed."
                        txn_abort_quiet
                        pause_and_clear
                        continue
                    fi

                    local -a del_lines=() removed_ips=()
                    local _ln="" _own="" _rd="" _raw="" _cand_ip=""
                    while IFS=$'\t' read -r _ln _own _rd _raw; do
                        [ -n "$_ln" ] || continue
                        del_lines+=("$_ln")
                        _cand_ip="${_rd%%[[:space:]]*}"
                        is_valid_ipv4 "$_cand_ip" && removed_ips+=("$_cand_ip")
                    done <<< "$matches"

                    backup_file "$sel_file" || { txn_rollback; pause_and_clear; continue; }
                    local ztmp2="" del_csv=""
                    if ! make_tmp_for "$sel_file" ztmp2; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    del_csv="$(IFS=,; echo "${del_lines[*]}")"
                    if ! _zone_delete_lines "$sel_file" "$ztmp2" "$del_csv"; then
                        log_error "Failed to update zone file."
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    if ! _zone_install_editedtmp "$ztmp2" "$sel_zone" "$sel_file"; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    log_success "Removed ${#del_lines[@]} A record(s) for ${del_host}.${sel_zone}."
                    for _cand_ip in "${removed_ips[@]}"; do
                        zone_ptr_remove "$sel_zone" "$del_host" "$_cand_ip" || true
                    done
                    if ! _reload_bind9_for_zones; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    txn_commit
                    pause_and_clear
                    ;;
                4)
                    clear_screen
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    print_separator
                    echo -e "${BOLD}  Sync PTR Records — ${sel_zone}${RESET}"
                    print_separator
                    if is_reverse_zone_name "$sel_zone"; then
                        log_warn "PTR sync runs from a forward zone (it reads A records)."
                        pause_and_clear
                        continue
                    fi
                    txn_begin || { pause_and_clear; continue; }
                    local synced=0 _rtype="" _rname="" _rval=""
                    while IFS=$'\t' read -r _rtype _rname _rval; do
                        [ "$_rtype" = "A" ] || continue
                        [ -n "$_rname" ] && [ -n "$_rval" ] || continue
                        case "$_rname" in @|\*|\*.*) continue ;; esac
                        if zone_ptr_sync "$sel_zone" "$_rname" "$_rval"; then
                            synced=$((synced+1))
                        fi
                    done <<< "$(_zone_records_from_file "$sel_file")"
                    if [ "$synced" -gt 0 ]; then
                        if ! _reload_bind9_for_zones; then
                            txn_rollback
                            pause_and_clear
                            continue
                        fi
                        log_success "PTR sync complete (${synced} record(s) processed)."
                        txn_commit
                    else
                        log_warn "No PTRs synced (no matching reverse zone registered, or no eligible A records)."
                        txn_abort_quiet
                    fi
                    pause_and_clear
                    ;;
                5|6|7|8|9)
                    clear_screen
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    print_separator
                    if is_reverse_zone_name "$sel_zone"; then
                        if [ "$action" != "5" ]; then
                            echo -e "${BOLD}  Zone '${sel_zone}'${RESET}"
                            print_separator
                            log_warn "Reverse zones only support PTR records (options 2-3)."
                            pause_and_clear
                            continue
                        fi
                        echo -e "${BOLD}  Remove PTR Record — ${sel_zone}${RESET}"
                        print_separator
                        txn_begin || { pause_and_clear; continue; }
                        local del_octet=""
                        if ! prompt_validated "  Last octet to remove (0-255, or 'c' to cancel): " del_octet \
                                is_valid_octet "Invalid octet (0-255 expected, no leading zeros)."; then
                            txn_abort_quiet
                            [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                            log_info "Remove PTR record cancelled."
                            pause_and_clear
                            continue
                        fi
                        local ptr_matches="" ptr_del_csv="" _ln="" _own="" _rd="" _raw=""
                        ptr_matches="$(_zone_match_records "$sel_file" "$del_octet" "PTR")"
                        if [ -z "$ptr_matches" ]; then
                            log_warn "No PTR record for octet ${del_octet} found; nothing removed."
                            txn_abort_quiet
                            pause_and_clear
                            continue
                        fi
                        while IFS=$'\t' read -r _ln _own _rd _raw; do
                            [ -n "$_ln" ] || continue
                            ptr_del_csv="${ptr_del_csv:+${ptr_del_csv},}${_ln}"
                        done <<< "$ptr_matches"
                        backup_file "$sel_file" || { txn_rollback; pause_and_clear; continue; }
                        local rtmp2=""
                        if ! make_tmp_for "$sel_file" rtmp2; then
                            txn_rollback
                            pause_and_clear
                            continue
                        fi
                        if ! _zone_delete_lines "$sel_file" "$rtmp2" "$ptr_del_csv"; then
                            log_error "Failed to update reverse zone file."
                            txn_rollback
                            pause_and_clear
                            continue
                        fi
                        if ! _zone_install_editedtmp "$rtmp2" "$sel_zone" "$sel_file"; then
                            txn_rollback
                            pause_and_clear
                            continue
                        fi
                        log_success "Removed PTR record(s) for octet ${del_octet}."
                        if ! _reload_bind9_for_zones; then
                            txn_rollback
                            pause_and_clear
                            continue
                        fi
                        txn_commit
                        pause_and_clear
                        continue
                    fi

                    local rtype="" rhost="" rvalue="" rprompt="" rvalidator="" rerr=""
                    case "$action" in
                        5) rtype="AAAA";  rprompt="IPv6 address"; rvalidator="is_valid_ipv6"; rerr="Invalid IPv6 address." ;;
                        6) rtype="CNAME"; rprompt="Target hostname"; rvalidator="is_valid_dns_target"; rerr="Invalid target name." ;;
                        7) rtype="MX";    rprompt="MX value (pref target, e.g. 10 mail.${sel_zone})"; rvalidator="is_valid_mx_rdata"; rerr="Invalid MX value (expected '<0-65535> <target>')." ;;
                        8) rtype="TXT";   rprompt="TXT text"; rvalidator="is_valid_txt_rdata"; rerr="Invalid TXT text (non-empty; no double quotes, backslashes, or control chars)." ;;
                        9) rtype="SRV";   rprompt="SRV value (priority weight port target)"; rvalidator="is_valid_srv_rdata"; rerr="Invalid SRV value (expected '<priority> <weight> <port> <target>')." ;;
                    esac
                    echo -e "${BOLD}  Add ${rtype} Record — ${sel_zone}${RESET}"
                    print_separator

                    txn_begin || { pause_and_clear; continue; }
                    local _host_validator="is_valid_record_owner"
                    local _host_err="Invalid record owner. Allowed: hostname, '*' wildcard, '@' apex, _service label, or dotted multi-label."
                    local _host_prompt="  Record owner (e.g. web-01, *, @, _dmarc, default._domainkey; or 'c' to cancel): "
                    if [ "$rtype" = "SRV" ]; then
                        _host_validator="is_valid_srv_owner"
                        _host_err="Invalid SRV owner (expected _service._proto, e.g. _sip._tcp)."
                        _host_prompt="  SRV owner (e.g. _sip._tcp, or 'c' to cancel): "
                    fi
                    if ! prompt_validated "$_host_prompt" rhost "$_host_validator" "$_host_err"; then
                        txn_abort_quiet
                        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                        log_info "Add ${rtype} record cancelled."
                        pause_and_clear
                        continue
                    fi
                    if [ "$rtype" = "CNAME" ] && [ "$rhost" = "@" ]; then
                        log_warn "CNAME cannot be placed at the zone apex ('@')."
                        txn_abort_quiet
                        pause_and_clear
                        continue
                    fi
                    if [ "$rtype" = "CNAME" ]; then
                        local _existing_non_cname=""
                        _existing_non_cname="$(_zone_match_records "$sel_file" "$rhost" "" | awk -F'\t' '$0 != "" { print $4 }' || true)"
                        # Check specifically for A/AAAA/MX/TXT/SRV/NS coexistence
                        local _conflict=0 _ct=""
                        for _ct in A AAAA MX TXT SRV NS; do
                            if [ -n "$(_zone_match_records "$sel_file" "$rhost" "$_ct")" ]; then
                                _conflict=1
                                break
                            fi
                        done
                        if [ "$_conflict" -eq 1 ]; then
                            log_warn "'${rhost}' already has other record types; a CNAME cannot coexist with them."
                            txn_abort_quiet
                            pause_and_clear
                            continue
                        fi
                    else
                        if [ -n "$(_zone_match_records "$sel_file" "$rhost" "CNAME")" ]; then
                            log_warn "'${rhost}' is a CNAME alias; remove it before adding ${rtype} records."
                            txn_abort_quiet
                            pause_and_clear
                            continue
                        fi
                    fi
                    if ! prompt_validated "  ${rprompt} for ${rhost}.${sel_zone} (or 'c' to cancel): " rvalue "$rvalidator" "$rerr"; then
                        txn_abort_quiet
                        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                        log_info "Add ${rtype} record cancelled."
                        pause_and_clear
                        continue
                    fi

                    local rdata="$rvalue"
                    case "$rtype" in
                        CNAME)
                            rdata="$(ensure_fqdn_dot "$(printf '%s' "$rvalue" | tr -d ' \t')")"
                            ;;
                        MX)
                            local _mxp="" _mxt=""
                            read -r _mxp _mxt <<< "$rvalue"
                            rdata="${_mxp} $(ensure_fqdn_dot "$_mxt")"
                            ;;
                        SRV)
                            local _sp="" _sw="" _spo="" _st=""
                            read -r _sp _sw _spo _st <<< "$rvalue"
                            rdata="${_sp} ${_sw} ${_spo} $(ensure_fqdn_dot "$_st")"
                            ;;
                        TXT)
                            rdata="$(_format_txt_rdata "$rvalue")"
                            ;;
                    esac

                    backup_file "$sel_file" || { txn_rollback; pause_and_clear; continue; }
                    local rtmp3=""
                    if ! make_tmp_for "$sel_file" rtmp3 || ! cp "$sel_file" "$rtmp3"; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    printf '%s    IN      %s       %s\n' "$rhost" "$rtype" "$rdata" >> "$rtmp3"
                    if ! _zone_install_editedtmp "$rtmp3" "$sel_zone" "$sel_file"; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    log_success "Added ${rtype} record: ${rhost}.${sel_zone} -> ${rdata}"
                    if ! _reload_bind9_for_zones; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    txn_commit
                    case "$rtype" in
                        AAAA|CNAME) _verify_record "$rhost" "$sel_zone" "$rtype" "$rdata" || true ;;
                    esac
                    pause_and_clear
                    ;;
                10)
                    clear_screen
                    [ "${IN_INTERACTIVE_MENU:-0}" -eq 1 ] && print_banner
                    print_separator
                    echo -e "${BOLD}  Remove Record (any type) — ${sel_zone}${RESET}"
                    print_separator
                    if is_reverse_zone_name "$sel_zone"; then
                        log_warn "Use option 3 to remove PTR records from a reverse zone."
                        pause_and_clear
                        continue
                    fi
                    txn_begin || { pause_and_clear; continue; }
                    local gtype="" gname=""
                    if ! prompt_value "  Record type to remove (A/AAAA/CNAME/MX/TXT/SRV/NS, or 'c' to cancel): " gtype; then
                        txn_abort_quiet
                        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                        log_info "Remove record cancelled."
                        pause_and_clear
                        continue
                    fi
                    gtype="$(_trim_ws "$gtype" | tr '[:lower:]' '[:upper:]')"
                    case "$gtype" in
                        A|AAAA|CNAME|MX|TXT|SRV|NS) ;;
                        PTR)
                            log_warn "PTR records are managed in reverse zones (*.in-addr.arpa). Select the reverse zone and use options 2-3."
                            txn_abort_quiet
                            pause_and_clear
                            continue
                            ;;
                        *)
                            log_error "Invalid type '${gtype}' (expected A, AAAA, CNAME, MX, TXT, SRV, or NS)."
                            txn_abort_quiet
                            pause_and_clear
                            continue
                            ;;
                    esac
                    if ! prompt_value "  Record owner to remove ${gtype} from (e.g. web-01, *, @, _dmarc, _sip._tcp; or 'c' to cancel): " gname; then
                        txn_abort_quiet
                        [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                        log_info "Remove record cancelled."
                        pause_and_clear
                        continue
                    fi
                    gname="$(_trim_ws "$gname")"
                    if ! is_valid_record_owner "$gname"; then
                        log_error "Invalid owner '${gname}'. Allowed: hostname, '*' wildcard, '@' apex, _service label, or dotted multi-label."
                        txn_abort_quiet
                        pause_and_clear
                        continue
                    fi

                    local matches=""
                    matches="$(_zone_match_records "$sel_file" "$gname" "$gtype")"
                    if [ -z "$matches" ]; then
                        log_warn "No ${gtype} record for '${gname}' found in ${sel_zone}; nothing removed."
                        txn_abort_quiet
                        pause_and_clear
                        continue
                    fi

                    local -a m_lines=() m_owners=() m_rdatas=() m_raws=()
                    local _ln="" _own="" _rd="" _raw=""
                    while IFS=$'\t' read -r _ln _own _rd _raw; do
                        [ -n "$_ln" ] || continue
                        m_lines+=("$_ln")
                        m_owners+=("$_own")
                        m_rdatas+=("$_rd")
                        m_raws+=("$_raw")
                    done <<< "$matches"

                    local -a sel_lines=() del_a_ips=()
                    if [ "${#m_lines[@]}" -eq 1 ]; then
                        echo ""
                        echo -e "  ${BOLD}Matching record:${RESET}"
                        echo "    ${m_raws[0]}"
                        echo ""
                        local rm_confirm=""
                        if ! prompt_yes_no "  Remove this ${gtype} record? [y/N/c]: " rm_confirm "no"; then
                            txn_abort_quiet
                            [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                            log_info "Remove record cancelled."
                            pause_and_clear
                            continue
                        fi
                        if [ "$rm_confirm" != "y" ]; then
                            log_info "Aborted. No record removed."
                            txn_abort_quiet
                            pause_and_clear
                            continue
                        fi
                        sel_lines+=("${m_lines[0]}")
                        if [ "$gtype" = "A" ]; then
                            local _cand_ip="${m_rdatas[0]%%[[:space:]]*}"
                            is_valid_ipv4 "$_cand_ip" && del_a_ips+=("$_cand_ip")
                        fi
                    else
                        echo ""
                        echo -e "  ${BOLD}Found ${#m_lines[@]} matching ${gtype} record(s) for '${gname}':${RESET}"
                        local _mi=0
                        for (( _mi=0; _mi<${#m_lines[@]}; _mi++ )); do
                            echo "    $((_mi+1))) ${m_raws[$_mi]}"
                        done
                        echo "    a) Remove ALL ${#m_lines[@]} matching records"
                        echo "    0) Cancel"
                        echo ""
                        local rm_sel=""
                        if ! prompt_choice "  Choose record to remove [1-${#m_lines[@]}, 'a' for all, 0 to cancel]: " rm_sel; then
                            txn_abort_quiet
                            [ "${_READ_EOF:-0}" -eq 1 ] && return 0
                            log_info "Remove record cancelled."
                            pause_and_clear
                            continue
                        fi
                        rm_sel="$(_trim_ws "$rm_sel" | tr '[:upper:]' '[:lower:]')"
                        case "$rm_sel" in
                            0|b|back)
                                log_info "Aborted. No record removed."
                                txn_abort_quiet
                                pause_and_clear
                                continue
                                ;;
                            a|all)
                                for (( _mi=0; _mi<${#m_lines[@]}; _mi++ )); do
                                    sel_lines+=("${m_lines[$_mi]}")
                                    if [ "$gtype" = "A" ]; then
                                        local _cand_ip="${m_rdatas[$_mi]%%[[:space:]]*}"
                                        is_valid_ipv4 "$_cand_ip" && del_a_ips+=("$_cand_ip")
                                    fi
                                done
                                ;;
                            *)
                                if ! is_positive_int "$rm_sel" || (( 10#$rm_sel < 1 || 10#$rm_sel > ${#m_lines[@]} )); then
                                    log_error "Invalid selection: ${rm_sel}"
                                    txn_abort_quiet
                                    pause_and_clear
                                    continue
                                fi
                                local _pick=$((10#$rm_sel - 1))
                                sel_lines+=("${m_lines[$_pick]}")
                                if [ "$gtype" = "A" ]; then
                                    local _cand_ip="${m_rdatas[$_pick]%%[[:space:]]*}"
                                    is_valid_ipv4 "$_cand_ip" && del_a_ips+=("$_cand_ip")
                                fi
                                ;;
                        esac
                    fi

                    # Safeguard: never allow removing the last remaining NS record in a zone.
                    if [ "$gtype" = "NS" ]; then
                        local total_ns=0
                        total_ns="$(_zone_count_type "$sel_file" "NS")"
                        if (( total_ns - ${#sel_lines[@]} < 1 )); then
                            log_error "Refusing to remove the last NS record in '${sel_zone}' (a valid zone requires at least one NS record)."
                            txn_abort_quiet
                            pause_and_clear
                            continue
                        fi
                    fi

                    backup_file "$sel_file" || { txn_rollback; pause_and_clear; continue; }
                    local gtmp="" del_csv=""
                    if ! make_tmp_for "$sel_file" gtmp; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    del_csv="$(IFS=,; echo "${sel_lines[*]}")"
                    if ! _zone_delete_lines "$sel_file" "$gtmp" "$del_csv"; then
                        log_error "Failed to update zone file."
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    if ! _zone_install_editedtmp "$gtmp" "$sel_zone" "$sel_file"; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    log_success "Removed ${#sel_lines[@]} ${gtype} record(s) for ${gname}.${sel_zone}."
                    if [ "$gtype" = "A" ] && [ "${#del_a_ips[@]}" -gt 0 ]; then
                        local _ip=""
                        for _ip in "${del_a_ips[@]}"; do
                            zone_ptr_remove "$sel_zone" "$gname" "$_ip" || true
                        done
                    fi
                    if ! _reload_bind9_for_zones; then
                        txn_rollback
                        pause_and_clear
                        continue
                    fi
                    txn_commit
                    pause_and_clear
                    ;;
                *)
                    log_error "Invalid choice: ${action}"
                    pause_and_clear
                    ;;
            esac
        done
    done
}

# ----------------------------- Standalone Reverse Zone Setup ------------------

setup_reverse_zone_bind9() {
    print_separator
    echo -e "${BOLD}  CREATE REVERSE (PTR) ZONE (BIND9)${RESET}"
    print_separator
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' at any prompt to abort.${RESET}\n"
    txn_begin || return 1

    if ! command -v named &>/dev/null; then
        log_warn "BIND9 is not installed. Installing now..."
        if ! install_bind9; then
            txn_abort_quiet
            return 1
        fi
    fi
    if ! ensure_named_local_file; then
        txn_rollback
        return 1
    fi

    local net_input=""
    if ! prompt_value "  Enter a host IP in the subnet (e.g. 192.168.10.1), network 192.168.10.0/24, or 'c' to cancel: " net_input; then
        log_warn "Reverse zone setup cancelled."
        txn_abort_quiet
        return 0
    fi

    local o1="" o2="" o3="" o4=""
    if [[ "$net_input" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)/24$ ]]; then
        o1="${BASH_REMATCH[1]}"; o2="${BASH_REMATCH[2]}"; o3="${BASH_REMATCH[3]}"; o4="${BASH_REMATCH[4]}"
        if ! is_valid_octet "$o1" || ! is_valid_octet "$o2" || ! is_valid_octet "$o3" || ! is_valid_octet "$o4"; then
            log_error "Invalid IPv4 network '${net_input}'."
            txn_abort_quiet
            return 1
        fi
        if [ "$o4" != "0" ]; then
            log_warn "Network address should end in .0; using ${o1}.${o2}.${o3}.0/24."
        fi
    elif is_valid_ipv4 "$net_input"; then
        IFS='.' read -r o1 o2 o3 o4 <<< "$net_input"
    else
        log_error "Invalid input '${net_input}' (expected IPv4 host or x.x.x.0/24 network)."
        txn_abort_quiet
        return 1
    fi

    local reverse_zone="${o3}.${o2}.${o1}.in-addr.arpa"
    local reverse_file="${ZONES_DB_DIR}/db.${o1}.${o2}.${o3}"

    local fwd_guess=""
    local _z="" _f=""
    while IFS=$'\t' read -r _z _f; do
        [ -n "$_z" ] || continue
        is_reverse_zone_name "$_z" && continue
        fwd_guess="$_z"
        break
    done <<< "$(list_registered_zones)"

    local ns_host=""
    if ! prompt_validated "  Primary NS hostname short name [default: ns1, or 'c' to cancel]: " ns_host \
            is_valid_hostname_label "Invalid hostname label (letters/digits/hyphens only, no dots or spaces)." \
            "ns1"; then
        log_warn "Reverse zone setup cancelled."
        txn_abort_quiet
        return 0
    fi

    local fwd_zone="" fwd_zone_prompt=""
    if [ -n "$fwd_guess" ]; then
        fwd_zone_prompt="  Forward zone for PTR targets [default: ${fwd_guess}, or 'c' to cancel]: "
    else
        fwd_zone_prompt="  Forward zone for PTR targets (e.g. corp.local, or 'c' to cancel): "
    fi
    if ! prompt_validated "$fwd_zone_prompt" fwd_zone \
            is_valid_zone_name "Invalid forward zone name." \
            "$fwd_guess"; then
        log_warn "Reverse zone setup cancelled."
        txn_abort_quiet
        return 0
    fi
    fwd_zone="${fwd_zone%.}"

    local admin_email=""
    if ! prompt_validated "  Admin email for SOA [default: admin@${fwd_zone}, or 'c' to cancel]: " admin_email \
            is_valid_soa_email "Invalid email format (use e.g. admin@${fwd_zone}; no spaces or special characters)." \
            "admin@${fwd_zone}"; then
        log_warn "Reverse zone setup cancelled."
        txn_abort_quiet
        return 0
    fi
    local admin_email_soa=""
    admin_email_soa="$(format_soa_email "$admin_email")"
    local ns_fqdn="${ns_host}.${fwd_zone}."

    mkdir -p "$ZONES_DB_DIR"

    backup_file "$NAMED_LOCAL_FILE" || { txn_rollback; return 1; }
    local rtmp=""
    if ! make_tmp_for "$NAMED_LOCAL_FILE" rtmp || ! cp "$NAMED_LOCAL_FILE" "$rtmp"; then
        txn_rollback
        return 1
    fi
    remove_zone_block "$rtmp" "$reverse_zone" || {
        log_error "Failed to update reverse zone block for '${reverse_zone}'."
        txn_rollback
        return 1
    }
    cat <<EOF >> "$rtmp"

// Reverse zone for ${o1}.${o2}.${o3}.0/24 - added by dns-setup.sh
zone "${reverse_zone}" {
    type master;
    file "${reverse_file}";
    allow-update { none; };
};
EOF
    if ! atomic_install "$rtmp" "$NAMED_LOCAL_FILE"; then
        txn_rollback
        return 1
    fi
    fixup_config_file "$NAMED_LOCAL_FILE"
    log_success "Registered reverse zone '${reverse_zone}' in ${NAMED_LOCAL_FILE}."

    local fwd_file=""
    fwd_file="$(zone_file_for "$fwd_zone" 2>/dev/null || true)"
    [ -f "$fwd_file" ] || fwd_file="${ZONES_DB_DIR}/db.${fwd_zone}"

    backup_file "$reverse_file" || { txn_rollback; return 1; }
    local rev_tmp="" rev_prev_serial="" rev_serial=""
    if ! make_tmp_for "$reverse_file" rev_tmp; then
        txn_rollback
        return 1
    fi
    rev_prev_serial="$(_read_zone_serial "$reverse_file")"
    rev_serial="$(new_zone_serial "$rev_prev_serial")"

    {
        echo "\$TTL    604800"
        echo "@       IN      SOA     ${ns_fqdn} ${admin_email_soa}. ("
        echo "                         ${rev_serial}     ; Serial"
        echo "                         3600          ; Refresh"
        echo "                         900           ; Retry"
        echo "                         604800        ; Expire"
        echo "                         86400 )       ; Negative Cache TTL"
        echo ";"
        echo "@       IN      NS      ${ns_fqdn}"
        if [ -f "$fwd_file" ]; then
            local _rt="" _rn="" _rv=""
            while IFS=$'\t' read -r _rt _rn _rv; do
                [ "$_rt" = "A" ] || continue
                [ -n "$_rn" ] && [ -n "$_rv" ] || continue
                case "$_rn" in @|\*|\*.*) continue ;; esac
                is_valid_ipv4 "$_rv" || continue
                local _a="" _b="" _c="" _d=""
                IFS='.' read -r _a _b _c _d <<< "$_rv"
                if [ "$_a" = "$o1" ] && [ "$_b" = "$o2" ] && [ "$_c" = "$o3" ]; then
                    echo "${_d}    IN      PTR     ${_rn}.${fwd_zone}."
                fi
            done <<< "$(_zone_records_from_file "$fwd_file")"
        fi
    } > "$rev_tmp"

    if command -v named-checkzone &>/dev/null; then
        local rev_check_out=""
        if rev_check_out="$(named-checkzone "$reverse_zone" "$rev_tmp" 2>&1)"; then
            log_success "Reverse zone file syntax OK."
        else
            log_error "Reverse zone syntax check failed; rolling back:"
            printf '%s\n' "$rev_check_out" | sed 's/^/    /'
            txn_rollback
            return 1
        fi
    fi

    if ! atomic_install "$rev_tmp" "$reverse_file"; then
        txn_rollback
        return 1
    fi
    fixup_zone_file "$reverse_file"
    log_success "Created reverse zone file ${reverse_file}."

    log_info "Validating BIND9 configuration and reloading ${BIND_SERVICE}..."
    if ! _reload_bind9_for_zones; then
        txn_rollback
        systemctl reload "$BIND_SERVICE" 2>/dev/null || systemctl restart "$BIND_SERVICE" 2>/dev/null || true
        return 1
    fi

    log_success "Reverse zone '${reverse_zone}' is now active on BIND9 (${BIND_SERVICE})."
    offer_open_firewall_port53 "restricted" "${o1}.${o2}.${o3}.0/24"
    txn_commit
    return 0
}

# ----------------------------- CLI & Interactive Menu -------------------------

print_usage() {
    echo "Usage: $0 [OPTION] [--log[=PATH]]"
    echo ""
    echo "Supported Distros: Debian/Ubuntu (apt-get), RedHat/Rocky/Fedora (dnf), SUSE/openSUSE (zypper)"
    echo ""
    echo "Options:"
    echo "  --internet-resolve   Configure hardened Internet Resolve-Only forwarder"
    echo "  --local-zone         Configure Local LAN DNS Zone (BIND9)"
    echo "  --manage-zones       Manage zones (Setup New Zone / records / PTR sync)"
    echo "  --reverse-zone       Create a standalone reverse (PTR) zone"
    echo "  --status             View DNS services status & port 53 listeners"
    echo "  --config             Show current BIND9 configuration & backups"
    echo "  --test               Test local DNS resolution & DNSSEC"
    echo "  --rollback           Restore previous DNS configuration"
    echo "  --audit              Audit forward/reverse zone consistency (A/PTR, duplicates)"
    echo "  --doctor             Validate BIND9 config & all registered zones"
    echo "  --log[=PATH]         Also log to file (default: /var/log/dns-setup.log)"
    echo "  --version            Show version and exit"
    echo "  -h, --help           Display this help message"
    echo ""
    echo "With no OPTION, an interactive menu is shown."
    echo "Environment: DNS_SETUP_LOG=PATH enables logging without --log."
}

print_version() {
    echo "dns-setup.sh ${SCRIPT_VERSION}"
}

main() {
    CLI_ORIG_ARGS=("$@")
    local arg="" log_arg=""
    local _args=() _a=""
    for _a in "$@"; do
        case "$_a" in
            --log)
                log_arg="/var/log/dns-setup.log" ;;
            --log=*)
                log_arg="${_a#--log=}" ;;
            *)
                _args+=("$_a") ;;
        esac
    done
    if [ "${#_args[@]}" -gt 0 ]; then
        set -- "${_args[@]}"
        arg="${1:-}"
    else
        set --
        arg=""
    fi

    if [ -n "$log_arg" ]; then
        enable_logging "$log_arg" 1 || true
    elif [ -n "${LOG_FILE:-}" ]; then
        enable_logging "$LOG_FILE" 1 || true
    fi

    if [ "$arg" = "--help" ] || [ "$arg" = "-h" ]; then
        print_banner
        print_usage
        exit 0
    fi
    if [ "$arg" = "--version" ] || [ "$arg" = "-V" ]; then
        print_version
        exit 0
    fi

    case "$arg" in
        ""|--internet-resolve|--local-zone|--manage-zones|--reverse-zone|--status|--config|--test|--rollback|--audit|--doctor)
            ;;
        -*)
            log_error "Unknown option: ${arg}"
            print_usage >&2
            exit 1
            ;;
        *)
            log_error "Unknown argument: ${arg}"
            print_usage >&2
            exit 1
            ;;
    esac

    detect_environment

    case "$arg" in
        --internet-resolve)
            print_banner
            configure_internet_resolve_mode
            exit $?
            ;;
        --status)
            print_banner
            show_status_config basic
            exit $?
            ;;
        --config)
            print_banner
            show_status_config full
            exit $?
            ;;
        --test)
            print_banner
            test_dns_resolution
            exit $?
            ;;
        --rollback)
            print_banner
            rollback_config
            exit $?
            ;;
        --local-zone)
            print_banner
            setup_local_zone_bind9
            exit $?
            ;;
        --manage-zones)
            print_banner
            manage_zones_bind9
            exit $?
            ;;
        --reverse-zone)
            print_banner
            setup_reverse_zone_bind9
            exit $?
            ;;
        --audit)
            print_banner
            audit_zones_bind9
            exit $?
            ;;
        --doctor)
            print_banner
            validate_bind9_zones
            exit $?
            ;;
    esac

    # Interactive Menu Loop
    IN_INTERACTIVE_MENU=1
    while true; do
        clear_screen
        print_banner
        print_separator
        echo -e "${BOLD}  Host:${RESET} ${DISTRO_NAME} (${DISTRO_FAMILY} / ${PKG_MANAGER})  ${DIM}|  Service: ${BIND_SERVICE}${RESET}"
        print_separator
        echo -e "${BOLD}  Available Actions:${RESET}"
        echo "    1) Install BIND9"
        echo "    2) Configure Internet Resolve-Only Mode (Hardened Forwarder)"
        echo "    3) Test Local DNS Resolution (127.0.0.1)"
        echo "    4) View DNS Services Status & Port 53 Listeners"
        echo "    5) Restore / Rollback Configuration"
        echo "    6) Show Detailed BIND9 Service Status"
        echo "    7) Service Management (stop / start / restart / reload / enable / disable)"
        echo "    8) Show Current Configuration"
        echo "    9) Manage Existing Zones (Setup New Zone / records / PTR sync)"
        echo "   10) Create Reverse Zone (PTR)"
        echo "   11) Audit Zones (A/PTR consistency)"
        echo "   12) Doctor — Validate Config & All Zones"
        echo "    0) Exit / Cancel"
        print_separator

        local option=""
        if ! _read_prompt "  Choose an option [0-12, or 'c' to exit]: " option; then
            echo ""
            log_info "Exiting DNS Setup Tool. Goodbye!"
            exit 0
        fi

        case "$option" in
            1)
                _run_submenu_loop "Install BIND9" "Re-run installation" install_bind9
                ;;
            2)
                _run_submenu_loop "Internet Resolve-Only Mode" "Reconfigure forwarder" configure_internet_resolve_mode
                ;;
            3)
                _run_submenu_loop "Test Local DNS Resolution" "Run test again" test_dns_resolution
                ;;
            4)
                _run_submenu_loop "DNS Services Status" "Refresh status" show_status_config basic
                ;;
            5)
                rollback_config || true
                ;;
            6)
                _run_submenu_loop "Detailed BIND9 Service Status" "Refresh status" bind9_status
                ;;
            7)
                service_management_menu || true
                ;;
            8)
                _run_submenu_loop "Current Configuration" "Refresh configuration" show_status_config full
                ;;
            9)
                manage_zones_bind9 || true
                ;;
            10)
                _run_submenu_loop "Create Reverse Zone (PTR)" "Create another reverse zone" setup_reverse_zone_bind9
                ;;
            11)
                _run_submenu_loop "Audit Zones" "Re-run audit" audit_zones_bind9
                ;;
            12)
                _run_submenu_loop "Doctor — Validate Zones" "Re-run doctor" validate_bind9_zones
                ;;
            0|c|C|cancel|CANCEL|q|Q|quit|QUIT|exit|EXIT)
                echo ""
                log_info "Exiting DNS Setup Tool. Goodbye!"
                exit 0
                ;;
            "")
                continue
                ;;
            *)
                log_error "Invalid option: ${option}"
                echo ""
                local cont_choice=""
                if ! _read_prompt "  Press [Enter] to continue (or 'c' to exit)... " cont_choice; then
                    echo ""
                    log_info "Exiting DNS Setup Tool. Goodbye!"
                    exit 0
                fi
                if is_cancel "$cont_choice"; then
                    echo ""
                    log_info "Exiting DNS Setup Tool. Goodbye!"
                    exit 0
                fi
                ;;
        esac

        if [ "${_READ_EOF:-0}" -eq 1 ]; then
            echo ""
            log_info "Exiting DNS Setup Tool. Goodbye!"
            exit 0
        fi
    done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
