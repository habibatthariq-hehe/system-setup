#!/usr/bin/env bash
# ==============================================================================
# firewall.sh - Interactive Linux Firewall & NAT Management CLI
# Version     : 2.0.0
# Supported OS: Debian family, Red Hat family, and openSUSE/SUSE family
# Backends    : iptables (primary rule editor), nftables, firewalld, ufw
# Scope       : IPv4 rule management (iptables) + snapshot/rollback (iptables/nft)
# Features    : Distro/Init/Backend Auto-Detection, Conflict Management,
#               Tables & Custom Chains, Guided Interactive Rule Builder,
#               NAT/DNAT/SNAT/Masquerade/Port Forwarding/REDIRECT,
#               Default Policy/Flush/Reset with SSH Lockout Guard & 60s Timer,
#               SHA-256 Verified Snapshots & Safe Rollback, Distro Persistence,
#               Mutation Locking (flock), Audit Logging, Terminal Sanitization,
#               Double Ctrl+C Interrupt Protection & Cancel Anywhere
# Requires    : Bash 4.0+, root privileges (sudo) unless using --dry-run
# ==============================================================================

set -uo pipefail
umask 027

# ------------------------------------------------------------------------------
# Security Environment Hardening
# ------------------------------------------------------------------------------
unset CDPATH ENV BASH_ENV GLOBIGNORE LD_PRELOAD LD_LIBRARY_PATH \
      PYTHONPATH PYTHONSTARTUP PYTHONHOME PERL5OPT RUBYOPT TMPDIR 2>/dev/null || true
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
IFS=$' \t\n'
hash -r 2>/dev/null || true

# ------------------------------------------------------------------------------
# Bash Version Check
# ------------------------------------------------------------------------------
check_bash_version() {
    if ((BASH_VERSINFO[0] < 4)); then
        printf 'Error: This script requires Bash 4.0 or newer (found %s).\n' "${BASH_VERSION:-unknown}" >&2
        exit 1
    fi
}

# ------------------------------------------------------------------------------
# UI Colors, Borders & Formatting
# ------------------------------------------------------------------------------
if [[ -t 1 ]]; then
    RED=$'\033[0;31m'
    GREEN=$'\033[0;32m'
    YELLOW=$'\033[1;33m'
    BLUE=$'\033[0;34m'
    CYAN=$'\033[0;36m'
    BOLD=$'\033[1m'
    DIM=$'\033[2m'
    RESET=$'\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; BOLD=''; DIM=''; RESET=''
fi

readonly BANNER_WIDTH=69
if [[ "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" == *[Uu][Tt][Ff]*8* ]]; then
    BOX_TL='╔'; BOX_TR='╗'; BOX_BL='╚'; BOX_BR='╝'; BOX_H='═'; BOX_V='║'; SEP_CH='─'
else
    BOX_TL='+'; BOX_TR='+'; BOX_BL='+'; BOX_BR='+'; BOX_H='='; BOX_V='|'; SEP_CH='-'
fi

# ------------------------------------------------------------------------------
# Global Constants & Paths (supports explicit env overrides for testing)
# ------------------------------------------------------------------------------
readonly SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_VERSION="2.0.0"
readonly BACKUP_DIR="${FW_BACKUP_DIR:-/etc/firewall-backup}"
readonly AUDIT_LOG_PATH="${FW_AUDIT_LOG:-/var/log/firewall-script.log}"
readonly MUTATION_LOCK_PATH="${FW_LOCK_PATH:-/run/lock/firewall-script.lock}"
readonly LOCK_DIR_FALLBACK="${BACKUP_DIR}/.mutation.lock.d"
INTERRUPT_WINDOW="${FW_INTERRUPT_WINDOW:-5}"
readonly AUTO_ROLLBACK_SECONDS=60

# ------------------------------------------------------------------------------
# Runtime State
# ------------------------------------------------------------------------------
DRY_RUN=false
FORCE_MODE=false
ACTION=""
DISTRO_FAMILY="unknown"
DISTRO_ID="unknown"
DISTRO_NAME="Unknown Linux"
OS_ID=""
OS_ID_LIKE=""
INIT_SYSTEM="non-systemd"
ACTIVE_BACKEND=""
IPTABLES_VARIANT="n/a"
DETECTED_BACKENDS=()
HAS_IPTABLES=false
HAS_NFT=false
HAS_FIREWALLD=false
HAS_UFW=false
ACT_IPTABLES=false
ACT_NFT=false
ACT_FIREWALLD=false
ACT_UFW=false

# Interrupt, transaction & lock state
INTERRUPT_ARMED=0
INTERRUPT_ARMED_AT=0
INTERRUPT_FIRST_SIGNAL=""
TX_ACTIVE=0
TX_SNAPSHOT=""
MUTATION_ACTIVE=0
MUTATION_LOCK_MODE=""
MUTATION_LOCK_DEPTH=0
LOG_SYMLINK_WARNED=false
FLOCK_WARNED=false
SNAPSHOT_FILES=()

# Shared buffer for guided rule builder arguments (avoids local -n for Bash 4.0-4.2)
RULE_ARGS=()

# ------------------------------------------------------------------------------
# Sanitization, Audit Logging & Aligned Log Output
# ------------------------------------------------------------------------------
sanitize_terminal_text() {
    local input="${1-}"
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
    local action="${1:-INFO}"
    local detail="${2:-}"
    local log_dir actor ts safe_action safe_detail

    # Never write audit logs during --dry-run
    [[ "$DRY_RUN" == true ]] && return 0

    log_dir="$(dirname "$AUDIT_LOG_PATH")"
    if [[ -L "$log_dir" || -L "$AUDIT_LOG_PATH" ]]; then
        if [[ "$LOG_SYMLINK_WARNED" == false ]]; then
            LOG_SYMLINK_WARNED=true
            printf '  %s[WARN]%s    %s\n' "${YELLOW}${BOLD}" "${RESET}" \
                "Security warning: audit log path or parent is a symlink (${AUDIT_LOG_PATH}); logging disabled." >&2
        fi
        return 1
    fi

    [[ -d "$log_dir" ]] || mkdir -p -- "$log_dir" 2>/dev/null || return 1
    actor="$(sanitize_terminal_text "${SUDO_USER:-$(id -un 2>/dev/null || echo root)}")"
    [[ -z "$actor" ]] && actor="root"
    safe_action="$(sanitize_terminal_text "$action")"
    safe_detail="$(sanitize_terminal_text "$detail")"
    ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo "unknown-time")"

    (
        umask 077
        printf '%s pid=%s actor=%s uid=%s action=%s detail="%s"\n' \
            "$ts" "$$" "$actor" "${EUID:-unknown}" "$safe_action" "$safe_detail" >> "$AUDIT_LOG_PATH"
    ) 2>/dev/null || return 1

    chmod 600 -- "$AUDIT_LOG_PATH" 2>/dev/null || true
    chown root:root -- "$AUDIT_LOG_PATH" 2>/dev/null || true
    return 0
}

log_info() {
    local clean
    clean="$(sanitize_terminal_text "$*")"
    printf '  %s[INFO]%s    %s\n' "${BLUE}${BOLD}" "${RESET}" "$clean"
    audit_log "INFO" "$clean" || true
}

log_success() {
    local clean
    clean="$(sanitize_terminal_text "$*")"
    printf '  %s[OK]%s      %s\n' "${GREEN}${BOLD}" "${RESET}" "$clean"
    audit_log "OK" "$clean" || true
}

log_warn() {
    local clean
    clean="$(sanitize_terminal_text "$*")"
    printf '  %s[WARN]%s    %s\n' "${YELLOW}${BOLD}" "${RESET}" "$clean"
    audit_log "WARN" "$clean" || true
}

log_error() {
    local clean
    clean="$(sanitize_terminal_text "$*")"
    printf '  %s[ERROR]%s   %s\n' "${RED}${BOLD}" "${RESET}" "$clean" >&2
    audit_log "ERROR" "$clean" || true
}

log_dryrun() {
    local clean
    clean="$(sanitize_terminal_text "$*")"
    printf '  %s[DRY-RUN]%s %s\n' "${YELLOW}${BOLD}" "${RESET}" "$clean"
}

# ------------------------------------------------------------------------------
# Path Validation & SHA-256 Hashing
# ------------------------------------------------------------------------------
validate_safe_abs_path() {
    local label="$1" path="$2"
    if [[ -z "$path" ]]; then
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
    parent="$(dirname "$path")"
    if [[ -L "$path" ]]; then
        log_error "Security error: ${label} cannot be a symlink (${path})."
        return 1
    fi
    if [[ -L "$parent" ]]; then
        log_error "Security error: parent directory of ${label} cannot be a symlink (${parent})."
        return 1
    fi
    return 0
}

validate_runtime_paths() {
    validate_safe_abs_path "BACKUP_DIR" "$BACKUP_DIR" || exit 1
    validate_safe_abs_path "AUDIT_LOG_PATH" "$AUDIT_LOG_PATH" || exit 1
    validate_safe_abs_path "MUTATION_LOCK_PATH" "$MUTATION_LOCK_PATH" || exit 1

    if [[ "$DRY_RUN" == false ]]; then
        check_path_symlink_safety "BACKUP_DIR" "$BACKUP_DIR" || exit 1
        check_path_symlink_safety "AUDIT_LOG_PATH" "$AUDIT_LOG_PATH" || exit 1
        check_path_symlink_safety "MUTATION_LOCK_PATH" "$MUTATION_LOCK_PATH" || exit 1
    fi

    if ! [[ "$INTERRUPT_WINDOW" =~ ^[0-9]+$ ]] || (( 10#$INTERRUPT_WINDOW < 1 || 10#$INTERRUPT_WINDOW > 60 )); then
        log_warn "Invalid FW_INTERRUPT_WINDOW; using default (5s)."
        INTERRUPT_WINDOW=5
    else
        INTERRUPT_WINDOW=$((10#$INTERRUPT_WINDOW))
    fi
}

compute_sha256() {
    local file="$1"
    [[ -f "$file" && ! -L "$file" ]] || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -- "$file" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$file" 2>/dev/null | awk '{print $NF}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        return 1
    fi
}

# ------------------------------------------------------------------------------
# UI Layout Helpers (Banner, Separator, Status Bar, Clear & Safe Input)
# ------------------------------------------------------------------------------
repeat_char() {
    local ch="$1" count="$2" out="" i
    for ((i = 0; i < count; i++)); do
        out+="$ch"
    done
    printf '%s' "$out"
}

clear_screen() {
    if [[ -t 1 ]]; then
        clear 2>/dev/null || printf '\033[2J\033[H'
    fi
}

print_separator() {
    local line
    line="$(repeat_char "$SEP_CH" "$BANNER_WIDTH")"
    printf '%s\n' "${DIM}${line}${RESET}"
}

print_banner() {
    local title
    title="$(sanitize_terminal_text "${1:-LINUX FIREWALL MANAGER v${SCRIPT_VERSION}}")"
    local subtitle
    subtitle="$(sanitize_terminal_text "${2:-}")"
    local inner=$((BANNER_WIDTH - 2))
    local border
    border="$(repeat_char "$BOX_H" "$inner")"

    ((${#title} > inner - 2)) && title="${title:0:$((inner - 5))}..."
    ((${#subtitle} > inner - 2)) && subtitle="${subtitle:0:$((inner - 5))}..."

    local pad_l pad_r
    pad_l=$(((inner - ${#title}) / 2))
    pad_r=$((inner - ${#title} - pad_l))

    printf '%s\n' "${CYAN}${BOLD}${BOX_TL}${border}${BOX_TR}${RESET}"
    printf '%s%*s%s%*s%s\n' "${CYAN}${BOLD}${BOX_V}" "$pad_l" "" "$title" "$pad_r" "" "${BOX_V}${RESET}"
    if [[ -n "$subtitle" ]]; then
        local spad_l spad_r
        spad_l=$(((inner - ${#subtitle}) / 2))
        spad_r=$((inner - ${#subtitle} - spad_l))
        printf '%s%*s%s%s%s%*s%s\n' "${CYAN}${BOLD}${BOX_V}${RESET}" "$spad_l" "" "${DIM}" "$subtitle" "${RESET}" "$spad_r" "" "${CYAN}${BOLD}${BOX_V}${RESET}"
    fi
    printf '%s\n' "${CYAN}${BOLD}${BOX_BL}${border}${BOX_BR}${RESET}"
}

get_latest_snapshot_label() {
    local link="${BACKUP_DIR}/latest.rules"
    if [[ -L "$link" ]]; then
        local resolved base
        resolved="$(readlink -f "$link" 2>/dev/null || true)"
        if [[ -n "$resolved" && -f "$resolved" ]]; then
            base="$(sanitize_terminal_text "$(basename "$resolved")")"
            printf '%s' "$base"
            return 0
        fi
    fi
    printf 'none'
}

print_status_bar() {
    local mode_label="LIVE" mode_col="$GREEN"
    if [[ "$DRY_RUN" == true ]]; then
        mode_label="DRY-RUN"
        mode_col="$YELLOW"
    fi
    [[ "$FORCE_MODE" == true ]] && mode_label="${mode_label}+FORCE"

    local backend_str="${GREEN}${ACTIVE_BACKEND:-none}${RESET}"
    if ((${#DETECTED_BACKENDS[@]} > 1)); then
        backend_str="${YELLOW}${ACTIVE_BACKEND} (CONFLICT: ${#DETECTED_BACKENDS[@]} active)${RESET}"
    fi

    local persist_label snap_label os_short
    persist_label="$(detect_persistence_label)"
    snap_label="$(get_latest_snapshot_label)"
    os_short="$(sanitize_terminal_text "$DISTRO_NAME")"
    ((${#os_short} > 28)) && os_short="${os_short:0:25}..."

    printf '%s\n' "  ${DIM}OS:${RESET} ${os_short} (${DISTRO_FAMILY}) ${DIM}| Init:${RESET} ${INIT_SYSTEM} ${DIM}| Mode:${RESET} ${mode_col}${mode_label}${RESET}"
    printf '%s\n' "  ${DIM}Backend:${RESET} ${backend_str} ${DIM}| Persist:${RESET} ${persist_label} ${DIM}| Snap:${RESET} ${snap_label}"
    print_separator
}

# ------------------------------------------------------------------------------
# Interrupt Protection (Double Ctrl+C) & Transaction Rollback
# ------------------------------------------------------------------------------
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

tx_begin() {
    local snap_path="${1:-}"
    TX_ACTIVE=1
    TX_SNAPSHOT="$snap_path"
}

tx_end() {
    TX_ACTIVE=0
    TX_SNAPSHOT=""
}

tx_abort_rollback() {
    if (( TX_ACTIVE == 1 )) && [[ -n "$TX_SNAPSHOT" && -f "$TX_SNAPSHOT" && ! -L "$TX_SNAPSHOT" ]]; then
        echo ""
        log_warn "Active firewall transaction interrupted; rolling back to $(basename "$TX_SNAPSHOT")..."
        if rollback_snapshot "$TX_SNAPSHOT" "skip_confirm"; then
            log_success "Automatic safety rollback completed."
        else
            log_error "Automatic rollback failed! Restore manually from: $TX_SNAPSHOT"
        fi
    fi
    tx_end
}

graceful_interrupt_exit() {
    local status="${1:-130}"
    echo ""
    if (( TX_ACTIVE == 1 )); then
        log_warn "Exit confirmation received during an active firewall transaction."
        tx_abort_rollback
    elif (( MUTATION_ACTIVE == 1 )); then
        log_warn "Exit confirmation received during a locked operation. Releasing lock safely..."
    else
        log_warn "Exit confirmation received (second Ctrl+C). Stopping safely..."
    fi
    MUTATION_ACTIVE=0
    mutation_release_lock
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
        log_warn "Ctrl+C (SIGINT) detected. Script will not exit immediately."
    else
        log_warn "Signal SIG${sig} detected. Script will not exit immediately."
    fi

    if (( TX_ACTIVE == 1 )); then
        log_warn "WARNING: An unconfirmed firewall change is active (automatic rollback runs if aborted)."
    elif (( MUTATION_ACTIVE == 1 )); then
        log_warn "WARNING: A firewall mutation is currently holding the lock."
    fi

    log_info "Press ${BOLD}Ctrl+C${RESET} again within ${BOLD}${INTERRUPT_WINDOW} seconds${RESET} to abort, or continue input to keep running."
}

cleanup_on_exit() {
    if (( TX_ACTIVE == 1 )); then
        tx_abort_rollback
    fi
    MUTATION_ACTIVE=0
    mutation_release_lock
}

setup_signal_traps() {
    trap 'handle_interrupt_signal INT'  INT
    trap 'handle_interrupt_signal TERM' TERM
    trap 'handle_interrupt_signal HUP'  HUP
    trap 'handle_interrupt_signal QUIT' QUIT
    trap 'handle_interrupt_signal TSTP' TSTP
    trap 'cleanup_on_exit' EXIT
}

# Safe read wrapper matching kea-dhcp-setup.sh semantics plus optional timeout.
# Usage: safe_read [-p "prompt"] [-t seconds] var_name
# Return codes: 0=ok, 1=EOF (non-tty or timeout=0), 2=timeout elapsed
safe_read() {
    local __sr_prompt="" __sr_timeout="" __sr_var="" __sr_rc=0 __deadline=0 __rem=0
    while (($# > 0)); do
        case "$1" in
            -p) __sr_prompt="$2"; shift 2 ;;
            -t) __sr_timeout="$2"; shift 2 ;;
            *)  __sr_var="$1"; shift ;;
        esac
    done

    if [[ -n "$__sr_timeout" ]]; then
        __deadline=$((SECONDS + __sr_timeout))
    fi

    while true; do
        __sr_rc=0
        if [[ -n "$__sr_timeout" ]]; then
            __rem=$((__deadline - SECONDS))
            if ((__rem <= 0)); then
                printf -v "$__sr_var" '%s' ""
                return 2
            fi
            if [[ -n "$__sr_prompt" ]]; then
                read -r -t "$__rem" -p "$__sr_prompt" "$__sr_var" || __sr_rc=$?
            else
                read -r -t "$__rem" "$__sr_var" || __sr_rc=$?
            fi
        else
            if [[ -n "$__sr_prompt" ]]; then
                read -r -p "$__sr_prompt" "$__sr_var" || __sr_rc=$?
            else
                read -r "$__sr_var" || __sr_rc=$?
            fi
        fi

        if (( __sr_rc == 0 )); then
            reset_interrupt_guard
            return 0
        elif (( __sr_rc > 128 )); then
            # Distinguish bash read timeout (142 = SIGALRM) from user SIGINT (130)
            if [[ -n "$__sr_timeout" && "$__sr_rc" -eq 142 ]]; then
                printf -v "$__sr_var" '%s' ""
                return 2
            fi
            continue
        else
            printf -v "$__sr_var" '%s' ""
            # Ignore accidental Ctrl+D EOF on interactive prompts (except during rollback countdown)
            if [[ -t 0 && -z "$__sr_timeout" ]]; then
                echo ""
                log_warn "EOF input (Ctrl+D) ignored. Use menu option 0 or press Ctrl+C twice to quit."
                continue
            fi
            return "$__sr_rc"
        fi
    done
}

is_cancel() {
    local val="${1-}"
    case "${val,,}" in
        c|cancel|q|quit|exit) return 0 ;;
        *) return 1 ;;
    esac
}

is_back() {
    local val="${1-}"
    case "${val,,}" in
        0|b|back|c|cancel|q|quit|exit) return 0 ;;
        *) return 1 ;;
    esac
}

is_exit_choice() {
    local val="${1-}"
    case "${val,,}" in
        0|q|quit|exit) return 0 ;;
        *) return 1 ;;
    esac
}

pause_and_clear() {
    local msg="${1:-Press [Enter] to continue...}"
    echo ""
    local _dummy=""
    safe_read -p "  ${msg}" _dummy || true
    clear_screen
}

confirm() {
    local prompt="${1:-Proceed?}"
    if [[ "$FORCE_MODE" == true ]]; then
        log_warn "Force mode enabled: auto-confirming '$prompt'"
        return 0
    fi
    local ans=""
    if ! safe_read -p "  ${YELLOW}${prompt} [y/N]: ${RESET}" ans; then
        echo ""
        log_info "Confirmation aborted."
        return 1
    fi
    [[ "$ans" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ------------------------------------------------------------------------------
# Mutation Locking (flock with Bash 4.0-safe FD 9 + mkdir fallback)
# ------------------------------------------------------------------------------
mutation_release_lock() {
    if (( MUTATION_LOCK_DEPTH > 1 )); then
        ((MUTATION_LOCK_DEPTH--))
        return 0
    fi
    if (( MUTATION_LOCK_DEPTH == 0 )); then
        return 0
    fi

    case "$MUTATION_LOCK_MODE" in
        flock)
            flock -u 9 2>/dev/null || true
            exec 9>&- 2>/dev/null || true
            ;;
        mkdir)
            rm -f -- "${LOCK_DIR_FALLBACK}/pid" 2>/dev/null || true
            rmdir -- "$LOCK_DIR_FALLBACK" 2>/dev/null || true
            ;;
    esac
    MUTATION_LOCK_MODE=""
    MUTATION_LOCK_DEPTH=0
}

with_mutation_lock() {
    if [[ "$DRY_RUN" == true ]]; then
        "$@"
        return $?
    fi

    if (( MUTATION_LOCK_DEPTH > 0 )); then
        ((MUTATION_LOCK_DEPTH++))
        local nested_rc=0
        "$@" || nested_rc=$?
        ((MUTATION_LOCK_DEPTH--))
        return "$nested_rc"
    fi

    local lock_dir _prev_umask action_rc=0
    lock_dir="$(dirname "$MUTATION_LOCK_PATH")"
    if [[ -L "$lock_dir" || -L "$MUTATION_LOCK_PATH" ]]; then
        log_error "Security error: lock path or parent is a symlink (${MUTATION_LOCK_PATH})."
        return 1
    fi
    mkdir -p -- "$lock_dir" 2>/dev/null || true

    if command -v flock >/dev/null 2>&1 && [[ -d "$lock_dir" && -w "$lock_dir" ]]; then
        _prev_umask="$(umask)"
        umask 077
        if ! exec 9>"$MUTATION_LOCK_PATH"; then
            umask "$_prev_umask"
            log_error "Could not open lock file: $MUTATION_LOCK_PATH"
            return 1
        fi
        umask "$_prev_umask"
        chmod 600 -- "$MUTATION_LOCK_PATH" 2>/dev/null || true
        chown root:root -- "$MUTATION_LOCK_PATH" 2>/dev/null || true
        if ! flock -n 9; then
            exec 9>&-
            log_error "Another firewall mutation or rollback operation is already running."
            return 1
        fi
        MUTATION_LOCK_MODE="flock"
        MUTATION_LOCK_DEPTH=1
    else
        if [[ "$FLOCK_WARNED" == false ]]; then
            FLOCK_WARNED=true
            log_warn "'flock' unavailable; using fallback directory lock."
        fi
        if ! mkdir -- "$LOCK_DIR_FALLBACK" 2>/dev/null; then
            log_error "Another firewall mutation holds the lock (${LOCK_DIR_FALLBACK})."
            return 1
        fi
        printf '%s\n' "$$" > "${LOCK_DIR_FALLBACK}/pid" 2>/dev/null || true
        MUTATION_LOCK_MODE="mkdir"
        MUTATION_LOCK_DEPTH=1
    fi

    MUTATION_ACTIVE=1
    setup_signal_traps
    "$@" || action_rc=$?
    MUTATION_ACTIVE=0
    mutation_release_lock
    setup_signal_traps
    return "$action_rc"
}

# ------------------------------------------------------------------------------
# Command Preview, Execution, Privileges & Directory Initialization
# ------------------------------------------------------------------------------
fmt_cmd_preview() {
    local out="" arg safe_arg
    for arg in "$@"; do
        safe_arg="$(sanitize_terminal_text "$arg")"
        if [[ "$safe_arg" == *[[:space:]]* || -z "$safe_arg" ]]; then
            out+="${out:+ }\"${safe_arg}\""
        else
            out+="${out:+ }${safe_arg}"
        fi
    done
    printf '%s' "$out"
}

run_cmd() {
    local cmd_str
    cmd_str="$(fmt_cmd_preview "$@")"
    if [[ "$DRY_RUN" == true ]]; then
        log_dryrun "$cmd_str"
        return 0
    fi
    audit_log "EXEC" "$cmd_str" || true
    "$@"
}

check_root() {
    if [[ "$EUID" -ne 0 && "$DRY_RUN" == false ]]; then
        log_error "This script must be run as root (use sudo) or with --dry-run."
        exit 1
    fi
}

init_dirs() {
    [[ "$DRY_RUN" == true ]] && return 0

    if [[ -L "$BACKUP_DIR" ]]; then
        log_error "Security error: backup directory cannot be a symlink ($BACKUP_DIR)."
        exit 1
    fi
    mkdir -p -m 700 -- "$BACKUP_DIR" || { log_error "Failed to create directory $BACKUP_DIR"; exit 1; }
    chmod 700 -- "$BACKUP_DIR" 2>/dev/null || true
    chown root:root -- "$BACKUP_DIR" 2>/dev/null || true

    local log_dir
    log_dir="$(dirname "$AUDIT_LOG_PATH")"
    if [[ ! -L "$log_dir" && ! -L "$AUDIT_LOG_PATH" ]]; then
        mkdir -p -- "$log_dir" 2>/dev/null || true
        (umask 077; touch -- "$AUDIT_LOG_PATH" 2>/dev/null) || true
        chmod 600 -- "$AUDIT_LOG_PATH" 2>/dev/null || true
        chown root:root -- "$AUDIT_LOG_PATH" 2>/dev/null || true
    fi
}

# ------------------------------------------------------------------------------
# Input Validation Helpers
# ------------------------------------------------------------------------------
trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

is_valid_chain_name() {
    [[ "$1" =~ ^[A-Za-z0-9_.-]{1,28}$ ]]
}

is_builtin_chain() {
    [[ "$1" =~ ^(INPUT|OUTPUT|FORWARD|PREROUTING|POSTROUTING)$ ]]
}

is_valid_iface() {
    [[ "$1" =~ ^!?[A-Za-z0-9._:+-]{1,15}$ ]]
}

is_valid_ip_or_cidr() {
    local val="$1" ip prefix=""
    [[ "$val" == \!* ]] && val="${val#!}"
    ip="$val"
    if [[ "$val" == */* ]]; then
        ip="${val%%/*}"
        prefix="${val#*/}"
        [[ "$prefix" =~ ^[0-9]{1,2}$ ]] || return 1
        ((10#$prefix >= 0 && 10#$prefix <= 32)) || return 1
    fi
    if [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
        ((10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255)) || return 1
        return 0
    fi
    [[ -z "$prefix" && "$ip" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]
}

is_valid_single_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]{1,5}$ ]] || return 1
    ((10#$p >= 1 && 10#$p <= 65535))
}

is_valid_port_spec() {
    local spec="$1" part lo hi
    [[ "$spec" == \!* ]] && spec="${spec#!}"
    [[ -z "$spec" ]] && return 1
    local IFS=','
    local parts=()
    read -r -a parts <<< "$spec"
    ((${#parts[@]} > 0)) || return 1
    for part in "${parts[@]}"; do
        if [[ "$part" == *:* ]]; then
            lo="${part%%:*}"
            hi="${part#*:}"
            [[ "$hi" == *:* ]] && return 1
            is_valid_single_port "$lo" || return 1
            is_valid_single_port "$hi" || return 1
            ((10#$lo <= 10#$hi)) || return 1
        else
            is_valid_single_port "$part" || return 1
        fi
    done
    return 0
}

is_valid_mac() {
    local val="$1"
    [[ "$val" == \!* ]] && val="${val#!}"
    [[ "$val" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]]
}

is_valid_ctstate() {
    local val="$1" item
    [[ -z "$val" ]] && return 1
    local IFS=','
    local items=()
    read -r -a items <<< "${val^^}"
    ((${#items[@]} > 0)) || return 1
    for item in "${items[@]}"; do
        [[ "$item" =~ ^(NEW|ESTABLISHED|RELATED|INVALID|UNTRACKED|SNAT|DNAT)$ ]] || return 1
    done
    return 0
}

is_valid_rate_limit() {
    [[ "$1" =~ ^[1-9][0-9]*/(s|sec|second|m|min|minute|h|hour|d|day)$ ]]
}

is_valid_tcp_flags() {
    local tokens=() mlist=() clist=() flag
    read -r -a tokens <<< "${1^^}"
    ((${#tokens[@]} == 2)) || return 1
    local IFS=','
    read -r -a mlist <<< "${tokens[0]}"
    read -r -a clist <<< "${tokens[1]}"
    ((${#mlist[@]} > 0 && ${#clist[@]} > 0)) || return 1
    for flag in "${mlist[@]}" "${clist[@]}"; do
        [[ "$flag" =~ ^(SYN|ACK|FIN|RST|URG|PSH|ALL|NONE)$ ]] || return 1
    done
    return 0
}

is_valid_to_dest() {
    local val="$1" host port_part lo hi
    if [[ "$val" == *:* ]]; then
        host="${val%%:*}"
        port_part="${val#*:}"
        [[ "$port_part" == *:* ]] && return 1
        is_valid_ip_or_cidr "$host" && [[ "$host" != */* ]] || return 1
        if [[ "$port_part" == *-* ]]; then
            lo="${port_part%%-*}"
            hi="${port_part#*-}"
            [[ "$hi" == *-* ]] && return 1
            is_valid_single_port "$lo" && is_valid_single_port "$hi" && ((10#$lo <= 10#$hi))
        else
            is_valid_single_port "$port_part"
        fi
        return $?
    fi
    is_valid_ip_or_cidr "$val" && [[ "$val" != */* ]]
}

# ------------------------------------------------------------------------------
# 1. Distribution, Init System, Persistence & Firewall Backend Detection
# ------------------------------------------------------------------------------
parse_os_release_safe() {
    local os_file="${1:-/etc/os-release}"
    local line key val pretty="" name="" id="" id_like=""
    [[ -r "$os_file" && -f "$os_file" ]] || return 1

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="$(trim_ws "$line")"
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
                val="$(sanitize_terminal_text "$val")"
                case "$key" in
                    PRETTY_NAME) pretty="$val" ;;
                    NAME)        name="$val" ;;
                    ID)          id="${val,,}" ;;
                    ID_LIKE)     id_like="${val,,}" ;;
                esac
                ;;
        esac
    done < "$os_file"

    DISTRO_NAME="${pretty:-${name:-Unknown Linux}}"
    OS_ID="$id"
    OS_ID_LIKE="$id_like"
    DISTRO_ID="${id:-unknown}"
    return 0
}

detect_distro_family_from_os_release() {
    local token
    for token in $OS_ID $OS_ID_LIKE; do
        case "$token" in
            debian|ubuntu|linuxmint|devuan|raspbian|kali|pop)
                printf 'debian\n'
                return 0
                ;;
            rhel|redhat|fedora|centos|rocky|almalinux|ol|eurolinux|scientific|amzn)
                printf 'redhat\n'
                return 0
                ;;
            opensuse|opensuse-*|suse|sles|sled)
                printf 'suse\n'
                return 0
                ;;
        esac
    done
    return 1
}

detect_iptables_variant() {
    if ! command -v iptables >/dev/null 2>&1; then
        IPTABLES_VARIANT="n/a"
        return 0
    fi
    local ver_line
    ver_line="$(iptables --version 2>/dev/null | head -n1 || true)"
    if [[ "$ver_line" == *nf_tables* ]]; then
        IPTABLES_VARIANT="nf_tables"
    elif [[ "$ver_line" == *legacy* ]]; then
        IPTABLES_VARIANT="legacy"
    else
        IPTABLES_VARIANT="installed"
    fi
}

detect_environment() {
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        INIT_SYSTEM="systemd"
    else
        INIT_SYSTEM="non-systemd"
    fi

    if ! parse_os_release_safe /etc/os-release; then
        log_error "File /etc/os-release not found or unreadable. Cannot detect distribution."
        exit 1
    fi

    if ! DISTRO_FAMILY="$(detect_distro_family_from_os_release)"; then
        log_error "Unsupported distribution: $DISTRO_NAME (ID: $DISTRO_ID)"
        log_error "Supported families: Debian, Red Hat, and openSUSE/SUSE."
        exit 1
    fi

    detect_iptables_variant
}

detect_persistence_label() {
    if [[ "$ACT_FIREWALLD" == true ]]; then
        printf 'firewalld'
        return 0
    fi
    case "$DISTRO_FAMILY" in
        debian)
            if command -v netfilter-persistent >/dev/null 2>&1; then
                printf 'netfilter-persistent'
            elif [[ -f /etc/iptables/rules.v4 ]]; then
                printf '/etc/iptables/rules.v4'
            else
                printf 'unconfigured'
            fi
            ;;
        redhat)
            if [[ "$INIT_SYSTEM" == "systemd" ]] && systemctl list-unit-files 2>/dev/null | grep -q '^iptables.service'; then
                printf 'iptables-services'
            elif [[ -f /etc/sysconfig/iptables ]]; then
                printf '/etc/sysconfig/iptables'
            else
                printf 'unconfigured'
            fi
            ;;
        suse)
            if command -v SuSEfirewall2 >/dev/null 2>&1; then
                printf 'SuSEfirewall2'
            elif [[ -f /etc/sysconfig/iptables ]]; then
                printf '/etc/sysconfig/iptables'
            else
                printf 'unconfigured'
            fi
            ;;
        *)
            printf 'unknown'
            ;;
    esac
}

is_service_active() {
    local svc="$1"
    if [[ "$INIT_SYSTEM" == "systemd" ]]; then
        systemctl is-active --quiet "$svc" 2>/dev/null
    elif command -v service >/dev/null 2>&1; then
        service "$svc" status >/dev/null 2>&1
    else
        return 1
    fi
}

detect_firewalls() {
    DETECTED_BACKENDS=()
    HAS_IPTABLES=false; HAS_NFT=false; HAS_FIREWALLD=false; HAS_UFW=false
    ACT_IPTABLES=false; ACT_NFT=false; ACT_FIREWALLD=false; ACT_UFW=false

    if command -v iptables >/dev/null 2>&1; then
        HAS_IPTABLES=true
        local ipt_count=0
        if (( EUID == 0 )); then
            ipt_count="$(iptables -S 2>/dev/null | grep -c '^-A' || true)"
        fi
        if is_service_active iptables || is_service_active netfilter-persistent; then
            ACT_IPTABLES=true
        elif [[ "$ipt_count" =~ ^[0-9]+$ ]] && ((ipt_count > 0)); then
            ACT_IPTABLES=true
        fi
        [[ "$ACT_IPTABLES" == true ]] && DETECTED_BACKENDS+=("iptables")
    fi

    if command -v nft >/dev/null 2>&1; then
        HAS_NFT=true
        local nft_tables=""
        if (( EUID == 0 )); then
            nft_tables="$(nft list tables 2>/dev/null || true)"
        fi
        if is_service_active nftables || [[ -n "$nft_tables" ]]; then
            ACT_NFT=true
            DETECTED_BACKENDS+=("nftables")
        fi
    fi

    if command -v firewall-cmd >/dev/null 2>&1; then
        HAS_FIREWALLD=true
        if is_service_active firewalld; then
            ACT_FIREWALLD=true
            DETECTED_BACKENDS+=("firewalld")
        fi
    fi

    if command -v ufw >/dev/null 2>&1; then
        HAS_UFW=true
        if (( EUID == 0 )) && ufw status 2>/dev/null | grep -qi '^Status: active'; then
            ACT_UFW=true
            DETECTED_BACKENDS+=("ufw")
        fi
    fi

    if [[ -z "$ACTIVE_BACKEND" ]]; then
        if [[ "$ACT_IPTABLES" == true ]]; then
            ACTIVE_BACKEND="iptables"
        elif [[ "$ACT_FIREWALLD" == true ]]; then
            ACTIVE_BACKEND="firewalld"
        elif [[ "$ACT_UFW" == true ]]; then
            ACTIVE_BACKEND="ufw"
        elif [[ "$ACT_NFT" == true ]]; then
            ACTIVE_BACKEND="nftables"
        elif [[ "$HAS_IPTABLES" == true ]]; then
            ACTIVE_BACKEND="iptables"
        elif [[ "$HAS_NFT" == true ]]; then
            ACTIVE_BACKEND="nftables"
        elif [[ "$DRY_RUN" == true ]]; then
            ACTIVE_BACKEND="none"
            log_warn "No firewall backend detected in PATH (continuing because --dry-run is enabled)."
        else
            log_error "No firewall backend (iptables/nftables/firewalld/ufw) is installed."
            exit 1
        fi
    fi
}

show_firewall_status() {
    detect_firewalls
    detect_iptables_variant

    echo ""
    printf '  %sEnvironment & Firewall Summary%s\n' "${BOLD}${CYAN}" "${RESET}"
    print_separator
    printf '    %-18s : %s%s%s (family: %s)\n' "Distribution" "${CYAN}" "$DISTRO_NAME" "${RESET}" "$DISTRO_FAMILY"
    printf '    %-18s : %s\n' "Init System" "$INIT_SYSTEM"
    printf '    %-18s : %s%s%s\n' "Active Backend" "${GREEN}${BOLD}" "$ACTIVE_BACKEND" "${RESET}"
    printf '    %-18s : %s\n' "iptables Variant" "$IPTABLES_VARIANT"
    printf '    %-18s : %s\n' "Persistence" "$(detect_persistence_label)"
    printf '    %-18s : %s\n' "Latest Snapshot" "$(get_latest_snapshot_label)"
    if (( EUID != 0 )) && [[ "$DRY_RUN" == true ]]; then
        printf '    %-18s : %sNon-root --dry-run (live rule inspection limited)%s\n' "Privilege Notice" "$YELLOW" "$RESET"
    fi

    echo ""
    printf '  %s%-14s %-12s %-12s %-20s%s\n' "${BOLD}" "BACKEND" "INSTALLED" "STATUS" "NOTES" "${RESET}"
    printf '  %-14s %-12s %-12s %-20s\n' "-------" "---------" "------" "-----"

    local name b_inst b_stat note inst_raw inst_col stat_raw stat_col
    for name in iptables nftables firewalld ufw; do
        note="-"
        case "$name" in
            iptables)  b_inst="$HAS_IPTABLES";  b_stat="$ACT_IPTABLES";  [[ "$b_inst" == true ]] && note="variant: ${IPTABLES_VARIANT}" ;;
            nftables)  b_inst="$HAS_NFT";       b_stat="$ACT_NFT" ;;
            firewalld) b_inst="$HAS_FIREWALLD"; b_stat="$ACT_FIREWALLD" ;;
            ufw)       b_inst="$HAS_UFW";       b_stat="$ACT_UFW" ;;
        esac
        inst_raw="No";       inst_col="$DIM"
        stat_raw="inactive"; stat_col="$YELLOW"
        [[ "$b_inst" == true ]] && { inst_raw="Yes";    inst_col="$GREEN"; }
        [[ "$b_stat" == true ]] && { stat_raw="active"; stat_col="$GREEN"; }
        printf '  %-14s %s%-12s%s %s%-12s%s %-20s\n' \
            "$name" "$inst_col" "$inst_raw" "$RESET" "$stat_col" "$stat_raw" "$RESET" "$note"
    done

    if ((${#DETECTED_BACKENDS[@]} > 1)); then
        echo ""
        log_warn "CONFLICT DETECTED: Multiple active backends (${DETECTED_BACKENDS[*]})."
        log_warn "Running multiple firewall managers simultaneously can overwrite or conflict rules."
    fi
}

disable_conflicting_backends_action() {
    if ((${#DETECTED_BACKENDS[@]} <= 1)); then
        log_info "No backend conflicts detected."
        return 0
    fi
    local b
    for b in "${DETECTED_BACKENDS[@]}"; do
        [[ "$b" == "$ACTIVE_BACKEND" ]] && continue
        echo ""
        printf '  %sConflict Resolution Summary:%s\n' "${BOLD}" "${RESET}"
        printf '    Keep active : %s%s%s\n' "$GREEN" "$ACTIVE_BACKEND" "$RESET"
        printf '    Disable     : %s%s%s\n' "$YELLOW" "$b" "$RESET"
        if confirm "Disable conflicting backend '${b}'?"; then
            case "$b" in
                ufw)
                    run_cmd ufw disable && log_success "Disabled ufw."
                    ;;
                firewalld)
                    if [[ "$INIT_SYSTEM" == "systemd" ]]; then
                        run_cmd systemctl stop firewalld
                        run_cmd systemctl disable firewalld
                    else
                        run_cmd service firewalld stop
                    fi
                    log_success "Stopped and disabled firewalld."
                    ;;
                nftables)
                    if [[ "$INIT_SYSTEM" == "systemd" ]]; then
                        run_cmd systemctl stop nftables
                        run_cmd systemctl disable nftables
                    else
                        run_cmd service nftables stop
                    fi
                    log_success "Stopped and disabled nftables."
                    ;;
                iptables)
                    log_warn "iptables is a kernel netfilter interface. Use 'Default Policy, Flush & Clean Reset' to clear rules if needed."
                    ;;
            esac
        fi
    done
    detect_firewalls
}

manage_backend_conflicts() {
    local opt="" choice="" rc=0
    while true; do
        clear_screen
        print_banner "BACKEND & CONFLICT MANAGEMENT" "Select session backend or disable conflicting managers"
        print_status_bar
        show_firewall_status
        echo ""
        print_separator
        echo "    1) Select primary backend for this session"
        echo "    2) Disable conflicting active backends"
        echo "    0) Back to Main Menu"
        print_separator
        rc=0
        safe_read -p "  Select an option [0-2]: " opt || rc=$?
        if ((rc != 0)) || is_back "$opt"; then
            clear_screen
            return 0
        fi
        case "$opt" in
            1)
                echo ""
                echo "  Available backends: iptables | nftables | firewalld | ufw"
                if safe_read -p "  Enter backend name (c=cancel): " choice && ! is_cancel "$choice"; then
                    if [[ "$choice" =~ ^(iptables|nftables|firewalld|ufw)$ ]]; then
                        ACTIVE_BACKEND="$choice"
                        log_success "Active session backend set to: $ACTIVE_BACKEND"
                    else
                        log_warn "Invalid backend name: '$(sanitize_terminal_text "$choice")'."
                    fi
                else
                    log_info "Cancelled."
                fi
                pause_and_clear
                ;;
            2)
                with_mutation_lock disable_conflicting_backends_action
                pause_and_clear
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 2. SHA-256 Verified Snapshots, Rollback & SSH Lockout Protection
# ------------------------------------------------------------------------------
verify_snapshot_checksum() {
    # Returns: 0=OK, 1=mismatch/corrupt, 2=missing sidecar, 3=no hash tool
    local target="$1"
    local sumfile="${target}.sha256"
    [[ -f "$sumfile" && ! -L "$sumfile" ]] || return 2
    if ! command -v sha256sum >/dev/null 2>&1 \
        && ! command -v openssl >/dev/null 2>&1 \
        && ! command -v shasum >/dev/null 2>&1; then
        return 3
    fi
    local expected actual
    expected="$(awk 'NR==1 {print $1}' "$sumfile" 2>/dev/null || true)"
    actual="$(compute_sha256 "$target" 2>/dev/null || true)"
    if [[ -z "$expected" || -z "$actual" || "$expected" != "$actual" ]]; then
        return 1
    fi
    return 0
}

create_snapshot() {
    local label="${1:-auto}"
    label="$(printf '%s' "$label" | tr -cd 'A-Za-z0-9_-')"
    [[ -z "$label" ]] && label="auto"

    local mode="" ext="rules" ts file tmp_file suffix=1 digest
    if command -v iptables-save >/dev/null 2>&1; then
        mode="iptables"; ext="rules"
    elif command -v nft >/dev/null 2>&1; then
        mode="nft"; ext="nft"
    else
        log_warn "Neither iptables-save nor nft is available; snapshot skipped."
        return 1
    fi

    ts="$(date '+%Y%m%d_%H%M%S')"
    file="${BACKUP_DIR}/snapshot_${ts}_${label}.${ext}"
    while [[ -e "$file" ]]; do
        file="${BACKUP_DIR}/snapshot_${ts}_${label}_${suffix}.${ext}"
        ((suffix++))
    done

    if [[ "$DRY_RUN" == true ]]; then
        log_dryrun "Create snapshot (${mode}) -> ${file} (+ .sha256 sidecar)"
        return 0
    fi

    if [[ -L "$BACKUP_DIR" ]]; then
        log_error "Security error: backup directory is a symlink ($BACKUP_DIR)."
        return 1
    fi
    mkdir -p -m 700 -- "$BACKUP_DIR" || { log_error "Failed to create $BACKUP_DIR"; return 1; }

    tmp_file="$(umask 077 && mktemp "${BACKUP_DIR}/.snap.XXXXXX")" || { log_error "Failed to create temp snapshot file."; return 1; }
    chmod 600 -- "$tmp_file"

    if [[ "$mode" == "iptables" ]]; then
        if ! iptables-save > "$tmp_file" 2>/dev/null; then
            rm -f -- "$tmp_file"
            log_error "Failed to save iptables snapshot."
            return 1
        fi
    else
        if ! nft list ruleset > "$tmp_file" 2>/dev/null; then
            rm -f -- "$tmp_file"
            log_error "Failed to save nftables snapshot."
            return 1
        fi
    fi

    if [[ ! -s "$tmp_file" ]]; then
        rm -f -- "$tmp_file"
        log_error "Captured snapshot was empty; refusing to save."
        return 1
    fi

    mv -f -- "$tmp_file" "$file" || { rm -f -- "$tmp_file"; log_error "Failed to store snapshot $file"; return 1; }
    chmod 600 -- "$file"
    chown root:root -- "$file" 2>/dev/null || true

    if digest="$(compute_sha256 "$file" 2>/dev/null)"; then
        (umask 077; printf '%s  %s\n' "$digest" "$(basename "$file")" > "${file}.sha256")
        chmod 600 -- "${file}.sha256" 2>/dev/null || true
        chown root:root -- "${file}.sha256" 2>/dev/null || true
    else
        log_warn "No SHA-256 tool found; snapshot saved without integrity sidecar."
    fi

    ln -sfn "$(basename "$file")" "${BACKUP_DIR}/latest.rules"
    log_success "Snapshot saved: $file"
    return 0
}

rollback_snapshot() {
    local target="${1:-}"
    local skip_confirm="${2:-}"

    if [[ -z "$target" ]]; then
        if [[ -L "${BACKUP_DIR}/latest.rules" ]]; then
            target="$(readlink -f "${BACKUP_DIR}/latest.rules" 2>/dev/null || true)"
            local backup_real
            backup_real="$(readlink -f "$BACKUP_DIR" 2>/dev/null || echo "$BACKUP_DIR")"
            if [[ "$target" != "${backup_real}/"* ]]; then
                log_error "Security error: latest.rules resolves outside $BACKUP_DIR."
                return 1
            fi
        else
            log_error "No latest snapshot found in $BACKUP_DIR."
            return 1
        fi
    fi

    if [[ -L "$target" ]]; then
        log_error "Security error: refusing to roll back directly from a symlink ($target)."
        return 1
    fi
    if [[ ! -f "$target" || ! -r "$target" ]]; then
        log_error "Snapshot file not found or unreadable: $target"
        return 1
    fi

    local sum_rc=0
    verify_snapshot_checksum "$target" || sum_rc=$?
    case "$sum_rc" in
        0) log_info "SHA-256 integrity verified for $(basename "$target")." ;;
        1)
            log_error "SHA-256 checksum mismatch for $(basename "$target")! Snapshot may be corrupted or tampered with."
            log_error "Rollback aborted for safety."
            return 1
            ;;
        2)
            log_warn "No .sha256 sidecar found for $(basename "$target"); integrity cannot be cryptographically verified."
            if [[ "$skip_confirm" != "skip_confirm" && "$DRY_RUN" == false ]]; then
                if ! confirm "Continue rollback without SHA-256 verification?"; then
                    log_info "Rollback cancelled."
                    return 1
                fi
            fi
            ;;
        3)
            log_warn "No SHA-256 tool available; skipping checksum verification."
            ;;
    esac

    if [[ "$target" == *.nft ]]; then
        if [[ "$DRY_RUN" == false ]] && command -v nft >/dev/null 2>&1; then
            if ! nft -c -f "$target" 2>/dev/null; then
                log_error "nftables syntax check failed for $(basename "$target"); rollback aborted."
                return 1
            fi
        fi
        log_info "Rolling back nftables ruleset from: $(basename "$target")"
        if run_cmd nft flush ruleset && run_cmd nft -f "$target"; then
            log_success "Rollback applied successfully."
            return 0
        fi
    else
        if [[ "$DRY_RUN" == false ]] && command -v iptables-restore >/dev/null 2>&1; then
            if iptables-restore --test < "$target" 2>/dev/null; then
                log_info "iptables snapshot syntax check passed."
            else
                log_error "iptables-restore syntax check failed for $(basename "$target"); rollback aborted."
                return 1
            fi
        fi
        log_info "Rolling back iptables ruleset from: $(basename "$target")"
        if [[ "$DRY_RUN" == true ]]; then
            log_dryrun "iptables-restore < $target"
            log_success "Dry-run rollback simulated."
            return 0
        fi
        audit_log "EXEC" "iptables-restore < $target" || true
        if iptables-restore < "$target"; then
            log_success "Rollback applied successfully."
            return 0
        fi
    fi

    log_error "Rollback failed!"
    return 1
}

collect_snapshots() {
    SNAPSHOT_FILES=()
    shopt -s nullglob
    local f
    for f in "${BACKUP_DIR}"/snapshot_*; do
        [[ "$f" == *.sha256 || -L "$f" || ! -f "$f" ]] && continue
        SNAPSHOT_FILES+=("$f")
    done
    shopt -u nullglob
}

list_snapshots_table() {
    collect_snapshots
    if ((${#SNAPSHOT_FILES[@]} == 0)); then
        log_warn "No snapshots found in $BACKUP_DIR."
        return 1
    fi

    local latest_real=""
    [[ -L "${BACKUP_DIR}/latest.rules" ]] && latest_real="$(readlink -f "${BACKUP_DIR}/latest.rules" 2>/dev/null || true)"

    echo ""
    printf '  %s%-4s %-38s %-9s %-10s %-8s%s\n' "${BOLD}" "#" "SNAPSHOT FILE" "SIZE" "SHA-256" "MARKER" "${RESET}"
    printf '  %-4s %-38s %-9s %-10s %-8s\n' "---" "-------------" "----" "-------" "------"

    local i=1 f base size_str sum_rc sum_txt sum_col marker
    for f in "${SNAPSHOT_FILES[@]}"; do
        base="$(sanitize_terminal_text "$(basename "$f")")"
        ((${#base} > 38)) && base="${base:0:35}..."
        size_str="$(wc -c < "$f" 2>/dev/null | tr -d ' ')B"
        sum_rc=0
        verify_snapshot_checksum "$f" || sum_rc=$?
        case "$sum_rc" in
            0) sum_txt="OK";      sum_col="$GREEN" ;;
            1) sum_txt="FAILED";  sum_col="$RED" ;;
            2) sum_txt="MISSING"; sum_col="$YELLOW" ;;
            *) sum_txt="SKIPPED"; sum_col="$DIM" ;;
        esac
        marker="-"
        [[ -n "$latest_real" && "$(readlink -f "$f" 2>/dev/null || true)" == "$latest_real" ]] && marker="latest"
        printf '  %-4s %-38s %-9s %s%-10s%s %-8s\n' "$i" "$base" "$size_str" "$sum_col" "$sum_txt" "$RESET" "$marker"
        ((i++))
    done
    return 0
}

select_and_rollback() {
    list_snapshots_table || return 0
    echo ""
    local idx="" chosen=""
    if ! safe_read -p "  Select snapshot number to restore (0/c=cancel): " idx || is_back "$idx"; then
        log_info "Rollback cancelled."
        return 0
    fi
    if [[ "$idx" =~ ^[1-9][0-9]*$ ]] && ((idx >= 1 && idx <= ${#SNAPSHOT_FILES[@]})); then
        chosen="${SNAPSHOT_FILES[$((idx - 1))]}"
        echo ""
        printf '  %sRollback Summary:%s\n' "${BOLD}" "${RESET}"
        printf '    Target snapshot : %s\n' "$(sanitize_terminal_text "$(basename "$chosen")")"
        if confirm "Restore firewall rules from this snapshot?"; then
            rollback_snapshot "$chosen"
        fi
    else
        log_warn "Invalid snapshot number."
    fi
}

verify_all_snapshots() {
    if list_snapshots_table; then
        echo ""
        log_info "Verified SHA-256 status for ${#SNAPSHOT_FILES[@]} snapshot(s)."
    fi
}

menu_snapshots() {
    local opt="" rc=0
    while true; do
        clear_screen
        print_banner "SNAPSHOT & ROLLBACK MANAGER" "SHA-256 verified backups in ${BACKUP_DIR}"
        print_status_bar
        echo "    1) Create manual snapshot now"
        echo "    2) Roll back to latest snapshot"
        echo "    3) List & select snapshot to roll back"
        echo "    4) Verify integrity (SHA-256) of all snapshots"
        echo "    0) Back to Main Menu"
        print_separator
        rc=0
        safe_read -p "  Select an option [0-4]: " opt || rc=$?
        if ((rc != 0)) || is_back "$opt"; then
            clear_screen
            return 0
        fi
        case "$opt" in
            1)
                with_mutation_lock create_snapshot "manual"
                pause_and_clear
                ;;
            2)
                echo ""
                printf '  %sRollback Summary:%s\n' "${BOLD}" "${RESET}"
                printf '    Target snapshot : %s\n' "$(get_latest_snapshot_label)"
                if confirm "Roll back firewall rules to the latest snapshot?"; then
                    with_mutation_lock rollback_snapshot
                fi
                pause_and_clear
                ;;
            3)
                with_mutation_lock select_and_rollback
                pause_and_clear
                ;;
            4)
                verify_all_snapshots
                pause_and_clear
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                ;;
        esac
    done
}

# Verify whether inbound SSH traffic is permitted before switching INPUT -> DROP
check_ssh_allowed() {
    [[ "$HAS_IPTABLES" == true ]] || return 0
    local ssh_ports=("22" "ssh")
    local cfg_files=("/etc/ssh/sshd_config")
    shopt -s nullglob
    local dfile
    for dfile in /etc/ssh/sshd_config.d/*.conf; do
        cfg_files+=("$dfile")
    done
    shopt -u nullglob

    local cfg cfg_port
    for cfg in "${cfg_files[@]}"; do
        [[ -r "$cfg" ]] || continue
        while read -r _ cfg_port _; do
            [[ "$cfg_port" =~ ^[0-9]+$ ]] && ssh_ports+=("$cfg_port")
        done < <(grep -Ei '^[[:space:]]*Port[[:space:]]+[0-9]+' "$cfg" 2>/dev/null || true)
    done

    local rules p line
    rules="$(iptables -S INPUT 2>/dev/null || true)"
    while IFS= read -r line; do
        [[ "$line" == *"-j ACCEPT"* ]] || continue
        [[ "$line" == *"-p udp"* && "$line" != *"-p tcp"* ]] && continue
        for p in "${ssh_ports[@]}"; do
            if grep -Eq "(--dport ${p}(\b|$)|--dports [0-9,:]*\b${p}\b)" <<< "$line"; then
                if [[ "$line" == *"-s "* ]]; then
                    log_warn "Note: Found source-restricted SSH ACCEPT rule: $(sanitize_terminal_text "$line")"
                fi
                return 0
            fi
        done
    done <<< "$rules"
    return 1
}

# 60-second safety confirmation timer to prevent remote SSH lockout
run_with_rollback_timer() {
    local snap_override="${1:-}"
    local timeout_sec="$AUTO_ROLLBACK_SECONDS"
    if [[ "$DRY_RUN" == true || "$FORCE_MODE" == true ]]; then
        return 0
    fi
    if ! confirm "Enable ${timeout_sec}s auto-rollback timer to prevent SSH lockout?"; then
        return 0
    fi

    local latest_snap="$snap_override"
    if [[ -z "$latest_snap" ]]; then
        latest_snap="$(readlink -f "${BACKUP_DIR}/latest.rules" 2>/dev/null || true)"
    fi
    if [[ -z "$latest_snap" || ! -f "$latest_snap" || -L "$latest_snap" ]]; then
        log_warn "No valid snapshot available for auto-rollback timer."
        return 0
    fi

    tx_begin "$latest_snap"
    echo ""
    log_warn "Changes applied! Type 'OK' and press Enter within ${timeout_sec} seconds to keep them."
    log_warn "Without confirmation, rules automatically roll back to $(basename "$latest_snap")."

    local reply="" rc=0
    safe_read -t "$timeout_sec" -p "  Confirm [OK]: " reply || rc=$?
    if ((rc == 0)) && [[ "${reply^^}" == "OK" ]]; then
        tx_end
        log_success "Changes confirmed and retained."
    else
        echo ""
        log_warn "Confirmation timed out or aborted; initiating automatic rollback..."
        tx_abort_rollback
    fi
}

# ------------------------------------------------------------------------------
# 3. Table & Chain Management (iptables)
# ------------------------------------------------------------------------------
ensure_iptables() {
    if [[ "$HAS_IPTABLES" == false ]]; then
        log_error "iptables is not installed on this system."
        return 1
    fi
    return 0
}

print_iptables_table() {
    local tbl="$1" chain="${2:-}"
    echo ""
    printf '  %sTable: %s%s%s\n' "${BOLD}${CYAN}" "$tbl" "${chain:+ | Chain: $chain}" "${RESET}"
    print_separator
    if [[ "$DRY_RUN" == true ]] && (( EUID != 0 )); then
        log_dryrun "iptables -t ${tbl} -n -L ${chain:+${chain} }-v --line-numbers"
        return 0
    fi
    if [[ -n "$chain" ]]; then
        iptables -t "$tbl" -n -L "$chain" -v --line-numbers
    else
        iptables -t "$tbl" -n -L -v --line-numbers
    fi
}

select_table() {
    echo "" >&2
    printf '  %sSelect Table:%s\n' "${BOLD}" "${RESET}" >&2
    echo "    1) filter   (default)" >&2
    echo "    2) nat" >&2
    echo "    3) mangle" >&2
    echo "    4) raw" >&2
    echo "    5) security" >&2
    local t_opt=""
    if ! safe_read -p "  Selection [1-5, default 1, c=cancel]: " t_opt || is_cancel "$t_opt"; then
        return 1
    fi
    case "${t_opt:-1}" in
        1) printf 'filter\n' ;;
        2) printf 'nat\n' ;;
        3) printf 'mangle\n' ;;
        4) printf 'raw\n' ;;
        5) printf 'security\n' ;;
        *) log_warn "Invalid selection; defaulting to 'filter'." >&2; printf 'filter\n' ;;
    esac
}

create_chain_action() {
    local tbl="$1" cname="$2"
    create_snapshot "new_chain" || true
    if run_cmd iptables -t "$tbl" -N "$cname"; then
        log_success "Chain '$cname' created in table '$tbl'."
    else
        log_error "Failed to create chain '$cname'."
        return 1
    fi
}

delete_chain_action() {
    local tbl="$1" cname="$2"
    create_snapshot "del_chain" || true
    if run_cmd iptables -t "$tbl" -F "$cname" && run_cmd iptables -t "$tbl" -X "$cname"; then
        log_success "Chain '$cname' deleted from table '$tbl'."
    else
        log_error "Failed to delete chain '$cname' (ensure it exists and is unreferenced)."
        return 1
    fi
}

flush_chain_action() {
    local tbl="$1" cname="$2"
    create_snapshot "flush_${tbl}" || true
    if [[ -n "$cname" ]]; then
        run_cmd iptables -t "$tbl" -F "$cname" && log_success "Flushed chain '$cname' in table '$tbl'."
    else
        run_cmd iptables -t "$tbl" -F && log_success "Flushed all chains in table '$tbl'."
    fi
}

menu_tables_chains() {
    ensure_iptables || { pause_and_clear; return 0; }
    local opt="" tbl="" cname="" rc=0
    while true; do
        clear_screen
        print_banner "TABLES & CHAINS MANAGEMENT" "Inspect, create, delete, or flush iptables chains"
        print_status_bar
        echo "    1) Show rules by table (-n -L -v --line-numbers)"
        echo "    2) Create custom user chain (-N)"
        echo "    3) Delete custom user chain (-X)"
        echo "    4) Flush chain or entire table (-F)"
        echo "    0) Back to Main Menu"
        print_separator
        rc=0
        safe_read -p "  Select an option [0-4]: " opt || rc=$?
        if ((rc != 0)) || is_back "$opt"; then
            clear_screen
            return 0
        fi
        case "$opt" in
            1)
                tbl="$(select_table)" || { log_info "Cancelled."; pause_and_clear; continue; }
                print_iptables_table "$tbl"
                pause_and_clear
                ;;
            2)
                tbl="$(select_table)" || { log_info "Cancelled."; pause_and_clear; continue; }
                if ! safe_read -p "  New custom chain name (c=cancel): " cname || is_cancel "$cname"; then
                    log_info "Cancelled."
                elif ! is_valid_chain_name "$cname"; then
                    log_warn "Invalid chain name (1-28 chars: A-Z, a-z, 0-9, _, ., -)."
                elif is_builtin_chain "${cname^^}"; then
                    log_warn "'$cname' is a reserved built-in chain name."
                else
                    echo ""
                    printf '  %sCreate Chain Summary:%s\n' "${BOLD}" "${RESET}"
                    printf '    Table : %s\n' "$tbl"
                    printf '    Chain : %s\n' "$cname"
                    if confirm "Create custom chain '${cname}' in table '${tbl}'?"; then
                        with_mutation_lock create_chain_action "$tbl" "$cname"
                    fi
                fi
                pause_and_clear
                ;;
            3)
                tbl="$(select_table)" || { log_info "Cancelled."; pause_and_clear; continue; }
                if ! safe_read -p "  Custom chain name to delete (c=cancel): " cname || is_cancel "$cname"; then
                    log_info "Cancelled."
                elif ! is_valid_chain_name "$cname"; then
                    log_warn "Invalid chain name."
                elif is_builtin_chain "${cname^^}"; then
                    log_error "Built-in chain '$cname' cannot be deleted."
                else
                    echo ""
                    printf '  %sDelete Chain Summary:%s\n' "${BOLD}" "${RESET}"
                    printf '    Table : %s\n' "$tbl"
                    printf '    Chain : %s (flush + delete)\n' "$cname"
                    if confirm "Delete chain '${cname}' from table '${tbl}'?"; then
                        with_mutation_lock delete_chain_action "$tbl" "$cname"
                    fi
                fi
                pause_and_clear
                ;;
            4)
                tbl="$(select_table)" || { log_info "Cancelled."; pause_and_clear; continue; }
                if ! safe_read -p "  Chain to flush (Enter=ALL chains in ${tbl}, c=cancel): " cname || is_cancel "$cname"; then
                    log_info "Cancelled."
                elif [[ -n "$cname" ]] && ! is_valid_chain_name "$cname"; then
                    log_warn "Invalid chain name."
                else
                    echo ""
                    printf '  %sFlush Summary:%s\n' "${BOLD}" "${RESET}"
                    printf '    Table : %s\n' "$tbl"
                    printf '    Scope : %s\n' "${cname:-ALL chains}"
                    if confirm "WARNING: Flush ${cname:-ALL chains} in table '${tbl}'?"; then
                        with_mutation_lock flush_chain_action "$tbl" "$cname"
                    fi
                fi
                pause_and_clear
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 4. Interactive Rule Builder (Idempotent, Guided Parameters)
# ------------------------------------------------------------------------------
apply_rule_idempotent() {
    local tbl="$1" mode="$2" pos="$3" chain="$4"
    shift 4
    local rule_args=("$@")

    # Skip duplicates using iptables -C
    if [[ "$DRY_RUN" == false ]] && iptables -t "$tbl" -C "$chain" "${rule_args[@]+"${rule_args[@]}"}" 2>/dev/null; then
        log_warn "Rule already exists in table '$tbl' chain '$chain' (skipped duplicate)."
        return 0
    fi

    if [[ "$mode" == "I" && -n "$pos" ]]; then
        run_cmd iptables -t "$tbl" -I "$chain" "$pos" "${rule_args[@]+"${rule_args[@]}"}"
    elif [[ "$mode" == "I" ]]; then
        run_cmd iptables -t "$tbl" -I "$chain" "${rule_args[@]+"${rule_args[@]}"}"
    else
        run_cmd iptables -t "$tbl" -A "$chain" "${rule_args[@]+"${rule_args[@]}"}"
    fi
}

rb_fmt() {
    if [[ -n "${1-}" ]]; then
        printf '%s%s%s' "$GREEN" "$(sanitize_terminal_text "$1")" "$RESET"
    else
        printf '%s[empty]%s' "$DIM" "$RESET"
    fi
}

# Assemble RULE_ARGS only from populated parameters (uses dynamic scoping for Bash 4.0-4.2)
build_rule_args() {
    RULE_ARGS=()

    [[ -n "$rb_proto" && "$rb_proto" != "all" ]] && RULE_ARGS+=(-p "$rb_proto")
    [[ -n "$rb_src" ]] && RULE_ARGS+=(-s "$rb_src")
    [[ -n "$rb_dst" ]] && RULE_ARGS+=(-d "$rb_dst")
    [[ -n "$rb_iif" ]] && RULE_ARGS+=(-i "$rb_iif")
    [[ -n "$rb_oif" ]] && RULE_ARGS+=(-o "$rb_oif")

    if [[ "$rb_proto" =~ ^(tcp|udp)$ ]]; then
        if [[ -n "$rb_sport" ]]; then
            if [[ "$rb_sport" == *,* ]]; then
                RULE_ARGS+=(-m multiport --sports "$rb_sport")
            else
                RULE_ARGS+=(--sport "$rb_sport")
            fi
        fi
        if [[ -n "$rb_dport" ]]; then
            if [[ "$rb_dport" == *,* ]]; then
                RULE_ARGS+=(-m multiport --dports "$rb_dport")
            else
                RULE_ARGS+=(--dport "$rb_dport")
            fi
        fi
    fi

    if [[ "$rb_proto" == "tcp" && -n "$rb_tcpflags" ]]; then
        local _tf=()
        read -r -a _tf <<< "$rb_tcpflags"
        ((${#_tf[@]} > 0)) && RULE_ARGS+=(--tcp-flags "${_tf[@]}")
    fi

    [[ -n "$rb_mac" ]]   && RULE_ARGS+=(-m mac --mac-source "$rb_mac")
    [[ -n "$rb_state" ]] && RULE_ARGS+=(-m conntrack --ctstate "$rb_state")
    [[ -n "$rb_limit" ]] && RULE_ARGS+=(-m limit --limit "$rb_limit" --limit-burst "${rb_burst:-5}")

    if [[ -n "$rb_recent" ]]; then
        if [[ "${rb_recent,,}" == "set" ]]; then
            RULE_ARGS+=(-m recent --set --rsource)
        else
            local r_sec="${rb_recent%/*}"
            local r_hit="${rb_recent#*/}"
            RULE_ARGS+=(-m recent --update --seconds "${r_sec:-60}" --hitcount "${r_hit:-20}" --rsource)
        fi
    fi

    [[ -n "$rb_comment" ]] && RULE_ARGS+=(-m comment --comment "$rb_comment")

    if [[ -n "$rb_action" ]]; then
        RULE_ARGS+=(-j "$rb_action")
        case "$rb_action" in
            REJECT)   [[ -n "$rb_reject_with" ]] && RULE_ARGS+=(--reject-with "$rb_reject_with") ;;
            LOG)      [[ -n "$rb_log_prefix" ]]  && RULE_ARGS+=(--log-prefix "$rb_log_prefix") ;;
            DNAT)     [[ -n "$rb_to_dest" ]]     && RULE_ARGS+=(--to-destination "$rb_to_dest") ;;
            SNAT)     [[ -n "$rb_to_src" ]]      && RULE_ARGS+=(--to-source "$rb_to_src") ;;
            REDIRECT) [[ -n "$rb_to_ports" ]]    && RULE_ARGS+=(--to-ports "$rb_to_ports") ;;
        esac
    fi
}

print_rule_summary() {
    local preview_str="$1"
    echo ""
    printf '  %sRule Application Summary%s\n' "${BOLD}${CYAN}" "${RESET}"
    print_separator
    printf '    %-18s : %s / %s (%s%s)\n' "Target" "$rb_table" "$rb_chain" "$rb_mode" "${rb_pos:+ #$rb_pos}"
    [[ -n "$rb_proto" ]]   && printf '    %-18s : %s\n' "Protocol" "$rb_proto"
    [[ -n "$rb_src" ]]     && printf '    %-18s : %s\n' "Source IP" "$rb_src"
    [[ -n "$rb_dst" ]]     && printf '    %-18s : %s\n' "Destination IP" "$rb_dst"
    [[ -n "$rb_sport" ]]   && printf '    %-18s : %s\n' "Source Port" "$rb_sport"
    [[ -n "$rb_dport" ]]   && printf '    %-18s : %s\n' "Destination Port" "$rb_dport"
    [[ -n "$rb_iif" ]]     && printf '    %-18s : %s\n' "In Interface" "$rb_iif"
    [[ -n "$rb_oif" ]]     && printf '    %-18s : %s\n' "Out Interface" "$rb_oif"
    [[ -n "$rb_state" ]]   && printf '    %-18s : %s\n' "Conn. State" "$rb_state"
    [[ -n "$rb_mac" ]]     && printf '    %-18s : %s\n' "Source MAC" "$rb_mac"
    [[ -n "$rb_tcpflags" ]] && printf '    %-18s : %s\n' "TCP Flags" "$rb_tcpflags"
    [[ -n "$rb_limit" ]]   && printf '    %-18s : %s (burst %s)\n' "Rate Limit" "$rb_limit" "${rb_burst:-5}"
    [[ -n "$rb_recent" ]]  && printf '    %-18s : %s\n' "Recent Tracker" "$rb_recent"
    [[ -n "$rb_comment" ]] && printf '    %-18s : %s\n' "Comment" "$(sanitize_terminal_text "$rb_comment")"
    printf '    %-18s : %s\n' "Action (-j)" "$rb_action"
    printf '    %-18s : %s%s%s\n' "Command" "$CYAN" "$preview_str" "$RESET"
    print_separator
}

apply_builder_rule_action() {
    local tbl="$1" mode="$2" pos="$3" chain="$4" action="$5"
    shift 5
    local args=("$@")
    if [[ "$tbl" == "nat" && "$action" =~ ^(DNAT|SNAT|MASQUERADE)$ ]]; then
        enable_ip_forward
    fi
    create_snapshot "builder_add_rule" || true
    if apply_rule_idempotent "$tbl" "$mode" "$pos" "$chain" "${args[@]+"${args[@]}"}"; then
        log_success "Rule processed successfully."
        return 0
    fi
    log_error "Failed to apply rule."
    return 1
}

menu_add_rule() {
    ensure_iptables || { pause_and_clear; return 0; }

    local rb_table="filter" rb_chain="INPUT" rb_mode="A" rb_pos=""
    local rb_proto="" rb_src="" rb_dst="" rb_sport="" rb_dport=""
    local rb_iif="" rb_oif="" rb_state="" rb_mac="" rb_tcpflags=""
    local rb_limit="" rb_burst="" rb_recent="" rb_comment=""
    local rb_action="ACCEPT" rb_reject_with="" rb_log_prefix=""
    local rb_to_dest="" rb_to_src="" rb_to_ports=""

    local sel="" v="" mode_label="" preview_str="" rc=0
    local preview_args=()

    while true; do
        build_rule_args
        mode_label="$rb_mode"
        [[ "$rb_mode" == "I" && -n "$rb_pos" ]] && mode_label="I #${rb_pos}"
        preview_args=(iptables -t "$rb_table" "-${rb_mode}" "$rb_chain")
        [[ "$rb_mode" == "I" && -n "$rb_pos" ]] && preview_args+=("$rb_pos")
        preview_args+=("${RULE_ARGS[@]+"${RULE_ARGS[@]}"}")
        preview_str="$(fmt_cmd_preview "${preview_args[@]}")"

        clear_screen
        print_banner "INTERACTIVE RULE BUILDER" "Fill only the parameters you need; empty fields are omitted"
        print_status_bar

        printf '  %s[ GENERAL ]%s\n' "${BOLD}" "${RESET}"
        printf '    %-4s %-18s : %s\n' "1)"  "Table"           "$(rb_fmt "$rb_table")"
        printf '    %-4s %-18s : %s\n' "2)"  "Chain"           "$(rb_fmt "$rb_chain")"
        printf '    %-4s %-18s : %s\n' "3)"  "Mode / Position" "$(rb_fmt "$mode_label")"
        printf '    %-4s %-18s : %s\n' "4)"  "Protocol"        "$(rb_fmt "$rb_proto")"
        printf '    %-4s %-18s : %s\n' "5)"  "Src. Address"    "$(rb_fmt "$rb_src")"
        printf '    %-4s %-18s : %s\n' "6)"  "Dst. Address"    "$(rb_fmt "$rb_dst")"
        printf '    %-4s %-18s : %s\n' "7)"  "Src. Port"       "$(rb_fmt "$rb_sport")"
        printf '    %-4s %-18s : %s\n' "8)"  "Dst. Port"       "$(rb_fmt "$rb_dport")"
        printf '    %-4s %-18s : %s\n' "9)"  "In. Interface"   "$(rb_fmt "$rb_iif")"
        printf '    %-4s %-18s : %s\n' "10)" "Out. Interface"  "$(rb_fmt "$rb_oif")"

        echo ""
        printf '  %s[ ADVANCED & EXTRA ]%s\n' "${BOLD}" "${RESET}"
        printf '    %-4s %-18s : %s\n' "11)" "Conn. State"     "$(rb_fmt "$rb_state")"
        printf '    %-4s %-18s : %s\n' "12)" "Src. MAC"        "$(rb_fmt "$rb_mac")"
        printf '    %-4s %-18s : %s\n' "13)" "TCP Flags"       "$(rb_fmt "$rb_tcpflags")"
        printf '    %-4s %-18s : %s\n' "14)" "Rate Limit"      "$(rb_fmt "${rb_limit}${rb_limit:+${rb_burst:+ (burst ${rb_burst})}}")"
        printf '    %-4s %-18s : %s\n' "15)" "Recent Tracker"  "$(rb_fmt "$rb_recent")"
        printf '    %-4s %-18s : %s\n' "16)" "Comment"         "$(rb_fmt "$rb_comment")"

        echo ""
        printf '  %s[ ACTION ]%s\n' "${BOLD}" "${RESET}"
        printf '    %-4s %-18s : %s\n' "17)" "Action (-j)"     "$(rb_fmt "$rb_action")"
        case "$rb_action" in
            REJECT)   printf '    %-4s %-18s : %s\n' "18)" "Reject With"    "$(rb_fmt "$rb_reject_with")" ;;
            LOG)      printf '    %-4s %-18s : %s\n' "18)" "Log Prefix"     "$(rb_fmt "$rb_log_prefix")" ;;
            DNAT)     printf '    %-4s %-18s : %s\n' "18)" "To Destination" "$(rb_fmt "$rb_to_dest")" ;;
            SNAT)     printf '    %-4s %-18s : %s\n' "18)" "To Source"      "$(rb_fmt "$rb_to_src")" ;;
            REDIRECT) printf '    %-4s %-18s : %s\n' "18)" "To Ports"       "$(rb_fmt "$rb_to_ports")" ;;
        esac

        if [[ ( -n "$rb_sport" || -n "$rb_dport" ) && ! "$rb_proto" =~ ^(tcp|udp)$ ]]; then
            echo ""
            printf '  %s[!] Ports are set, but Protocol is not tcp/udp (ports omitted from preview).%s\n' "$YELLOW" "$RESET"
        fi
        if [[ -n "$rb_tcpflags" && "$rb_proto" != "tcp" ]]; then
            echo ""
            printf '  %s[!] TCP Flags are set, but Protocol is not tcp (flags omitted from preview).%s\n' "$YELLOW" "$RESET"
        fi
        if [[ "$rb_action" =~ ^(DNAT|SNAT|MASQUERADE|REDIRECT)$ && "$rb_table" != "nat" ]]; then
            echo ""
            printf '  %s[!] Action '\''%s'\'' is normally used in table '\''nat'\'' (current: %s).%s\n' "$YELLOW" "$rb_action" "$rb_table" "$RESET"
        fi

        echo ""
        printf '  %sLive Preview:%s\n' "${BOLD}" "${RESET}"
        printf '    %s%s%s\n' "$CYAN" "$preview_str" "$RESET"
        print_separator
        printf '    [%sA%s] Apply Rule   [%sR%s] Reset Form   [%s0%s] Back to Main Menu\n' \
            "${GREEN}${BOLD}" "$RESET" "${YELLOW}${BOLD}" "$RESET" "${RED}${BOLD}" "$RESET"
        printf '  %s  Enter 1-18 to edit; bare Enter clears optional fields; '\''c'\'' cancels edit.%s\n' "$DIM" "$RESET"

        rc=0
        safe_read -p "  Selection: " sel || rc=$?
        if ((rc != 0)) || is_back "$sel"; then
            clear_screen
            return 0
        fi

        case "${sel^^}" in
            1)
                safe_read -p "  Table [filter/nat/mangle/raw/security] (Enter=${rb_table}, c=cancel): " v || continue
                is_cancel "$v" && continue
                [[ -z "$v" ]] && continue
                if [[ "${v,,}" =~ ^(filter|nat|mangle|raw|security)$ ]]; then
                    rb_table="${v,,}"
                else
                    log_warn "Invalid table name."
                    sleep 1
                fi
                ;;
            2)
                safe_read -p "  Chain [INPUT/OUTPUT/FORWARD/PREROUTING/POSTROUTING/custom] (Enter=${rb_chain}, c=cancel): " v || continue
                is_cancel "$v" && continue
                [[ -z "$v" ]] && continue
                if is_valid_chain_name "$v"; then
                    rb_chain="$v"
                else
                    log_warn "Invalid chain name (1-28 chars: A-Z, a-z, 0-9, _, ., -)."
                    sleep 1
                fi
                ;;
            3)
                safe_read -p "  Mode [A=Append / I=Insert] (Enter=${rb_mode}, c=cancel): " v || continue
                is_cancel "$v" && continue
                v="${v^^}"
                if [[ -n "$v" ]]; then
                    if [[ "$v" =~ ^(A|I)$ ]]; then
                        rb_mode="$v"
                    else
                        log_warn "Mode must be A or I."
                        sleep 1
                        continue
                    fi
                fi
                if [[ "$rb_mode" == "I" ]]; then
                    safe_read -p "  Insert position (>=1, Enter=top position 1, c=cancel): " v || continue
                    is_cancel "$v" && continue
                    if [[ -z "$v" || "$v" =~ ^[1-9][0-9]*$ ]]; then
                        rb_pos="$v"
                    else
                        log_warn "Position must be a positive integer."
                        sleep 1
                    fi
                else
                    rb_pos=""
                fi
                ;;
            4)
                safe_read -p "  Protocol [tcp/udp/icmp/all] (Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                v="${v,,}"
                if [[ -z "$v" || "$v" =~ ^(tcp|udp|icmp|all)$ ]]; then
                    rb_proto="$v"
                else
                    log_warn "Protocol must be tcp, udp, icmp, or all."
                    sleep 1
                fi
                ;;
            5)
                safe_read -p "  Src. Address / CIDR (e.g. 192.168.1.0/24; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                if [[ -z "$v" ]] || is_valid_ip_or_cidr "$v"; then
                    rb_src="$v"
                else
                    log_warn "Invalid IPv4/CIDR or hostname."
                    sleep 1
                fi
                ;;
            6)
                safe_read -p "  Dst. Address / CIDR (e.g. 10.0.0.5; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                if [[ -z "$v" ]] || is_valid_ip_or_cidr "$v"; then
                    rb_dst="$v"
                else
                    log_warn "Invalid IPv4/CIDR or hostname."
                    sleep 1
                fi
                ;;
            7)
                safe_read -p "  Src. Port (e.g. 1024:65535 or 80,443; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                if [[ -z "$v" ]] || is_valid_port_spec "$v"; then
                    rb_sport="$v"
                else
                    log_warn "Invalid port specification (1-65535, optional range or comma list)."
                    sleep 1
                fi
                ;;
            8)
                safe_read -p "  Dst. Port (e.g. 22 or 80,443; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                if [[ -z "$v" ]] || is_valid_port_spec "$v"; then
                    rb_dport="$v"
                else
                    log_warn "Invalid port specification (1-65535, optional range or comma list)."
                    sleep 1
                fi
                ;;
            9)
                safe_read -p "  In. Interface (e.g. eth0 or tun0; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                if [[ -z "$v" ]] || is_valid_iface "$v"; then
                    rb_iif="$v"
                else
                    log_warn "Invalid interface name."
                    sleep 1
                fi
                ;;
            10)
                safe_read -p "  Out. Interface (e.g. eth0; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                if [[ -z "$v" ]] || is_valid_iface "$v"; then
                    rb_oif="$v"
                else
                    log_warn "Invalid interface name."
                    sleep 1
                fi
                ;;
            11)
                safe_read -p "  Conn. State (NEW,ESTABLISHED,RELATED,INVALID; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                if [[ -z "$v" ]] || is_valid_ctstate "$v"; then
                    rb_state="${v^^}"
                else
                    log_warn "Invalid state list (use NEW,ESTABLISHED,RELATED,INVALID,UNTRACKED,SNAT,DNAT)."
                    sleep 1
                fi
                ;;
            12)
                safe_read -p "  Src. MAC Address (e.g. AA:BB:CC:DD:EE:FF; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                if [[ -z "$v" ]] || is_valid_mac "$v"; then
                    rb_mac="${v^^}"
                else
                    log_warn "Invalid MAC address format."
                    sleep 1
                fi
                ;;
            13)
                safe_read -p "  TCP Flags (e.g. SYN,ACK,FIN,RST SYN; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                if [[ -z "$v" ]] || is_valid_tcp_flags "$v"; then
                    rb_tcpflags="${v^^}"
                else
                    log_warn "Format must be '<MASK> <COMP>', e.g. 'SYN,ACK,FIN,RST SYN'."
                    sleep 1
                fi
                ;;
            14)
                safe_read -p "  Rate Limit (e.g. 25/minute; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                if [[ -z "$v" ]]; then
                    rb_limit=""; rb_burst=""
                elif is_valid_rate_limit "$v"; then
                    rb_limit="$v"
                    safe_read -p "  Limit Burst (>=1, Enter=default 5, c=cancel): " v || continue
                    if ! is_cancel "$v"; then
                        if [[ -z "$v" || "$v" =~ ^[1-9][0-9]*$ ]]; then
                            rb_burst="$v"
                        else
                            log_warn "Burst must be a positive integer."
                            sleep 1
                        fi
                    fi
                else
                    log_warn "Invalid rate limit (examples: 25/minute, 10/second, 100/hour)."
                    sleep 1
                fi
                ;;
            15)
                safe_read -p "  Recent Tracker ('set' or seconds/hits, e.g. 60/20; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                v="${v,,}"
                if [[ -z "$v" || "$v" == "set" || "$v" =~ ^[1-9][0-9]*/[1-9][0-9]*$ ]]; then
                    rb_recent="$v"
                else
                    log_warn "Format must be 'set' or <seconds>/<hits> (e.g. 60/20)."
                    sleep 1
                fi
                ;;
            16)
                safe_read -p "  Comment (max 255 chars; Enter=clear, c=cancel): " v || continue
                is_cancel "$v" && continue
                v="$(sanitize_terminal_text "$v")"
                if ((${#v} > 255)); then
                    log_warn "Comment exceeds 255 characters."
                    sleep 1
                else
                    rb_comment="$v"
                fi
                ;;
            17)
                safe_read -p "  Action [ACCEPT/DROP/REJECT/LOG/RETURN/MASQUERADE/DNAT/SNAT/REDIRECT/chain] (Enter=${rb_action}, c=cancel): " v || continue
                is_cancel "$v" && continue
                [[ -z "$v" ]] && continue
                if is_valid_chain_name "$v"; then
                    rb_action="$v"
                else
                    log_warn "Invalid action/target name."
                    sleep 1
                fi
                ;;
            18)
                case "$rb_action" in
                    REJECT)
                        safe_read -p "  Reject With (e.g. tcp-reset / icmp-port-unreachable; Enter=clear, c=cancel): " v || continue
                        is_cancel "$v" && continue
                        rb_reject_with="$(sanitize_terminal_text "$v")"
                        ;;
                    LOG)
                        safe_read -p "  Log Prefix (e.g. '[FW-DROP] '; Enter=clear, c=cancel): " v || continue
                        is_cancel "$v" && continue
                        rb_log_prefix="$(sanitize_terminal_text "$v")"
                        ;;
                    DNAT)
                        safe_read -p "  To Destination (e.g. 192.168.1.10:80; Enter=clear, c=cancel): " v || continue
                        is_cancel "$v" && continue
                        if [[ -z "$v" ]] || is_valid_to_dest "$v"; then
                            rb_to_dest="$v"
                        else
                            log_warn "Invalid DNAT destination (use IP or IP:port)."
                            sleep 1
                        fi
                        ;;
                    SNAT)
                        safe_read -p "  To Source (e.g. 203.0.113.1; Enter=clear, c=cancel): " v || continue
                        is_cancel "$v" && continue
                        if [[ -z "$v" ]] || is_valid_to_dest "$v"; then
                            rb_to_src="$v"
                        else
                            log_warn "Invalid SNAT source address."
                            sleep 1
                        fi
                        ;;
                    REDIRECT)
                        safe_read -p "  To Ports (e.g. 8080; Enter=clear, c=cancel): " v || continue
                        is_cancel "$v" && continue
                        if [[ -z "$v" ]] || is_valid_single_port "$v"; then
                            rb_to_ports="$v"
                        else
                            log_warn "Invalid port (1-65535)."
                            sleep 1
                        fi
                        ;;
                    *)
                        log_warn "Option 18 applies only to REJECT, LOG, DNAT, SNAT, or REDIRECT."
                        sleep 1
                        ;;
                esac
                ;;
            R)
                rb_table="filter"; rb_chain="INPUT"; rb_mode="A"; rb_pos=""
                rb_proto=""; rb_src=""; rb_dst=""; rb_sport=""; rb_dport=""
                rb_iif=""; rb_oif=""; rb_state=""; rb_mac=""; rb_tcpflags=""
                rb_limit=""; rb_burst=""; rb_recent=""; rb_comment=""
                rb_action="ACCEPT"; rb_reject_with=""; rb_log_prefix=""
                rb_to_dest=""; rb_to_src=""; rb_to_ports=""
                log_info "Form reset to defaults."
                sleep 1
                ;;
            A)
                if [[ -z "$rb_action" ]]; then
                    log_warn "Action (-j) is required before applying the rule."
                    sleep 1
                    continue
                fi
                if [[ ( -n "$rb_sport" || -n "$rb_dport" ) && ! "$rb_proto" =~ ^(tcp|udp)$ ]]; then
                    log_warn "Protocol must be tcp or udp when Src/Dst Port is set."
                    sleep 2
                    continue
                fi
                if [[ -n "$rb_tcpflags" && "$rb_proto" != "tcp" ]]; then
                    log_warn "Protocol must be tcp when TCP Flags are set."
                    sleep 2
                    continue
                fi
                if [[ "$rb_action" =~ ^(DNAT|SNAT|MASQUERADE|REDIRECT)$ && "$rb_table" != "nat" ]]; then
                    if ! confirm "Action '${rb_action}' is typically used in table 'nat'. Continue on '${rb_table}'?"; then
                        continue
                    fi
                fi

                print_rule_summary "$preview_str"
                if confirm "Apply this firewall rule?"; then
                    with_mutation_lock apply_builder_rule_action \
                        "$rb_table" "$rb_mode" "$rb_pos" "$rb_chain" "$rb_action" "${RULE_ARGS[@]+"${RULE_ARGS[@]}"}"
                    pause_and_clear
                    return 0
                fi
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                ;;
        esac
    done
}

delete_rule_action() {
    local tbl="$1" chain="$2" rnum="$3"
    create_snapshot "del_rule" || true
    if run_cmd iptables -t "$tbl" -D "$chain" "$rnum"; then
        log_success "Rule #${rnum} deleted from ${tbl}/${chain}."
    else
        log_error "Failed to delete rule #${rnum} from ${tbl}/${chain}."
        return 1
    fi
}

menu_delete_rule() {
    ensure_iptables || { pause_and_clear; return 0; }
    clear_screen
    print_banner "DELETE FIREWALL RULE" "Remove an iptables rule by line number"
    print_status_bar

    local tbl="" chain="" rnum=""
    tbl="$(select_table)" || { log_info "Cancelled."; pause_and_clear; return 0; }
    if ! safe_read -p "  Chain name [default INPUT, c=cancel]: " chain || is_cancel "$chain"; then
        log_info "Cancelled."
        pause_and_clear
        return 0
    fi
    chain="${chain:-INPUT}"
    if ! is_valid_chain_name "$chain"; then
        log_warn "Invalid chain name."
        pause_and_clear
        return 0
    fi

    print_iptables_table "$tbl" "$chain"
    echo ""
    if ! safe_read -p "  Rule number to delete (0/c=cancel): " rnum || is_back "$rnum"; then
        log_info "Cancelled."
        pause_and_clear
        return 0
    fi
    if [[ "$rnum" =~ ^[1-9][0-9]*$ ]]; then
        echo ""
        printf '  %sDelete Rule Summary:%s\n' "${BOLD}" "${RESET}"
        printf '    Table  : %s\n' "$tbl"
        printf '    Chain  : %s\n' "$chain"
        printf '    Rule # : %s\n' "$rnum"
        if confirm "Delete rule #${rnum} from ${tbl}/${chain}?"; then
            with_mutation_lock delete_rule_action "$tbl" "$chain" "$rnum"
        fi
    else
        log_warn "Invalid rule number."
    fi
    pause_and_clear
}

# ------------------------------------------------------------------------------
# 5. NAT, DNAT, SNAT, Masquerade & Port Forwarding
# ------------------------------------------------------------------------------
enable_ip_forward() {
    local current
    current="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0)"
    if [[ "$current" == "1" ]]; then
        log_info "net.ipv4.ip_forward is already enabled (1)."
        return 0
    fi
    if confirm "NAT/forwarding requires net.ipv4.ip_forward=1. Enable it now?"; then
        run_cmd sysctl -w net.ipv4.ip_forward=1 && log_success "IPv4 forwarding enabled."
    fi
}

nat_snat_action() {
    local oif="$1" src_net="$2" to_ip="$3"
    enable_ip_forward
    create_snapshot "nat_snat" || true
    local args=()
    [[ -n "$oif" ]] && args+=(-o "$oif")
    [[ -n "$src_net" ]] && args+=(-s "$src_net")
    args+=(-j SNAT --to-source "$to_ip")
    apply_rule_idempotent nat A "" POSTROUTING "${args[@]}" && log_success "SNAT rule applied."
}

nat_dnat_action() {
    local proto="$1" dport="$2" to_dest="$3"
    enable_ip_forward
    create_snapshot "nat_dnat" || true
    apply_rule_idempotent nat A "" PREROUTING -p "$proto" --dport "$dport" -j DNAT --to-destination "$to_dest" && log_success "DNAT rule applied."
}

nat_masq_action() {
    local oif="$1" src_net="$2"
    enable_ip_forward
    create_snapshot "nat_masq" || true
    local args=(-o "$oif")
    [[ -n "$src_net" ]] && args+=(-s "$src_net")
    args+=(-j MASQUERADE)
    apply_rule_idempotent nat A "" POSTROUTING "${args[@]}" && log_success "MASQUERADE rule applied."
}

nat_portfwd_action() {
    local iif="$1" proto="$2" ext_port="$3" int_ip="$4" int_port="$5"
    enable_ip_forward
    create_snapshot "nat_portfwd" || true
    local snap=""
    snap="$(readlink -f "${BACKUP_DIR}/latest.rules" 2>/dev/null || true)"
    local pre_args=(-p "$proto" --dport "$ext_port" -j DNAT --to-destination "${int_ip}:${int_port}")
    [[ -n "$iif" ]] && pre_args=(-i "$iif" "${pre_args[@]}")

    if ! apply_rule_idempotent nat A "" PREROUTING "${pre_args[@]}"; then
        log_error "Failed to apply PREROUTING DNAT rule."
        return 1
    fi
    if ! apply_rule_idempotent filter A "" FORWARD -p "$proto" -d "$int_ip" --dport "$int_port" -j ACCEPT; then
        log_error "Failed to apply FORWARD ACCEPT rule."
        if [[ -n "$snap" && -f "$snap" && ! -L "$snap" && "$DRY_RUN" == false ]]; then
            log_warn "Rolling back partial port-forwarding change..."
            rollback_snapshot "$snap" "skip_confirm" || true
        fi
        return 1
    fi
    log_success "Port forwarding ${ext_port}/${proto} -> ${int_ip}:${int_port} applied."
}

nat_redirect_action() {
    local proto="$1" from_port="$2" to_port="$3"
    create_snapshot "nat_redirect" || true
    apply_rule_idempotent nat A "" PREROUTING -p "$proto" --dport "$from_port" -j REDIRECT --to-ports "$to_port" && log_success "REDIRECT rule applied."
}

menu_nat() {
    ensure_iptables || { pause_and_clear; return 0; }
    local opt="" oif="" iif="" src_net="" to_ip="" proto="" dport="" to_dest=""
    local ext_port="" int_ip="" int_port="" from_port="" to_port="" rc=0
    while true; do
        clear_screen
        print_banner "NAT & PORT FORWARDING" "SNAT, DNAT, Masquerade, Port Forwarding, and REDIRECT"
        print_status_bar
        echo "    1) SNAT (-t nat POSTROUTING --to-source)"
        echo "    2) DNAT (-t nat PREROUTING --to-destination)"
        echo "    3) Masquerade (gateway / router)"
        echo "    4) Port Forwarding (external port -> internal IP:port)"
        echo "    5) REDIRECT (local port redirection)"
        echo "    6) Show NAT table"
        echo "    0) Back to Main Menu"
        print_separator
        rc=0
        safe_read -p "  Select an option [0-6]: " opt || rc=$?
        if ((rc != 0)) || is_back "$opt"; then
            clear_screen
            return 0
        fi
        case "$opt" in
            1)
                oif=""; src_net=""; to_ip=""
                safe_read -p "  Outbound interface (-o, optional, e.g. eth0; c=cancel): " oif || continue
                is_cancel "$oif" && continue
                if [[ -n "$oif" ]] && ! is_valid_iface "$oif"; then
                    log_warn "Invalid interface name."; pause_and_clear; continue
                fi
                safe_read -p "  Source subnet (-s, optional, e.g. 192.168.1.0/24; c=cancel): " src_net || continue
                is_cancel "$src_net" && continue
                if [[ -n "$src_net" ]] && ! is_valid_ip_or_cidr "$src_net"; then
                    log_warn "Invalid source CIDR."; pause_and_clear; continue
                fi
                safe_read -p "  Public SNAT IP (--to-source; c=cancel): " to_ip || continue
                is_cancel "$to_ip" && continue
                if [[ -z "$to_ip" ]] || ! is_valid_to_dest "$to_ip"; then
                    log_warn "Valid SNAT target IP is required."; pause_and_clear; continue
                fi
                echo ""
                printf '  %sSNAT Summary:%s\n' "${BOLD}" "${RESET}"
                printf '    Out Interface : %s\n' "${oif:-any}"
                printf '    Source Subnet : %s\n' "${src_net:-any}"
                printf '    To Source     : %s\n' "$to_ip"
                confirm "Apply SNAT rule?" && with_mutation_lock nat_snat_action "$oif" "$src_net" "$to_ip"
                pause_and_clear
                ;;
            2)
                proto=""; dport=""; to_dest=""
                safe_read -p "  Protocol [tcp/udp, default tcp; c=cancel]: " proto || continue
                is_cancel "$proto" && continue
                proto="${proto:-tcp}"; proto="${proto,,}"
                if [[ ! "$proto" =~ ^(tcp|udp)$ ]]; then
                    log_warn "Protocol must be tcp or udp."; pause_and_clear; continue
                fi
                safe_read -p "  Inbound port (--dport; c=cancel): " dport || continue
                is_cancel "$dport" && continue
                if ! is_valid_port_spec "$dport"; then
                    log_warn "Invalid port specification."; pause_and_clear; continue
                fi
                safe_read -p "  Destination (--to-destination, e.g. 192.168.1.10:80; c=cancel): " to_dest || continue
                is_cancel "$to_dest" && continue
                if ! is_valid_to_dest "$to_dest"; then
                    log_warn "Invalid destination (use IP or IP:port)."; pause_and_clear; continue
                fi
                echo ""
                printf '  %sDNAT Summary:%s\n' "${BOLD}" "${RESET}"
                printf '    Protocol       : %s\n' "$proto"
                printf '    Inbound Port   : %s\n' "$dport"
                printf '    To Destination : %s\n' "$to_dest"
                confirm "Apply DNAT rule?" && with_mutation_lock nat_dnat_action "$proto" "$dport" "$to_dest"
                pause_and_clear
                ;;
            3)
                oif=""; src_net=""
                safe_read -p "  Outbound internet interface (-o, e.g. eth0; c=cancel): " oif || continue
                is_cancel "$oif" && continue
                if [[ -z "$oif" ]] || ! is_valid_iface "$oif"; then
                    log_warn "Valid outbound interface is required."; pause_and_clear; continue
                fi
                safe_read -p "  Internal source subnet (-s, optional; c=cancel): " src_net || continue
                is_cancel "$src_net" && continue
                if [[ -n "$src_net" ]] && ! is_valid_ip_or_cidr "$src_net"; then
                    log_warn "Invalid source CIDR."; pause_and_clear; continue
                fi
                echo ""
                printf '  %sMASQUERADE Summary:%s\n' "${BOLD}" "${RESET}"
                printf '    Out Interface : %s\n' "$oif"
                printf '    Source Subnet : %s\n' "${src_net:-any}"
                confirm "Apply MASQUERADE rule?" && with_mutation_lock nat_masq_action "$oif" "$src_net"
                pause_and_clear
                ;;
            4)
                iif=""; proto=""; ext_port=""; int_ip=""; int_port=""
                safe_read -p "  Inbound interface (-i, optional, e.g. eth0; c=cancel): " iif || continue
                is_cancel "$iif" && continue
                if [[ -n "$iif" ]] && ! is_valid_iface "$iif"; then
                    log_warn "Invalid interface name."; pause_and_clear; continue
                fi
                safe_read -p "  Protocol [tcp/udp, default tcp; c=cancel]: " proto || continue
                is_cancel "$proto" && continue
                proto="${proto:-tcp}"; proto="${proto,,}"
                if [[ ! "$proto" =~ ^(tcp|udp)$ ]]; then
                    log_warn "Protocol must be tcp or udp."; pause_and_clear; continue
                fi
                safe_read -p "  External port (1-65535; c=cancel): " ext_port || continue
                is_cancel "$ext_port" && continue
                if ! is_valid_single_port "$ext_port"; then
                    log_warn "Invalid external port."; pause_and_clear; continue
                fi
                safe_read -p "  Internal target IP (c=cancel): " int_ip || continue
                is_cancel "$int_ip" && continue
                if ! is_valid_ip_or_cidr "$int_ip" || [[ "$int_ip" == */* ]]; then
                    log_warn "Invalid internal target IP."; pause_and_clear; continue
                fi
                safe_read -p "  Internal target port (1-65535; c=cancel): " int_port || continue
                is_cancel "$int_port" && continue
                if ! is_valid_single_port "$int_port"; then
                    log_warn "Invalid internal port."; pause_and_clear; continue
                fi
                echo ""
                printf '  %sPort Forwarding Summary:%s\n' "${BOLD}" "${RESET}"
                printf '    In Interface  : %s\n' "${iif:-any}"
                printf '    Forward Rule  : %s/%s -> %s:%s (DNAT + FORWARD ACCEPT)\n' "$ext_port" "$proto" "$int_ip" "$int_port"
                confirm "Apply port forwarding rules?" && with_mutation_lock nat_portfwd_action "$iif" "$proto" "$ext_port" "$int_ip" "$int_port"
                pause_and_clear
                ;;
            5)
                proto=""; from_port=""; to_port=""
                safe_read -p "  Protocol [tcp/udp, default tcp; c=cancel]: " proto || continue
                is_cancel "$proto" && continue
                proto="${proto:-tcp}"; proto="${proto,,}"
                if [[ ! "$proto" =~ ^(tcp|udp)$ ]]; then
                    log_warn "Protocol must be tcp or udp."; pause_and_clear; continue
                fi
                safe_read -p "  Source port (--dport; c=cancel): " from_port || continue
                is_cancel "$from_port" && continue
                if ! is_valid_single_port "$from_port"; then
                    log_warn "Invalid source port."; pause_and_clear; continue
                fi
                safe_read -p "  Local target port (--to-ports; c=cancel): " to_port || continue
                is_cancel "$to_port" && continue
                if ! is_valid_single_port "$to_port"; then
                    log_warn "Invalid target port."; pause_and_clear; continue
                fi
                echo ""
                printf '  %sREDIRECT Summary:%s\n' "${BOLD}" "${RESET}"
                printf '    Redirect : %s/%s -> local port %s\n' "$from_port" "$proto" "$to_port"
                confirm "Apply REDIRECT rule?" && with_mutation_lock nat_redirect_action "$proto" "$from_port" "$to_port"
                pause_and_clear
                ;;
            6)
                print_iptables_table nat
                pause_and_clear
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 6. Default Policy, Flush & Clean Reset
# ------------------------------------------------------------------------------
set_policy_action() {
    local chain="$1" policy="$2"
    create_snapshot "policy_${chain}_${policy}" || true
    local snap=""
    snap="$(readlink -f "${BACKUP_DIR}/latest.rules" 2>/dev/null || true)"
    run_cmd iptables -P "$chain" "$policy" || { log_error "Failed to set policy $chain -> $policy."; return 1; }
    log_success "Default policy for $chain set to $policy."
    if [[ "$chain" == "INPUT" && "$policy" == "DROP" ]]; then
        run_with_rollback_timer "$snap"
    fi
}

flush_all_tables_action() {
    create_snapshot "flush_all" || true
    local snap="" t
    snap="$(readlink -f "${BACKUP_DIR}/latest.rules" 2>/dev/null || true)"
    for t in filter nat mangle raw; do
        run_cmd iptables -t "$t" -F 2>/dev/null || true
        run_cmd iptables -t "$t" -X 2>/dev/null || true
    done
    log_success "Flushed all rules and custom chains across filter, nat, mangle, and raw."
    run_with_rollback_timer "$snap"
}

reset_clean_action() {
    create_snapshot "reset_clean" || true
    local t
    run_cmd iptables -P INPUT ACCEPT
    run_cmd iptables -P FORWARD ACCEPT
    run_cmd iptables -P OUTPUT ACCEPT
    for t in filter nat mangle raw; do
        run_cmd iptables -t "$t" -F 2>/dev/null || true
        run_cmd iptables -t "$t" -X 2>/dev/null || true
    done
    log_success "Firewall reset to clean state (all default policies set to ACCEPT)."
}

menu_default_policy() {
    ensure_iptables || { pause_and_clear; return 0; }
    local opt="" chain="" policy="" ack="" rc=0
    while true; do
        clear_screen
        print_banner "DEFAULT POLICY & RESET" "Configure chain defaults, flush tables, or clean reset"
        print_status_bar
        echo "    1) Change default policy (INPUT / FORWARD / OUTPUT)"
        echo "    2) Flush all rules (filter, nat, mangle, raw)"
        echo "    3) Clean reset (policies -> ACCEPT + flush all tables)"
        echo "    0) Back to Main Menu"
        print_separator
        rc=0
        safe_read -p "  Select an option [0-3]: " opt || rc=$?
        if ((rc != 0)) || is_back "$opt"; then
            clear_screen
            return 0
        fi
        case "$opt" in
            1)
                chain=""; policy=""; ack=""
                safe_read -p "  Chain [INPUT/FORWARD/OUTPUT, c=cancel]: " chain || continue
                is_cancel "$chain" && continue
                chain="${chain^^}"
                if [[ ! "$chain" =~ ^(INPUT|FORWARD|OUTPUT)$ ]]; then
                    log_warn "Invalid chain."; pause_and_clear; continue
                fi

                safe_read -p "  New policy [ACCEPT/DROP, c=cancel]: " policy || continue
                is_cancel "$policy" && continue
                policy="${policy^^}"
                if [[ ! "$policy" =~ ^(ACCEPT|DROP)$ ]]; then
                    log_warn "Invalid policy."; pause_and_clear; continue
                fi

                if [[ "$chain" == "INPUT" && "$policy" == "DROP" ]]; then
                    if ! check_ssh_allowed; then
                        echo ""
                        log_error "CRITICAL WARNING: No inbound ACCEPT rule for SSH was detected in INPUT!"
                        log_error "Changing INPUT policy to DROP may immediately sever your SSH session."
                        if [[ "$FORCE_MODE" == false ]]; then
                            safe_read -p "  Type 'I UNDERSTAND' to proceed, or Enter to cancel: " ack || continue
                            if [[ "$ack" != "I UNDERSTAND" ]]; then
                                log_info "Policy change cancelled for safety."
                                pause_and_clear
                                continue
                            fi
                        fi
                    fi
                fi

                echo ""
                printf '  %sPolicy Change Summary:%s\n' "${BOLD}" "${RESET}"
                printf '    Chain  : %s\n' "$chain"
                printf '    Policy : %s\n' "$policy"
                if confirm "Change default policy of ${chain} to ${policy}?"; then
                    with_mutation_lock set_policy_action "$chain" "$policy"
                fi
                pause_and_clear
                ;;
            2)
                echo ""
                printf '  %sFlush All Summary:%s\n' "${BOLD}" "${RESET}"
                printf '    Tables : filter, nat, mangle, raw (rules + custom chains)\n'
                if confirm "WARNING: Flush ALL rules across filter, nat, mangle, and raw?"; then
                    with_mutation_lock flush_all_tables_action
                fi
                pause_and_clear
                ;;
            3)
                echo ""
                printf '  %sClean Reset Summary:%s\n' "${BOLD}" "${RESET}"
                printf '    Policies : INPUT=ACCEPT, FORWARD=ACCEPT, OUTPUT=ACCEPT\n'
                printf '    Tables   : Flush filter, nat, mangle, raw (+ custom chains)\n'
                if confirm "WARNING: Reset firewall to clean ACCEPT state and delete all rules?"; then
                    with_mutation_lock reset_clean_action
                fi
                pause_and_clear
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 7. Distribution-Aware Persistence
# ------------------------------------------------------------------------------
save_iptables_atomic() {
    local dest="$1"
    local dest_dir tmp_file
    dest_dir="$(dirname "$dest")"

    if [[ "$DRY_RUN" == true ]]; then
        log_dryrun "mkdir -p ${dest_dir} && iptables-save > ${dest} (mode 0600, atomic replace)"
        return 0
    fi

    if [[ -L "$dest_dir" || -L "$dest" ]]; then
        log_error "Security error: refusing to overwrite symlink path (${dest})."
        return 1
    fi

    mkdir -p -- "$dest_dir" || { log_error "Failed to create directory $dest_dir"; return 1; }
    tmp_file="$(umask 077 && mktemp "${dest_dir}/.iptables-save.XXXXXX")" || { log_error "Failed to create temp file in $dest_dir"; return 1; }
    chmod 600 -- "$tmp_file"

    if ! iptables-save > "$tmp_file" 2>/dev/null; then
        rm -f -- "$tmp_file"
        log_error "iptables-save failed."
        return 1
    fi
    if [[ ! -s "$tmp_file" ]]; then
        rm -f -- "$tmp_file"
        log_error "iptables-save produced empty output; refusing to overwrite $dest."
        return 1
    fi
    if command -v iptables-restore >/dev/null 2>&1; then
        if ! iptables-restore --test < "$tmp_file" 2>/dev/null; then
            rm -f -- "$tmp_file"
            log_error "Generated rules failed iptables-restore syntax check; aborting save."
            return 1
        fi
    fi

    mv -f -- "$tmp_file" "$dest" || { rm -f -- "$tmp_file"; log_error "Failed to replace $dest"; return 1; }
    chmod 600 -- "$dest"
    chown root:root -- "$dest" 2>/dev/null || true
    audit_log "EXEC" "atomic iptables-save > ${dest} (mode 0600)" || true
    log_success "IPv4 rules saved atomically to $dest"
    return 0
}

save_persistent_action() {
    log_info "Detecting persistence mechanism for distribution family: $DISTRO_FAMILY"
    create_snapshot "pre_save" || true

    case "$DISTRO_FAMILY" in
        debian)
            if command -v netfilter-persistent >/dev/null 2>&1; then
                run_cmd netfilter-persistent save && log_success "Rules saved via netfilter-persistent."
            else
                save_iptables_atomic "/etc/iptables/rules.v4" || return 1
                log_warn "'netfilter-persistent' is not installed."
                log_info "Install 'iptables-persistent' so rules reload automatically on boot."
            fi
            ;;
        redhat)
            if [[ "$ACT_FIREWALLD" == true ]]; then
                run_cmd firewall-cmd --runtime-to-permanent && log_success "firewalld runtime rules saved permanently."
            fi
            if [[ "$HAS_IPTABLES" == true ]]; then
                save_iptables_atomic "/etc/sysconfig/iptables" || return 1
                if [[ "$INIT_SYSTEM" == "systemd" ]] && systemctl list-unit-files 2>/dev/null | grep -q '^iptables.service'; then
                    log_info "Ensure 'iptables.service' is enabled (systemctl enable iptables) for boot persistence."
                else
                    log_warn "'iptables-services' is not installed or enabled. Rules stored in /etc/sysconfig/iptables."
                fi
            fi
            ;;
        suse)
            if [[ "$ACT_FIREWALLD" == true ]]; then
                run_cmd firewall-cmd --runtime-to-permanent && log_success "firewalld runtime rules saved permanently."
            elif command -v SuSEfirewall2 >/dev/null 2>&1; then
                log_info "SuSEfirewall2 detected; review /etc/sysconfig/SuSEfirewall2 for boot configuration."
            fi
            if [[ "$HAS_IPTABLES" == true ]]; then
                save_iptables_atomic "/etc/sysconfig/iptables" || return 1
            fi
            ;;
        *)
            log_warn "No automated persistence handler defined for family '$DISTRO_FAMILY'."
            return 1
            ;;
    esac

    if [[ "$ACTIVE_BACKEND" == "nftables" && "$HAS_NFT" == true ]]; then
        log_info "Note: nftables is active. Review /etc/nftables.conf for native nft persistence."
    fi
}

save_persistent() {
    with_mutation_lock save_persistent_action
}

# ------------------------------------------------------------------------------
# 8. CLI Flags & Help
# ------------------------------------------------------------------------------
show_help() {
    print_banner "LINUX FIREWALL MANAGER v${SCRIPT_VERSION}" "Usage & Non-Interactive CLI Options"
    printf '  %sUsage:%s %s [OPTIONS]\n\n' "${BOLD}" "${RESET}" "$SCRIPT_NAME"
    printf '  %sCLI Options (non-interactive):%s\n' "${BOLD}" "${RESET}"
    echo "    --list                Display current firewall rules (filter table)"
    echo "    --status              Display OS, init system, persistence, and backend status"
    echo "    --allow <port/proto>  Quickly allow an inbound IPv4 port (e.g. --allow 22/tcp)"
    echo "    --rollback [file]     Roll back to latest snapshot (or a specific file)"
    echo "    --save                Persist current rules using distro-native mechanism"
    echo "    --dry-run             Simulate commands without making changes or writing logs"
    echo "    --force               Skip interactive confirmation prompts (use with caution)"
    echo "    -h, --help            Show this help screen"
    echo ""
    printf '  Run without options to launch the %sinteractive menu%s.\n' "${BOLD}" "${RESET}"
    printf '  Scope: IPv4 rule editing via iptables; snapshot/rollback supports iptables & nftables.\n'
}

cli_allow_port_action() {
    local port="$1" proto="$2"
    create_snapshot "cli_allow_${port}_${proto}" || true
    if apply_rule_idempotent filter A "" INPUT -p "$proto" --dport "$port" -j ACCEPT; then
        log_success "Inbound port ${port}/${proto} allowed on INPUT."
        return 0
    fi
    log_error "Failed to allow port ${port}/${proto}."
    return 1
}

cli_allow_port() {
    local spec="$1"
    if [[ ! "$spec" =~ ^([0-9]{1,5})/(tcp|udp)$ ]]; then
        log_error "Invalid port specification: '$spec'. Expected <port>/<tcp|udp> (e.g. 22/tcp)"
        exit 1
    fi
    local port="${BASH_REMATCH[1]}"
    local proto="${BASH_REMATCH[2]}"
    if ! is_valid_single_port "$port"; then
        log_error "Port out of valid range (1-65535): $port"
        exit 1
    fi
    ensure_iptables || exit 1
    with_mutation_lock cli_allow_port_action "$port" "$proto"
}

# ------------------------------------------------------------------------------
# Main Interactive Menu Loop
# ------------------------------------------------------------------------------
main_menu() {
    local choice="" rc=0
    while true; do
        clear_screen
        print_banner "LINUX FIREWALL MANAGER v${SCRIPT_VERSION}" "Interactive Firewall & NAT Administration CLI"
        print_status_bar
        echo "    1) Firewall Status & Backend Detection"
        echo "    2) Backend Conflict Management / Selection"
        echo "    3) Tables & Chains (filter / nat / mangle / raw / security)"
        echo "    4) Add / Insert Rule (Interactive Rule Builder)"
        echo "    5) Delete Rule"
        echo "    6) NAT / DNAT / SNAT / Masquerade / Port Forwarding"
        echo "    7) Default Policy, Flush & Clean Reset"
        echo "    8) Snapshot & Rollback Manager"
        echo "    9) Save Rules Permanently (Persistence)"
        echo "    ?) Help & CLI Usage Summary"
        echo "    0) Exit"
        print_separator

        rc=0
        safe_read -p "  Select an option [0-9/?]: " choice || rc=$?
        if ((rc != 0)) || is_exit_choice "$choice"; then
            echo ""
            log_info "Goodbye!"
            exit 0
        fi

        case "$choice" in
            1)
                clear_screen
                print_banner "FIREWALL STATUS & DETECTION" "Runtime environment and active backend summary"
                print_status_bar
                show_firewall_status
                pause_and_clear "Press [Enter] to return to the main menu..."
                ;;
            2) manage_backend_conflicts ;;
            3) menu_tables_chains ;;
            4) menu_add_rule ;;
            5) menu_delete_rule ;;
            6) menu_nat ;;
            7) menu_default_policy ;;
            8) menu_snapshots ;;
            9)
                clear_screen
                print_banner "SAVE PERSISTENT RULES" "Persist firewall rules for ${DISTRO_FAMILY}"
                print_status_bar
                if confirm "Save current firewall rules permanently (${DISTRO_FAMILY})?"; then
                    save_persistent
                fi
                pause_and_clear "Press [Enter] to return to the main menu..."
                ;;
            "?"|h|H|help|HELP)
                clear_screen
                show_help
                pause_and_clear "Press [Enter] to return to the main menu..."
                ;;
            *)
                log_error "Invalid option."
                sleep 1
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Entry Point
# ------------------------------------------------------------------------------
set_action() {
    local new_action="$1"
    if [[ -n "$ACTION" ]]; then
        log_error "Conflicting action flags specified: '--${ACTION}' and '--${new_action}'. Choose only one."
        exit 1
    fi
    ACTION="$new_action"
}

main() {
    check_bash_version
    local action_arg=""

    while (($# > 0)); do
        case "$1" in
            --dry-run) DRY_RUN=true; shift ;;
            --force)   FORCE_MODE=true; shift ;;
            --list)    set_action "list"; shift ;;
            --status)  set_action "status"; shift ;;
            --save)    set_action "save"; shift ;;
            --rollback)
                set_action "rollback"
                if [[ -n "${2:-}" && "${2}" != --* ]]; then
                    action_arg="$2"
                    shift
                fi
                shift
                ;;
            --allow)
                set_action "allow"
                action_arg="${2:-}"
                [[ -z "$action_arg" ]] && { log_error "--allow requires <port/proto> argument."; exit 1; }
                shift 2
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done

    check_root
    validate_runtime_paths
    setup_signal_traps
    detect_environment
    init_dirs
    detect_firewalls

    case "$ACTION" in
        list)     ensure_iptables && print_iptables_table filter ;;
        status)   show_firewall_status ;;
        allow)    cli_allow_port "$action_arg" ;;
        rollback) with_mutation_lock rollback_snapshot "$action_arg" ;;
        save)     save_persistent ;;
        "")       main_menu ;;
    esac
}

main "$@"
