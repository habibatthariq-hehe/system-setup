#!/usr/bin/env bash
# ==============================================================================
# MAIL SERVER SETUP TOOL (Postfix + Dovecot)
# Multi-distro: Debian/Ubuntu and RHEL/Rocky (and similar).
# UI: classic plain-text menu.
# Safety: transactional backups, atomic config writes, rollback, dry-run, lock.
# ==============================================================================
SCRIPT_VERSION="1.0.0"
set -euo pipefail

# ----------------------------- UI Colors --------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'
CYAN='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; RESET='\033[0m'
NO_COLOR_MODE=0
[ -t 1 ] || NO_COLOR_MODE=1
[ -n "${NO_COLOR:-}" ] && NO_COLOR_MODE=1
[ "${TERM:-}" = "dumb" ] && NO_COLOR_MODE=1
if [ "$NO_COLOR_MODE" = "1" ]; then
    RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; BOLD=''; DIM=''; RESET=''
fi

# ----------------------------- Globals ----------------------------------------
PKG_MANAGER=""; DISTRO_FAMILY=""; DISTRO_NAME=""; DISTRO_ID=""
POSTFIX_SERVICE="postfix"; DOVECOT_SERVICE="dovecot"
BACKUP_DIR="/var/backups/mail-setup"; MANIFEST="/var/lib/mail-setup-manifest"
TXN_ID=""; TXN_ACTIVE=0; _TXN_COMMITTED=0
_TXN_BACKUP_FOR=()
_TXN_FIREWALL_BACKEND=""; _TXN_FIREWALL_ITEMS=()
LOG_FILE="${MAIL_SETUP_LOG:-}"; LOG_TIMESTAMPS="${MAIL_SETUP_TIMESTAMPS:-0}"
_owned_tmp_files=()
# Preserve env-provided identity (validated later in ensure_mail_identity).
MAIL_DOMAIN="${MAIL_DOMAIN:-}"; MAIL_HOSTNAME="${MAIL_HOSTNAME:-}"
LOCK_FILE="/var/run/mail-setup.lock"; LOCK_FD=""; _LOCK_HELD=0
DRY_RUN="${MAIL_SETUP_DRY_RUN:-0}"

# ----------------------------- Logging ----------------------------------------
_log_append() {
    [ -n "${LOG_FILE:-}" ] || return 0
    local ts=""
    [ "${LOG_TIMESTAMPS:-0}" = "1" ] && ts="$(date '+%Y-%m-%d %H:%M:%S ')"
    { printf '%s[%s] %s\n' "$ts" "$1" "$2" >> "$LOG_FILE"; } 2>/dev/null || true
}
log_info()    { printf '  %b%b[INFO]%b    %s\n' "$BLUE" "$BOLD" "$RESET" "$1"; _log_append INFO "$1"; }
log_success() { printf '  %b%b[OK]%b      %s\n' "$GREEN" "$BOLD" "$RESET" "$1"; _log_append OK "$1"; }
log_warn()    { printf '  %b%b[WARN]%b    %s\n' "$YELLOW" "$BOLD" "$RESET" "$1"; _log_append WARN "$1"; }
log_error()   { printf '  %b%b[ERROR]%b   %s\n' "$RED" "$BOLD" "$RESET" "$1"; _log_append ERROR "$1"; }

print_banner() { printf '%b\n' "${CYAN}${BOLD}╔═══════════════════════════════════════════════════════════════════╗${RESET}"; printf '%b\n' "${CYAN}${BOLD}║                 MAIL SERVER SETUP TOOL (v${SCRIPT_VERSION})            ║${RESET}"; printf '%b\n' "${CYAN}${BOLD}╚═══════════════════════════════════════════════════════════════════╝${RESET}"; printf '\n'; }
print_separator() { printf '%b\n' "${DIM}─────────────────────────────────────────────────────────────────────${RESET}"; }

is_cancel() { [[ "$1" =~ ^(c|cancel|C|CANCEL|q|quit|Q|QUIT|exit|EXIT)$ ]]; }
dry_run() { [ "$DRY_RUN" = "1" ]; }
dry_skip() { log_info "[DRY RUN] Would $1"; return 0; }

# ----------------------------- Plain-text UI ----------------------------------
show_msg() { # title msg
    print_separator; printf '%b  %s%b\n' "$BOLD" "$1" "$RESET"; printf '%b\n' "$2"; print_separator
}
# ask_yesno: return 0 = yes, 1 = no, 2 = cancel (callers must distinguish cancel)
ask_yesno() { # title msg (title is not displayed in plain-text mode)
    local ans=""
    read -r -p "  $2 [Y/n/c]: " ans || return 2
    is_cancel "$ans" && return 2
    [[ "$ans" =~ ^[Nn]([Oo])?$ ]] && return 1
    return 0
}
ask_input() { # title msg default -> prints value; return 1 on cancel/EOF
    local _v=""
    read -r -p "  $2 [default: $3]: " _v || return 1
    is_cancel "$_v" && return 1
    [ -z "$_v" ] && _v="$3"
    printf '%s' "$_v"
}
# Kea-style pause: hold the action output on screen until Enter, then clear.
# EOF (piped/closed stdin) proceeds immediately instead of hanging.
pause_and_clear() { # [msg]
    local _pause=""
    printf '\n'
    read -r -p "  ${1:-Press [Enter] to continue...}" _pause || true
    if [ -t 1 ] && command -v clear >/dev/null 2>&1; then clear || true; fi
    return 0
}

# ----------------------------- Env detection ----------------------------------
_os_release_value() {
    local key="$1"; [ -r /etc/os-release ] || return 0
    local line; line="$(grep -E "^${key}=" /etc/os-release 2>/dev/null | head -n 1 | cut -d= -f2-)"
    line="${line%\"}"; line="${line#\"}"; line="${line%\'}"; line="${line#\'}"
    printf '%s' "$line"
}
check_privileges() {
    [ "${SKIP_ROOT_CHECK:-false}" = "true" ] && return 0
    [ "$(id -u)" -eq 0 ] || { log_error "Root privileges required. Run with sudo."; exit 1; }
}
detect_environment() {
    local os_id os_like
    os_id="$(_os_release_value ID)"; os_like="$(_os_release_value ID_LIKE)"
    DISTRO_ID="${os_id:-}"
    DISTRO_NAME="$(_os_release_value PRETTY_NAME)"; [ -z "$DISTRO_NAME" ] && DISTRO_NAME="${os_id:-unknown}"
    local family=""
    case " ${os_id} ${os_like} " in
        *" debian "*|*" ubuntu "*|*" raspbian "*|*" linuxmint "*|*" kali "*) family="debian" ;;
        *" rhel "*|*" rocky "*|*" centos "*|*" fedora "*|*" almalinux "*|*" oracle "*|*" alma "*) family="redhat" ;;
        # SLES/SUSE intentionally unsupported: they use zypper, not dnf/apt-get.
    esac
    if [ -z "$family" ]; then
        if command -v apt-get >/dev/null 2>&1; then family="debian"
        elif command -v dnf >/dev/null 2>&1; then family="redhat"; fi
    fi
    case "$family" in
        debian) PKG_MANAGER="apt-get"; DISTRO_FAMILY="debian" ;;
        redhat) PKG_MANAGER="dnf"; DISTRO_FAMILY="redhat" ;;
        *) log_error "Unsupported distribution"; exit 1 ;;
    esac
}

# ----------------------------- Validators -------------------------------------
is_valid_fqdn() {
    local h="$1"; [ -n "$h" ] || return 1
    [ "${#h}" -le 253 ] || return 1
    [[ "$h" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$ ]]
}

is_valid_dkim_selector() {
    local s="$1"; [ -n "$s" ] || return 1
    [[ "$s" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,62}$ ]]
}

# Ensure hostname/domain are set, prompting when an action is run standalone.
ensure_mail_identity() {
    local hn="${MAIL_HOSTNAME:-}"
    if [ -n "$hn" ] && ! is_valid_fqdn "$hn"; then
        log_error "Invalid MAIL_HOSTNAME from environment: ${hn}"
        return 1
    fi
    if [ -n "${MAIL_DOMAIN:-}" ] && ! is_valid_fqdn "${MAIL_DOMAIN}"; then
        log_error "Invalid MAIL_DOMAIN from environment: ${MAIL_DOMAIN}"
        return 1
    fi
    if [ -z "$hn" ]; then
        hn=$(ask_input "Hostname" "Enter FQDN for this mail server (e.g. mail.example.com):" "mail.example.com") || return 1
        is_cancel "$hn" && return 1
        while ! is_valid_fqdn "$hn"; do
            log_error "Invalid FQDN."
            hn=$(ask_input "Hostname" "Enter FQDN:" "mail.example.com") || return 1
            is_cancel "$hn" && return 1
        done
        MAIL_HOSTNAME="$hn"
    fi
    if [ -z "${MAIL_DOMAIN:-}" ]; then
        local parts=(); IFS='.' read -ra parts <<< "$MAIL_HOSTNAME"
        local n="${#parts[@]}"
        # Multi-part public suffixes (co.uk, com.au, ...) need three labels, not two.
        local take=2
        if [ "$n" -ge 3 ]; then
            case "${parts[$((n-2))]}.${parts[$((n-1))]}" in
                co.uk|ac.uk|gov.uk|org.uk|net.uk|me.uk|com.au|net.au|org.au|edu.au|gov.au|co.jp|or.jp|ne.jp|ac.jp|co.nz|com.br|com.cn|co.kr|com.tw|com.sg|com.hk|co.in|com.mx|co.za|com.ar|com.my|co.id|com.ph|com.vn|com.tr|co.il|com.pl)
                    take=3 ;;
            esac
        fi
        if [ "$n" -ge "$take" ]; then
            MAIL_DOMAIN=""
            local i
            for ((i = n - take; i < n; i++)); do MAIL_DOMAIN+="${parts[$i]}."; done
            MAIL_DOMAIN="${MAIL_DOMAIN%.}"
        else
            MAIL_DOMAIN="$MAIL_HOSTNAME"
        fi
    fi
    return 0
}

# ----------------------------- Backup/txn (reused pattern) ---------------------
txn_begin() { TXN_ID="$(date '+%Y%m%d_%H%M%S')_$$"; TXN_ACTIVE=1; _TXN_COMMITTED=0; _TXN_BACKUP_FOR=(); _TXN_FIREWALL_BACKEND=""; _TXN_FIREWALL_ITEMS=(); }
txn_commit() {
    _TXN_COMMITTED=1; TXN_ACTIVE=0
    _TXN_BACKUP_FOR=(); _TXN_FIREWALL_ITEMS=(); _TXN_FIREWALL_BACKEND=""
    [ -n "$TXN_ID" ] && rm -rf "${BACKUP_DIR}/.txn-${TXN_ID}" 2>/dev/null || true
}
txn_rollback() {
    [ "$TXN_ACTIVE" = "1" ] || return 0
    local orig snap
    for orig in "${_TXN_BACKUP_FOR[@]:-}"; do
        [ -n "$orig" ] || continue
        snap="$(_snap_path_for "$orig")"
        if [ -f "${snap}.absent" ]; then
            if [ -d "$orig" ]; then rm -rf "$orig" 2>/dev/null || log_warn "Rollback: could not remove $orig"
            else rm -f "$orig" 2>/dev/null || log_warn "Rollback: could not remove $orig"; fi
        elif [ -f "$snap" ]; then cp "$snap" "$orig" 2>/dev/null || log_warn "Rollback: could not restore $orig"
        fi
    done
    # Undo firewall openings recorded by open_firewall (best effort).
    if [ -n "$_TXN_FIREWALL_BACKEND" ]; then
        local item
        if [ "$_TXN_FIREWALL_BACKEND" = "firewalld" ]; then
            for item in "${_TXN_FIREWALL_ITEMS[@]:-}"; do
                [ -n "$item" ] && firewall-cmd --permanent --remove-service="$item" >/dev/null 2>&1 || true
            done
            firewall-cmd --reload >/dev/null 2>&1 || true
        elif [ "$_TXN_FIREWALL_BACKEND" = "ufw" ]; then
            for item in "${_TXN_FIREWALL_ITEMS[@]:-}"; do
                [ -n "$item" ] && ufw delete allow "$item" >/dev/null 2>&1 || true
            done
        fi
    fi
    # Restart services that were running so restored configs take effect.
    if [ "${#_TXN_BACKUP_FOR[@]}" -gt 0 ]; then
        systemctl try-restart postfix dovecot opendkim >/dev/null 2>&1 || true
    fi
    _TXN_BACKUP_FOR=(); _TXN_FIREWALL_ITEMS=(); _TXN_FIREWALL_BACKEND=""
    [ -n "$TXN_ID" ] && rm -rf "${BACKUP_DIR}/.txn-${TXN_ID}" 2>/dev/null || true
    TXN_ACTIVE=0
    return 0
}
backup_file() {
    [ -f "$1" ] || return 0
    mkdir -p "$BACKUP_DIR" "$(dirname "$MANIFEST")" || return 1
    # NOTE: do not register here -- _TXN_BACKUP_FOR is the rollback snapshot list.
    # Full-path-derived name avoids same-basename collisions; $$ + timestamp avoid same-second overwrites.
    local ts bp; ts="$(date +%Y%m%d_%H%M%S)"; bp="${BACKUP_DIR}/$(printf '%s' "$1" | tr '/' '_').bak_${ts}_$$"
    cp "$1" "$bp" || return 1
    if [ "$TXN_ACTIVE" = "1" ] && [ -n "$TXN_ID" ]; then echo "${TXN_ID}|$1|$bp" >> "$MANIFEST"; else echo "$1|$bp" >> "$MANIFEST"; fi
    # Prune manifest to last 1000 entries so it cannot grow unbounded.
    local _lines; _lines="$(wc -l < "$MANIFEST" 2>/dev/null)" || _lines=0
    if [ "$_lines" -gt 1000 ] 2>/dev/null; then
        local _mt=""; _mt="$(mktemp "$(dirname "$MANIFEST")/.manifest.XXXXXX" 2>/dev/null)"
        if [ -n "$_mt" ] && tail -n 1000 "$MANIFEST" > "$_mt" && mv -f "$_mt" "$MANIFEST"; then
            :
        else
            rm -f "$_mt"
        fi
    fi
    log_info "Backed up $(basename "$1")"
    return 0
}
make_tmp_for() {
    local target="$1" rv="$2"; local dir; dir="$(dirname "$target")"; mkdir -p "$dir" 2>/dev/null || true
    local t; t="$(mktemp "${dir}/.mail-setup.XXXXXX")" || return 1
    _owned_tmp_files+=("$t"); printf -v "$rv" '%s' "$t"
}
atomic_install() {
    local tmp="$1" target="$2"; local dir; dir="$(dirname "$target")"; mkdir -p "$dir" 2>/dev/null || true
    if [ -f "$target" ]; then chmod --reference="$target" "$tmp" 2>/dev/null || chmod 644 "$tmp"; chown --reference="$target" "$tmp" 2>/dev/null || true; else chmod 644 "$tmp"; fi
    mv -f "$tmp" "$target" || { log_error "Failed to install $target"; return 1; }
    local kept=() f
    if [ "${#_owned_tmp_files[@]}" -gt 0 ]; then
        for f in "${_owned_tmp_files[@]}"; do [ "$f" != "$tmp" ] && kept+=("$f"); done
    fi
    _owned_tmp_files=(); [ "${#kept[@]}" -gt 0 ] && _owned_tmp_files+=("${kept[@]}")
    return 0
}
_cleanup_tmp() { local f; for f in "${_owned_tmp_files[@]:-}"; do [ -n "$f" ] && rm -f "$f" 2>/dev/null; done; return 0; }

# Snapshot name derived from the full path so files with the same basename don't collide.
_snap_path_for() {
    local orig="$1" snapdir="${BACKUP_DIR}/.txn-${TXN_ID}"
    printf '%s/%s.snap' "$snapdir" "$(printf '%s' "$orig" | tr '/' '_')"
}

_on_exit() {
    local rc=$?
    if [ "$TXN_ACTIVE" = "1" ] && [ "$_TXN_COMMITTED" != "1" ] && [ "$rc" -ne 0 ]; then
        txn_rollback
    fi
    _cleanup_tmp
    if [ "${_LOCK_HELD:-0}" = "1" ] && [ -n "${LOCK_FD:-}" ]; then
        flock -u "$LOCK_FD" 2>/dev/null || true
        exec {LOCK_FD}>&- 2>/dev/null || true
        _LOCK_HELD=0
    fi
    return "$rc"
}
trap _on_exit EXIT INT TERM

# snapshot before modify
_txn_snapshot_for() {
    [ "$TXN_ACTIVE" = "1" ] || return 0
    local orig="$1" s snap
    snap="$(_snap_path_for "$orig")"
    local snapdir="${snap%/*}"
    mkdir -p "$snapdir" 2>/dev/null || true
    for s in "${_TXN_BACKUP_FOR[@]:-}"; do [ "$s" = "$orig" ] && return 0; done
    _TXN_BACKUP_FOR+=("$orig")
    if [ -f "$orig" ]; then cp "$orig" "$snap" 2>/dev/null || true; else : > "${snap}.absent"; fi
}

# ----------------------------- Locking ----------------------------------------
acquire_lock() {
    dry_run && return 0
    mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
    exec {LOCK_FD}>"$LOCK_FILE"
    if ! flock -n "$LOCK_FD"; then
        log_error "Another mail-setup instance is running."
        exec {LOCK_FD}>&- 2>/dev/null || true
        LOCK_FD=""
        exit 1
    fi
    _LOCK_HELD=1
}

# ----------------------------- Pre-flight -------------------------------------
preflight() {
    log_info "Running pre-flight checks..."
    # disk space
    for p in /var /etc; do
        local avail; avail=$(df -m "$p" 2>/dev/null | awk 'NR==2{print $4}')
        if [ -n "$avail" ] && [ "$avail" -lt 500 ]; then log_error "Low disk space on $p (${avail}MB < 500MB)"; return 1; fi
    done
    # port conflicts
    if command -v ss >/dev/null; then
        for port in 25 587 465 143 993 110 995; do
            if ss -tlnp 2>/dev/null | grep -q ":${port} "; then
                local owner; owner=$(ss -tlnp 2>/dev/null | grep ":${port} " | head -1)
                log_warn "Port $port in use: $owner"
            fi
        done
    fi
    log_success "Pre-flight checks passed."
    return 0
}

# ----------------------------- Install packages -------------------------------
install_packages() {
    local pkgs=()
    if [ "$DISTRO_FAMILY" = "debian" ]; then
        pkgs=(postfix dovecot-core dovecot-imapd dovecot-pop3d mailutils)
    else
        pkgs=(postfix dovecot mailx)
    fi
    if dry_run; then
        log_info "[DRY RUN] Would install: ${pkgs[*]}"
        log_info "[DRY RUN] Would offer OpenDKIM installation and configuration"
        return 0
    fi
    # Identity first so a standalone DKIM setup has MAIL_DOMAIN available.
    ensure_mail_identity || return 1
    log_info "Installing mail server packages..."
    if [ "$DISTRO_FAMILY" = "debian" ]; then
        DEBIAN_FRONTEND=noninteractive "$PKG_MANAGER" update || { log_error "Package index update failed"; return 1; }
        DEBIAN_FRONTEND=noninteractive "$PKG_MANAGER" install -y "${pkgs[@]}" || { log_error "Package install failed"; return 1; }
    else
        # EPEL only exists on EL-family distros (not Fedora); failure is non-fatal but visible.
        case " ${DISTRO_ID} ${DISTRO_NAME} " in
            *" rhel "*|*" rocky "*|*" centos "*|*" almalinux "*|*" alma "*|*" oracle "*|*" Red Hat "*|*" Rocky "*|*" CentOS "*|*" AlmaLinux "*)
                "$PKG_MANAGER" install -y epel-release || log_warn "epel-release install failed (continuing)"
                ;;
        esac
        "$PKG_MANAGER" install -y "${pkgs[@]}" || { log_error "Package install failed"; return 1; }
    fi
    local dkim=0 yn=0
    ask_yesno "OpenDKIM" "Install OpenDKIM for DKIM signing? (optional)" || yn=$?
    if [ "$yn" -eq 2 ]; then log_warn "OpenDKIM prompt cancelled; aborting install action"; return 1; fi
    if [ "$yn" -eq 0 ]; then
        dkim=1
        if [ "$DISTRO_FAMILY" = "debian" ]; then
            "$PKG_MANAGER" install -y opendkim opendkim-tools || log_warn "OpenDKIM install failed (continuing)"
        else
            "$PKG_MANAGER" install -y opendkim || log_warn "OpenDKIM install failed (continuing)"
        fi
    fi
    if [ "$dkim" = "1" ]; then configure_opendkim || log_warn "OpenDKIM configuration failed (continuing)"; fi
    log_success "Packages installed."
}

# ----------------------------- Configure OpenDKIM ------------------------------
configure_opendkim() {
    if dry_run; then dry_skip "configure OpenDKIM"; return 0; fi
    command -v opendkim-genkey >/dev/null 2>&1 || { log_warn "opendkim-genkey not found; skipping DKIM configuration"; return 0; }
    [ -n "${MAIL_DOMAIN:-}" ] || { log_warn "Mail domain unknown; skipping DKIM configuration (run full setup)"; return 0; }
    local sel="" d="/etc/opendkim/keys/${MAIL_DOMAIN}"
    sel=$(ask_input "DKIM" "DKIM selector:" "mail") || return 1
    is_cancel "$sel" && return 1
    [ -n "$sel" ] || sel="mail"
    while ! is_valid_dkim_selector "$sel"; do
        log_error "Invalid DKIM selector (use letters, digits, '-' or '_'; no slashes or spaces)."
        sel=$(ask_input "DKIM" "DKIM selector:" "mail") || return 1
        is_cancel "$sel" && return 1
        [ -n "$sel" ] || sel="mail"
    done
    mkdir -p "$d" || { log_error "Cannot create DKIM key directory"; return 1; }
    backup_file "$d/${sel}.private" || return 1; _txn_snapshot_for "$d/${sel}.private"
    backup_file "$d/${sel}.txt" || return 1; _txn_snapshot_for "$d/${sel}.txt"
    if [ ! -f "$d/${sel}.private" ]; then
        ( cd "$d" && opendkim-genkey -s "$sel" -d "$MAIL_DOMAIN" ) || { log_warn "DKIM key generation failed"; return 0; }
    fi
    chown -R opendkim:opendkim "$d" 2>/dev/null || true
    chmod 600 "$d/${sel}.private" 2>/dev/null || true
    local conf="/etc/opendkim.conf"
    backup_file "$conf" || return 1; _txn_snapshot_for "$conf"
    local tmp=""; make_tmp_for "$conf" tmp || return 1
    cat > "$tmp" <<EOF || return 1
Syslog                  yes
UMask                   007
Domain                  ${MAIL_DOMAIN}
KeyFile                 ${d}/${sel}.private
Selector                ${sel}
Socket                  inet:127.0.0.1:8891
EOF
    atomic_install "$tmp" "$conf" || return 1

    local cf="/etc/postfix/main.cf"
    if [ -f "$cf" ]; then
        backup_file "$cf" || return 1; _txn_snapshot_for "$cf"
        local mt=""; make_tmp_for "$cf" mt || return 1
        awk '/^# BEGIN mail-setup dkim/ { skip=1; next } /^# END mail-setup dkim/ { skip=0; next } !skip { print }' "$cf" > "$mt" || return 1
        cat >> "$mt" <<'EOF' || return 1

# BEGIN mail-setup dkim
milter_protocol = 6
milter_default_action = accept
smtpd_milters = inet:127.0.0.1:8891
non_smtpd_milters = inet:127.0.0.1:8891
# END mail-setup dkim
EOF
        atomic_install "$mt" "$cf" || return 1
    fi
    systemctl enable opendkim >/dev/null 2>&1 || true
    if ! systemctl restart opendkim >/dev/null 2>&1; then
        log_error "OpenDKIM failed to start"
        return 1
    fi
    log_success "OpenDKIM configured. Publish the TXT record from ${d}/${sel}.txt"
}

# ----------------------------- Configure Postfix ------------------------------
configure_postfix() {
    if dry_run; then
        log_info "[DRY RUN] Would configure Postfix (main.cf, master.cf) and restart the service"
        return 0
    fi
    ensure_mail_identity || return 1
    if [ ! -f /etc/ssl/certs/mail-setup.pem ] || [ ! -f /etc/ssl/private/mail-setup.key ]; then
        log_error "TLS certificate/key not found; run 'Setup TLS certificate' (menu 5) or full setup first."
        return 1
    fi
    local maincf="/etc/postfix/main.cf"
    [ -f "$maincf" ] || { log_error "Postfix main.cf not found"; return 1; }
    backup_file "$maincf" || return 1
    _txn_snapshot_for "$maincf"
    local tmp=""; make_tmp_for "$maincf" tmp || return 1
    # Strip any previous generated block using awk (no python3 dependency).
    awk '/^# BEGIN mail-setup generated/ { skip=1; next } /^# END mail-setup generated/ { skip=0; next } !skip { print }' "$maincf" > "$tmp" || return 1
    cat >> "$tmp" <<EOF || return 1

# BEGIN mail-setup generated
myhostname = ${MAIL_HOSTNAME}
mydomain = ${MAIL_DOMAIN}
myorigin = \$mydomain
inet_interfaces = all
mydestination = \$myhostname, localhost.\$mydomain, localhost, \$mydomain
home_mailbox = Maildir/
smtpd_banner = \$myhostname ESMTP
smtpd_tls_security_level = may
smtp_tls_security_level = may
smtpd_tls_cert_file = /etc/ssl/certs/mail-setup.pem
smtpd_tls_key_file = /etc/ssl/private/mail-setup.key
smtpd_sasl_type = dovecot
smtpd_sasl_path = private/auth
smtpd_sasl_auth_enable = yes
smtpd_recipient_restrictions = permit_mynetworks, permit_sasl_authenticated, reject_unauth_destination
mynetworks = 127.0.0.0/8 [::1]/128
# END mail-setup generated
EOF
    # master.cf: enable submission (built into a temp; installed only after staged validation)
    local mastercf="/etc/postfix/master.cf"
    local mt=""
    if [ -f "$mastercf" ]; then
        backup_file "$mastercf" || return 1; _txn_snapshot_for "$mastercf"
        if ! grep -qE '^[[:space:]]*submission[[:space:]]' "$mastercf"; then
            make_tmp_for "$mastercf" mt || return 1
            cp "$mastercf" "$mt" || return 1
            cat >> "$mt" <<'EOF' || return 1

submission inet n - y - - smtpd
  -o syslog_name=postfix/submission
  -o smtpd_tls_security_level=encrypt
  -o smtpd_sasl_auth_enable=yes
  -o smtpd_recipient_restrictions=permit_sasl_authenticated,reject
EOF
        fi
    fi
    # Validate staged copies BEFORE touching live config, so a bad config never goes live.
    if command -v postfix >/dev/null; then
        local stage=""; stage="$(mktemp -d)" || return 1
        local okstage=1
        cp "$tmp" "$stage/main.cf" || okstage=0
        if [ "$okstage" = "1" ]; then
            if [ -n "$mt" ]; then cp "$mt" "$stage/master.cf" || okstage=0
            else cp "$mastercf" "$stage/master.cf" || okstage=0; fi
        fi
        if [ "$okstage" != "1" ]; then
            log_error "Could not build staged Postfix config for validation"
            [ -n "$stage" ] && rm -rf "$stage" 2>/dev/null || true
            return 1
        fi
        local serr="" src=0
        serr="$(postfix -c "$stage" check 2>&1)" || src=$?
        [ -n "$stage" ] && rm -rf "$stage" 2>/dev/null || true
        if [ "$src" -ne 0 ]; then
            log_error "Staged 'postfix check' failed; live config unchanged: ${serr}"
            return 1
        fi
    fi
    if ! atomic_install "$tmp" "$maincf"; then return 1; fi
    if [ -n "$mt" ]; then atomic_install "$mt" "$mastercf" || return 1; fi
    # validate live config as a final guard before restart
    if command -v postfix >/dev/null; then
        local pcerr; pcerr="$(mktemp)" || return 1
        _owned_tmp_files+=("$pcerr")
        if ! postfix check 2>"$pcerr"; then
            log_error "postfix check failed: $(cat "$pcerr")"; return 1
        fi
    fi
    systemctl enable "$POSTFIX_SERVICE" >/dev/null 2>&1 || true
    systemctl restart "$POSTFIX_SERVICE" || { log_error "Postfix failed to start"; return 1; }
    systemctl is-active --quiet "$POSTFIX_SERVICE" || { log_error "Postfix not active"; return 1; }
    log_success "Postfix configured."
}

# ----------------------------- TLS cert ---------------------------------------
# Certbot deploy hook: on every renewal, copy the fresh cert/key to the static
# paths Postfix/Dovecot are configured with, then restart the services.
install_le_deploy_hook() {
    local hook="/etc/letsencrypt/renewal-hooks/deploy/mail-setup.sh"
    backup_file "$hook" || return 1; _txn_snapshot_for "$hook"
    local tmp=""; make_tmp_for "$hook" tmp || return 1
    cat > "$tmp" <<EOF || return 1
#!/bin/sh
set -eu
lineage="\${RENEWED_LINEAGE:-/etc/letsencrypt/live/${MAIL_HOSTNAME}}"
cp "\$lineage/fullchain.pem" /etc/ssl/certs/mail-setup.pem
cp "\$lineage/privkey.pem" /etc/ssl/private/mail-setup.key
chmod 644 /etc/ssl/certs/mail-setup.pem
chmod 600 /etc/ssl/private/mail-setup.key
systemctl try-restart postfix dovecot 2>/dev/null || true
EOF
    atomic_install "$tmp" "$hook" || return 1
    chmod 755 "$hook" || return 1
    return 0
}

setup_tls() {
    local cert="/etc/ssl/certs/mail-setup.pem"; local key="/etc/ssl/private/mail-setup.key"
    if dry_run; then
        log_info "[DRY RUN] Would generate/install a TLS certificate at $cert"
        return 0
    fi
    ensure_mail_identity || return 1
    if [ -f "$cert" ] && [ -f "$key" ]; then
        local yn=0
        ask_yesno "TLS" "Existing TLS cert found. Replace it?" || yn=$?
        if [ "$yn" -eq 2 ]; then log_warn "TLS prompt cancelled; aborting"; return 1; fi
        if [ "$yn" -ne 0 ]; then return 0; fi
    fi
    backup_file "$cert" || return 1; _txn_snapshot_for "$cert"
    backup_file "$key" || return 1; _txn_snapshot_for "$key"
    mkdir -p /etc/ssl/private || { log_error "Cannot create /etc/ssl/private"; return 1; }
    local used_le=0 yn=0
    ask_yesno "TLS" "Use Let's Encrypt (certbot) instead of self-signed?" || yn=$?
    if [ "$yn" -eq 2 ]; then log_warn "TLS prompt cancelled; aborting"; return 1; fi
    if [ "$yn" -eq 0 ]; then
        if command -v certbot >/dev/null 2>&1; then
            local lec="/etc/letsencrypt/live/${MAIL_HOSTNAME}/fullchain.pem"
            local lek="/etc/letsencrypt/live/${MAIL_HOSTNAME}/privkey.pem"
            if certbot certonly --standalone -d "$MAIL_HOSTNAME" --agree-tos -m "admin@${MAIL_DOMAIN}" -n; then
                if [ -f "$lec" ] && [ -f "$lek" ]; then
                    # Keep the paths referenced by Postfix/Dovecot, but install the LE cert.
                    if cp "$lec" "$cert" && cp "$lek" "$key" && chmod 644 "$cert" && chmod 600 "$key"; then
                        used_le=1
                        install_le_deploy_hook || log_warn "Could not install certbot renewal deploy hook; renewed certs will not be copied automatically"
                    else
                        log_warn "Could not copy Let's Encrypt certificate; falling back to self-signed"
                    fi
                else
                    log_warn "certbot did not produce expected certificate files; falling back to self-signed"
                fi
            else
                log_warn "certbot failed; falling back to self-signed"
            fi
        else
            log_warn "certbot not found; falling back to self-signed"
        fi
    fi
    if [ "$used_le" != 1 ]; then
        openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
            -keyout "$key" -out "$cert" -subj "/CN=${MAIL_HOSTNAME}" \
            -addext "subjectAltName=DNS:${MAIL_HOSTNAME}" >/dev/null 2>&1 || { log_error "cert generation failed"; return 1; }
        chmod 600 "$key" || return 1; chmod 644 "$cert" || return 1
        log_success "Self-signed certificate generated."
    else
        log_success "Let's Encrypt certificate installed."
    fi
}

# ----------------------------- Configure Dovecot ------------------------------
configure_dovecot() {
    if dry_run; then
        log_info "[DRY RUN] Would configure Dovecot conf.d files and restart the service"
        return 0
    fi
    if [ ! -f /etc/ssl/certs/mail-setup.pem ] || [ ! -f /etc/ssl/private/mail-setup.key ]; then
        log_error "TLS certificate/key not found; run 'Setup TLS certificate' (menu 5) or full setup first."
        return 1
    fi
    local dconf="/etc/dovecot/dovecot.conf"
    [ -f "$dconf" ] || { log_error "Dovecot config not found"; return 1; }
    backup_file "$dconf" || return 1; _txn_snapshot_for "$dconf"
    # minimal dovecot.conf include
    local tmp=""; make_tmp_for "$dconf" tmp || return 1
    cat > "$tmp" <<'EOF' || return 1
# Generated by mail-setup
protocols = imap pop3 lmtp
!include conf.d/*.conf
EOF

    mkdir -p /etc/dovecot/conf.d
    # Generate every conf.d temp first; nothing is installed until staged validation passes.
    # 10-mail.conf
    local f="/etc/dovecot/conf.d/10-mail.conf"
    backup_file "$f" || return 1; _txn_snapshot_for "$f"
    local tmail=""; make_tmp_for "$f" tmail || return 1
    cat > "$tmail" <<EOF || return 1
mail_location = maildir:~/Maildir
namespace inbox {
  inbox = yes
}
EOF

    # 10-auth.conf
    f="/etc/dovecot/conf.d/10-auth.conf"
    backup_file "$f" || return 1; _txn_snapshot_for "$f"
    local tauth=""; make_tmp_for "$f" tauth || return 1
    cat > "$tauth" <<'EOF' || return 1
disable_plaintext_auth = yes
auth_mechanisms = plain login
!include auth-system.conf.ext
EOF

    # 10-ssl.conf
    f="/etc/dovecot/conf.d/10-ssl.conf"
    backup_file "$f" || return 1; _txn_snapshot_for "$f"
    local tssl=""; make_tmp_for "$f" tssl || return 1
    cat > "$tssl" <<'EOF' || return 1
ssl = required
ssl_cert = </etc/ssl/certs/mail-setup.pem
ssl_key = </etc/ssl/private/mail-setup.key
EOF

    # auth socket for postfix (temp + snapshot so rollback covers it)
    f="/etc/dovecot/conf.d/10-master.conf"
    backup_file "$f" || return 1; _txn_snapshot_for "$f"
    local tmaster=""
    # Anchored match: commented-out service/listener lines must not count as present.
    # If a service auth block exists without this listener, append a merged block (dovecot merges them).
    if ! grep -qE '^[[:space:]]*unix_listener[[:space:]]+/var/spool/postfix/private/auth[[:space:]]*\{' "$f" 2>/dev/null; then
        make_tmp_for "$f" tmaster || return 1
        if [ -f "$f" ]; then cat "$f" > "$tmaster" || return 1; fi
        cat >> "$tmaster" <<'EOF' || return 1

service auth {
  unix_listener /var/spool/postfix/private/auth {
    mode = 0600
    user = postfix
    group = postfix
  }
}
EOF
    fi

    # Validate a staged mirror of the config BEFORE installing anything live.
    if command -v dovecot >/dev/null; then
        local stage=""; stage="$(mktemp -d)" || return 1
        mkdir -p "$stage/conf.d" || { [ -n "$stage" ] && rm -rf "$stage" 2>/dev/null || true; return 1; }
        cp -a /etc/dovecot/conf.d/. "$stage/conf.d/" 2>/dev/null || true
        local okstage=1
        cp "$tmp" "$stage/dovecot.conf" || okstage=0
        [ "$okstage" = "1" ] && cp "$tmail" "$stage/conf.d/10-mail.conf" || okstage=0
        [ "$okstage" = "1" ] && cp "$tauth" "$stage/conf.d/10-auth.conf" || okstage=0
        [ "$okstage" = "1" ] && cp "$tssl" "$stage/conf.d/10-ssl.conf" || okstage=0
        if [ "$okstage" = "1" ] && [ -n "$tmaster" ]; then cp "$tmaster" "$stage/conf.d/10-master.conf" || okstage=0; fi
        if [ "$okstage" != "1" ]; then
            log_error "Could not build staged Dovecot config for validation"
            [ -n "$stage" ] && rm -rf "$stage" 2>/dev/null || true
            return 1
        fi
        local derr="" dsrc=0
        derr="$(dovecot -c "$stage" -n 2>&1 >/dev/null)" || dsrc=$?
        [ -n "$stage" ] && rm -rf "$stage" 2>/dev/null || true
        if [ "$dsrc" -ne 0 ]; then
            log_error "Staged 'dovecot -n' failed; live config unchanged: ${derr}"
            return 1
        fi
    fi

    atomic_install "$tmp" "$dconf" || return 1
    atomic_install "$tmail" "/etc/dovecot/conf.d/10-mail.conf" || return 1
    atomic_install "$tauth" "/etc/dovecot/conf.d/10-auth.conf" || return 1
    atomic_install "$tssl" "/etc/dovecot/conf.d/10-ssl.conf" || return 1
    if [ -n "$tmaster" ]; then atomic_install "$tmaster" "/etc/dovecot/conf.d/10-master.conf" || return 1; fi

    # Final live check before restart; failure rolls back via transaction.
    if command -v dovecot >/dev/null; then
        if ! dovecot -n >/dev/null 2>&1; then
            log_error "dovecot -n reported issues after install; rolling back"
            return 1
        fi
    fi
    systemctl enable "$DOVECOT_SERVICE" >/dev/null 2>&1 || true
    systemctl restart "$DOVECOT_SERVICE" || { log_error "Dovecot failed to start"; return 1; }
    systemctl is-active --quiet "$DOVECOT_SERVICE" || { log_error "Dovecot not active"; return 1; }
    setup_skel_maildir || log_warn "Skeleton Maildir setup failed (continuing)"
    log_success "Dovecot configured."
}

# Create the skeleton Maildir template so useradd gives every new system user
# a ready-made Maildir (copied from /etc/skel) without needing a first login.
# Additive and idempotent; failure is non-fatal to the Dovecot configuration.
setup_skel_maildir() {
    local skel="/etc/skel/Maildir"
    if [ -e "$skel" ] && [ ! -d "$skel" ]; then
        log_error "${skel} exists and is not a directory; skipping skeleton Maildir"
        return 1
    fi
    if ! command -v maildirmake.dovecot >/dev/null 2>&1; then
        log_warn "maildirmake.dovecot not found; skipping skeleton Maildir in /etc/skel"
        return 0
    fi
    if [ ! -d "$skel" ]; then
        # Newly created by us: snapshot the absence so rollback removes it again.
        _txn_snapshot_for "$skel"
    fi
    mkdir -p /etc/skel || { log_error "Cannot create /etc/skel"; return 1; }
    if ! maildirmake.dovecot "$skel"; then
        log_error "maildirmake.dovecot failed for ${skel}"
        return 1
    fi
    log_success "Skeleton Maildir ready at ${skel} (new users get it via useradd)"
    return 0
}

# ----------------------------- Dovecot encryption toggles ---------------------
# Current value of a key in a Dovecot conf file (last non-comment assignment),
# or the supplied default when the file/key is absent. Prints normalized value.
_dovecot_conf_value() { # file key default
    local file="$1" key="$2" def="$3" val=""
    if [ -f "$file" ]; then
        val="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$file" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d ' \t\r' | tr '[:upper:]' '[:lower:]')"
    fi
    if [ -n "$val" ]; then printf '%s' "$val"; else printf '%s' "$def"; fi
}

# Apply one setting to a Dovecot conf file transactionally, validate with
# 'dovecot -n', and restart Dovecot. Returns 1 on any failure (menu rolls back).
_dovecot_apply_setting() { # file key value
    local file="$1" key="$2" value="$3"
    if [ ! -d /etc/dovecot ]; then
        log_error "Dovecot is not configured yet; run 'Full mail server setup' or 'Configure Dovecot only' first."
        return 1
    fi
    backup_file "$file" || return 1; _txn_snapshot_for "$file"
    local tmp=""; make_tmp_for "$file" tmp || return 1
    if [ -f "$file" ]; then
        awk -v k="$key" -v v="$value" '$0 ~ "^[[:space:]]*" k "[[:space:]]*=" { print k " = " v; next } { print }' "$file" > "$tmp" || return 1
        if ! grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$tmp"; then
            printf '%s = %s\n' "$key" "$value" >> "$tmp" || return 1
        fi
    else
        printf '%s = %s\n' "$key" "$value" > "$tmp" || return 1
    fi
    atomic_install "$tmp" "$file" || return 1
    if command -v dovecot >/dev/null 2>&1; then
        if ! dovecot -n >/dev/null 2>&1; then
            log_error "dovecot -n reported issues after setting ${key} = ${value}; rolling back"
            return 1
        fi
    fi
    systemctl restart "$DOVECOT_SERVICE" >/dev/null 2>&1 || { log_error "Dovecot failed to restart"; return 1; }
    systemctl is-active --quiet "$DOVECOT_SERVICE" || { log_error "Dovecot not active"; return 1; }
    log_success "${key} set to ${value} (Dovecot restarted)."
    return 0
}

# Warn when the resulting combination permits cleartext password transmission.
_warn_insecure_combo() {
    local plain ssl_now
    plain="$(_dovecot_conf_value "/etc/dovecot/conf.d/10-auth.conf" "disable_plaintext_auth" "yes")"
    ssl_now="$(_dovecot_conf_value "/etc/dovecot/conf.d/10-ssl.conf" "ssl" "yes")"
    if [ "$plain" != "yes" ] && [ "$ssl_now" != "required" ]; then
        log_warn "Insecure combination: plaintext passwords are allowed and TLS is not required (ssl = ${ssl_now})."
    fi
}

toggle_dovecot_plaintext_auth() {
    local file="/etc/dovecot/conf.d/10-auth.conf"
    local cur new
    cur="$(_dovecot_conf_value "$file" "disable_plaintext_auth" "yes")"
    if [ "$cur" = "yes" ]; then new="no"; else new="yes"; fi
    if dry_run; then
        log_info "[DRY RUN] Would set disable_plaintext_auth = ${new} (currently ${cur}) and restart Dovecot"
        return 0
    fi
    if [ ! -d /etc/dovecot ]; then
        log_error "Dovecot is not configured yet; run 'Full mail server setup' or 'Configure Dovecot only' first."
        return 1
    fi
    if [ "$new" = "no" ]; then
        # Weakening a protection: default-safe question (Enter/yes = keep protection).
        local yn=0
        ask_yesno "Security" "Keep plaintext authentication protection ON? Choosing 'n' allows passwords over unencrypted connections." || yn=$?
        if [ "$yn" -eq 2 ]; then log_warn "Cancelled; no change made."; return 1; fi
        if [ "$yn" -eq 0 ]; then log_info "Keeping disable_plaintext_auth = yes; no change made."; return 0; fi
    fi
    _dovecot_apply_setting "$file" "disable_plaintext_auth" "$new" || return 1
    _warn_insecure_combo
    return 0
}

toggle_dovecot_ssl_required() {
    local file="/etc/dovecot/conf.d/10-ssl.conf"
    local cur new
    cur="$(_dovecot_conf_value "$file" "ssl" "yes")"
    if [ "$cur" = "required" ]; then new="yes"; else new="required"; fi
    if dry_run; then
        log_info "[DRY RUN] Would set ssl = ${new} (currently ${cur}) and restart Dovecot"
        return 0
    fi
    if [ ! -d /etc/dovecot ]; then
        log_error "Dovecot is not configured yet; run 'Full mail server setup' or 'Configure Dovecot only' first."
        return 1
    fi
    if [ "$new" = "yes" ]; then
        # Weakening TLS from required to opportunistic: default-safe question.
        local yn=0
        ask_yesno "Security" "Keep TLS required (ssl = required, recommended)? Choosing 'n' downgrades to opportunistic TLS (ssl = yes)." || yn=$?
        if [ "$yn" -eq 2 ]; then log_warn "Cancelled; no change made."; return 1; fi
        if [ "$yn" -eq 0 ]; then log_info "Keeping ssl = required; no change made."; return 0; fi
    fi
    _dovecot_apply_setting "$file" "ssl" "$new" || return 1
    _warn_insecure_combo
    return 0
}

# ----------------------------- Firewall ---------------------------------------
open_firewall() {
    local backend=""
    if dry_run; then
        log_info "[DRY RUN] Would open mail ports (25, 465, 587, 143, 993, 110, 995)"
        return 0
    fi
    if command -v firewall-cmd >/dev/null; then backend="firewalld"
    elif command -v ufw >/dev/null; then backend="ufw"
    else backend="none"; fi
    case "$backend" in
        firewalld)
            if ! firewall-cmd --state >/dev/null 2>&1; then
                log_error "firewalld is not running; cannot open mail ports."
                return 1
            fi
            _TXN_FIREWALL_BACKEND="firewalld"
            local fwfail=0 s=""
            for s in smtp smtps submission imap imaps pop3 pop3s; do
                firewall-cmd --permanent --add-service="$s" >/dev/null 2>&1 || fwfail=1
                _TXN_FIREWALL_ITEMS+=("$s")
            done
            firewall-cmd --reload >/dev/null 2>&1 || fwfail=1
            if [ "$fwfail" = "1" ]; then
                log_error "firewalld failed to open one or more mail services (see journalctl -u firewalld)."
                return 1
            fi
            for s in "${_TXN_FIREWALL_ITEMS[@]}"; do
                if ! firewall-cmd --permanent --query-service="$s" >/dev/null 2>&1; then
                    log_error "firewalld service '${s}' not present after update."
                    return 1
                fi
            done
            log_success "Firewall (firewalld) opened and verified for mail services."
            ;;
        ufw)
            local ustatus=""
            ustatus="$(ufw status 2>/dev/null | head -n 1)"
            if ! [[ "$ustatus" == *"Status: active"* ]]; then
                log_warn "UFW is not active; run 'ufw enable' first. Mail ports NOT opened."
                return 1
            fi
            _TXN_FIREWALL_BACKEND="ufw"
            local fwfail=0 p=""
            for p in 25/tcp 465/tcp 587/tcp 143/tcp 993/tcp 110/tcp 995/tcp; do
                ufw allow "$p" >/dev/null 2>&1 || fwfail=1
                _TXN_FIREWALL_ITEMS+=("$p")
            done
            if [ "$fwfail" = "1" ]; then
                log_error "ufw failed to open one or more mail ports."
                return 1
            fi
            log_success "Firewall (ufw) opened for mail ports."
            ;;
        *) log_warn "No firewall backend detected; open ports manually."; return 1 ;;
    esac
    return 0
}

# ----------------------------- Status -----------------------------------------
show_status() {
    print_separator
    printf '%b\n' "${BOLD}  Mail Services Status${RESET}"
    print_separator
    for svc in "$POSTFIX_SERVICE" "$DOVECOT_SERVICE"; do
        printf '  %s: ' "$svc"
        if systemctl is-active --quiet "$svc" 2>/dev/null; then printf '%b\n' "${GREEN}ACTIVE${RESET}"; else printf '%b\n' "${RED}INACTIVE${RESET}"; fi
    done
    printf '\n'
    printf '%b\n' "${BOLD}  Listening ports:${RESET}"
    if command -v ss >/dev/null; then ss -tlnp | grep -E ':(25|587|465|143|993|110|995) ' || echo "  (none)"; fi
    print_separator
}

# ----------------------------- Main setup -------------------------------------
run_full_setup() {
    preflight || return 1
    ensure_mail_identity || return 1
    install_packages || return 1
    setup_tls || return 1
    configure_postfix || return 1
    configure_dovecot || return 1
    open_firewall || return 1
    if dry_run; then
        show_msg "Dry Run" "DRY RUN complete - no changes were made.\nHostname: ${MAIL_HOSTNAME}\nDomain: ${MAIL_DOMAIN}"
    else
        show_msg "Done" "Mail server setup complete.\nHostname: ${MAIL_HOSTNAME}\nDomain: ${MAIL_DOMAIN}\n\nConfigure DNS MX/SPF/DKIM/DMARC externally."
    fi
    show_status
}

# ----------------------------- Main menu --------------------------------------
# Interactive entry point (plain-text, like the other module scripts): pick an
# action, it runs inside a transaction, then control returns here. The
# --status / --help options bypass the menu entirely (see main below).
main_menu() {
    local choice="" rc=0
    while true; do
        if [ -t 1 ] && command -v clear >/dev/null 2>&1; then clear || true; fi
        print_banner
        printf '%b\n' "${BOLD}  Main Menu:${RESET}"
        local plain_cur ssl_cur
        plain_cur="$(_dovecot_conf_value "/etc/dovecot/conf.d/10-auth.conf" "disable_plaintext_auth" "yes")"
        ssl_cur="$(_dovecot_conf_value "/etc/dovecot/conf.d/10-ssl.conf" "ssl" "yes")"
        printf '%s\n' \
            "    1) Full mail server setup (Postfix + Dovecot)" \
            "    2) Install packages only" \
            "    3) Configure Postfix only" \
            "    4) Configure Dovecot only" \
            "    5) Setup TLS certificate" \
            "    6) Open firewall ports" \
            "    7) Show status" \
            "    8) Toggle plaintext auth protection (disable_plaintext_auth = ${plain_cur})" \
            "    9) Toggle required TLS (ssl = ${ssl_cur})" \
            "    0) Exit"
        print_separator
        read -r -p "  Please choose an option [0-9]: " choice || { printf '\n'; log_warn "End of input received; exiting."; break; }

        # One transaction per action so rollback covers every file it touches.
        # Actions run in a tested context (|| rc) so a failure does not kill the
        # menu via set -e; on failure we roll back explicitly and continue.
        txn_begin
        rc=0
        case "$choice" in
            1) run_full_setup || rc=$? ;;
            2) install_packages || rc=$? ;;
            3) configure_postfix || rc=$? ;;
            4) configure_dovecot || rc=$? ;;
            5) setup_tls || rc=$? ;;
            6) open_firewall || rc=$? ;;
            7) show_status || rc=$? ;;
            8) toggle_dovecot_plaintext_auth || rc=$? ;;
            9) toggle_dovecot_ssl_required || rc=$? ;;
            0) txn_commit; break ;;
            *) log_warn "Invalid option. Please select a number between 0 and 9."; txn_commit; sleep 1 || true; continue ;;
        esac
        if [ "$rc" -ne 0 ]; then
            log_error "Action failed (exit ${rc}); rolling back changes."
            txn_rollback
            pause_and_clear "Press [Enter] to return to the main menu..."
            continue
        fi
        txn_commit
        pause_and_clear "Press [Enter] to return to the main menu..."
    done
    log_success "Exited mail-setup."
}

# ----------------------------- CLI / main -------------------------------------
main() {
    # parse args
    for a in "$@"; do
        case "$a" in
            --dry-run) DRY_RUN=1 ;;
            --status) detect_environment; show_status; exit 0 ;;
            -h|--help)
                printf '%s\n' \
                    "Usage: $0 [--dry-run] [--status] [--help]" \
                    "" \
                    "Environment:" \
                    "  MAIL_HOSTNAME       FQDN of this mail server (e.g. mail.example.com)" \
                    "  MAIL_DOMAIN         Mail domain (derived from MAIL_HOSTNAME if unset)" \
                    "  MAIL_SETUP_LOG      Append log lines to this file" \
                    "  MAIL_SETUP_TIMESTAMPS=1  Prefix log file lines with timestamps" \
                    "  MAIL_SETUP_DRY_RUN=1     Same as --dry-run" \
                    "  SKIP_ROOT_CHECK=true     Skip root-privilege check (testing only)"
                exit 0
                ;;
            *) log_error "Unknown option: $a"; printf 'Try: %s --help\n' "$0" >&2; exit 2 ;;
        esac
    done
    detect_environment
    [ "$DRY_RUN" = "1" ] || check_privileges
    [ "$DRY_RUN" = "1" ] || acquire_lock
    if [ "$DRY_RUN" = "1" ]; then log_info "DRY RUN mode - no changes will be made."; fi
    main_menu
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi