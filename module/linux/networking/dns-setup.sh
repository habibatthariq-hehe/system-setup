#!/bin/bash

# ==============================================================================
# DNS SERVER & RESOLVER SETUP TOOL
# Features:
#   * Multi-distro package detection & installation (apt, dnf)
#   * Internet Resolve-Only Mode: Configure BIND9 or DNSMASQ as a high-performance
#     caching DNS forwarder that only resolves from public internet upstream DNS
#     (Cloudflare, Google, Quad9, OpenDNS, or custom upstream servers)
#   * Automated config syntax verification (named-checkconf / dnsmasq --test)
#   * Real-time DNS resolution testing (dig / nslookup / host)
#   * Safe backup & rollback support (transactional, multi-file restore)
#   * Atomic config writes (temp file + validate + rename)
#   * Cancel options in every setup, prompt, and menu
# ==============================================================================

SCRIPT_VERSION="2.0.0"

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
# Transactional backup/rollback state: backups taken during one setup run
# share a TXN_ID; rollback restores the newest transaction as a set.
TXN_ID=""
TXN_ACTIVE=0
# Log file (opt-in via --log[=PATH] or DNS_SETUP_LOG env var). Empty = off.
LOG_FILE="${DNS_SETUP_LOG:-}"
LOG_TIMESTAMPS=0
# Failure snapshots for trap-based restore-on-failure (see _on_exit_restore).
_TXN_SNAPSHOT_FILES=()
_TXN_BACKUP_FOR=()
_TXN_COMMITTED=0

# Global variables
PKG_MANAGER=""
DISTRO_FAMILY=""
DISTRO_NAME=""
BIND_PKGS=()
BIND_SERVICE=""
BIND_CONF_DIR=""
BIND_OPTIONS_FILE=""
ZONES_DB_DIR=""
NAMED_LOCAL_FILE=""
DNSMASQ_PKG="dnsmasq"
DNSMASQ_SERVICE="dnsmasq"
DNSMASQ_CONF="/etc/dnsmasq.conf"
DNSMASQ_DIR="/etc/dnsmasq.d"
# Firewall backend detected lazily by detect_firewall_backend():
# "firewalld" | "ufw" | "iptables" | "none"
FIREWALL_BACKEND=""
# Temp files pending atomic install (cleaned up by the EXIT trap).
_owned_tmp_files=()

# ----------------------------- UI & Logging Helpers ---------------------------

print_banner() {
    echo -e "${CYAN}${BOLD}╔═══════════════════════════════════════════════════════════════════╗${RESET}"
    echo -e "${CYAN}${BOLD}║                   DNS SERVER & RESOLVER TOOL                      ║${RESET}"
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

# Append a plain-text copy of a log line to $LOG_FILE (when enabled).
# Console output is unchanged; the log file never contains ANSI colors.
_log_append() {
    local level="$1" msg="$2"
    [ -n "${LOG_FILE:-}" ] || return 0
    local ts=""
    if [ "${LOG_TIMESTAMPS:-0}" = "1" ]; then
        ts="$(date '+%Y-%m-%d %H:%M:%S') "
    fi
    # Best-effort only: logging must never fail the run (set -e safe).
    { printf '%s[%s] %s\n' "$ts" "$level" "$msg" >> "$LOG_FILE"; } 2>/dev/null || true
    return 0
}

# enable_logging PATH [TIMESTAMPS]
#   Enables the log file, creating parent dirs and writing a header.
enable_logging() {
    local path="$1" stamps="${2:-0}"
    LOG_FILE="$path"
    LOG_TIMESTAMPS="$stamps"
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    {
        printf '=== dns-setup.sh v%s — %s ===\n' "$SCRIPT_VERSION" "$(date '+%Y-%m-%d %H:%M:%S %z')"
        printf 'args: %s\n' "${0:-dns-setup.sh} ${*:-}"
    } >> "$LOG_FILE" 2>/dev/null || true
    return 0
}

is_cancel() {
    local val="$1"
    [[ "$val" =~ ^(c|cancel|C|CANCEL|q|quit|Q|QUIT|exit|EXIT)$ ]]
}

# --- Prompt helpers ------------------------------------------------------------
# These replace the repeated "read -> if cancel return -> while ! valid ->
# re-read" blocks. Prompt texts, defaults, and cancel behaviour are unchanged.

# prompt_value PROMPT VARNAME [DEFAULT]
#   Reads one value. Returns 1 if the user cancelled / EOF (VARNAME empty).
#   NOTE: the internal buffer is named _pv_input (never "input") because
#   callers pass var_name="input"; bash vars are dynamically scoped and
#   printf -v would otherwise overwrite this function's own local.
prompt_value() {
    local prompt_text="$1" var_name="$2" default_val="${3:-}"
    local _pv_input=""
    if ! read -p "$prompt_text" _pv_input; then
        # EOF (piped stdin exhausted / Ctrl-D): treat as cancel instead of
        # spinning forever on an empty, always-invalid value.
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

# prompt_validated PROMPT VARNAME VALIDATOR_FN ERRMSG [DEFAULT] [PROMPT2]
#   Reads until VALIDATOR_FN accepts the value (or the user cancels).
#   PROMPT2 is used on re-prompts (defaults to PROMPT). Empty input falls
#   back to DEFAULT (if given) before validation, on every attempt.
#   Returns 1 on cancel.
prompt_validated() {
    local prompt_text="$1" var_name="$2" validator="$3" err_msg="$4"
    local default_val="${5:-}" reprompt_text="${6:-$prompt_text}"
    # Buffer MUST NOT be named "input": callers pass var_name="input" and
    # printf -v from prompt_value would hit this local (dynamic scoping),
    # leaving the validated value stuck at the first (invalid) entry.
    # The caller's variable is written ONLY after a value validates (or on
    # cancel, as ""), so a cancelled re-prompt never leaves the first
    # invalid entry behind in the caller's variable.
    local _pvd_value=""
    # First attempt (prompt_value applies the default for empty input).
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

# prompt_yes_no PROMPT VARNAME [DEFAULT_YES|DEFAULT_NO]
#   VARNAME ends as "y" or "n". Returns 1 on cancel.
#   Default (pressing Enter) depends on the third argument.
prompt_yes_no() {
    local prompt_text="$1" var_name="$2" default_ans="${3:-yes}"
    local _yn_input=""
    if ! read -p "$prompt_text" _yn_input; then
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
    else
        printf -v "$var_name" '%s' "n"
    fi
    return 0
}

# prompt_choice PROMPT VARNAME
#   Reads a menu choice verbatim. Returns 1 on cancel (incl. "0" handled by
#   the caller where "0" means cancel is fine, but callers that treat "0"
#   specially should NOT use this). For plain choices only.
prompt_choice() {
    local prompt_text="$1" var_name="$2"
    local _pc_input=""
    if ! read -p "$prompt_text" _pc_input; then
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

is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o
    for o in "${BASH_REMATCH[@]:1}"; do
        (( o <= 255 )) || return 1
    done
    return 0
}

# Validate a domain-ish name (zone name). Allows a trailing dot
# (FQDN form) and single-label LAN zones such as "corp" or "localhost".
is_valid_zone_name() {
    local z="$1"
    z="${z%.}"
    [ -n "$z" ] || return 1
    # single label (e.g. corp, localhost)
    if [[ "$z" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
        return 0
    fi
    [[ "$z" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] && \
    [[ "$z" =~ \. ]] && \
    [[ ! "$z" =~ ^[0-9.]+$ ]]
}

# Validate a single hostname label (no dots/spaces/semicolons).
# Used for the NS hostname and per-host A-record names entered for a zone.
is_valid_hostname_label() {
    local h="$1"
    [[ "$h" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]
}

# Record-owner validator for the Manage-Zones add/remove flows. Unlike
# is_valid_hostname_label (real single-label host/NS names only), this accepts
# the owner forms BIND and named-checkzone allow but the strict regex blocked:
#   "@"                       zone apex
#   "*" / "*.foo"             wildcard (only as the leftmost label)
#   "_dmarc", "default._domainkey", "_acme-challenge", "_sip._tcp"
#                             leading-underscore / dotted service labels
#   "east.web-01"             controlled multi-label relative owners
# Owners stay relative (no trailing-dot absolute FQDN). The positive allowlist
# is also the injection boundary: only letters, digits, underscore, hyphen and
# dot separators (plus a leading "*" or apex "@") can match, so whitespace,
# ';', '"', braces, '$', backslash, newlines and other metacharacters are
# rejected. named-checkzone remains the authoritative backstop.
is_valid_record_owner() {
    local o="${1:-}"
    [ -n "$o" ] || return 1

    # Reject absolute/FQDN owners (trailing dot) and empty labels ("..").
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

# _ere_escape STRING
#   Escape ERE metacharacters in STRING so it matches literally when
#   interpolated into a `grep -E` pattern. Record owners may contain "*"
#   (wildcard) and "." / "_" (multi-label/service names); unescaped, "*" is
#   read as a regex quantifier and breaks the remove/replace greps.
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

# IPv6 validation (full and ::-compressed forms, optional zone-id rejected).
# Checks character set, at most one "::", valid 1-4-hex-digit groups, and
# that the total group count is correct (8 uncompressed; <8 compressed).
is_valid_ipv6() {
    local ip="$1"
    [ -n "$ip" ] || return 1
    case "$ip" in
        *%*|*:::*|*[!0-9a-fA-F:]*) return 1 ;;
    esac
    # Count "::" occurrences (must be 0 or 1).
    local tmp="$ip" dbl=0
    while [[ "$tmp" == *"::"* ]]; do
        dbl=$((dbl+1))
        tmp="${tmp#*::}"
        [ "$dbl" -gt 1 ] && return 1
    done
    # Split around "::" (if present), validate each group, count groups.
    local left="" right="" groups=0 g=""
    if [ "$dbl" -eq 1 ]; then
        left="${ip%%::*}"
        right="${ip#*::}"
        # A single ":" adjacent to "::" (e.g. "1:::2" or ":1::2") is invalid;
        # "::: " already rejected above; also reject leading/trailing single
        # colon on either side.
        case "$left" in *:|*::) return 1 ;; esac
        case "$right" in :*|*::) return 1 ;; esac
        # "::" alone, "::1", "1::" are all valid with 0 groups on one side.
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
        # "::" compresses at least one group of zeros, so total must be < 8
        # (e.g. "1:2:3:4:5:6:7::" = 7 groups is ok; 8 groups + "::" is not).
        [ "$groups" -lt 8 ] || return 1
        return 0
    fi
    # No compression: exactly 8 groups, no empty groups.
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

# CIDR-aware address validators for ACL entry input. Accept a plain address or
# address/prefix-length, reusing the strict IP validators so the charset and
# injection guarantees match the upstream/custom-DNS prompts.
is_valid_ipv4_cidr() {
    local entry="$1" addr pfx
    if [[ "$entry" != */* ]]; then
        is_valid_ipv4 "$entry"
        return $?
    fi
    addr="${entry%%/*}"
    pfx="${entry#*/}"
    is_valid_ipv4 "$addr" || return 1
    [[ "$pfx" =~ ^[0-9]{1,2}$ ]] || return 1
    [ "$pfx" -le 32 ] 2>/dev/null || return 1
    return 0
}

is_valid_ipv6_cidr() {
    local entry="$1" addr pfx
    if [[ "$entry" != */* ]]; then
        is_valid_ipv6 "$entry"
        return $?
    fi
    addr="${entry%%/*}"
    pfx="${entry#*/}"
    is_valid_ipv6 "$addr" || return 1
    [[ "$pfx" =~ ^[0-9]{1,3}$ ]] || return 1
    [ "$pfx" -le 128 ] 2>/dev/null || return 1
    return 0
}

# BIND address-match list entry: IPv4/IPv6 plain or CIDR, plus the built-in
# "any" token. Whitespace, semicolons, quotes and other metacharacters are
# rejected implicitly because none of the accepted forms contain them.
is_valid_acl_entry() {
    local e="${1:-}"
    [ -n "$e" ] || return 1
    case "$e" in
        any) return 0 ;;
    esac
    is_valid_ipv4_cidr "$e" || is_valid_ipv6_cidr "$e"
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

# Read ID / ID_LIKE / PRETTY_NAME from /etc/os-release (when present).
# Echoes "id id_like pretty_name" on one line (values may contain spaces
# in PRETTY_NAME, so callers must parse carefully — we only need ID/ID_LIKE
# for detection; PRETTY_NAME is informational).
_os_release_value() {
    local key="$1"
    [ -r /etc/os-release ] || return 0
    local line=""
    line="$(grep -E "^${key}=" /etc/os-release 2>/dev/null | head -n 1 | cut -d= -f2-)"
    # Strip surrounding quotes if any.
    line="${line%\"}"; line="${line#\"}"
    line="${line%\'}"; line="${line#\'}"
    printf '%s' "$line"
}

detect_environment() {
    check_privileges

    # Prefer /etc/os-release identity; fall back to package-manager presence
    # only when os-release is missing/unrecognised. This avoids mis-detecting
    # a host that merely has both apt-get and dnf installed.
    local os_id="" os_like=""
    os_id="$(_os_release_value ID)"
    os_like="$(_os_release_value ID_LIKE)"
    DISTRO_NAME="$(_os_release_value PRETTY_NAME)"
    [ -z "$DISTRO_NAME" ] && DISTRO_NAME="${os_id:-unknown}"

    local family=""
    case " ${os_id} ${os_like} " in
        *" debian "*|*" ubuntu "*|*" raspbian "*|*" linuxmint "*|*" kali "*)
            family="debian" ;;
        *" rhel "*|*" rocky "*|*" centos "*|*" fedora "*|*" almalinux "*|*" oracle "*|*" alma "*)
            family="redhat" ;;
        *" sles "*|*" suse "*|*" opensuse "*)
            family="redhat" ;;
    esac

    if [ -z "$family" ]; then
        # Fallback (unchanged legacy behaviour): probe package managers.
        if command -v apt-get &> /dev/null; then
            family="debian"
        elif command -v dnf &> /dev/null; then
            family="redhat"
        fi
    fi

    case "$family" in
        debian)
            PKG_MANAGER="apt-get"
            DISTRO_FAMILY="debian"
            BIND_PKGS=(bind9 bind9-utils dnsutils)
            BIND_SERVICE="bind9"
            BIND_CONF_DIR="/etc/bind"
            BIND_OPTIONS_FILE="/etc/bind/named.conf.options"
            ZONES_DB_DIR="/etc/bind/zones"
            NAMED_LOCAL_FILE="/etc/bind/named.conf.local"
            ;;
        redhat)
            PKG_MANAGER="dnf"
            DISTRO_FAMILY="redhat"
            BIND_PKGS=(bind bind-utils)
            BIND_SERVICE="named"
            BIND_CONF_DIR="/etc"
            BIND_OPTIONS_FILE="/etc/named.conf"
            # RHEL-family (RHEL/Rocky/Fedora) differs from Debian: there is no
            # named.conf.local shipped or included by default, and zone DB files
            # live in /var/named (the options directory, SELinux named_zone_t),
            # not under /etc.
            ZONES_DB_DIR="/var/named"
            NAMED_LOCAL_FILE="/etc/named.conf.local"
            ;;
        *)
            log_error "Unsupported distribution (os-release ID='${os_id}' ID_LIKE='${os_like}'); apt-get or dnf required."
            exit 1
            ;;
    esac

    # Only create backup state on demand (in backup_file) so read-only
    # commands (--status/--config/--help) don't touch the filesystem.
    mkdir -p "$(dirname "$MANIFEST")" 2>/dev/null || true
}

# RHEL-family (RHEL/Rocky/Fedora) does not ship named.conf.local and stock
# /etc/named.conf never includes it. Create the file if missing and make
# sure /etc/named.conf pulls it in, otherwise any zone registered in it
# would silently never load.
ensure_named_local_file() {
    local include_path="$NAMED_LOCAL_FILE"

    if [ ! -f "$NAMED_LOCAL_FILE" ]; then
        mkdir -p "$(dirname "$NAMED_LOCAL_FILE")" 2>/dev/null || true
        local empty_tmp=""
        make_tmp_for "$NAMED_LOCAL_FILE" empty_tmp || {
            log_error "Failed to create ${NAMED_LOCAL_FILE}."
            return 1
        }
        : > "$empty_tmp" || {
            log_error "Failed to create ${NAMED_LOCAL_FILE}."
            return 1
        }
        atomic_install "$empty_tmp" "$NAMED_LOCAL_FILE" || {
            log_error "Failed to create ${NAMED_LOCAL_FILE}."
            return 1
        }
        log_info "Created ${NAMED_LOCAL_FILE}."
    fi

    if [ "$DISTRO_FAMILY" = "redhat" ]; then
        # BIND_CONFIG_FILE env var can point at a non-default master config.
        local master_conf="${BIND_CONFIG_FILE:-/etc/named.conf}"
        if [ ! -f "$master_conf" ]; then
            log_warn "Master config ${master_conf} not found; cannot ensure include of ${include_path}."
            return 0
        fi
        if ! grep -q "include.*\"${include_path}\"" "$master_conf" 2>/dev/null; then
            backup_file "$master_conf"
            append_include_atomic "$master_conf" "$include_path" || return 1
            log_success "Added include for ${include_path} to ${master_conf}."
        fi
    fi
    return 0
}

# Zone DB files must be readable by the named user and, on RHEL-family
# systems, carry the named_zone_t SELinux context or the confined named
# service will fail to load them ("permission denied" on /var/named files
# created without the correct label).
fixup_zone_file() {
    local f="$1"

    # Debian: bind9 user/group. RHEL-family: "named" user (also the group).
    local bind_group="$BIND_SERVICE"
    if chown "$BIND_SERVICE:$bind_group" "$f" 2>/dev/null; then
        :
    else
        # Fall back to the distro family defaults.
        if [ "$DISTRO_FAMILY" = "debian" ]; then
            chown bind9:bind "$f" 2>/dev/null || true
        else
            chown named:named "$f" 2>/dev/null || true
        fi
    fi
    chmod 644 "$f" 2>/dev/null || true

    if command -v restorecon &> /dev/null; then
        restorecon -v "$f" 2>/dev/null || true
    fi
    # If restorecon could not label it (e.g. file created before any policy
    # entry existed), force the zone type used under /var/named.
    if command -v getenforce &> /dev/null && [ "$(getenforce)" != "Disabled" ] &&
       [ "$DISTRO_FAMILY" = "redhat" ]; then
        if command -v chcon &> /dev/null; then
            chcon -t named_zone_t "$f" 2>/dev/null || true
        fi
    fi
}

# --- Transactional backup / rollback -------------------------------------------
# Every setup run that modifies files opens a transaction (txn_begin).
# backup_file() records entries as "txn_id|original|backup" in the manifest
# (legacy 2-field lines "original|backup" are still understood on read).
# Rollback then restores a whole transaction as a set, atomically per file.
# On failure, the EXIT trap restores pre-transaction snapshots (see below).

txn_begin() {
    TXN_ID="$(date '+%Y%m%d_%H%M%S')_$$"
    TXN_ACTIVE=1
    _TXN_COMMITTED=0
    _TXN_SNAPSHOT_FILES=()
    _TXN_BACKUP_FOR=()
    return 0
}

# txn_commit: mark the transaction successful (disables trap-restore).
txn_commit() {
    _TXN_COMMITTED=1
    TXN_ACTIVE=0
    return 0
}

# txn_abort_quiet: abandon transaction bookkeeping without restoring
# (used when the caller already handled the failure explicitly).
txn_abort_quiet() {
    _TXN_COMMITTED=1
    TXN_ACTIVE=0
    return 0
}

# _txn_snapshot_for FILE
#   Before a file in an active transaction is first modified, snapshot its
#   current content (or record its absence) so the EXIT trap can restore it
#   if the setup later fails. Snapshots live in $BACKUP_DIR/.txn-<id>/.
_txn_snapshot_for() {
    local file="$1"
    [ "${TXN_ACTIVE:-0}" = "1" ] || return 0
    local orig=""
    orig="$file"
    local snap_dir="${BACKUP_DIR}/.txn-${TXN_ID}"
    mkdir -p "$snap_dir" 2>/dev/null || true
    # De-duplicate: only snapshot each original once per transaction.
    local existing=""
    for existing in "${_TXN_BACKUP_FOR[@]:-}"; do
        [ "$existing" = "$orig" ] && return 0
    done
    _TXN_BACKUP_FOR+=("$orig")
    local snap_path="${snap_dir}/$(basename "$orig").snap"
    if [ -f "$orig" ]; then
        cp "$orig" "$snap_path" 2>/dev/null || true
        _TXN_SNAPSHOT_FILES+=("$snap_path")
    else
        # Record absence so trap-restore can remove a file we created.
        : > "${snap_path}.absent" 2>/dev/null || true
        _TXN_SNAPSHOT_FILES+=("${snap_path}.absent")
    fi
    return 0
}

# _restore_txn_snapshots
#   Restore every snapshot taken in the active transaction (best effort).
#   Called by the EXIT trap when a transaction started but never committed.
_restore_txn_snapshots() {
    [ "${TXN_ACTIVE:-0}" = "1" ] || return 0
    [ "${_TXN_COMMITTED:-0}" = "1" ] && return 0
    local snap_dir="${BACKUP_DIR}/.txn-${TXN_ID}"
    [ -n "${TXN_ID:-}" ] || return 0
    [ -d "$snap_dir" ] || return 0
    local orig="" snap=""
    for orig in "${_TXN_BACKUP_FOR[@]:-}"; do
        [ -n "$orig" ] || continue
        snap="${snap_dir}/$(basename "$orig").snap"
        if [ -f "${snap}.absent" ]; then
            rm -f "$orig" 2>/dev/null || true
        elif [ -f "$snap" ]; then
            cp "$snap" "$orig" 2>/dev/null || true
        fi
    done
    return 0
}

# _cleanup_txn_snapshots: remove snapshot dir (on commit or after restore).
_cleanup_txn_snapshots() {
    [ -n "${TXN_ID:-}" ] || return 0
    rm -rf "${BACKUP_DIR}/.txn-${TXN_ID}" 2>/dev/null || true
    return 0
}

backup_file() {
    local file="$1"
    if [ -f "$file" ]; then
        mkdir -p "$BACKUP_DIR" "$(dirname "$MANIFEST")" 2>/dev/null || true
        _txn_snapshot_for "$file"
        local timestamp
        timestamp="$(date +%Y%m%d_%H%M%S)"
        local backup_path="${BACKUP_DIR}/$(basename "$file").bak_${timestamp}"
        cp "$file" "$backup_path"
        if [ "${TXN_ACTIVE:-0}" = "1" ] && [ -n "${TXN_ID:-}" ]; then
            echo "${TXN_ID}|${file}|${backup_path}" >> "$MANIFEST"
        else
            echo "${file}|${backup_path}" >> "$MANIFEST"
        fi
        log_info "Backed up $(basename "$file") to ${backup_path}"
    fi
}

# read_manifest_entries
#   Prints normalized "txn_id|original|backup" lines for every manifest
#   entry whose backup file still exists. Legacy 2-field lines get an
#   empty txn_id. Used by rollback listing and --config.
read_manifest_entries() {
    [ -s "$MANIFEST" ] || return 0
    local line="" f1="" f2="" f3=""
    while IFS='|' read -r f1 f2 f3 || [ -n "$f1" ]; do
        [ -n "$f1" ] || continue
        if [ -n "${f3:-}" ]; then
            # 3-field: txn|orig|backup
            [ -f "$f3" ] && printf '%s|%s|%s\n' "$f1" "$f2" "$f3"
        else
            # 2-field legacy: orig|backup
            [ -f "$f2" ] && printf '|%s|%s\n' "$f1" "$f2"
        fi
    done < "$MANIFEST"
    return 0
}

# --- Atomic config writes --------------------------------------------------------
# Pattern: write to a temp file in the SAME directory as the target, validate
# it, then rename over the target. A crash/interrupt mid-write can never leave
# a half-written live config. Temp files are removed by the EXIT trap.

_cleanup_tmp_files() {
    local f
    for f in "${_owned_tmp_files[@]:-}"; do
        [ -n "$f" ] && rm -f "$f" 2>/dev/null
    done
}

# Combined EXIT handler: restore-on-failure for an uncommitted transaction,
# clean up snapshots, then remove leftover temp files. Preserves exit status.
_on_exit_restore() {
    local rc=$?
    # Only restore when a transaction is active, uncommitted, and the
    # run is actually failing (non-zero exit). Normal `return 1` flows
    # from setup functions also land here via the caller's exit path;
    # interactive menu returns (rc 0) never trigger a restore.
    if [ "${TXN_ACTIVE:-0}" = "1" ] && [ "${_TXN_COMMITTED:-0}" != "1" ] && [ "$rc" -ne 0 ]; then
        _restore_txn_snapshots || true
    fi
    _cleanup_txn_snapshots || true
    _cleanup_tmp_files || true
    return "$rc"
}
trap _on_exit_restore EXIT

# make_tmp_for TARGET RESULT_VAR
#   Creates a fresh temp file next to TARGET, registers it for EXIT-trap
#   cleanup, and stores its path in RESULT_VAR. Must NOT be called via
#   $(...) command substitution: the registry append would be lost in the
#   subshell and failed validations would leak temp files.
make_tmp_for() {
    local target="$1" result_var="$2"
    # Internal temp MUST NOT be named "tmp": append_include_atomic passes
    # result_var="tmp" and a local "tmp" here would shadow the caller's
    # variable under dynamic scoping (printf -v would hit the wrong one).
    local dir _mt_tmp
    dir="$(dirname "$target")"
    mkdir -p "$dir" 2>/dev/null || true
    _mt_tmp="$(mktemp "${dir}/.dns-setup.XXXXXX")" || return 1
    _owned_tmp_files+=("$_mt_tmp")
    printf -v "$result_var" '%s' "$_mt_tmp"
    return 0
}

# atomic_install TMP TARGET
#   Renames TMP over TARGET (same filesystem -> atomic). Preserves the
#   target's ownership/mode when the target already exists; otherwise 0644.
atomic_install() {
    local tmp="$1" target="$2"
    local dir
    dir="$(dirname "$target")"
    mkdir -p "$dir" 2>/dev/null || true
    if [ -f "$target" ]; then
        # Preserve existing ownership/mode on the replacement.
        chmod --reference="$target" "$tmp" 2>/dev/null || chmod 644 "$tmp" 2>/dev/null || true
        chown --reference="$target" "$tmp" 2>/dev/null || true
    else
        chmod 644 "$tmp" 2>/dev/null || true
    fi
    if ! mv -f "$tmp" "$target"; then
        log_error "Failed to install ${target}."
        return 1
    fi
    # Drop the temp from the cleanup registry (it no longer exists there).
    local kept=() f
    for f in "${_owned_tmp_files[@]:-}"; do
        [ "$f" != "$tmp" ] && kept+=("$f")
    done
    _owned_tmp_files=()
    [ "${#kept[@]}" -gt 0 ] && _owned_tmp_files+=("${kept[@]}")
    return 0
}

# append_include_atomic MASTER INCLUDE_PATH
#   Appends an include line to MASTER via temp+rename (no-op if present).
append_include_atomic() {
    local master="$1" include_path="$2"
    if grep -q "include.*\"${include_path}\"" "$master" 2>/dev/null; then
        return 0
    fi
    local tmp=""
    make_tmp_for "$master" tmp || return 1
    cat "$master" > "$tmp" || return 1
    printf '\ninclude "%s";\n' "$include_path" >> "$tmp" || return 1
    atomic_install "$tmp" "$master"
}

# preserve_rhel_named_conf ORIG_MASTER TMP_CONF
#   RHEL-family only. The internet-resolve flow regenerates the master
#   /etc/named.conf from a managed template, which historically dropped
#   distro/admin content such as `include "/etc/named.root.key";`, the
#   managed-keys-directory / secroots-file / recursing-file directives and
#   any extra drop-in includes. This helper carries that content from the
#   ORIG_MASTER into the generated TMP_CONF before validation/install:
#     * extra top-level include lines are appended (deduped against includes
#       the template already emits, e.g. rfc1912.zones / named.conf.local);
#     * a small allowlist of version-appropriate distro path/key option
#       statements found in the original options {} block is injected at the
#       __DNS_SETUP_PRESERVED_OPTIONS__ marker.
#   Best-effort and NON-fatal: any problem is logged and the plain generated
#   template is left in place (the marker is itself a valid BIND comment), so
#   the caller's validate -> atomic-install flow is never broken here.
preserve_rhel_named_conf() {
    local orig_master="$1" tmp_conf="$2"
    [ -n "$orig_master" ] && [ -n "$tmp_conf" ] || return 0
    [ -f "$orig_master" ] && [ -f "$tmp_conf" ] || return 0

    # 1) Preserve existing include lines while keeping their ORIGINAL CONTEXT.
    #    A plain line grep cannot tell a top-level include from one nested in
    #    options {}; notably RHEL's `include crypto-policies/.../bind.config;`
    #    lives INSIDE options and its disable-algorithms / disable-ds-digests
    #    statements are options-only. Appending such an include at global scope
    #    makes named-checkconf reject the generated config ("unknown option").
    #    A brace/context-aware awk classifies each include as:
    #      OPT   - inside the options {} block -> re-inject at the marker (step 2)
    #      TOP   - depth 0 top-level include   -> append at end (root.key, ...)
    #      OTHER - nested in another block     -> warn; never relocate to global
    #    Includes the template already emits (rfc1912.zones, named.conf.local)
    #    are skipped by the dedup grep.
    local inc_ctx="" inc_line="" inc_path="" preserved_opt_inc=""
    while IFS=$'\t' read -r inc_ctx inc_line; do
        [ -n "$inc_line" ] || continue
        inc_path="$(printf '%s' "$inc_line" | sed -E 's/.*include[[:space:]]+"([^"]+)".*/\1/' 2>/dev/null)" || inc_path=""
        [ -n "$inc_path" ] || continue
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
                log_info "Preserved existing include from $(basename "$orig_master"): ${inc_path}"
                ;;
            *)
                log_warn "Include ${inc_path} is nested in a non-options block in $(basename "$orig_master"); cannot auto-relocate it to the managed template. Merge manually if required."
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

            is_inc = (line ~ /^[[:space:]]*include[[:space:]]+"[^"]+"[[:space:]]*;/)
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

    # 2) Preserve distro key/path option statements the managed template does
    #    not reproduce. Taken from the live original so only directives valid
    #    on this BIND version are carried (e.g. secroots-file is absent on older
    #    releases). These are scalar single-line options, not nested blocks.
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

    # In-options includes (OPT, e.g. RHEL crypto-policies bind.config) were
    # collected by the context-aware scan above; fold them into the same marker
    # injection so they stay inside options {} (global scope would reject their
    # options-only disable-algorithms / disable-ds-digests statements).
    if [ -n "$preserved_opt_inc" ]; then
        preserved_opts+="$preserved_opt_inc"
    fi

    # Inject preserved options at the marker (a valid BIND comment if empty).
    # Pass via ENVIRON so multi-line content is not escape-processed by awk -v.
    local tmp_out="${tmp_conf}.preserve"
    if DNS_SETUP_PRESERVED_OPTS="$preserved_opts" awk '
        index($0, "__DNS_SETUP_PRESERVED_OPTIONS__") > 0 {
            printf "%s", ENVIRON["DNS_SETUP_PRESERVED_OPTS"]
            next
        }
        { print }
    ' "$tmp_conf" > "$tmp_out" 2>/dev/null; then
        mv -f "$tmp_out" "$tmp_conf" 2>/dev/null || { rm -f "$tmp_out" 2>/dev/null || true; }
    else
        rm -f "$tmp_out" 2>/dev/null || true
        log_warn "Could not inject preserved distro options into $(basename "$tmp_conf"); continuing with generated config."
    fi

    return 0
}

# --- Firewall detection ----------------------------------------------------------
# Detect (never install) the host firewall so setups can warn/offer to open
# port 53. Detection only checks for tools + running services; it changes
# nothing on the system.

detect_firewall_backend() {
    if [ -n "${FIREWALL_BACKEND:-}" ]; then
        printf '%s' "$FIREWALL_BACKEND"
        return 0
    fi
    local backend="none"
    if command -v firewall-cmd &> /dev/null; then
        backend="firewalld"
    elif command -v ufw &> /dev/null; then
        backend="ufw"
    elif command -v iptables &> /dev/null; then
        backend="iptables"
    fi
    FIREWALL_BACKEND="$backend"
    printf '%s' "$backend"
}

# firewall_port53_open -> 0 if port 53 is reachable by the detected backend.
firewall_port53_open() {
    local backend
    backend="$(detect_firewall_backend)"
    case "$backend" in
        firewalld)
            # firewalld not even running -> not filtering (open).
            if ! systemctl is-active --quiet firewalld 2>/dev/null; then
                [ "$(systemctl is-active firewalld 2>/dev/null)" != "active" ] && return 0
            fi
            firewall-cmd --query-service=dns &> /dev/null && return 0
            # Also accept an explicit port rule.
            firewall-cmd --query-port=53/udp &> /dev/null && return 0
            firewall-cmd --query-port=53/tcp &> /dev/null && return 0
            return 1
            ;;
        ufw)
            if ! ufw status 2>/dev/null | grep -qi "^Status: active"; then
                return 0
            fi
            ufw status 2>/dev/null | grep -Eq '53/(udp|tcp)' && return 0
            return 1
            ;;
        iptables)
            # Heuristic only: an INPUT rule mentioning dport 53 means opened;
            # otherwise report "unknown" as open to avoid false alarms.
            if iptables -C INPUT -p udp --dport 53 -j ACCEPT 2>/dev/null; then
                return 0
            fi
            return 0
            ;;
        *)
            return 0
            ;;
    esac
}

# warn_firewall_port53 [action_hint]
#   Prints WARN lines when a detected+active firewall likely blocks port 53.
#   Returns 1 when a warning was printed, 0 otherwise. Changes nothing.
warn_firewall_port53() {
    local backend
    backend="$(detect_firewall_backend)"
    [ "$backend" = "none" ] && return 0
    if firewall_port53_open; then
        return 0
    fi
    log_warn "Firewall (${backend}) appears to block DNS port 53."
    case "$backend" in
        firewalld)
            log_warn "  Allow it with: firewall-cmd --permanent --add-service=dns && firewall-cmd --reload"
            ;;
        ufw)
            log_warn "  Allow it with: ufw allow 53/udp && ufw allow 53/tcp"
            ;;
        iptables)
            log_warn "  Allow it with: iptables -I INPUT -p udp --dport 53 -j ACCEPT (and tcp)"
            ;;
    esac
    return 1
}

# offer_open_firewall_port53
#   After a successful setup, if port 53 looks blocked, offer (with cancel)
#   to open it using the detected backend. Never installs packages.
offer_open_firewall_port53() {
    local backend
    backend="$(detect_firewall_backend)"
    [ "$backend" = "none" ] && return 0
    firewall_port53_open && return 0

    log_warn "DNS port 53 appears blocked by ${backend}."
    local ans=""
    if ! prompt_yes_no "  Open port 53 (udp+tcp) in ${backend} now? [Y/n/c]: " ans "yes"; then
        log_warn "Skipped (cancelled). Remote clients may not reach this DNS server."
        return 0
    fi
    if [ "$ans" != "y" ]; then
        log_warn "Skipped. Remote clients may not reach this DNS server."
        return 0
    fi
    case "$backend" in
        firewalld)
            if firewall-cmd --permanent --add-service=dns &> /dev/null && \
               firewall-cmd --reload &> /dev/null; then
                log_success "Opened DNS service (port 53) in firewalld."
            else
                log_error "Failed to open port 53 in firewalld. Run manually:"
                log_error "  firewall-cmd --permanent --add-service=dns && firewall-cmd --reload"
            fi
            ;;
        ufw)
            if ufw allow 53/udp &> /dev/null && ufw allow 53/tcp &> /dev/null; then
                log_success "Opened port 53 (udp+tcp) in ufw."
            else
                log_error "Failed to open port 53 in ufw. Run manually: ufw allow 53/udp && ufw allow 53/tcp"
            fi
            ;;
        iptables)
            log_warn "iptables backend: add rules manually, e.g.:"
            log_warn "  iptables -I INPUT -p udp --dport 53 -j ACCEPT"
            log_warn "  iptables -I INPUT -p tcp --dport 53 -j ACCEPT"
            log_warn "  (persist with your distro's iptables-save mechanism)"
            ;;
    esac
    return 0
}

# ----------------------------- Package Installation ---------------------------

install_dnsmasq() {
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' to return to the menu.${RESET}\n"
    read -p "  Proceed with installing DNSMASQ via ${PKG_MANAGER}? [Y/n/c]: " confirm
    if is_cancel "$confirm" || [[ "$confirm" =~ ^[Nn]$ ]]; then
        log_warn "Installation cancelled by user."
        return 1
    fi

    log_info "Installing DNSMASQ using ${PKG_MANAGER}..."
    local install_rc=0
    case "$PKG_MANAGER" in
        apt-get)
            apt-get update -y && apt-get install -y dnsmasq dnsutils || install_rc=$? ;;
        dnf)
            dnf install -y dnsmasq bind-utils || install_rc=$? ;;
    esac

    if [ $install_rc -eq 0 ]; then
        log_success "DNSMASQ installed successfully."
        return 0
    else
        log_error "Failed to install DNSMASQ."
        return 1
    fi
}

install_bind9() {
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' to return to the menu.${RESET}\n"
    read -p "  Proceed with installing BIND9 (${BIND_PKGS[*]:-}) via ${PKG_MANAGER}? [Y/n/c]: " confirm
    if is_cancel "$confirm" || [[ "$confirm" =~ ^[Nn]$ ]]; then
        log_warn "Installation cancelled by user."
        return 1
    fi

    log_info "Installing BIND9 using ${PKG_MANAGER}..."
    local install_rc=0
    case "$PKG_MANAGER" in
        apt-get)
            apt-get update -y && apt-get install -y "${BIND_PKGS[@]}" || install_rc=$? ;;
        dnf)
            dnf install -y "${BIND_PKGS[@]}" || install_rc=$? ;;
    esac

    if [ $install_rc -eq 0 ]; then
        log_success "BIND9 installed successfully."
        return 0
    else
        log_error "Failed to install BIND9."
        return 1
    fi
}

# ----------------------------- Upstream DNS Presets ---------------------------

# Map an IPv6 literal to the token BIND/dnsmasq expect in config files.
# BIND wants the bare address; dnsmasq wants server=<addr> (bare too).
dns_ip_token() {
    printf '%s' "$1"
}

select_upstream_dns() {
    echo ""
    echo -e "${BOLD}  Select upstream Internet DNS servers to forward to:${RESET}"
    echo "    1) Cloudflare DNS       (1.1.1.1, 1.0.0.1) [Fast & Privacy-focused]"
    echo "    2) Google Public DNS     (8.8.8.8, 8.8.4.4) [High Reliability]"
    echo "    3) Quad9 DNS             (9.9.9.9, 149.112.112.112) [Malware Blocking]"
    echo "    4) OpenDNS / Cisco       (208.67.222.222, 208.67.220.220)"
    echo "    5) Custom Upstream IPs   (Specify your own public DNS servers)"
    echo "    0) Cancel"
    echo ""
    if ! prompt_choice "  Enter choice [1-5, default: 1, or 'c' to cancel]: " dns_choice; then
        log_warn "Upstream DNS selection cancelled."
        return 1
    fi
    if [ "$dns_choice" = "0" ]; then
        log_warn "Upstream DNS selection cancelled."
        return 1
    fi

    case "$dns_choice" in
        2)
            UPSTREAM_SERVERS=("8.8.8.8" "8.8.4.4")
            DNS_PROVIDER_NAME="Google Public DNS"
            ;;
        3)
            UPSTREAM_SERVERS=("9.9.9.9" "149.112.112.112")
            DNS_PROVIDER_NAME="Quad9 DNS"
            ;;
        4)
            UPSTREAM_SERVERS=("208.67.222.222" "208.67.220.220")
            DNS_PROVIDER_NAME="OpenDNS"
            ;;
        5)
            DNS_PROVIDER_NAME="Custom DNS"
            echo ""
            if ! prompt_validated "  Enter primary DNS IP (or 'c' to cancel): " custom_dns1 \
                    is_valid_ip "Invalid IP address (IPv4 or IPv6 expected)."; then
                log_warn "Upstream DNS configuration cancelled."
                return 1
            fi

            if ! prompt_value "  Enter secondary DNS IP (optional, press Enter to skip, or 'c' to cancel): " custom_dns2; then
                log_warn "Upstream DNS configuration cancelled."
                return 1
            fi
            while [ -n "$custom_dns2" ] && ! is_valid_ip "$custom_dns2"; do
                log_error "Invalid IP address (IPv4 or IPv6 expected, or press Enter to skip)."
                if ! prompt_value "  Enter secondary DNS IP (optional, press Enter to skip, or 'c' to cancel): " custom_dns2; then
                    log_warn "Upstream DNS configuration cancelled."
                    return 1
                fi
            done

            UPSTREAM_SERVERS=("$custom_dns1")
            [ -n "$custom_dns2" ] && UPSTREAM_SERVERS+=("$custom_dns2")
            ;;
        1|"")
            UPSTREAM_SERVERS=("1.1.1.1" "1.0.0.1")
            DNS_PROVIDER_NAME="Cloudflare DNS"
            ;;
        *)
            log_error "Invalid choice: ${dns_choice}"
            return 1
            ;;
    esac
    return 0
}

# select_custom_acl
#   Interactive builder for a user-defined BIND address-match list used by
#   allow-query AND allow-recursion (the same coupling the preset ACL choices
#   use). Entries are IPv4/IPv6 addresses or CIDR subnets, validated before
#   acceptance. Sets globals CUSTOM_ACL_BLOCK and CUSTOM_RRL_BLOCK (RRL only
#   for an open resolver). Returns 1 if the admin cancels / provides nothing.
select_custom_acl() {
    CUSTOM_ACL_BLOCK=""
    CUSTOM_RRL_BLOCK=""

    echo ""
    echo -e "${BOLD}  Custom query & recursion ACL${RESET}"
    echo "    Enter allowed client addresses/networks, one per line."
    echo "    IPv4: 192.168.1.5  or  10.0.0.0/8"
    echo "    IPv6: ::1  or  2001:db8::/32"
    echo "    The BIND token 'any' is also accepted (open resolver)."
    echo "    Press Enter on an empty line when done, or type 'c' to cancel."

    local -a acl_entries=()
    local ce="" trimmed=""
    while true; do
        if ! prompt_value "    ACL entry (IP/CIDR, or Enter to finish): " ce; then
            log_warn "Custom ACL selection cancelled."
            return 1
        fi
        trimmed="$(printf '%s' "$ce" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
        if [ -z "$trimmed" ]; then
            break
        fi
        if ! is_valid_acl_entry "$trimmed"; then
            log_error "Invalid ACL entry '${trimmed}'. Use an IPv4/IPv6 address or CIDR (e.g. 192.168.1.5, 10.0.0.0/8, ::1, 2001:db8::/32), or 'any'."
            continue
        fi
        acl_entries+=("$trimmed")
        log_success "Added ACL entry: ${trimmed}"
    done

    if [ "${#acl_entries[@]}" -eq 0 ]; then
        log_warn "No custom ACL entries provided; nothing to configure."
        return 1
    fi

    local block="" e=""
    for e in "${acl_entries[@]}"; do
        block+="${e}; "
    done
    CUSTOM_ACL_BLOCK="$block"

    # Open-resolver safety gate, mirroring preset choice 2: warn, confirm, and
    # offer RRL when the list permits everyone (any / 0.0.0.0/0 / ::/0).
    local is_open=0
    for e in "${acl_entries[@]}"; do
        case "$e" in
            any|0.0.0.0/0|::/0) is_open=1 ;;
        esac
    done

    if [ "$is_open" -eq 1 ]; then
        log_warn "WARNING: your custom ACL permits ALL clients (an OPEN recursive resolver)."
        log_warn "Anyone on the internet can use this server to attack others (DNS amplification)."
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
        if ! prompt_yes_no "  Enable Response Rate Limiting (RRL) to reduce amplification attacks? [Y/n/c]: " rrl_ans "yes"; then
            log_warn "Custom ACL cancelled by user. No changes made."
            return 1
        fi
        if [ "$rrl_ans" = "y" ]; then
            CUSTOM_RRL_BLOCK='    rate-limit {
        responses-per-second 5;
        window 5;
        slip 2;
    };'
            log_success "Response Rate Limiting (RRL) will be enabled for this open resolver."
        else
            CUSTOM_RRL_BLOCK=""
            log_warn "RRL skipped. Open resolver remains unthrottled (higher amplification risk)."
        fi
    fi

    return 0
}

# ----------------------------- Internet Resolve Mode Setup --------------------

setup_internet_resolve_bind9() {
    txn_begin
    log_info "Configuring BIND9 in Internet Resolve-Only mode (Forwarder)..."
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' at any prompt to abort.${RESET}\n"

    # Ensure bind is installed
    if ! command -v named &> /dev/null; then
        log_warn "BIND9 is not installed. Installing now..."
        install_bind9 || return 1
    fi

    select_upstream_dns || return 1

    # Ask for allowed subnets
    echo ""
    echo -e "${BOLD}  Network Access Control (ACL) for DNS queries:${RESET}"
    echo "    1) Localhost and Local Subnets (127.0.0.1, 192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12) [Recommended]"
    echo "    2) Any client (0.0.0.0/0 - Open recursive resolver)"
    echo "    3) Localhost only (127.0.0.1)"
    echo "    4) Custom address list (enter your own IPv4/IPv6 IPs or CIDR subnets)"
    echo "    0) Cancel"
    echo ""
    if ! prompt_choice "  Enter choice [1-4, default: 1, or 'c' to cancel]: " acl_choice; then
        log_warn "Configuration cancelled by user. No changes made."
        return 1
    fi
    if [ "$acl_choice" = "0" ]; then
        log_warn "Configuration cancelled by user. No changes made."
        return 1
    fi

    local acl_block=""
    # Multi-line BIND `rate-limit { ... };` options block, set ONLY when the
    # admin opts into RRL on the open-resolver path; empty for every other ACL
    # choice so generated configs are unchanged.
    local rrl_options_block=""
    case "$acl_choice" in
        2)
            log_warn "WARNING: 'any' creates an OPEN recursive resolver."
            log_warn "Anyone on the internet can use this server to attack others (DNS amplification)."
            local open_confirm=""
            if ! prompt_yes_no "  Continue with open resolver? [y/N/c]: " open_confirm "no"; then
                log_warn "Configuration cancelled by user. No changes made."
                return 1
            fi
            if [ "$open_confirm" != "y" ]; then
                log_warn "Configuration cancelled by user. No changes made."
                return 1
            fi
            acl_block="any;"

            # Optional Response Rate Limiting for the open/internet-facing
            # resolver to blunt DNS amplification (RRL is a BIND options block).
            local rrl_ans=""
            if ! prompt_yes_no "  Enable Response Rate Limiting (RRL) to reduce amplification attacks? [Y/n/c]: " rrl_ans "yes"; then
                log_warn "Configuration cancelled by user. No changes made."
                return 1
            fi
            if [ "$rrl_ans" = "y" ]; then
                rrl_options_block='    rate-limit {
        responses-per-second 5;
        window 5;
        slip 2;
    };'
                log_success "Response Rate Limiting (RRL) will be enabled for this open resolver."
            else
                rrl_options_block=""
                log_warn "RRL skipped. Open resolver remains unthrottled (higher amplification risk)."
            fi
            ;;
        4)
            select_custom_acl || return 1
            acl_block="$CUSTOM_ACL_BLOCK"
            rrl_options_block="$CUSTOM_RRL_BLOCK"
            ;;
        3)
            acl_block="127.0.0.1; ::1;"
            ;;
        1|"")
            acl_block="127.0.0.1; ::1; 192.168.0.0/16; 10.0.0.0/8; 172.16.0.0/12;"
            ;;
        *)
            log_error "Invalid choice: ${acl_choice}"
            return 1
            ;;
    esac

    # Format forwarders block for named.conf
    local forwarders_text=""
    for s in "${UPSTREAM_SERVERS[@]}"; do
        forwarders_text+="        ${s};\n"
    done

    mkdir -p "$BIND_CONF_DIR"
    backup_file "$BIND_OPTIONS_FILE"

    # Write to a temp file in the same directory, validate it, then rename
    # atomically over the live config (no half-written configs on crash).
    local bind_tmp=""
    make_tmp_for "$BIND_OPTIONS_FILE" bind_tmp || {
        log_error "Failed to create temporary file for ${BIND_OPTIONS_FILE}."
        return 1
    }

    if [ "$DISTRO_FAMILY" = "debian" ]; then
        cat <<EOF > "$bind_tmp"
// Generated by dns-setup.sh - Internet Resolve-Only Mode
options {
    directory "/var/cache/bind";

    // Enable recursion and forward ONLY to public Internet DNS
    recursion yes;
    forward only;

    forwarders {
$(echo -e "$forwarders_text")    };

    allow-query {
        ${acl_block}
    };

    allow-recursion {
        ${acl_block}
    };

    listen-on { any; };
    listen-on-v6 { any; };

    allow-transfer { none; };

    dnssec-validation auto;
    auth-nxdomain no;
$rrl_options_block
};
EOF
    else
        # RHEL / Fedora / Arch / SUSE
        cat <<EOF > "$bind_tmp"
// Generated by dns-setup.sh - Internet Resolve-Only Mode
options {
    directory "/var/named";
    dump-file "/var/named/data/cache_dump.db";
    statistics-file "/var/named/data/named_stats.txt";
    memstatistics-file "/var/named/data/named_mem_stats.txt";

    // Enable recursion and forward ONLY to public Internet DNS
    recursion yes;
    forward only;

    forwarders {
$(echo -e "$forwarders_text")    };

    allow-query {
        ${acl_block}
    };

    allow-recursion {
        ${acl_block}
    };

    listen-on port 53 { any; };
    listen-on-v6 port 53 { any; };

    allow-transfer { none; };

    dnssec-validation auto;
$rrl_options_block
/* __DNS_SETUP_PRESERVED_OPTIONS__ */
};

include "/etc/named.rfc1912.zones";
EOF
        # Keep our local-zones include (if present) so previously created
        # LAN zones survive an internet-resolve reconfigure: the file
        # NAMED_LOCAL_FILE itself still exists on disk — just include it
        # in the new temp config before installing.
        if [ -f "$NAMED_LOCAL_FILE" ]; then
            grep -q "include.*\"${NAMED_LOCAL_FILE}\"" "$bind_tmp" 2>/dev/null || \
                printf '\ninclude "%s";\n' "$NAMED_LOCAL_FILE" >> "$bind_tmp"
        fi

        # Preserve distro/admin content from the live master that the managed
        # template does not reproduce (root.key include, managed-keys-directory,
        # secroots/recursing paths, extra drop-in includes). Best-effort and
        # non-fatal; named-checkconf validation + atomic-install still run.
        preserve_rhel_named_conf "$BIND_OPTIONS_FILE" "$bind_tmp" || true
    fi

    # Validate the TEMP config before it goes live; on failure the live
    # config is untouched and the temp is removed by the EXIT trap.
    log_info "Validating BIND9 configuration with named-checkconf..."
    if command -v named-checkconf &> /dev/null; then
        if ! named-checkconf "$bind_tmp"; then
            log_error "BIND9 configuration validation failed! Live config unchanged."
            return 1
        fi
        log_success "Configuration syntax verified successfully."
    fi

    if ! atomic_install "$bind_tmp" "$BIND_OPTIONS_FILE"; then
        return 1
    fi

    # Enable and restart service
    log_info "Restarting and enabling ${BIND_SERVICE}..."
    systemctl enable "$BIND_SERVICE" &> /dev/null
    systemctl restart "$BIND_SERVICE"

    if systemctl is-active --quiet "$BIND_SERVICE"; then
        log_success "BIND9 is running in Internet Resolve-Only mode using ${DNS_PROVIDER_NAME} (${UPSTREAM_SERVERS[*]})."
        offer_open_firewall_port53
        txn_commit
    else
        log_error "BIND9 failed to start. Run 'journalctl -u ${BIND_SERVICE} -n 30' for details."
        return 1
    fi
}

setup_internet_resolve_dnsmasq() {
    txn_begin
    log_info "Configuring DNSMASQ in Internet Resolve-Only mode (Forwarder)..."
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' at any prompt to abort.${RESET}\n"

    # Ensure dnsmasq is installed
    if ! command -v dnsmasq &> /dev/null; then
        log_warn "DNSMASQ is not installed. Installing now..."
        install_dnsmasq || return 1
    fi

    select_upstream_dns || return 1

    mkdir -p "$DNSMASQ_DIR"
    backup_file "$DNSMASQ_CONF"

    local server_lines=""
    for s in "${UPSTREAM_SERVERS[@]}"; do
        server_lines+="server=${s}\n"
    done

    # Create optimized dnsmasq configuration in a temp file, validate it
    # with dnsmasq --test against THAT file, then install atomically.
    local dm_tmp=""
    make_tmp_for "$DNSMASQ_CONF" dm_tmp || {
        log_error "Failed to create temporary file for ${DNSMASQ_CONF}."
        return 1
    }
    cat <<EOF > "$dm_tmp"
# Generated by dns-setup.sh - Internet Resolve-Only Mode

# Do not read /etc/resolv.conf, strictly resolve via upstream servers below
no-resolv
no-poll

# Upstream Internet DNS Servers (${DNS_PROVIDER_NAME})
$(echo -e "$server_lines")
# Caching & performance settings
cache-size=1500
neg-ttl=60
domain-needed
bogus-priv

# Listen on all local interfaces
listen-address=127.0.0.1
bind-interfaces

# Include additional custom configs
conf-dir=/etc/dnsmasq.d/,*.conf
EOF

    # Validate dnsmasq configuration syntax (temp file; live config untouched
    # until it passes).
    log_info "Validating DNSMASQ configuration..."
    if dnsmasq --conf-file="$dm_tmp" --test &> /dev/null; then
        log_success "DNSMASQ configuration is valid."
    else
        log_error "DNSMASQ configuration test failed! Live config unchanged."
        return 1
    fi

    if ! atomic_install "$dm_tmp" "$DNSMASQ_CONF"; then
        return 1
    fi

    # Handle systemd-resolved conflict on port 53 if active
    if systemctl is-active --quiet systemd-resolved; then
        log_warn "systemd-resolved is active and may occupy port 53."
        local disable_stub=""
        if ! prompt_yes_no "  Disable systemd-resolved DNS stub listener to avoid port 53 conflicts? [Y/n/c]: " disable_stub "yes"; then
            log_warn "Configuration cancelled by user."
            return 1
        fi
        if [ "$disable_stub" = "y" ]; then
            mkdir -p /etc/systemd/resolved.conf.d
            backup_file /etc/systemd/resolved.conf.d/disable-stub.conf
            local stub_tmp=""
            make_tmp_for /etc/systemd/resolved.conf.d/disable-stub.conf stub_tmp || {
                log_error "Failed to create temporary stub config."
                return 1
            }
            cat <<EOF > "$stub_tmp"
[Resolve]
DNSStubListener=no
EOF
            atomic_install "$stub_tmp" /etc/systemd/resolved.conf.d/disable-stub.conf
            systemctl restart systemd-resolved
            log_success "Disabled systemd-resolved stub listener."
        fi
    fi

    log_info "Restarting and enabling ${DNSMASQ_SERVICE}..."
    systemctl enable "$DNSMASQ_SERVICE" &> /dev/null
    systemctl restart "$DNSMASQ_SERVICE"

    if systemctl is-active --quiet "$DNSMASQ_SERVICE"; then
        log_success "DNSMASQ is running in Internet Resolve-Only mode using ${DNS_PROVIDER_NAME} (${UPSTREAM_SERVERS[*]})."
        offer_open_firewall_port53
        txn_commit
    else
        log_error "DNSMASQ failed to start. Run 'journalctl -u ${DNSMASQ_SERVICE} -n 30' for details."
        return 1
    fi
}

configure_internet_resolve_mode() {
    print_separator
    echo -e "${BOLD}  INTERNET RESOLVE-ONLY MODE SETUP${RESET}"
    echo -e "  Configures a caching forwarder DNS resolver to query public internet DNS."
    print_separator
    echo "    1) Configure BIND9 as Internet Resolve-Only forwarder"
    echo "    2) Configure DNSMASQ as Internet Resolve-Only forwarder"
    echo "    0) Return to Main Menu / Cancel"
    echo ""
    if ! prompt_choice "  Choose backend [1-2, default: 1, or 'c' to cancel]: " backend_choice; then
        log_warn "Cancelled."
        return 0
    fi

    local res=0
    case "$backend_choice" in
        2)
            setup_internet_resolve_dnsmasq || res=$?
            ;;
        0|c|C|cancel|CANCEL|q|Q|quit|QUIT|exit|EXIT)
            log_warn "Cancelled."
            return 0
            ;;
        1|"")
            setup_internet_resolve_bind9 || res=$?
            ;;
        *)
            log_error "Invalid choice: ${backend_choice}"
            return 1
            ;;
    esac

    if [ $res -eq 0 ]; then
        test_dns_resolution
    fi
}

# ----------------------------- Verification & Testing -------------------------

test_dns_resolution() {
    print_separator
    echo -e "${BOLD}  Testing Local DNS Resolution (127.0.0.1)...${RESET}"
    print_separator

    local test_domains=("google.com" "cloudflare.com" "github.com")
    local success_count=0

    for domain in "${test_domains[@]}"; do
        if command -v dig &> /dev/null; then
            local out="" rc=0 ans="" reason=""
            # NOTE: dig prints its ";; communications error / connection
            # refused / timed out" diagnostics to STDOUT (the 2>/dev/null only
            # hides real stderr). The old `... | head -n1` captured that error
            # text and the non-empty check reported a false [OK]. Capture full
            # stdout, then treat only a non-comment answer line as a result.
            out=$(dig @127.0.0.1 "$domain" +short +time=2 +tries=2 2>/dev/null) || rc=$?
            ans=$(awk '
                /^[[:space:]]*;;/ { next }
                /^[[:space:]]*$/ { next }
                { print; exit }
            ' <<< "$out") || true
            if [ -n "$ans" ]; then
                log_success "Resolved ${domain} -> ${ans} (via 127.0.0.1)"
                success_count=$((success_count+1))
            else
                reason=$(grep -E 'communications error|connection refused|timed out|no servers could be reached|SERVFAIL|status:|ANSWER: 0' <<< "$out" | head -n1 | sed -E 's/^[[:space:]]*;;[[:space:]]*//') || true
                if [ -n "$reason" ]; then
                    log_error "Failed to resolve ${domain} via 127.0.0.1: ${reason}"
                else
                    log_error "Failed to resolve ${domain} via 127.0.0.1 (no answer; dig exit ${rc})."
                fi
            fi
        elif command -v nslookup &> /dev/null; then
            if nslookup "$domain" 127.0.0.1 &> /dev/null; then
                log_success "Resolved ${domain} successfully via 127.0.0.1"
                success_count=$((success_count+1))
            else
                log_error "Failed to resolve ${domain} via 127.0.0.1"
            fi
        elif command -v host &> /dev/null; then
            if host "$domain" 127.0.0.1 &> /dev/null; then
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

    if [ "$success_count" -gt 0 ]; then
        log_success "DNS resolution is working properly!"
    else
        log_warn "DNS queries to 127.0.0.1 did not return answers. Check service logs and firewall."
    fi
}

# --- Merged status / config views ---------------------------------------------
# One implementation, three depths (behaviour previously spread across
# show_service_status / bind9_status / dnsmasq_status / show_current_config):
#   basic    : service active state + port-53 listeners + firewall (old --status / menu 5)
#   detailed : basic + systemd `status` output for one service (old menu 7/8)
#   full     : basic + detailed config dump (old --config / menu 10, via show_current_config)
# The legacy function names below are thin aliases kept for compatibility.

# _status_service_line SERVICE LABEL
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

# _status_port53_and_firewall
_status_port53_and_firewall() {
    echo ""
    echo -e "${BOLD}  Active Port 53 Listeners:${RESET}"
    if command -v ss &> /dev/null; then
        ss -tulnp | grep ':53 ' || echo "  (No process listening on port 53)"
    elif command -v netstat &> /dev/null; then
        netstat -tulnp | grep ':53 ' || echo "  (No process listening on port 53)"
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

# show_status_config [basic|detailed|full] [SERVICE]
show_status_config() {
    local mode="${1:-basic}" svc="${2:-}"
    print_separator
    case "$mode" in
        basic)
            echo -e "${BOLD}  DNS Services Status:${RESET}"
            print_separator
            _status_service_line "${BIND_SERVICE:-}" "BIND9"
            _status_service_line "${DNSMASQ_SERVICE:-}" "DNSMASQ"
            _status_port53_and_firewall
            ;;
        detailed)
            [ -n "$svc" ] || svc="${BIND_SERVICE:-named}"
            echo -n "  ${svc}: "
            echo ""
            systemctl status "${svc}.service" 2>/dev/null || systemctl status "${svc}" 2>/dev/null || true
            ;;
        full)
            echo -e "${BOLD}  DNS Services Status & Configuration:${RESET}"
            print_separator
            _status_service_line "${BIND_SERVICE:-}" "BIND9"
            _status_service_line "${DNSMASQ_SERVICE:-}" "DNSMASQ"
            _status_port53_and_firewall
            echo ""
            # show_current_config prints its own header/separators; slice off
            # its leading separator+title+separator is fragile, so simply
            # call it — the duplicated header is harmless and keeps output
            # identical to the old menu-10 view.
            show_current_config
            ;;
        *)
            log_error "show_status_config: unknown mode '${mode}' (basic|detailed|full)"
            return 1
            ;;
    esac
    return 0
}

# Legacy aliases (unchanged behaviour, now delegating to the merged view).
show_service_status() { show_status_config basic; }
bind9_status() {
    print_separator
    show_status_config detailed "${BIND_SERVICE:-named}"
}
dnsmasq_status() {
    print_separator
    show_status_config detailed "${DNSMASQ_SERVICE:-dnsmasq}"
}

# Read-only summary of configuration already made on this host.
# Does not create, modify, install, or restart anything.
show_current_config() {
    print_separator
    echo -e "${BOLD}  Current DNS Configuration (already made)${RESET}"
    print_separator

    echo -e "${BOLD}  Environment / detection:${RESET}"
    echo "    Distro        : ${DISTRO_NAME:-unknown}"
    echo "    Distro family : ${DISTRO_FAMILY:-unknown}"
    echo "    Package mgr   : ${PKG_MANAGER:-unknown}"
    echo "    Hostname      : $(hostname 2>/dev/null || echo unknown)"
    echo "    BIND service  : ${BIND_SERVICE:-unknown}"
    echo "    BIND options  : ${BIND_OPTIONS_FILE:-unknown}"
    echo "    Local zones   : ${NAMED_LOCAL_FILE:-unknown}"
    echo "    Zone DB dir   : ${ZONES_DB_DIR:-unknown}"
    echo "    DNSMASQ conf  : ${DNSMASQ_CONF}"
    echo "    DNSMASQ dir   : ${DNSMASQ_DIR}"
    echo -n "    Firewall      : "
    local fw_backend_cfg
    fw_backend_cfg="$(detect_firewall_backend)"
    if [ "$fw_backend_cfg" = "none" ]; then
        echo "none detected"
    elif firewall_port53_open; then
        echo "${fw_backend_cfg} (port 53 open)"
    else
        echo "${fw_backend_cfg} (port 53 BLOCKED)"
    fi

    echo ""
    echo -e "${BOLD}  Installed binaries:${RESET}"
    if command -v named &> /dev/null; then
        echo "    named         : $(command -v named)"
        [ -n "${BIND_SERVICE:-}" ] && command -v named-checkconf &> /dev/null && echo "    named-checkconf: $(command -v named-checkconf)"
    else
        echo "    named         : not installed"
    fi
    if command -v dnsmasq &> /dev/null; then
        echo "    dnsmasq       : $(command -v dnsmasq)"
    else
        echo "    dnsmasq       : not installed"
    fi

    echo ""
    echo -e "${BOLD}  Service state:${RESET}"
    for svc in "${BIND_SERVICE:-}" "${DNSMASQ_SERVICE}"; do
        [ -z "$svc" ] && continue
        if systemctl list-unit-files "${svc}.service" &>/dev/null; then
            local state="inactive"
            systemctl is-active --quiet "$svc" 2>/dev/null && state="active"
            local enabled="disabled"
            systemctl is-enabled "$svc" &>/dev/null && enabled="enabled"
            echo "    ${svc}: ${state}, ${enabled}"
        else
            echo "    ${svc}: not installed (no unit file)"
        fi
    done

    # --- BIND9 ---
    echo ""
    echo -e "${BOLD}  BIND9 configuration (${BIND_OPTIONS_FILE:-n/a}):${RESET}"
    if [ -n "${BIND_OPTIONS_FILE:-}" ] && [ -f "$BIND_OPTIONS_FILE" ]; then
        if grep -q "Generated by dns-setup.sh" "$BIND_OPTIONS_FILE" 2>/dev/null; then
            echo "    Generated by dns-setup.sh"
        fi
        local fwd_mode=""
        grep -qE 'forward[[:space:]]+only' "$BIND_OPTIONS_FILE" 2>/dev/null && fwd_mode="forward only"
        grep -qE 'forward[[:space:]]+first' "$BIND_OPTIONS_FILE" 2>/dev/null && fwd_mode="forward first"
        [ -n "$fwd_mode" ] && echo "    Forward mode  : ${fwd_mode}"
        if grep -qE '^[[:space:]]*recursion[[:space:]]+yes' "$BIND_OPTIONS_FILE" 2>/dev/null; then
            echo "    Recursion     : yes"
        elif grep -qE '^[[:space:]]*recursion[[:space:]]+no' "$BIND_OPTIONS_FILE" 2>/dev/null; then
            echo "    Recursion     : no"
        fi
        local upstreams
        upstreams=$(awk '
            /forwarders[[:space:]]*\{/ {in_fwd=1; next}
            in_fwd && /^\s*\};/ {in_fwd=0}
            in_fwd {gsub(/[;[:space:]]/, "", $0); if ($0 != "") print $0}
        ' "$BIND_OPTIONS_FILE" 2>/dev/null | tr '\n' ' ') || true
        [ -n "$upstreams" ] && echo "    Upstream DNS  : ${upstreams}"
        # allow-query / allow-recursion (first block, single-line summary)
        for stmt in allow-query allow-recursion; do
            local acl_val
            acl_val=$(awk -v s="$stmt" '
                BEGIN {in_acl=0; buf=""}
                !in_acl && $0 ~ s"[[:space:]]*\\{" {
                    # opener may be multi-line block or single-line "stmt { ... };"
                    line=$0
                    sub(/^.*\{/, "", line)
                    if (line ~ /\};/) { sub(/\};.*$/, "", line); print line; exit }
                    buf=line " "; in_acl=1; next
                }
                in_acl && /\};/ { sub(/\};.*$/, ""); buf = buf $0; print buf; exit }
                in_acl {buf = buf $0 " "}
            ' "$BIND_OPTIONS_FILE" 2>/dev/null | tr -s ' \t' ' ' | sed 's/^ *//;s/ *$//') || true
            [ -n "$acl_val" ] && echo "    ${stmt}: ${acl_val}"
        done
        echo "    Includes in master/options file:"
        grep -E '^[[:space:]]*include[[:space:]]+"' "$BIND_OPTIONS_FILE" 2>/dev/null \
            | sed 's/^/      /' || echo "      (none)"
    else
        echo "    (no BIND options file found)"
    fi

    # --- DNSMASQ ---
    echo ""
    echo -e "${BOLD}  DNSMASQ configuration (${DNSMASQ_CONF}):${RESET}"
    if [ -f "$DNSMASQ_CONF" ]; then
        if grep -q "Generated by dns-setup.sh" "$DNSMASQ_CONF" 2>/dev/null; then
            echo "    Generated by dns-setup.sh"
        fi
        grep -qE '^no-resolv' "$DNSMASQ_CONF" 2>/dev/null && echo "    no-resolv     : yes (ignores /etc/resolv.conf)" || true
        local dm_servers
        dm_servers=$(grep -E '^server=' "$DNSMASQ_CONF" 2>/dev/null | cut -d= -f2- | tr '\n' ' ') || true
        [ -n "$dm_servers" ] && echo "    Upstream DNS  : ${dm_servers}"
        grep -E '^(cache-size|neg-ttl|listen-address|conf-dir)=' "$DNSMASQ_CONF" 2>/dev/null \
            | sed 's/^/    /' || true
        grep -qE '^domain-needed' "$DNSMASQ_CONF" 2>/dev/null && echo "    domain-needed : yes" || true
        grep -qE '^bogus-priv' "$DNSMASQ_CONF" 2>/dev/null && echo "    bogus-priv    : yes" || true
        if [ -d "$DNSMASQ_DIR" ] && ls "$DNSMASQ_DIR"/*.conf &>/dev/null 2>&1; then
            echo "    Extra configs in ${DNSMASQ_DIR}:"
            ls -1 "$DNSMASQ_DIR"/*.conf 2>/dev/null | sed 's/^/      /'
        fi
    else
        echo "    (no dnsmasq.conf found)"
    fi

    # --- Local LAN zones (BIND9) ---
    echo ""
    echo -e "${BOLD}  Local LAN zones (BIND9) (${NAMED_LOCAL_FILE:-n/a}):${RESET}"
    # On RHEL the master file is /etc/named.conf; only report include status there.
    local master_conf="${BIND_CONFIG_FILE:-/etc/named.conf}"
    if [ "$DISTRO_FAMILY" = "redhat" ] && [ -n "${NAMED_LOCAL_FILE:-}" ]; then
        if [ -f "$master_conf" ] && grep -q "include.*\"${NAMED_LOCAL_FILE}\"" "$master_conf" 2>/dev/null; then
            echo "    Included from ${master_conf}: yes"
        else
            echo "    Included from ${master_conf}: no (zones in this file will not load)"
        fi
    fi
    if [ -n "${NAMED_LOCAL_FILE:-}" ] && [ -f "$NAMED_LOCAL_FILE" ]; then
        if grep -qE '^[[:space:]]*zone[[:space:]]+"' "$NAMED_LOCAL_FILE" 2>/dev/null; then
            echo "    Registered zones:"
            grep -E '^[[:space:]]*zone[[:space:]]+"' "$NAMED_LOCAL_FILE" 2>/dev/null \
                | sed -E 's/^[[:space:]]*zone[[:space:]]+"([^"]+)".*/    - \1/' | sort -u
            echo "    Zone files:"
            grep -E '^[[:space:]]*file[[:space:]]+"' "$NAMED_LOCAL_FILE" 2>/dev/null \
                | sed -E 's/^[[:space:]]*file[[:space:]]+"([^"]+)".*/\1/' | sort -u \
                | while IFS= read -r zf; do
                    # trim leading/trailing whitespace from the extracted path
                    zf="$(printf '%s' "$zf" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
                    [ -z "$zf" ] && continue
                    if [ -f "$zf" ]; then
                        echo "      [exists] ${zf}"
                    else
                        echo "      [MISSING] ${zf}"
                    fi
                  done
        else
            echo "    (no zones registered yet)"
        fi
        if [ -n "${ZONES_DB_DIR:-}" ] && [ -d "$ZONES_DB_DIR" ]; then
            local db_count
            db_count=$(ls -1 "${ZONES_DB_DIR}"/db.* 2>/dev/null | wc -l)
            echo "    Zone DB files in ${ZONES_DB_DIR}: ${db_count}"
        fi
    else
        echo "    (local zones file not found — none created yet)"
    fi

    # --- Backups taken by this tool ---
    echo ""
    echo -e "${BOLD}  Backups made by dns-setup.sh:${RESET}"
    if [ -s "$MANIFEST" ]; then
        local bcount=0 etxn="" eorig="" eback=""
        while IFS='|' read -r etxn eorig eback; do
            [ -n "$eorig" ] || continue
            if [ -f "$eback" ]; then
                bcount=$((bcount+1))
                if [ -n "$etxn" ]; then
                    echo "    ${bcount}) [${etxn}] ${eorig} -> ${eback}"
                else
                    echo "    ${bcount}) ${eorig} -> ${eback}"
                fi
            fi
        done <<< "$(read_manifest_entries)"
        [ "$bcount" -eq 0 ] && echo "    (manifest exists but no backup files remain)"
    else
        echo "    (none — no manifest at ${MANIFEST})"
    fi
    echo "    Backup dir: ${BACKUP_DIR}"

    print_separator
}

# List backup transactions newest-first. Echoes one line per transaction:
#   <index>|<txn_id>|<filecount>
# Legacy single-file entries (no txn id) appear as their own transactions.
# "Newest" = last transaction to appear in the manifest (append order).
list_backup_transactions() {
    local entries=""
    entries="$(read_manifest_entries)"
    [ -n "$entries" ] || return 0
    # Collect unique txn ids in order of first appearance, counting files.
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
    # Emit reversed (newest transaction first) with display indexes 1..N.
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

# restore_transaction TXN_ID
#   Restores every file belonging to TXN_ID (or the single legacy entry
#   matching TXN_ID) atomically: each file goes via temp+rename. Returns
#   non-zero if any file fails (already-restored files stay restored;
#   the caller reports the partial state).
restore_transaction() {
    local want_txn="$1"
    local entries=""
    entries="$(read_manifest_entries)"
    local etxn="" eorig="" eback="" restored=0 failed=0
    while IFS='|' read -r etxn eorig eback; do
        local this_txn="$etxn"
        [ -z "$this_txn" ] && this_txn="legacy-${eorig}-${eback}"
        [ "$this_txn" = "$want_txn" ] || continue
        # Atomic per-file restore: copy backup to a same-dir temp, rename.
        local rtmp=""
        if ! make_tmp_for "$eorig" rtmp; then
            log_error "Failed to restore ${eorig} (temp creation failed)."
            failed=1
            continue
        fi
        if ! cp "$eback" "$rtmp" 2>/dev/null; then
            log_error "Failed to restore ${eorig} from ${eback}."
            failed=1
            continue
        fi
        if ! atomic_install "$rtmp" "$eorig"; then
            failed=1
            continue
        fi
        fixup_zone_file "$eorig" 2>/dev/null || true
        log_success "Restored ${eorig} from ${eback}"
        restored=$((restored+1))
    done <<< "$entries"
    [ "$failed" -eq 0 ] && [ "$restored" -gt 0 ] && return 0
    return 1
}

rollback_config() {
    print_separator
    echo -e "${BOLD}  DNS Configuration Rollback${RESET}"
    print_separator

    if [ ! -s "$MANIFEST" ]; then
        log_warn "No backups found in manifest (${MANIFEST})."
        return 0
    fi

    local txn_list=""
    txn_list="$(list_backup_transactions)"
    if [ -z "$txn_list" ]; then
        log_warn "No valid backup files found."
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

    echo "    0) Cancel"
    echo ""
    local restore_idx=""
    if ! prompt_value "  Enter backup set number to restore (or 'c' to cancel): " restore_idx; then
        log_warn "Rollback cancelled."
        return 0
    fi
    if [ "$restore_idx" = "0" ]; then
        log_warn "Rollback cancelled."
        return 0
    fi

    local chosen_txn=""
    while IFS='|' read -r idx txn cnt; do
        if [ "$idx" = "$restore_idx" ]; then
            chosen_txn="$txn"
            break
        fi
    done <<< "$txn_list"

    if [ -z "$chosen_txn" ]; then
        log_error "Invalid selection."
        return 1
    fi

    local restored=0
    if restore_transaction "$chosen_txn"; then
        restored=1
    else
        log_error "Rollback of transaction ${chosen_txn} incomplete (see above)."
        return 1
    fi

    if [ "$restored" -eq 1 ]; then
        local restart_svc=""
        if ! prompt_yes_no "  Restart DNS service now? [Y/n/c]: " restart_svc "yes"; then
            log_warn "Service restart cancelled."
            return 0
        fi
        if [ "$restart_svc" = "y" ]; then
            # BUG FIX: only restart services that are actually installed/active
            # to avoid spurious errors when only one backend was configured.
            if systemctl list-unit-files "${BIND_SERVICE}.service" &>/dev/null && \
               systemctl is-enabled "$BIND_SERVICE" &>/dev/null; then
                systemctl restart "$BIND_SERVICE" 2>/dev/null && log_success "Restarted ${BIND_SERVICE}"
            fi
            if systemctl list-unit-files "${DNSMASQ_SERVICE}.service" &>/dev/null && \
               systemctl is-enabled "$DNSMASQ_SERVICE" &>/dev/null; then
                systemctl restart "$DNSMASQ_SERVICE" 2>/dev/null && log_success "Restarted ${DNSMASQ_SERVICE}"
            fi
        fi
    else
        log_error "Invalid selection."
    fi
}

# ----------------------------- Local LAN Zone Setup (BIND9) -------------------

setup_local_zone_bind9() {
    txn_begin
    log_info "Configuring Local LAN DNS Zone (BIND9)..."
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' at any prompt to abort.${RESET}\n"

    if ! command -v named &> /dev/null; then
        log_warn "BIND9 is not installed. Installing now..."
        install_bind9 || return 1
    fi

    # Debian ships /etc/bind/named.conf.local; RHEL/Rocky/Fedora do not.
    # Create it (and the include in /etc/named.conf on RHEL-family) instead
    # of bailing out on those distros.
    ensure_named_local_file || return 1

    # --- Ask zone name ---
    echo ""
    if ! prompt_validated "  Enter the zone/domain name (e.g. lks.local, internal.lan, or 'c' to cancel): " zone_name \
            is_valid_zone_name "Invalid zone name format." \
            "" "  Enter the zone/domain name (or 'c' to cancel): "; then
        log_warn "Zone setup cancelled."
        return 1
    fi

    # --- Check if zone already registered ---
    if grep -q "zone \"${zone_name}\"" "$NAMED_LOCAL_FILE" 2>/dev/null; then
        log_warn "Zone '${zone_name}' already exists in ${NAMED_LOCAL_FILE}."
        local overwrite=""
        if ! prompt_yes_no "  Overwrite its zone file entries? [y/N/c]: " overwrite "no"; then
            log_warn "Zone setup cancelled."
            return 1
        fi
        if [ "$overwrite" != "y" ]; then
            log_info "Aborted. No changes made."
            return 0
        fi
    fi

    # --- Ask primary server hostname & IP ---
    if ! prompt_validated "  Enter this server's hostname [default: ns1, or 'c' to cancel]: " host_name \
            is_valid_hostname_label "Invalid hostname label (letters/digits/hyphens only, no dots or spaces)." \
            "ns1"; then
        log_warn "Zone setup cancelled."
        return 1
    fi

    if ! prompt_validated "  Enter this server's LAN IP (e.g. 192.168.10.1, or 'c' to cancel): " server_ip \
            is_valid_ipv4 "Invalid IPv4 address." \
            "" "  Enter this server's LAN IP (or 'c' to cancel): "; then
        log_warn "Zone setup cancelled."
        return 1
    fi

    if ! prompt_value "  Enter admin email for SOA [default: admin@${zone_name}, or 'c' to cancel]: " admin_email; then
        log_warn "Zone setup cancelled."
        return 1
    fi
    [ -z "$admin_email" ] && admin_email="admin.${zone_name}"
    # SOA format wants first dot instead of @
    admin_email_soa="${admin_email/@/.}"

    # Strip a trailing dot typed by the admin so file names stay canonical.
    zone_name="${zone_name%.}"
    local zone_file="${ZONES_DB_DIR}/db.${zone_name}"
    # Serial: date-based within BIND's 32-bit range (see new_zone_serial),
    # increasing per run so secondaries/clients always see a new version.
    local serial
    serial="$(new_zone_serial)"

    mkdir -p "$ZONES_DB_DIR"

    # --- Register zone in named.conf.local (atomically) ---
    backup_file "$NAMED_LOCAL_FILE"
    local local_tmp=""
    make_tmp_for "$NAMED_LOCAL_FILE" local_tmp || {
        log_error "Failed to create temporary file for ${NAMED_LOCAL_FILE}."
        return 1
    }
    cp "$NAMED_LOCAL_FILE" "$local_tmp" || {
        log_error "Failed to copy ${NAMED_LOCAL_FILE}."
        return 1
    }

    # Remove any pre-existing block for this zone before re-adding
    # (operates on the temp copy; live file untouched until install).
    # NOTE: brace counting is required — a `.*?\};` regex stops at the
    # inner `allow-update { none; };` and leaves a stray outer `}`.
    if command -v python3 &> /dev/null; then
        python3 - "$local_tmp" "$zone_name" <<'PYEOF'
import re, sys
path, zone = sys.argv[1], sys.argv[2]
with open(path) as f:
    lines = f.readlines()
out = []
i = 0
pat = re.compile(r'^\s*zone\s+"' + re.escape(zone) + r'"\s*\{')
while i < len(lines):
    if pat.search(lines[i]):
        # Skip until the matching closing brace (counting nested braces).
        depth = 0
        started = False
        while i < len(lines):
            for ch in lines[i]:
                if ch == '{':
                    depth += 1
                    started = True
                elif ch == '}':
                    depth -= 1
            i += 1
            if started and depth <= 0:
                break
        continue
    out.append(lines[i])
    i += 1
with open(path, 'w') as f:
    f.writelines(out)
PYEOF
    fi

    cat <<EOF >> "$local_tmp"

// LAN zone: ${zone_name} - added by dns-setup.sh
zone "${zone_name}" {
    type master;
    file "${zone_file}";
    allow-update { none; };
};
EOF

    # --- Optionally set up reverse zone ---
    local want_reverse=""
    if ! prompt_yes_no "  Also set up a reverse (PTR) zone for this subnet? [y/N/c]: " want_reverse "no"; then
        log_warn "Reverse zone skipped/cancelled."
        want_reverse="n"
    fi
    local reverse_zone="" reverse_file=""
    if [ "$want_reverse" = "y" ]; then
        IFS='.' read -r o1 o2 o3 o4 <<< "$server_ip"
        reverse_zone="${o3}.${o2}.${o1}.in-addr.arpa"
        reverse_file="${ZONES_DB_DIR}/db.${o1}.${o2}.${o3}"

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
        return 1
    fi
    log_success "Registered zone '${zone_name}' in ${NAMED_LOCAL_FILE}."
    [ -n "$reverse_zone" ] && log_success "Registered reverse zone '${reverse_zone}'."

    # --- Build forward zone db file (atomically) ---
    # Back up any existing zone DB first so rollback can restore it too
    # (previously only named.conf.local was manifested). The new content
    # is built in a temp file (A-record loop appends there), validated,
    # and only then installed over the live zone file.
    backup_file "$zone_file"
    local zone_tmp=""
    make_tmp_for "$zone_file" zone_tmp || {
        log_error "Failed to create temporary zone file."
        return 1
    }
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
        make_tmp_for "$reverse_file" ptr_tmp || {
            log_error "Failed to create temporary PTR file."
            return 1
        }
        : > "$ptr_tmp"
    fi

    # --- Loop: add A records for other local hosts ---
    echo ""
    echo -e "${BOLD}  Add additional host A records for this zone (e.g. web-01, mail-srv)${RESET}"
    echo "  Press Enter with empty hostname or 'c' to finish."
    local rec_host="" rec_ip=""
    while true; do
        if ! prompt_value "  Hostname (e.g. web-01) [Enter to finish, or 'c' to stop]: " rec_host; then
            break
        fi
        if [ -z "$rec_host" ]; then break; fi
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

        if ! prompt_validated "  IP address for ${rec_host}.${zone_name} (or 'c' to cancel this record): " rec_ip \
                is_valid_ipv4 "Invalid IPv4 address." \
                "" "  IP address for ${rec_host}.${zone_name} (or 'c' to cancel this record): "; then
            log_warn "Record cancelled."
            continue
        fi
        echo "${rec_host}    IN      A       ${rec_ip}" >> "$zone_tmp"
        log_success "Added A record: ${rec_host}.${zone_name} -> ${rec_ip}"

        if [ -n "$reverse_file" ] && [ -n "$ptr_tmp" ]; then
            IFS='.' read -r _ _ _ last_octet <<< "$rec_ip"
            echo "${last_octet}    IN      PTR     ${rec_host}.${zone_name}." >> "$ptr_tmp"
        fi
    done

    # Validate the temp zone file before it goes live.
    if command -v named-checkzone &> /dev/null; then
        local zone_check_out=""
        if zone_check_out="$(named-checkzone "$zone_name" "$zone_tmp" 2>&1)"; then
            log_success "Zone file syntax OK."
        else
            log_error "Zone file syntax check failed; live zone file unchanged:"
            echo "$zone_check_out" | sed 's/^/    /'
            return 1
        fi
    fi

    if ! atomic_install "$zone_tmp" "$zone_file"; then
        return 1
    fi
    fixup_zone_file "$zone_file"
    log_success "Created zone file ${zone_file}."

    # --- Build reverse zone db file (if requested, atomically) ---
    if [ -n "$reverse_file" ]; then
        backup_file "$reverse_file"
        local rev_tmp=""
        make_tmp_for "$reverse_file" rev_tmp || {
            log_error "Failed to create temporary reverse zone file."
            return 1
        }
        local rev_serial="$serial"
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
            IFS='.' read -r _ _ _ last_octet <<< "$server_ip"
            echo "${last_octet}    IN      PTR     ${host_name}.${zone_name}."
            [ -n "$ptr_tmp" ] && [ -s "$ptr_tmp" ] && cat "$ptr_tmp"
        } > "$rev_tmp"

        if command -v named-checkzone &> /dev/null; then
            local rev_check_out=""
            if rev_check_out="$(named-checkzone "$reverse_zone" "$rev_tmp" 2>&1)"; then
                log_success "Reverse zone file syntax OK."
            else
                log_error "Reverse zone syntax check failed; live reverse file unchanged:"
                echo "$rev_check_out" | sed 's/^/    /'
                return 1
            fi
        fi

        if ! atomic_install "$rev_tmp" "$reverse_file"; then
            return 1
        fi
        fixup_zone_file "$reverse_file"
        log_success "Created reverse zone file ${reverse_file}."
    fi

    # --- Validate & reload ---
    log_info "Validating BIND9 configuration with named-checkconf..."
    if command -v named-checkconf &> /dev/null; then
        if ! named-checkconf; then
            log_error "BIND9 configuration validation failed! Check ${NAMED_LOCAL_FILE} and ${zone_file} manually."
            return 1
        fi
        log_success "Configuration syntax verified successfully."
    fi

    log_info "Reloading ${BIND_SERVICE}..."
    systemctl reload "$BIND_SERVICE" 2>/dev/null || systemctl restart "$BIND_SERVICE"

    if systemctl is-active --quiet "$BIND_SERVICE"; then
        log_success "Local zone '${zone_name}' is now active on BIND9 (${BIND_SERVICE})."
        offer_open_firewall_port53
        txn_commit
    else
        log_error "BIND9 failed to reload/restart. Run 'journalctl -u ${BIND_SERVICE} -n 30' for details."
        return 1
    fi
}

# ----------------------------- Zone Management (list / records / PTR sync) -----
# Additive helpers for zones ALREADY created by setup_local_zone_bind9.
# They never change that function's behaviour; every edit goes through the
# same temp-file + validate + atomic-install + transaction pattern.

# list_registered_zones
#   Prints "zone_name<TAB>zone_file" for every zone block found in
#   $NAMED_LOCAL_FILE (forward and reverse alike), in file order.
list_registered_zones() {
    [ -n "${NAMED_LOCAL_FILE:-}" ] && [ -f "$NAMED_LOCAL_FILE" ] || return 0
    awk '
        /^[[:space:]]*zone[[:space:]]+"/ {
            name=$0; sub(/^[[:space:]]*zone[[:space:]]+"/, "", name); sub(/".*$/, "", name); cur=name; file=""
            getline_line=NR
            next
        }
        cur != "" && /^[[:space:]]*file[[:space:]]+"/ {
            f=$0; sub(/^[[:space:]]*file[[:space:]]+"/, "", f); sub(/".*$/, "", f); file=f
            print cur "\t" file
            cur=""
        }
    ' "$NAMED_LOCAL_FILE" 2>/dev/null || grep -E '^[[:space:]]*zone[[:space:]]+"' "$NAMED_LOCAL_FILE" 2>/dev/null \
        | sed -E 's/^[[:space:]]*zone[[:space:]]+"([^"]+)".*/\1\t/' || true
    return 0
}

# zone_file_for NAME -> echoes file path or empty; rc 0 if registered.
zone_file_for() {
    local want="$1" name="" file=""
    while IFS=$'\t' read -r name file; do
        [ "$name" = "$want" ] && { printf '%s' "$file"; return 0; }
    done <<< "$(list_registered_zones)"
    return 1
}

# is_reverse_zone_name NAME
is_reverse_zone_name() {
    case "$1" in *.in-addr.arpa) return 0 ;; *) return 1 ;; esac
}

# reverse_zone_for_ip IP -> e.g. 192.168.10.5 -> 10.168.192.in-addr.arpa
reverse_zone_for_ip() {
    local o1="" o2="" o3="" o4=""
    IFS='.' read -r o1 o2 o3 o4 <<< "$1"
    printf '%s.%s.%s.in-addr.arpa' "$o3" "$o2" "$o1"
}

# reverse_file_for_ip IP -> $ZONES_DB_DIR/db.<o1>.<o2>.<o3>
reverse_file_for_ip() {
    local o1="" o2="" o3="" o4=""
    IFS='.' read -r o1 o2 o3 o4 <<< "$1"
    printf '%s/db.%s.%s.%s' "${ZONES_DB_DIR}" "$o1" "$o2" "$o3"
}

# new_zone_serial [CURRENT]
#   Echoes a fresh SOA serial guaranteed to fit BIND's 32-bit unsigned
#   range (max 4294967295). Format: YYYYMMDDNN (10 digits: date + counter
#   00-99) — stays in range until 2107, unlike a full YYYYMMDDHHMMSS
#   timestamp (~2e13) which BIND rejects as "out of range". If CURRENT is
#   given and the date-based value would not exceed it, CURRENT+1 is used
#   (wrapping to 1 only past the 32-bit maximum as a last resort).
new_zone_serial() {
    local cur="${1:-}"
    local base=""
    base="$(date +%Y%m%d)01"
    # Same-day second call within the transaction: nudge by seconds-of-hour
    # via %H%M would overflow the NN field; instead ensure monotonicity
    # against CURRENT below, and use %S-derived low digits when no CURRENT.
    if [ -z "$cur" ]; then
        base="$(date +%Y%m%d%H)"
        # %H is 00-23, giving YYYYMMDDHH (10 digits) — unique per hour,
        # safely under 4294967295 (max 21071231xx in year 2107 is still
        # ~2.1e9; today's values are ~2.0e9).
        printf '%s' "$base"
        return 0
    fi
    if [[ "$cur" =~ ^[0-9]+$ ]] && [ "$base" -le "$cur" ] 2>/dev/null; then
        if [ "$cur" -lt 4294967295 ]; then
            printf '%s' "$((cur + 1))"
        else
            printf '1'
        fi
        return 0
    fi
    printf '%s' "$base"
    return 0
}

# _bump_zone_serial FILE
#   Rewrites the SOA serial in FILE (in place via caller-owned temp is the
#   caller's job; here we just bump on the given file). Uses a timestamp
#   serial strictly greater than the current one when possible.
_bump_zone_serial() {
    local zf="$1"
    [ -f "$zf" ] || return 0
    local cur=""
    cur="$(grep -E '^[[:space:]]*[0-9]+[[:space:]]+;[[:space:]]*Serial' "$zf" 2>/dev/null \
        | head -n 1 | awk '{print $1}' || true)"
    local newser=""
    newser="$(new_zone_serial "$cur")"
    awk -v ns="$newser" '
        !done && /^[[:space:]]*[0-9]+[[:space:]]+;[[:space:]]*Serial/ {
            sub(/^[[:space:]]*[0-9]+/, "                         " ns); done=1
        }
        {print}
    ' "$zf" > "${zf}.bump.$$" 2>/dev/null && mv -f "${zf}.bump.$$" "$zf" 2>/dev/null || rm -f "${zf}.bump.$$" 2>/dev/null || true
    return 0
}

# _reload_bind9_for_zones
#   Validates full config, reloads BIND. Returns 1 if validation fails.
_reload_bind9_for_zones() {
    if command -v named-checkconf &> /dev/null; then
        if ! named-checkconf 2>/dev/null; then
            log_error "BIND9 configuration validation failed (named-checkconf)."
            return 1
        fi
    fi
    systemctl reload "$BIND_SERVICE" 2>/dev/null || systemctl restart "$BIND_SERVICE" 2>/dev/null || true
    return 0
}

# zone_ptr_sync FORWARD_ZONE HOST IP [REVERSE_ZONE]
#   Ensures the reverse zone (explicit or derived from IP) has a PTR for
#   HOST.FORWARD_ZONE. No-op (rc 0) when the reverse zone is not registered.
#   PTR lines are replaced (not duplicated) and the serial bumped.
zone_ptr_sync() {
    local fwd_zone="$1" host="$2" ip="$3" rev_zone_arg="${4:-}"
    local rev_zone="" rev_file=""
    if [ -n "$rev_zone_arg" ]; then
        rev_zone="$rev_zone_arg"
        rev_file="$(zone_file_for "$rev_zone" 2>/dev/null || true)"
    else
        rev_zone="$(reverse_zone_for_ip "$ip")"
        rev_file="$(zone_file_for "$rev_zone" 2>/dev/null || true)"
        [ -n "$rev_file" ] || rev_file="$(reverse_file_for_ip "$ip")"
    fi
    # Only sync when the reverse zone is actually registered (never invent one).
    zone_file_for "$rev_zone" >/dev/null 2>&1 || return 0
    [ -n "$rev_file" ] && [ -f "$rev_file" ] || return 0

    local last_octet=""
    IFS='.' read -r _ _ _ last_octet <<< "$ip"
    backup_file "$rev_file"
    local rtmp=""
    make_tmp_for "$rev_file" rtmp || return 1
    cp "$rev_file" "$rtmp" || return 1
    # Drop any existing PTR line for this octet/name, then append fresh.
    # Escape the owner (wildcard/apex/multi-label) so "*" and dots match
    # literally rather than being read as regex metacharacters.
    local host_esc=""
    host_esc="$(_ere_escape "$host")"
    grep -vE "^[[:space:]]*${last_octet}[[:space:]]+IN[[:space:]]+PTR[[:space:]]+${host_esc}\.${fwd_zone}\." "$rtmp" > "${rtmp}.new" 2>/dev/null || cp "$rtmp" "${rtmp}.new"
    echo "${last_octet}    IN      PTR     ${host}.${fwd_zone}." >> "${rtmp}.new"
    mv -f "${rtmp}.new" "$rtmp" 2>/dev/null || true
    if command -v named-checkzone &> /dev/null; then
        named-checkzone "$rev_zone" "$rtmp" &> /dev/null || {
            log_warn "Reverse zone check failed for ${rev_zone}; PTR sync skipped."
            return 1
        }
    fi
    atomic_install "$rtmp" "$rev_file" || return 1
    _bump_zone_serial "$rev_file"
    fixup_zone_file "$rev_file"
    log_success "PTR synced: ${ip} -> ${host}.${fwd_zone}."
    return 0
}

# _zone_records_from_file FILE
#   Lists records from a zone DB file: "type<TAB>name<TAB>value".
#   Covers A, AAAA, CNAME, MX, TXT, SRV, PTR (value = RDATA rest of line).
_zone_records_from_file() {
    local zf="$1"
    [ -f "$zf" ] || return 0
    awk '
        /^[[:space:]]*[A-Za-z0-9_.-]+[[:space:]]+IN[[:space:]]+(A|AAAA|CNAME|MX|TXT|SRV)[[:space:]]+/ {
            t=$3; n=$1
            # RDATA: everything after the TYPE field.
            line=$0
            sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+IN[[:space:]]+(A|AAAA|CNAME|MX|TXT|SRV)[[:space:]]+/, "", line)
            print t "\t" n "\t" line; next
        }
        /^[[:space:]]*[0-9]+[[:space:]]+IN[[:space:]]+PTR[[:space:]]+/ {
            n=$1
            line=$0
            sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+IN[[:space:]]+PTR[[:space:]]+/, "", line)
            print "PTR\t" n "\t" line; next
        }
    ' "$zf" 2>/dev/null || true
    return 0
}

# --- Record-value validators (for prompt_validated) ---------------------------

# is_valid_fqdn_or_target: absolute or relative DNS target name.
# Accepts "host", "host.zone", "host.zone." forms; rejects spaces/semicolons.
is_valid_dns_target() {
    local t="$1"
    t="${t%.}"
    [ -n "$t" ] || return 1
    [[ "$t" =~ ^[A-Za-z0-9_]([A-Za-z0-9_.-]*[A-Za-z0-9_])?$ ]] || return 1
    case "$t" in *..*) return 1 ;; esac
    return 0
}

# MX RDATA: "<preference> <target>"
is_valid_mx_rdata() {
    local p="" target=""
    read -r p target <<< "$1"
    [[ "$p" =~ ^[0-9]+$ ]] || return 1
    [ "$p" -ge 0 ] 2>/dev/null && [ "$p" -le 65535 ] 2>/dev/null || return 1
    is_valid_dns_target "$target"
}

# SRV RDATA: "<priority> <weight> <port> <target>"
is_valid_srv_rdata() {
    local pri="" wgt="" port="" target="" extra=""
    read -r pri wgt port target extra <<< "$1"
    [ -z "${extra:-}" ] || return 1
    [[ "$pri" =~ ^[0-9]+$ ]] && [[ "$wgt" =~ ^[0-9]+$ ]] && [[ "$port" =~ ^[0-9]+$ ]] || return 1
    [ "$pri" -le 65535 ] 2>/dev/null && [ "$wgt" -le 65535 ] 2>/dev/null && [ "$port" -le 65535 ] 2>/dev/null || return 1
    is_valid_dns_target "$target"
}

# TXT RDATA: any non-empty text without a bare double-quote breakout risk.
# Quotes inside are escaped by the caller when writing; here we just
# require non-empty and no newline (read() already strips newlines).
is_valid_txt_rdata() {
    [ -n "$1" ] || return 1
    case "$1" in *'"'*) return 1 ;; esac
    return 0
}

# Ensure a trailing dot on a DNS target (for CNAME/MX/SRV/PTR RDATA).
ensure_fqdn_dot() {
    local t="$1"
    case "$t" in *. ) printf '%s' "$t" ;; *) printf '%s.' "$t" ;; esac
}

# _zone_remove_record FILE ZONE TYPE NAME
#   Rewrites FILE (via temp in same dir, caller installs) without the
#   NAME+TYPE line(s). Echoes the temp path. Caller must validate+install.
_zone_remove_to_tmp() {
    local zfile="$1" ztype="$2" zname="$3"
    local tmp="" zname_esc=""
    zname_esc="$(_ere_escape "$zname")"
    make_tmp_for "$zfile" tmp || return 1
    cp "$zfile" "$tmp" || return 1
    grep -vE "^[[:space:]]*${zname_esc}[[:space:]]+IN[[:space:]]+${ztype}[[:space:]]+" "$tmp" > "${tmp}.del" 2>/dev/null || cp "$tmp" "${tmp}.del"
    mv -f "${tmp}.del" "$tmp" 2>/dev/null || true
    printf '%s' "$tmp"
    return 0
}

# _zone_install_editedtmp TMP ZONE FILE
#   Validates TMP as ZONE, atomically installs over FILE, bumps serial,
#   fixups ownership. Returns 1 on validation/install failure.
_zone_install_editedtmp() {
    local tmp="$1" zone="$2" file="$3"
    if command -v named-checkzone &> /dev/null; then
        if ! named-checkzone "$zone" "$tmp" &> /dev/null; then
            log_error "Zone validation failed; no changes installed."
            return 1
        fi
    fi
    atomic_install "$tmp" "$file" || return 1
    _bump_zone_serial "$file"
    fixup_zone_file "$file"
    return 0
}

# manage_zones_bind9
#   Interactive manager for existing zones: list zones, show records,
#   add/remove A records (with PTR sync), and sync PTRs. Reuses the same
#   prompt/atomic/transaction machinery as zone creation.
manage_zones_bind9() {
    log_info "Managing existing BIND9 zones..."
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' at any prompt to abort.${RESET}\n"

    if ! command -v named &> /dev/null; then
        log_warn "BIND9 is not installed. Installing now..."
        install_bind9 || return 1
    fi
    ensure_named_local_file || return 1

    local zones_list=""
    zones_list="$(list_registered_zones)"
    if [ -z "$zones_list" ]; then
        log_warn "No zones are registered yet in ${NAMED_LOCAL_FILE}."
        log_info "Create one first with 'Setup Local LAN Zone' (menu 9)."
        return 0
    fi

    echo -e "${BOLD}  Registered zones:${RESET}"
    local idx=0 zname="" zfile=""
    local -a _znames=() _zfiles=()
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

    local choice=""
    if ! prompt_validated "  Select zone number [1-${#_znames[@]}, or 'c' to cancel]: " choice \
            is_positive_int "Invalid selection (enter a number from the list)." "" \
            "  Select zone number [1-${#_znames[@]}, or 'c' to cancel]: "; then
        return 0
    fi
    if [ "$choice" -lt 1 ] || [ "$choice" -gt "${#_znames[@]}" ]; then
        log_error "Invalid selection."
        return 1
    fi
    local sel_zone="${_znames[$((choice-1))]}"
    local sel_file="${_zfiles[$((choice-1))]}"
    [ -n "$sel_file" ] || sel_file="${ZONES_DB_DIR}/db.${sel_zone}"
    if [ ! -f "$sel_file" ]; then
        log_error "Zone file for '${sel_zone}' not found at ${sel_file}."
        return 1
    fi

    local action=""
    echo ""
    echo -e "${BOLD}  Zone '${sel_zone}' (${sel_file})${RESET}"
    echo "    1) List records"
    echo "    2) Add A record"
    echo "    3) Remove A record"
    echo "    4) Sync PTR records (from A records in this file)"
    if is_reverse_zone_name "$sel_zone"; then
        echo "    5) Remove PTR record"
    else
        echo "    5) Add AAAA record (IPv6)"
        echo "    6) Add CNAME record"
        echo "    7) Add MX record"
        echo "    8) Add TXT record"
        echo "    9) Add SRV record"
        echo "    10) Remove record (any type)"
    fi
    echo "    0) Cancel"
    local _act_max="4"
    if is_reverse_zone_name "$sel_zone"; then
        _act_max="5"
    else
        _act_max="10"
    fi
    if ! prompt_choice "  Choose action [0-${_act_max}, or 'c' to cancel]: " action; then
        return 0
    fi

    case "$action" in
        1)
            echo ""
            echo -e "${BOLD}  Records in ${sel_zone}:${RESET}"
            grep -E 'IN[[:space:]]+(A|AAAA|CNAME|MX|TXT|SRV|PTR|NS)[[:space:]]+' "$sel_file" 2>/dev/null || echo "    (none)"
            ;;
        2)
            if is_reverse_zone_name "$sel_zone"; then
                log_warn "Add-record is for forward zones. Use a forward zone, or sync PTRs from it."
                return 0
            fi
            txn_begin
            local new_host="" new_ip="" new_host_esc=""
            if ! prompt_validated "  Record owner (e.g. mail-01, *, @, _dmarc; or 'c' to cancel): " new_host \
                    is_valid_record_owner "Invalid owner. Allowed: hostname, '*' wildcard, '@' apex, _service label (_dmarc/_domainkey), or dotted multi-label; no spaces/quotes/semicolons."; then
                txn_abort_quiet
                return 0
            fi
            new_host_esc="$(_ere_escape "$new_host")"
            if ! prompt_validated "  IPv4 for ${new_host}.${sel_zone} (or 'c' to cancel): " new_ip \
                    is_valid_ipv4 "Invalid IPv4 address." "" "  IPv4 for ${new_host}.${sel_zone} (or 'c' to cancel): "; then
                txn_abort_quiet
                return 0
            fi
            backup_file "$sel_file"
            local ztmp=""
            make_tmp_for "$sel_file" ztmp || { txn_abort_quiet; return 1; }
            cp "$sel_file" "$ztmp" || { txn_abort_quiet; return 1; }
            # Replace any existing A line for this host, then append fresh.
            grep -vE "^[[:space:]]*${new_host_esc}[[:space:]]+IN[[:space:]]+A[[:space:]]+${new_ip}[[:space:]]*$" "$ztmp" > "${ztmp}.new" 2>/dev/null || cp "$ztmp" "${ztmp}.new"
            echo "${new_host}    IN      A       ${new_ip}" >> "${ztmp}.new"
            mv -f "${ztmp}.new" "$ztmp" 2>/dev/null || true
            if command -v named-checkzone &> /dev/null; then
                if ! named-checkzone "$sel_zone" "$ztmp" &> /dev/null; then
                    log_error "Zone validation failed; no changes installed."
                    txn_abort_quiet
                    return 1
                fi
            fi
            atomic_install "$ztmp" "$sel_file" || { txn_abort_quiet; return 1; }
            _bump_zone_serial "$sel_file"
            fixup_zone_file "$sel_file"
            log_success "Added A record: ${new_host}.${sel_zone} -> ${new_ip}"
            zone_ptr_sync "$sel_zone" "$new_host" "$new_ip" || true
            _reload_bind9_for_zones || { txn_abort_quiet; return 1; }
            txn_commit
            ;;
        3)
            if is_reverse_zone_name "$sel_zone"; then
                log_warn "Use option 5 to remove PTR records from a reverse zone."
                return 0
            fi
            txn_begin
            local del_host="" del_host_esc=""
            if ! prompt_validated "  Record owner to remove (e.g. web-01, *, @, _dmarc; or 'c' to cancel): " del_host \
                    is_valid_record_owner "Invalid owner. Allowed: hostname, '*' wildcard, '@' apex, _service label, or dotted multi-label; no spaces/quotes/semicolons."; then
                txn_abort_quiet
                return 0
            fi
            del_host_esc="$(_ere_escape "$del_host")"
            backup_file "$sel_file"
            local ztmp2=""
            make_tmp_for "$sel_file" ztmp2 || { txn_abort_quiet; return 1; }
            cp "$sel_file" "$ztmp2" || { txn_abort_quiet; return 1; }
            grep -vE "^[[:space:]]*${del_host_esc}[[:space:]]+IN[[:space:]]+A[[:space:]]+" "$ztmp2" > "${ztmp2}.del" 2>/dev/null || cp "$ztmp2" "${ztmp2}.del"
            if cmp -s "$ztmp2" "${ztmp2}.del"; then
                log_warn "No A record for '${del_host}' found in ${sel_zone}; nothing removed."
                txn_abort_quiet
                return 0
            fi
            mv -f "${ztmp2}.del" "$ztmp2" 2>/dev/null || true
            if command -v named-checkzone &> /dev/null; then
                if ! named-checkzone "$sel_zone" "$ztmp2" &> /dev/null; then
                    log_error "Zone validation failed; no changes installed."
                    txn_abort_quiet
                    return 1
                fi
            fi
            atomic_install "$ztmp2" "$sel_file" || { txn_abort_quiet; return 1; }
            _bump_zone_serial "$sel_file"
            fixup_zone_file "$sel_file"
            log_success "Removed A record for ${del_host}.${sel_zone}."
            _reload_bind9_for_zones || { txn_abort_quiet; return 1; }
            txn_commit
            ;;
        4)
            if is_reverse_zone_name "$sel_zone"; then
                log_warn "PTR sync runs from a forward zone (it reads A records)."
                return 0
            fi
            txn_begin
            local synced=0 _rtype="" _rname="" _rval=""
            while IFS=$'\t' read -r _rtype _rname _rval; do
                [ "$_rtype" = "A" ] || continue
                [ -n "$_rname" ] && [ -n "$_rval" ] || continue
                case "$_rname" in @) continue ;; esac
                if zone_ptr_sync "$sel_zone" "$_rname" "$_rval"; then
                    synced=$((synced+1))
                fi
            done <<< "$(_zone_records_from_file "$sel_file")"
            if [ "$synced" -gt 0 ]; then
                _reload_bind9_for_zones || { txn_abort_quiet; return 1; }
                log_success "PTR sync complete (${synced} record(s) processed)."
                txn_commit
            else
                log_warn "No PTRs synced (no matching reverse zone registered, or no A records)."
                txn_abort_quiet
            fi
            ;;
        5|6|7|8|9)
            # Action 5 means different things per zone kind (menu above):
            #   reverse zone -> 5 = Remove PTR record
            #   forward zone -> 5 = Add AAAA, 6 = CNAME, 7 = MX, 8 = TXT, 9 = SRV
            if is_reverse_zone_name "$sel_zone"; then
                if [ "$action" != "5" ]; then
                    log_warn "Reverse zones only support PTR removal (option 5)."
                    return 0
                fi
                txn_begin
                local del_octet=""
                if ! prompt_validated "  Last octet to remove (0-255, or 'c' to cancel): " del_octet \
                        is_valid_octet "Invalid octet (0-255 expected)."; then
                    txn_abort_quiet
                    return 0
                fi
                backup_file "$sel_file"
                local rtmp2=""
                make_tmp_for "$sel_file" rtmp2 || { txn_abort_quiet; return 1; }
                cp "$sel_file" "$rtmp2" || { txn_abort_quiet; return 1; }
                grep -vE "^[[:space:]]*${del_octet}[[:space:]]+IN[[:space:]]+PTR[[:space:]]+" "$rtmp2" > "${rtmp2}.del" 2>/dev/null || cp "$rtmp2" "${rtmp2}.del"
                if cmp -s "$rtmp2" "${rtmp2}.del"; then
                    log_warn "No PTR record for octet ${del_octet} found; nothing removed."
                    txn_abort_quiet
                    return 0
                fi
                mv -f "${rtmp2}.del" "$rtmp2" 2>/dev/null || true
                if command -v named-checkzone &> /dev/null; then
                    if ! named-checkzone "$sel_zone" "$rtmp2" &> /dev/null; then
                        log_error "Zone validation failed; no changes installed."
                        txn_abort_quiet
                        return 1
                    fi
                fi
                atomic_install "$rtmp2" "$sel_file" || { txn_abort_quiet; return 1; }
                _bump_zone_serial "$sel_file"
                fixup_zone_file "$sel_file"
                log_success "Removed PTR record for octet ${del_octet}."
                _reload_bind9_for_zones || { txn_abort_quiet; return 1; }
                txn_commit
                return 0
            fi
            # --- Forward zone: Add AAAA / CNAME / MX / TXT / SRV ---
            txn_begin
            local rtype="" rhost="" rvalue="" rprompt="" rvalidator="" rerr=""
            case "$action" in
                5) rtype="AAAA";  rprompt="IPv6 address";        rvalidator="is_valid_ipv6";     rerr="Invalid IPv6 address." ;;
                6) rtype="CNAME"; rprompt="Target hostname";     rvalidator="is_valid_dns_target"; rerr="Invalid target name." ;;
                7) rtype="MX";    rprompt="MX value (pref target, e.g. 10 mail.lks.local)"; rvalidator="is_valid_mx_rdata"; rerr="Invalid MX value (expected '<preference> <target>')." ;;
                8) rtype="TXT";   rprompt="TXT text";            rvalidator="is_valid_txt_rdata"; rerr="Invalid TXT text (non-empty, no internal double-quotes)." ;;
                9) rtype="SRV";   rprompt="SRV value (priority weight port target)"; rvalidator="is_valid_srv_rdata"; rerr="Invalid SRV value (expected '<priority> <weight> <port> <target>')." ;;
            esac
            local _host_validator="is_valid_record_owner" _host_err="Invalid record owner. Allowed: hostname, '*' wildcard, '@' apex, _service label (_dmarc/_domainkey), or dotted multi-label; no spaces/quotes/semicolons."
            local _host_prompt="  Record owner (e.g. web-01, *, @, _dmarc, default._domainkey; or 'c' to cancel): "
            if [ "$rtype" = "SRV" ]; then
                _host_validator="is_valid_srv_owner"
                _host_err="Invalid SRV owner (e.g. _sip._tcp)."
                _host_prompt="  SRV owner (e.g. _sip._tcp, or 'c' to cancel): "
            fi
            if ! prompt_validated "$_host_prompt" rhost \
                    "$_host_validator" "$_host_err"; then
                txn_abort_quiet
                return 0
            fi
            # Escape the owner for literal use in the exclusivity greps
            # (wildcard "*" / dotted service names are regex metacharacters).
            local rhost_esc=""
            rhost_esc="$(_ere_escape "$rhost")"
            # CNAME exclusivity: a name with other data cannot also be a CNAME
            # (and vice versa). Warn early; named-checkzone is the backstop.
            if [ "$rtype" = "CNAME" ] && grep -qE "^[[:space:]]*${rhost_esc}[[:space:]]+IN[[:space:]]+(A|AAAA|MX|TXT|SRV)[[:space:]]+" "$sel_file" 2>/dev/null; then
                log_warn "'${rhost}' already has other record types; a CNAME cannot coexist with them."
                txn_abort_quiet
                return 0
            fi
            if [ "$rtype" != "CNAME" ] && grep -qE "^[[:space:]]*${rhost_esc}[[:space:]]+IN[[:space:]]+CNAME[[:space:]]+" "$sel_file" 2>/dev/null; then
                log_warn "'${rhost}' is a CNAME alias; remove it before adding ${rtype} records."
                txn_abort_quiet
                return 0
            fi
            if ! prompt_validated "  ${rprompt} for ${rhost}.${sel_zone} (or 'c' to cancel): " rvalue \
                    "$rvalidator" "$rerr" "" "  ${rprompt} for ${rhost}.${sel_zone} (or 'c' to cancel): "; then
                txn_abort_quiet
                return 0
            fi
            # Normalize RDATA targets to absolute (trailing dot) where apt.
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
                    rdata="\"${rvalue}\""
                    ;;
            esac
            backup_file "$sel_file"
            local rtmp3=""
            make_tmp_for "$sel_file" rtmp3 || { txn_abort_quiet; return 1; }
            cp "$sel_file" "$rtmp3" || { txn_abort_quiet; return 1; }
            printf '%s    IN      %s       %s\n' "$rhost" "$rtype" "$rdata" >> "$rtmp3"
            if ! _zone_install_editedtmp "$rtmp3" "$sel_zone" "$sel_file"; then
                txn_abort_quiet
                return 1
            fi
            log_success "Added ${rtype} record: ${rhost}.${sel_zone} -> ${rdata}"
            _reload_bind9_for_zones || { txn_abort_quiet; return 1; }
            txn_commit
            ;;
        10)
            # --- Remove record (any type) ---
            if is_reverse_zone_name "$sel_zone"; then
                log_warn "Use option 5 to remove PTR records from a reverse zone."
                return 0
            fi
            txn_begin
            local gtype="" gname=""
            if ! prompt_value "  Record type to remove (A/AAAA/CNAME/MX/TXT/SRV, or 'c' to cancel): " gtype; then
                txn_abort_quiet
                return 0
            fi
            gtype="$(printf '%s' "$gtype" | tr '[:lower:]' '[:upper:]')"
            case "$gtype" in
                A|AAAA|CNAME|MX|TXT|SRV) ;;
                *)
                    log_error "Invalid type '${gtype}' (expected A, AAAA, CNAME, MX, TXT or SRV)."
                    txn_abort_quiet
                    return 1
                    ;;
            esac
            if ! prompt_validated "  Record owner to remove ${gtype} from (e.g. web-01, *, @, _dmarc; or 'c' to cancel): " gname \
                    is_valid_record_owner "Invalid owner. Allowed: hostname, '*' wildcard, '@' apex, _service label, or dotted multi-label; no spaces/quotes/semicolons."; then
                txn_abort_quiet
                return 0
            fi
            backup_file "$sel_file"
            local gtmp=""
            gtmp="$(_zone_remove_to_tmp "$sel_file" "$gtype" "$gname")" || { txn_abort_quiet; return 1; }
            # _zone_remove_to_tmp used $(...) so TMP not registered in parent;
            # register now for EXIT-trap cleanup if install doesn't happen.
            _owned_tmp_files+=("$gtmp")
            if cmp -s "$sel_file" "$gtmp"; then
                log_warn "No ${gtype} record for '${gname}' found in ${sel_zone}; nothing removed."
                txn_abort_quiet
                return 0
            fi
            if ! _zone_install_editedtmp "$gtmp" "$sel_zone" "$sel_file"; then
                txn_abort_quiet
                return 1
            fi
            log_success "Removed ${gtype} record for ${gname}.${sel_zone}."
            _reload_bind9_for_zones || { txn_abort_quiet; return 1; }
            txn_commit
            ;;
        0|"")
            log_info "Zone management cancelled."
            ;;
        *)
            log_error "Invalid choice: ${action}"
            return 1
            ;;
    esac
    return 0
}

# Positive-integer validator for menu selections (used via prompt_validated).
is_positive_int() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] 2>/dev/null
}

# SRV owner validator: allows service labels like "_sip._tcp".
is_valid_srv_owner() {
    local h="$1"
    [ -n "$h" ] || return 1
    case "$h" in *' '*|*';'*|*'@'*) return 1 ;; esac
    [[ "$h" =~ ^_?[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\._[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]] || return 1
    return 0
}

# Octet validator 0-255 (used via prompt_validated).
is_valid_octet() {
    [[ "$1" =~ ^[0-9]{1,3}$ ]] && [ "$1" -ge 0 ] 2>/dev/null && [ "$1" -le 255 ] 2>/dev/null
}

# setup_reverse_zone_bind9
#   Standalone reverse (PTR) zone creator for an existing subnet, mirroring
#   the forward-zone flow: register in named.conf.local, build the DB file
#   atomically, validate, reload. Optionally seeds PTRs from a forward zone.
setup_reverse_zone_bind9() {
    log_info "Configuring Reverse (PTR) Zone (BIND9)..."
    echo -e "  ${DIM}Tip: Type 'c' or 'cancel' at any prompt to abort.${RESET}\n"
    txn_begin

    if ! command -v named &> /dev/null; then
        log_warn "BIND9 is not installed. Installing now..."
        install_bind9 || { txn_abort_quiet; return 1; }
    fi
    ensure_named_local_file || { txn_abort_quiet; return 1; }

    # --- Ask subnet: accept a host IP (derive /24) or an explicit network.
    local net_input=""
    if ! prompt_value "  Enter a host IP in the subnet (e.g. 192.168.10.1), network 192.168.10.0/24, or 'c' to cancel: " net_input; then
        log_warn "Reverse zone setup cancelled."
        txn_abort_quiet
        return 0
    fi
    local o1="" o2="" o3="" o4="" base_ip=""
    if [[ "$net_input" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)/24$ ]]; then
        o1="${BASH_REMATCH[1]}"; o2="${BASH_REMATCH[2]}"; o3="${BASH_REMATCH[3]}"; o4="${BASH_REMATCH[4]}"
        base_ip="${o1}.${o2}.${o3}.0"
        if [ "$o4" != "0" ]; then
            log_warn "Network address should end in .0; using ${o1}.${o2}.${o3}.0/24 anyway."
        fi
    elif is_valid_ipv4 "$net_input"; then
        base_ip="$net_input"
        IFS='.' read -r o1 o2 o3 o4 <<< "$base_ip"
    else
        log_error "Invalid input '${net_input}' (expected IPv4 host or x.x.x.0/24 network)."
        txn_abort_quiet
        return 1
    fi
    # All octets must be ≤255 (network form skips is_valid_ipv4).
    local _o=""
    for _o in "$o1" "$o2" "$o3"; do
        if ! is_valid_octet "$_o"; then
            log_error "Invalid octet '${_o}' in '${net_input}'."
            txn_abort_quiet
            return 1
        fi
    done
    local reverse_zone="${o3}.${o2}.${o1}.in-addr.arpa"
    local reverse_file="${ZONES_DB_DIR}/db.${o1}.${o2}.${o3}"

    # SOA identity: prefer an existing forward zone's NS/admin if derivable,
    # otherwise ask (defaults mirror setup_local_zone_bind9).
    local fwd_guess=""
    if [ -n "${ZONES_DB_DIR:-}" ] && [ -d "$ZONES_DB_DIR" ]; then
        local _cand="" _base=""
        for _cand in "$ZONES_DB_DIR"/db.*; do
            [ -f "$_cand" ] || continue
            _base="$(basename "$_cand" | sed 's/^db\.//')"
            case "$_base" in *in-addr*|*[0-9]) continue ;; esac
            # Skip reverse-style names (pure dotted-quad suffixes like 192.168.10).
            if [[ "$_base" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                continue
            fi
            # Prefer a registered forward zone when one is known.
            if zone_file_for "$_base" >/dev/null 2>&1; then
                fwd_guess="$_base"
                break
            fi
            [ -z "$fwd_guess" ] && fwd_guess="$_base"
        done
    fi
    local ns_host="" admin_email=""
    if ! prompt_value "  Primary NS hostname short name [default: ns1, or 'c' to cancel]: " ns_host; then
        log_warn "Reverse zone setup cancelled."
        txn_abort_quiet
        return 0
    fi
    [ -z "$ns_host" ] && ns_host="ns1"
    while ! is_valid_hostname_label "$ns_host"; do
        log_error "Invalid hostname label (letters/digits/hyphens only, no dots or spaces)."
        if ! prompt_value "  Primary NS hostname short name [default: ns1, or 'c' to cancel]: " ns_host; then
            log_warn "Reverse zone setup cancelled."
            txn_abort_quiet
            return 0
        fi
        [ -z "$ns_host" ] && ns_host="ns1"
    done

    local fwd_zone_prompt=""
    if [ -n "$fwd_guess" ]; then
        fwd_zone_prompt="  Forward zone for PTR targets [default: ${fwd_guess}, or 'c' to cancel]: "
    else
        fwd_zone_prompt="  Forward zone for PTR targets (e.g. lks.local, or 'c' to cancel): "
    fi
    local fwd_zone=""
    if ! prompt_value "$fwd_zone_prompt" fwd_zone; then
        log_warn "Reverse zone setup cancelled."
        txn_abort_quiet
        return 0
    fi
    [ -z "$fwd_zone" ] && fwd_zone="$fwd_guess"
    if ! is_valid_zone_name "$fwd_zone"; then
        log_error "Invalid forward zone name '${fwd_zone}'."
        txn_abort_quiet
        return 1
    fi
    fwd_zone="${fwd_zone%.}"

    if ! prompt_value "  Admin email for SOA [default: admin@${fwd_zone}, or 'c' to cancel]: " admin_email; then
        log_warn "Reverse zone setup cancelled."
        txn_abort_quiet
        return 0
    fi
    [ -z "$admin_email" ] && admin_email="admin.${fwd_zone}"
    local admin_email_soa="${admin_email/@/.}"
    local ns_fqdn="${ns_host}.${fwd_zone}."

    mkdir -p "$ZONES_DB_DIR"

    # --- Register reverse zone (atomically), replacing any existing block.
    backup_file "$NAMED_LOCAL_FILE"
    local rtmp=""
    make_tmp_for "$NAMED_LOCAL_FILE" rtmp || { txn_abort_quiet; return 1; }
    cp "$NAMED_LOCAL_FILE" "$rtmp" || { txn_abort_quiet; return 1; }
    # Brace-counting removal (see setup_local_zone_bind9): a `.*?\};`
    # regex would stop at `allow-update { none; };` and strand a `}`.
    if command -v python3 &> /dev/null; then
        python3 - "$rtmp" "$reverse_zone" <<'PYEOF'
import re, sys
path, zone = sys.argv[1], sys.argv[2]
with open(path) as f:
    lines = f.readlines()
out = []
i = 0
pat = re.compile(r'^\s*zone\s+"' + re.escape(zone) + r'"\s*\{')
while i < len(lines):
    if pat.search(lines[i]):
        depth = 0
        started = False
        while i < len(lines):
            for ch in lines[i]:
                if ch == '{':
                    depth += 1
                    started = True
                elif ch == '}':
                    depth -= 1
            i += 1
            if started and depth <= 0:
                break
        continue
    out.append(lines[i])
    i += 1
with open(path, 'w') as f:
    f.writelines(out)
PYEOF
    fi
    cat <<EOF >> "$rtmp"

// Reverse zone for ${o1}.${o2}.${o3}.0/24 - added by dns-setup.sh
zone "${reverse_zone}" {
    type master;
    file "${reverse_file}";
    allow-update { none; };
};
EOF
    if ! atomic_install "$rtmp" "$NAMED_LOCAL_FILE"; then
        txn_abort_quiet
        return 1
    fi
    log_success "Registered reverse zone '${reverse_zone}' in ${NAMED_LOCAL_FILE}."

    # --- Build reverse zone DB (atomically). Seed PTRs from the forward
    # zone file when it exists (best effort), else start with just NS.
    local fwd_file=""
    fwd_file="$(zone_file_for "$fwd_zone" 2>/dev/null || true)"
    [ -f "$fwd_file" ] || fwd_file="${ZONES_DB_DIR}/db.${fwd_zone}"
    backup_file "$reverse_file"
    local rev_tmp=""
    make_tmp_for "$reverse_file" rev_tmp || { txn_abort_quiet; return 1; }
    local rev_serial=""
    rev_serial="$(new_zone_serial)"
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
            # Seed PTRs for A records whose IP falls in this /24.
            while IFS=$'\t' read -r _rt _rn _rv; do
                [ "$_rt" = "A" ] || continue
                [ -n "$_rn" ] && [ -n "$_rv" ] || continue
                case "$_rn" in @) continue ;; esac
                is_valid_ipv4 "$_rv" || continue
                local _a="" _b="" _c="" _d=""
                IFS='.' read -r _a _b _c _d <<< "$_rv"
                if [ "$_a" = "$o1" ] && [ "$_b" = "$o2" ] && [ "$_c" = "$o3" ]; then
                    echo "${_d}    IN      PTR     ${_rn}.${fwd_zone}."
                fi
            done <<< "$(_zone_records_from_file "$fwd_file")"
        fi
    } > "$rev_tmp"

    if command -v named-checkzone &> /dev/null; then
        local rev_check_out=""
        if rev_check_out="$(named-checkzone "$reverse_zone" "$rev_tmp" 2>&1)"; then
            log_success "Reverse zone file syntax OK."
        else
            log_error "Reverse zone syntax check failed; live reverse file unchanged:"
            echo "$rev_check_out" | sed 's/^/    /'
            txn_abort_quiet
            return 1
        fi
    fi
    if ! atomic_install "$rev_tmp" "$reverse_file"; then
        txn_abort_quiet
        return 1
    fi
    fixup_zone_file "$reverse_file"
    log_success "Created reverse zone file ${reverse_file}."

    # --- Validate & reload ---
    log_info "Validating BIND9 configuration with named-checkconf..."
    if command -v named-checkconf &> /dev/null; then
        if ! named-checkconf; then
            log_error "BIND9 configuration validation failed! Check ${NAMED_LOCAL_FILE} and ${reverse_file} manually."
            txn_abort_quiet
            return 1
        fi
        log_success "Configuration syntax verified successfully."
    fi
    log_info "Reloading ${BIND_SERVICE}..."
    systemctl reload "$BIND_SERVICE" 2>/dev/null || systemctl restart "$BIND_SERVICE" 2>/dev/null || true
    if systemctl is-active --quiet "$BIND_SERVICE"; then
        log_success "Reverse zone '${reverse_zone}' is now active on BIND9 (${BIND_SERVICE})."
        offer_open_firewall_port53
        txn_commit
        return 0
    fi
    log_error "BIND9 failed to reload/restart. Run 'journalctl -u ${BIND_SERVICE} -n 30' for details."
    txn_abort_quiet
    return 1
}

print_usage() {
    echo "Usage: $0 [OPTION] [--log[=PATH]]"
    echo ""
    echo "Options:"
    echo "  --internet-resolve   Configure Internet Resolve-Only forwarder"
    echo "  --local-zone         Configure Local LAN DNS Zone (BIND9)"
    echo "  --manage-zones       List/add/remove records in existing zones (+PTR sync)"
    echo "  --reverse-zone       Create a standalone reverse (PTR) zone"
    echo "  --status             View DNS services status & port 53 listeners"
    echo "  --config             Show current configuration already made"
    echo "  --test               Test local DNS resolution"
    echo "  --rollback           Restore previous DNS configuration"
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
    local arg="${1:-}"
    local log_arg=""

    # --- Extract bare --log / --log=PATH wherever it appears (any position).
    # It is an add-on modifier, not a mode: the mode flag (if any) still
    # decides what runs, exactly as before.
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
        arg=""
    fi

    # Apply logging FIRST so even early errors land in the file.
    # --log without a value means the default path; env var acts as default.
    if [ -n "$log_arg" ]; then
        enable_logging "$log_arg" 0
    elif [ -n "${LOG_FILE:-}" ]; then
        enable_logging "$LOG_FILE" 0
    fi

    # Help / version must work without root/detection side effects.
    if [ "$arg" = "--help" ] || [ "$arg" = "-h" ]; then
        print_banner
        print_usage
        exit 0
    fi
    if [ "$arg" = "--version" ] || [ "$arg" = "-V" ]; then
        print_version
        exit 0
    fi

    # Reject unknown flags instead of silently falling into the menu.
    case "$arg" in
        ""|--internet-resolve|--local-zone|--manage-zones|--reverse-zone|--status|--config|--test|--rollback)
            ;;
        -*)
            log_error "Unknown option: ${arg}"
            print_usage >&2
            exit 1
            ;;
        *)
            # Non-flag argument: treat as unknown (flags are the only CLI mode).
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
            exit 0
            ;;
        --status)
            print_banner
            show_status_config basic
            exit 0
            ;;
        --config)
            print_banner
            show_status_config full
            exit 0
            ;;
        --test)
            print_banner
            test_dns_resolution
            exit 0
            ;;
        --rollback)
            print_banner
            rollback_config
            exit 0
            ;;
        --local-zone)
            print_banner
            setup_local_zone_bind9
            exit 0
            ;;
        --manage-zones)
            print_banner
            manage_zones_bind9
            exit 0
            ;;
        --reverse-zone)
            print_banner
            setup_reverse_zone_bind9
            exit 0
            ;;
    esac

    # Interactive Menu Loop
    while true; do
        clear 2>/dev/null || true
        print_banner
        print_separator
        echo -e "${BOLD}  Available Actions:${RESET}"
        echo "    1) Install DNSMASQ"
        echo "    2) Install BIND9"
        echo "    3) Configure Internet Resolve-Only Mode (Forwarder)"
        echo "    4) Test Local DNS Resolution (127.0.0.1)"
        echo "    5) View DNS Services Status & Port 53 Listeners"
        echo "    6) Restore / Rollback Configuration"
        echo "    7) Show BIND9 Status"
        echo "    8) Show DNSMASQ Status"
        echo "    9) Setup Local LAN Zone (BIND9)"
        echo "    10) Show Current Configuration"
        echo "    11) Manage Existing Zones (records / PTR sync)"
        echo "    12) Create Reverse Zone (PTR)"
        echo "    0) Exit / Cancel"
        print_separator

        # EOF (piped input exhausted / Ctrl-D) exits cleanly instead of
        # tripping set -e on the failed read.
        if ! read -p "  Choose an option [0-12, or 'c' to exit]: " option; then
            echo ""
            log_info "Exiting DNS Setup Tool. Goodbye!"
            exit 0
        fi

        # Every action is guarded with || true: under set -e, a bare
        # failing call (return 1) would terminate the script and drop
        # the user back to the shell instead of returning to this menu.
        # The functions already log their own errors; the menu must
        # always continue to the "Press Enter" prompt below.
        case "$option" in
            1)
                print_separator
                install_dnsmasq || true
                ;;
            2)
                print_separator
                install_bind9 || true
                ;;
            3)
                configure_internet_resolve_mode || true
                ;;
            4)
                test_dns_resolution || true
                ;;
            5)
                show_status_config basic || true
                ;;
            6)
                rollback_config || true
                ;;
            7)
                bind9_status || true
                ;;
            8)
                dnsmasq_status || true
                ;;
            9)
                setup_local_zone_bind9 || true
                ;;
            10)
                show_status_config full || true
                ;;
            11)
                manage_zones_bind9 || true
                ;;
            12)
                setup_reverse_zone_bind9 || true
                ;;
            0|c|C|cancel|CANCEL|q|Q|quit|QUIT|exit|EXIT)
                echo ""
                log_info "Exiting DNS Setup Tool. Goodbye!"
                exit 0
                ;;
            *)
                log_error "Invalid option: ${option}"
                ;;
        esac

        echo ""
        if ! read -p "  Press [Enter] to continue (or 'c' to exit)..." cont_choice; then
            echo ""
            log_info "Exiting DNS Setup Tool. Goodbye!"
            exit 0
        fi
        if is_cancel "$cont_choice"; then
            echo ""
            log_info "Exiting DNS Setup Tool. Goodbye!"
            exit 0
        fi
    done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi