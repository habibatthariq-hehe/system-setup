#!/bin/bash
# ==============================================================================
# MAIL SERVER SETUP TOOL (Postfix + Dovecot)
# Multi-distro: Debian/Ubuntu and RHEL/Rocky (and similar).
# UI: classic plain-text menu (no whiptail).
# Safety: transactional backups, atomic config writes, rollback, dry-run, lock.
# ==============================================================================
SCRIPT_VERSION="1.0.0"
set -euo pipefail

# ----------------------------- UI Colors --------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'
CYAN='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; RESET='\033[0m'
NO_COLOR_MODE=0
[ -t 1 ] || NO_COLOR_MODE=1
[ "${NO_COLOR:-}" = "1" ] && NO_COLOR_MODE=1
if [ "$NO_COLOR_MODE" = "1" ]; then
    RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; BOLD=''; DIM=''; RESET=''
fi

# ----------------------------- Globals ----------------------------------------
PKG_MANAGER=""; DISTRO_FAMILY=""; DISTRO_NAME=""
POSTFIX_SERVICE="postfix"; DOVECOT_SERVICE="dovecot"
BACKUP_DIR="/var/backups/mail-setup"; MANIFEST="/var/lib/mail-setup-manifest"
TXN_ID=""; TXN_ACTIVE=0; _TXN_COMMITTED=0
_TXN_BACKUP_FOR=()
LOG_FILE="${MAIL_SETUP_LOG:-}"; LOG_TIMESTAMPS="${MAIL_SETUP_TIMESTAMPS:-0}"
_owned_tmp_files=()
USE_TUI=1; MAIL_DOMAIN=""; MAIL_HOSTNAME=""
LOCK_FILE="/var/run/mail-setup.lock"; LOCK_FD=9
DRY_RUN="${MAIL_SETUP_DRY_RUN:-0}"

# whiptail sizing
WT_H=20; WT_W=70
if command -v tput >/dev/null 2>&1; then
    _c=$(tput cols 2>/dev/null || echo 80); _r=$(tput lines 2>/dev/null || echo 24)
    [ "$_c" -gt 70 ] 2>/dev/null && WT_W=70
    [ "$_r" -gt 20 ] 2>/dev/null && WT_H=20
fi


# ----------------------------- Logging ----------------------------------------
_log_append() {
    [ -n "${LOG_FILE:-}" ] || return 0
    local ts=""
    [ "${LOG_TIMESTAMPS:-0}" = "1" ] && ts="$(date '+%Y-%m-%d %H:%M:%S ')"
    { printf '%s[%s] %s\n' "$ts" "$1" "$2" >> "$LOG_FILE"; } 2>/dev/null || true
}
log_info()    { echo -e "  ${BLUE}${BOLD}[INFO]${RESET}    $1"; _log_append INFO "$1"; }
log_success() { echo -e "  ${GREEN}${BOLD}[OK]${RESET}      $1"; _log_append OK "$1"; }
log_warn()    { echo -e "  ${YELLOW}${BOLD}[WARN]${RESET}    $1"; _log_append WARN "$1"; }
log_error()   { echo -e "  ${RED}${BOLD}[ERROR]${RESET}   $1"; _log_append ERROR "$1"; }

print_banner() { echo -e "${CYAN}${BOLD}╔═══════════════════════════════════════════════════════════════════╗${RESET}"; echo -e "${CYAN}${BOLD}║                 MAIL SERVER SETUP TOOL (v${SCRIPT_VERSION})            ║${RESET}"; echo -e "${CYAN}${BOLD}╚═══════════════════════════════════════════════════════════════════╝${RESET}"; echo ""; }
print_separator() { echo -e "${DIM}─────────────────────────────────────────────────────────────────────${RESET}"; }

is_cancel() { [[ "$1" =~ ^(c|cancel|C|CANCEL|q|quit|Q|QUIT|exit|EXIT)$ ]]; }
dry_run() { [ "$DRY_RUN" = "1" ]; }
dry_skip() { log_info "[DRY RUN] Would $1"; return 0; }

# ----------------------------- Whiptail wrappers ------------------------------
wt_available() { return 1; }

wt_msg() { # title msg
    if [ "$USE_TUI" = "1" ] && wt_available; then
        whiptail --title "$1" --msgbox "$2" $WT_H $WT_W
    else
        print_separator; echo -e "${BOLD}  $1${RESET}"; echo "$2"; print_separator
    fi
}
wt_yesno() { # title msg -> 0 yes
    if [ "$USE_TUI" = "1" ] && wt_available; then
        whiptail --title "$1" --yesno "$2" $WT_H $WT_W
    else
        local ans=""
        read -p "  $2 [Y/n/c]: " ans
        is_cancel "$ans" && return 1
        [[ "$ans" =~ ^[Nn]([Oo])?$ ]] && return 1
        return 0
    fi
}
wt_input() { # title msg default -> echo value; return 1 cancel
    local out=""
    if [ "$USE_TUI" = "1" ] && wt_available; then
        out=$(whiptail --title "$1" --inputbox "$2" $WT_H $WT_W "$3" 3>&1 1>&2 2>&3) || return 1
    else
        local _v=""
        read -p "  $2 [default: $3]: " _v
        is_cancel "$_v" && return 1
        [ -z "$_v" ] && _v="$3"
        out="$_v"
    fi
    printf '%s' "$out"
}
wt_menu() { # title msg default choice1 desc1 ...
    local title="$1" msg="$2" def="$3"
    shift 3
    if [ "$USE_TUI" = "1" ] && wt_available; then
        whiptail --title "$title" --menu "$msg" $WT_H $WT_W 10 "$@" 3>&1 1>&2 2>&3
    else
        # plain fallback: print numbered to stderr so only the choice is captured
        local i=1
        while [ $# -gt 0 ]; do echo "    $i) $1 - $2" >&2; shift 2; i=$((i+1)); done
        local c=""; read -p "  Choice: " c || c=""
        printf '%s' "$c"
    fi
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
    DISTRO_NAME="$(_os_release_value PRETTY_NAME)"; [ -z "$DISTRO_NAME" ] && DISTRO_NAME="${os_id:-unknown}"
    local family=""
    case " ${os_id} ${os_like} " in
        *" debian "*|*" ubuntu "*|*" raspbian "*|*" linuxmint "*|*" kali "*) family="debian" ;;
        *" rhel "*|*" rocky "*|*" centos "*|*" fedora "*|*" almalinux "*|*" oracle "*|*" alma "*) family="redhat" ;;
        *" sles "*|*" suse "*|*" opensuse "*) family="redhat" ;;
    esac
    [ -z "$family" ] && { command -v apt-get >/dev/null && family="debian"; command -v dnf >/dev/null && family="redhat"; }
    case "$family" in
        debian) PKG_MANAGER="apt-get"; DISTRO_FAMILY="debian" ;;
        redhat) PKG_MANAGER="dnf"; DISTRO_FAMILY="redhat" ;;
        *) log_error "Unsupported distribution"; exit 1 ;;
    esac
}

# ----------------------------- Validators -------------------------------------
is_valid_fqdn() {
    local h="$1"; [ -n "$h" ] || return 1
    [[ "$h" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$ ]]
}

# Ensure hostname/domain are set, prompting when an action is run standalone.
ensure_mail_identity() {
    local hn="${MAIL_HOSTNAME:-}"
    if [ -z "$hn" ]; then
        hn=$(wt_input "Hostname" "Enter FQDN for this mail server (e.g. mail.example.com):" "mail.example.com") || return 1
        is_cancel "$hn" && return 1
        while ! is_valid_fqdn "$hn"; do
            log_error "Invalid FQDN."
            hn=$(wt_input "Hostname" "Enter FQDN:" "mail.example.com") || return 1
            is_cancel "$hn" && return 1
        done
        MAIL_HOSTNAME="$hn"
    fi
    if [ -z "${MAIL_DOMAIN:-}" ]; then
        local parts=(); IFS='.' read -ra parts <<< "$MAIL_HOSTNAME"
        local n="${#parts[@]}"
        if [ "$n" -ge 2 ]; then
            MAIL_DOMAIN="${parts[$((n-2))]}.${parts[$((n-1))]}"
        else
            MAIL_DOMAIN="$MAIL_HOSTNAME"
        fi
    fi
    return 0
}

# ----------------------------- Backup/txn (reused pattern) ---------------------
txn_begin() { TXN_ID="$(date '+%Y%m%d_%H%M%S')_$$"; TXN_ACTIVE=1; _TXN_COMMITTED=0; _TXN_BACKUP_FOR=(); }
txn_commit() {
    _TXN_COMMITTED=1; TXN_ACTIVE=0
    [ -n "$TXN_ID" ] && rm -rf "${BACKUP_DIR}/.txn-${TXN_ID}" 2>/dev/null || true
}
backup_file() {
    [ -f "$1" ] || return 0
    mkdir -p "$BACKUP_DIR" "$(dirname "$MANIFEST")" 2>/dev/null || true
    # NOTE: do not register here -- _TXN_BACKUP_FOR is the rollback snapshot list.
    local ts bp; ts="$(date +%Y%m%d_%H%M%S)"; bp="${BACKUP_DIR}/$(basename "$1").bak_${ts}"
    cp "$1" "$bp" 2>/dev/null || return 0
    if [ "$TXN_ACTIVE" = "1" ] && [ -n "$TXN_ID" ]; then echo "${TXN_ID}|$1|$bp" >> "$MANIFEST"; else echo "$1|$bp" >> "$MANIFEST"; fi
    log_info "Backed up $(basename "$1")"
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
    local kept=() f; for f in "${_owned_tmp_files[@]:-}"; do [ "$f" != "$tmp" ] && kept+=("$f"); done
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
        local orig snap
        for orig in "${_TXN_BACKUP_FOR[@]:-}"; do
            [ -n "$orig" ] || continue
            snap="$(_snap_path_for "$orig")"
            if [ -f "${snap}.absent" ]; then rm -f "$orig" 2>/dev/null || true
            elif [ -f "$snap" ]; then cp "$snap" "$orig" 2>/dev/null || true; fi
        done
    fi
    _cleanup_tmp
    [ -n "${LOCK_FD:-}" ] && flock -u "$LOCK_FD" 2>/dev/null || true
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
    exec 9>"$LOCK_FILE"
    flock -n 9 || { log_error "Another mail-setup instance is running."; exit 1; }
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
    log_info "Installing mail server packages..."
    if [ "$DISTRO_FAMILY" = "debian" ]; then
        DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}" || { log_error "Package install failed"; return 1; }
    else
        dnf install -y epel-release >/dev/null 2>&1 || true
        dnf install -y "${pkgs[@]}" || { log_error "Package install failed"; return 1; }
    fi
    local dkim=0
    if wt_yesno "OpenDKIM" "Install OpenDKIM for DKIM signing? (optional)"; then
        dkim=1
        if [ "$DISTRO_FAMILY" = "debian" ]; then
            apt-get install -y opendkim opendkim-tools || log_warn "OpenDKIM install failed (continuing)"
        else
            dnf install -y opendkim || log_warn "OpenDKIM install failed (continuing)"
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
    sel=$(wt_input "DKIM" "DKIM selector:" "mail") || return 1
    is_cancel "$sel" && return 1
    [ -n "$sel" ] || sel="mail"
    mkdir -p "$d" || { log_error "Cannot create DKIM key directory"; return 1; }
    if [ ! -f "$d/${sel}.private" ]; then
        ( cd "$d" && opendkim-genkey -s "$sel" -d "$MAIL_DOMAIN" ) || { log_warn "DKIM key generation failed"; return 0; }
    fi
    chown -R opendkim:opendkim "$d" 2>/dev/null || true
    chmod 600 "$d/${sel}.private" 2>/dev/null || true
    local conf="/etc/opendkim.conf"
    backup_file "$conf"; _txn_snapshot_for "$conf"
    local tmp=""; make_tmp_for "$conf" tmp || return 1
    cat > "$tmp" <<EOF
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
        backup_file "$cf"; _txn_snapshot_for "$cf"
        local mt=""; make_tmp_for "$cf" mt || return 1
        awk '/^# BEGIN mail-setup dkim/ { skip=1; next } /^# END mail-setup dkim/ { skip=0; next } !skip { print }' "$cf" > "$mt" || return 1
        cat >> "$mt" <<'EOF'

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
    systemctl restart opendkim >/dev/null 2>&1 || log_warn "OpenDKIM failed to start"
    log_success "OpenDKIM configured. Publish the TXT record from ${d}/${sel}.txt"
}

# ----------------------------- Configure Postfix ------------------------------
configure_postfix() {
    if dry_run; then
        log_info "[DRY RUN] Would configure Postfix (main.cf, master.cf) and restart the service"
        return 0
    fi
    ensure_mail_identity || return 1
    local maincf="/etc/postfix/main.cf"
    [ -f "$maincf" ] || { log_error "Postfix main.cf not found"; return 1; }
    backup_file "$maincf"
    _txn_snapshot_for "$maincf"
    local tmp=""; make_tmp_for "$maincf" tmp || return 1
    # Strip any previous generated block using awk (no python3 dependency).
    awk '/^# BEGIN mail-setup generated/ { skip=1; next } /^# END mail-setup generated/ { skip=0; next } !skip { print }' "$maincf" > "$tmp" || return 1
    cat >> "$tmp" <<EOF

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
    # validate temp by copying into a staging dir check (postfix check on live not possible on temp);
    # do syntax-ish validation: postfix check against current after atomic install instead.
    if ! atomic_install "$tmp" "$maincf"; then return 1; fi
    # master.cf: enable submission
    local mastercf="/etc/postfix/master.cf"
    if [ -f "$mastercf" ]; then
        backup_file "$mastercf"; _txn_snapshot_for "$mastercf"
        if ! grep -qE '^[[:space:]]*submission[[:space:]]' "$mastercf"; then
            local mt=""; make_tmp_for "$mastercf" mt || return 1
            cp "$mastercf" "$mt"
            cat >> "$mt" <<'EOF'

submission inet n - y - - smtpd
  -o syslog_name=postfix/submission
  -o smtpd_tls_security_level=encrypt
  -o smtpd_sasl_auth_enable=yes
  -o smtpd_recipient_restrictions=permit_sasl_authenticated,reject
EOF
            atomic_install "$mt" "$mastercf" || return 1
        fi
    fi
    # validate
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
setup_tls() {
    local cert="/etc/ssl/certs/mail-setup.pem"; local key="/etc/ssl/private/mail-setup.key"
    if dry_run; then
        log_info "[DRY RUN] Would generate/install a TLS certificate at $cert"
        return 0
    fi
    ensure_mail_identity || return 1
    if [ -f "$cert" ] && [ -f "$key" ]; then
        if ! wt_yesno "TLS" "Existing TLS cert found. Replace it?"; then return 0; fi
    fi
    mkdir -p /etc/ssl/private || { log_error "Cannot create /etc/ssl/private"; return 1; }
    local used_le=0
    if wt_yesno "TLS" "Use Let's Encrypt (certbot) instead of self-signed?"; then
        if command -v certbot >/dev/null 2>&1; then
            local lec="/etc/letsencrypt/live/${MAIL_HOSTNAME}/fullchain.pem"
            local lek="/etc/letsencrypt/live/${MAIL_HOSTNAME}/privkey.pem"
            if certbot certonly --standalone -d "$MAIL_HOSTNAME" --agree-tos -m "admin@${MAIL_DOMAIN}" -n; then
                if [ -f "$lec" ] && [ -f "$lek" ]; then
                    # Keep the paths referenced by Postfix/Dovecot, but install the LE cert.
                    if cp "$lec" "$cert" && cp "$lek" "$key"; then
                        chmod 644 "$cert"; chmod 600 "$key"
                        used_le=1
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
            -keyout "$key" -out "$cert" -subj "/CN=${MAIL_HOSTNAME}" >/dev/null 2>&1 || { log_error "cert generation failed"; return 1; }
        chmod 600 "$key"; chmod 644 "$cert"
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
    local dconf="/etc/dovecot/dovecot.conf"
    [ -f "$dconf" ] || { log_error "Dovecot config not found"; return 1; }
    backup_file "$dconf"; _txn_snapshot_for "$dconf"
    # minimal dovecot.conf include
    local tmp=""; make_tmp_for "$dconf" tmp || return 1
    cat > "$tmp" <<'EOF'
# Generated by mail-setup
protocols = imap pop3 lmtp
!include conf.d/*.conf
EOF
    atomic_install "$tmp" "$dconf" || return 1

    mkdir -p /etc/dovecot/conf.d
    # 10-mail.conf
    local f="/etc/dovecot/conf.d/10-mail.conf"
    backup_file "$f"; _txn_snapshot_for "$f"
    local t=""; make_tmp_for "$f" t || return 1
    cat > "$t" <<EOF
mail_location = maildir:~/Maildir
namespace inbox {
  inbox = yes
}
EOF
    atomic_install "$t" "$f" || return 1

    # 10-auth.conf
    f="/etc/dovecot/conf.d/10-auth.conf"
    backup_file "$f"; _txn_snapshot_for "$f"
    t=""; make_tmp_for "$f" t || return 1
    cat > "$t" <<'EOF'
disable_plaintext_auth = yes
auth_mechanisms = plain login
!include auth-system.conf.ext
EOF
    atomic_install "$t" "$f" || return 1

    # 10-ssl.conf
    f="/etc/dovecot/conf.d/10-ssl.conf"
    backup_file "$f"; _txn_snapshot_for "$f"
    t=""; make_tmp_for "$f" t || return 1
    cat > "$t" <<'EOF'
ssl = required
ssl_cert = </etc/ssl/certs/mail-setup.pem
ssl_key = </etc/ssl/private/mail-setup.key
EOF
    atomic_install "$t" "$f" || return 1

    # auth socket for postfix (atomic + snapshot so rollback covers it)
    f="/etc/dovecot/conf.d/10-master.conf"
    backup_file "$f"; _txn_snapshot_for "$f"
    if [ ! -f "$f" ]; then : > "$f" || return 1; fi
    if ! grep -q "service auth" "$f" 2>/dev/null; then
        local mt=""; make_tmp_for "$f" mt || return 1
        cat "$f" > "$mt"
        cat >> "$mt" <<'EOF'

service auth {
  unix_listener /var/spool/postfix/private/auth {
    mode = 0600
    user = postfix
    group = postfix
  }
}
EOF
        atomic_install "$mt" "$f" || return 1
    fi

    if command -v dovecot >/dev/null; then
        if ! dovecot -n >/dev/null 2>&1; then
            log_warn "dovecot -n reported issues (continuing)"
        fi
    fi
    systemctl enable "$DOVECOT_SERVICE" >/dev/null 2>&1 || true
    systemctl restart "$DOVECOT_SERVICE" || { log_error "Dovecot failed to start"; return 1; }
    systemctl is-active --quiet "$DOVECOT_SERVICE" || { log_error "Dovecot not active"; return 1; }
    log_success "Dovecot configured."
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
            for s in smtp smtps submission imap imaps pop3 pop3s; do firewall-cmd --permanent --add-service="$s" >/dev/null 2>&1 || true; done
            firewall-cmd --reload >/dev/null 2>&1 || true
            log_success "Firewall (firewalld) opened for mail services."
            ;;
        ufw)
            for p in 25/tcp 465/tcp 587/tcp 143/tcp 993/tcp 110/tcp 995/tcp; do ufw allow "$p" >/dev/null 2>&1 || true; done
            log_success "Firewall (ufw) opened for mail ports."
            ;;
        *) log_warn "No firewall backend detected; open ports manually." ;;
    esac
}

# ----------------------------- Status -----------------------------------------
show_status() {
    print_separator
    echo -e "${BOLD}  Mail Services Status${RESET}"
    print_separator
    for svc in "$POSTFIX_SERVICE" "$DOVECOT_SERVICE"; do
        echo -n "  $svc: "
        if systemctl is-active --quiet "$svc" 2>/dev/null; then echo -e "${GREEN}ACTIVE${RESET}"; else echo -e "${RED}INACTIVE${RESET}"; fi
    done
    echo ""
    echo -e "${BOLD}  Listening ports:${RESET}"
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
    open_firewall
    if dry_run; then
        wt_msg "Dry Run" "DRY RUN complete - no changes were made.\nHostname: ${MAIL_HOSTNAME}\nDomain: ${MAIL_DOMAIN}"
    else
        wt_msg "Done" "Mail server setup complete.\nHostname: ${MAIL_HOSTNAME}\nDomain: ${MAIL_DOMAIN}\n\nConfigure DNS MX/SPF/DKIM/DMARC externally."
    fi
    show_status
}

# ----------------------------- CLI / main -------------------------------------
main() {
    # parse args
    for a in "$@"; do
        case "$a" in
            --no-tui) USE_TUI=0 ;;
            --dry-run) DRY_RUN=1 ;;
            --status) detect_environment; show_status; exit 0 ;;
            --help) echo "Usage: $0 [--no-tui] [--dry-run] [--status] [--help]"; exit 0 ;;
        esac
    done
    [ ! -t 0 ] && USE_TUI=0
    [ "${MAIL_NO_TUI:-0}" = "1" ] && USE_TUI=0
    detect_environment
    [ "$DRY_RUN" = "1" ] || check_privileges
    [ "$DRY_RUN" = "1" ] || acquire_lock
    if [ "$DRY_RUN" = "1" ]; then log_info "DRY RUN mode - no changes will be made."; fi
    print_banner
    while true; do
        local choice
        choice=$(wt_menu "Mail Server" "Choose an action:" "1" \
            "1" "Full mail server setup (Postfix + Dovecot)" \
            "2" "Install packages only" \
            "3" "Configure Postfix only" \
            "4" "Configure Dovecot only" \
            "5" "Setup TLS certificate" \
            "6" "Open firewall ports" \
            "7" "Show status" \
            "0" "Exit") || true
        # One transaction per action so rollback covers every file it touches.
        txn_begin
        case "$choice" in
            1) run_full_setup ;;
            2) install_packages ;;
            3) configure_postfix ;;
            4) configure_dovecot ;;
            5) setup_tls ;;
            6) open_firewall ;;
            7) show_status ;;
            0|"") txn_commit; break ;;
            *) log_warn "Invalid choice" ;;
        esac
        txn_commit
    done
    log_success "Exited mail-setup."
}

main "$@"