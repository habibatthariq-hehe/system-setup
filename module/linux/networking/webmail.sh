#!/bin/bash

# ==============================================================================
# WEBMAIL SERVER AUTOMATION TOOL
# Goal: Automates the setup of a Mail Server (Postfix, Dovecot, Roundcube)
# Features: Multi-distro support, Interactive Setup, Safety Backups, 
#           Dry-Run Mode, Rollback, and System Verification.
# ==============================================================================

# ----------------------------- UI Colors & Formatting -------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
RESET='\033[0m'

DRY_RUN=false
if [[ "${1:-}" == "--dry-run" ]]; then
    DRY_RUN=true
fi

# Detected values (set in detect_package_manager)
PKG_MGR=""
WEB_SVC=""
WEB_CONF_CMD=""
WEB_CONF_NOTE=""

log_info()    { echo -e "  ${BLUE}${BOLD}[INFO]${RESET}    $1"; }
log_success() { echo -e "  ${GREEN}${BOLD}[OK]${RESET}      $1"; }
log_warn()    { echo -e "  ${YELLOW}${BOLD}[WARN]${RESET}    $1"; }
log_error()   { echo -e "  ${RED}${BOLD}[ERROR]${RESET}   $1"; }
dry_run_print() { echo -e "  ${YELLOW}${BOLD}[DRY RUN]${RESET} $1"; }

check_root() {
    if [ "$EUID" -ne 0 ]; then
        if [ "$DRY_RUN" = true ]; then
            log_warn "Not running as root. This is allowed in DRY RUN mode."
        else
            log_error "This script must be run as root. Use: sudo bash $0"
            exit 1
        fi
    fi
}

is_cancel() {
    local val="$1"
    [[ "$val" =~ ^(c|cancel|C|CANCEL|q|quit|Q|QUIT|exit|EXIT)$ ]]
}

pause_and_clear() {
    echo ""
    read -p "  Press [Enter] to return to the main menu..." _
    clear
}

print_banner() {
    echo -e "${CYAN}${BOLD}╔═══════════════════════════════════════════════════════════════════╗${RESET}"
    echo -e "${CYAN}${BOLD}║                  WEBMAIL SERVER AUTOMATION TOOL                   ║${RESET}"
    echo -e "${CYAN}${BOLD}╚═══════════════════════════════════════════════════════════════════╝${RESET}"
    echo ""
}

print_separator() {
    echo -e "${DIM}─────────────────────────────────────────────────────────────────────${RESET}"
}

# ----------------------------- Backup & Rollback -------------------------------
BACKUP_DIR="/var/backups/webmail-setup"

backup_file() {
    local file="$1"
    if [ -f "$file" ]; then
        # BUG FIX: split local + assignment so command substitution exit code
        # is not masked by 'local' always returning 0.
        local timestamp
        timestamp=$(date +%Y%m%d%H%M%S)
        mkdir -p "$BACKUP_DIR"
        local backup_path="${BACKUP_DIR}/$(basename "$file").bak.${timestamp}"
        if [ "$DRY_RUN" = true ]; then
            dry_run_print "Would backup $file to $backup_path"
        else
            cp -a "$file" "$backup_path"
            log_info "Backed up $(basename "$file")"
        fi
    elif [ "$DRY_RUN" = true ] && [ -e "$file" ]; then
        dry_run_print "Would backup $file (exists)"
    fi
}

do_rollback() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Rollback] Restoring Original Configurations${RESET}"
    print_separator

    if [ ! -d "$BACKUP_DIR" ] || [ -z "$(ls -A "$BACKUP_DIR" 2>/dev/null)" ]; then
        log_warn "No backups found in $BACKUP_DIR."
        return
    fi

    local backups=()
    # BUG FIX: use the same sorted source for both display (nl) and the array
    # so the user's selected number always maps to the correct file.
    mapfile -t backups < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name '*.bak.*' -printf '%f\n' 2>/dev/null | sort)
    if [ "${#backups[@]}" -eq 0 ]; then
        log_warn "No backup files (*.bak.*) found in $BACKUP_DIR."
        return
    fi

    echo -e "  Available Backups:"
    printf '%s\n' "${backups[@]}" | nl
    echo ""
    read -r -p "  Enter the number of the backup to restore (or 'c' to cancel): " rb_choice
    if is_cancel "$rb_choice"; then return; fi

    if [[ ! "$rb_choice" =~ ^[0-9]+$ ]] || [ "$rb_choice" -lt 1 ] || [ "$rb_choice" -gt "${#backups[@]}" ]; then
        log_error "Invalid selection."
        return
    fi

    local selected_file="${backups[$((rb_choice-1))]}"
    log_info "Selected backup: $selected_file"

    # Map backup filenames back to original paths (based on known backed-up files)
    local target=""
    if [[ "$selected_file" == main.cf.bak.* ]]; then
        target="/etc/postfix/main.cf"
    elif [[ "$selected_file" == 10-mail.conf.bak.* ]]; then
        target="/etc/dovecot/conf.d/10-mail.conf"
    elif [[ "$selected_file" == 10-auth.conf.bak.* ]]; then
        target="/etc/dovecot/conf.d/10-auth.conf"
    elif [[ "$selected_file" == config.inc.php.bak.* ]]; then
        target="/etc/roundcube/config.inc.php"
    elif [[ "$selected_file" == roundcube.conf.bak.* ]]; then
        # Common Debian path
        target="/etc/apache2/conf-available/roundcube.conf"
    elif [[ "$selected_file" == roundcube.bak.* ]]; then
        # Common Fedora/RHEL path
        target="/etc/httpd/conf.d/roundcube.conf"
    else
        log_error "Could not determine target path for $selected_file"
        return
    fi

    if [ "$DRY_RUN" = true ]; then
        dry_run_print "Would restore $selected_file to $target"
        return
    fi

    if [ ! -f "$BACKUP_DIR/$selected_file" ]; then
        log_error "Backup file not found: $BACKUP_DIR/$selected_file"
        return
    fi
    local target_dir
    target_dir=$(dirname "$target")
    if [ ! -d "$target_dir" ]; then
        log_error "Target directory does not exist: $target_dir"
        return
    fi
    cp -a "$BACKUP_DIR/$selected_file" "$target"
    log_success "Restored $target"
}

# ----------------------------- Environment Detection ---------------------------
detect_package_manager() {
    if command -v apt >/dev/null 2>&1; then
        PKG_MGR="apt"
        WEB_SVC="apache2"
        if command -v a2enconf >/dev/null 2>&1; then
            WEB_CONF_CMD="a2enconf"
        else
            WEB_CONF_CMD=""
        fi
        WEB_CONF_NOTE="Roundcube config is typically enabled via a2enconf on Debian/Ubuntu."
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
        WEB_SVC="httpd"
        WEB_CONF_CMD=""
        WEB_CONF_NOTE="On Fedora/RHEL, ensure the Roundcube Apache config is enabled (package may place it under /etc/httpd/conf.d/)."
    else
        log_error "Only Debian/Ubuntu (apt) and Fedora/RHEL (dnf) are currently supported."
        exit 1
    fi
    log_success "Detected package manager: ${GREEN}$PKG_MGR${RESET}"
}

# ----------------------------- Setup Wizard ------------------------------------

setup_webmail() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Wizard] Mail Server Installation & Configuration${RESET}"
    print_separator

    # Step 1: Hostname & Domain
    echo -e "${CYAN}${BOLD}  [Step 1/5] Hostname Configuration${RESET}"
    local mail_hostname mail_domain
    read -r -p "  Enter Mail Hostname (e.g. mail.example.com) [mail.lks.id]: " mail_hostname
    [ -z "$mail_hostname" ] && mail_hostname="mail.lks.id"
    if is_cancel "$mail_hostname"; then return 0; fi
    # BUG FIX: basic format check - hostname must contain at least one dot
    if [[ "$mail_hostname" != *.* ]]; then
        log_error "Hostname must be a fully qualified domain name (e.g. mail.example.com)."
        return 1
    fi

    read -r -p "  Enter Mail Domain (e.g. example.com) [lks.id]: " mail_domain
    [ -z "$mail_domain" ] && mail_domain="lks.id"
    if is_cancel "$mail_domain"; then return 0; fi
    if [[ "$mail_domain" != *.* ]]; then
        log_error "Domain must contain at least one dot (e.g. example.com)."
        return 1
    fi

    if [ "$DRY_RUN" = true ]; then
        dry_run_print "Would set hostname to $mail_hostname"
    else
        if ! hostnamectl set-hostname "$mail_hostname"; then
            log_error "Failed to set hostname via hostnamectl."
            return 1
        fi
        log_success "Hostname set to $mail_hostname"
    fi

    # Step 2: Install Packages
    echo -e "\n${CYAN}${BOLD}  [Step 2/5] Installing Mail Packages${RESET}"
    if [ "$PKG_MGR" == "apt" ]; then
        local pkgs="postfix dovecot-core dovecot-imapd dovecot-pop3d mailutils roundcube roundcube-core roundcube-mysql"
    else
        local pkgs="postfix dovecot mailutils roundcube"
    fi

    if [ "$DRY_RUN" = true ]; then
        dry_run_print "Would install packages: $pkgs"
    else
        log_info "Updating package lists..."
        case "$PKG_MGR" in
            apt) apt-get update -qq > /dev/null 2>&1 ;;
            dnf) dnf makecache -q  > /dev/null 2>&1 ;;
        esac
        log_info "Installing packages (this may take a while)..."
        local install_rc=0
        # shellcheck disable=SC2086  # word-split of $pkgs is intentional
        $PKG_MGR install -y $pkgs || install_rc=$?
        if [ $install_rc -eq 0 ]; then
            log_success "Packages installed successfully."
        else
            log_error "Installation failed."
            return 1
        fi
    fi

    # Step 3: Postfix Setup
    echo -e "\n${CYAN}${BOLD}  [Step 3/5] Configuring Postfix${RESET}"
    backup_file "/etc/postfix/main.cf"
    if [ "$DRY_RUN" = true ]; then
        dry_run_print "Would configure Postfix with hostname: $mail_hostname and domain: $mail_domain"
    else
        postconf -e "myhostname = $mail_hostname"
        postconf -e "mydomain = $mail_domain"
        postconf -e "myorigin = \$mydomain"
        postconf -e "inet_interfaces = all"
        postconf -e "inet_protocols = ipv4"
        postconf -e "mydestination = \$myhostname, localhost.\$mydomain, localhost, \$mydomain"
        postconf -e "home_mailbox = Maildir/"
        systemctl enable postfix
        systemctl restart postfix
        log_success "Postfix configured and restarted."
    fi

    # Step 4: Dovecot Setup
    echo -e "\n${CYAN}${BOLD}  [Step 4/5] Configuring Dovecot${RESET}"
    backup_file "/etc/dovecot/conf.d/10-mail.conf"
    backup_file "/etc/dovecot/conf.d/10-auth.conf"
    if [ "$DRY_RUN" = true ]; then
        dry_run_print "Would configure Dovecot Maildir and Auth mechanisms"
    else
        local dov_mail="/etc/dovecot/conf.d/10-mail.conf"
        local dov_auth="/etc/dovecot/conf.d/10-auth.conf"
        if [ ! -f "$dov_mail" ]; then
            log_error "Missing Dovecot config: $dov_mail"
            return 1
        fi
        if [ ! -f "$dov_auth" ]; then
            log_error "Missing Dovecot config: $dov_auth"
            return 1
        fi
        if ! sed -i 's|^#\?mail_location =.*|mail_location = maildir:~/Maildir|' "$dov_mail"; then
            log_error "Failed to update $dov_mail"
            return 1
        fi
        if ! sed -i 's/^#\?disable_plaintext_auth =.*/disable_plaintext_auth = no/' "$dov_auth"; then
            log_error "Failed to update $dov_auth"
            return 1
        fi
        if ! sed -i 's/^#\?auth_mechanisms =.*/auth_mechanisms = plain login/' "$dov_auth"; then
            log_error "Failed to update $dov_auth"
            return 1
        fi
        if ! systemctl enable dovecot; then
            log_warn "Could not enable dovecot service."
        fi
        if ! systemctl restart dovecot; then
            log_error "Failed to restart dovecot."
            return 1
        fi
        log_success "Dovecot configured and restarted."
    fi

    # Step 5: Roundcube & Apache
    echo -e "\n${CYAN}${BOLD}  [Step 5/5] Enabling Webmail Interface${RESET}"
    if [ "$DRY_RUN" = true ]; then
        if [ "$PKG_MGR" = "apt" ]; then
            dry_run_print "Would enable Roundcube via a2enconf (if available) and restart apache2"
        else
            dry_run_print "Would ensure Roundcube web config is present and restart httpd ($WEB_CONF_NOTE)"
        fi
    else
        # Back up common Roundcube web config files if present
        if [ "$PKG_MGR" = "apt" ]; then
            backup_file "/etc/apache2/conf-available/roundcube.conf"
            backup_file "/etc/roundcube/config.inc.php"
        else
            backup_file "/etc/httpd/conf.d/roundcube.conf"
            backup_file "/etc/roundcube/config.inc.php"
        fi

        if [ "$PKG_MGR" = "apt" ]; then
            if [ -n "$WEB_CONF_CMD" ]; then
                if a2enconf roundcube; then
                    if systemctl restart apache2; then
                        log_success "Roundcube Apache config enabled (apache2 restarted)."
                    else
                        log_error "Failed to restart apache2."
                        return 1
                    fi
                else
                    log_error "Failed to run a2enconf roundcube."
                    return 1
                fi
            else
                log_warn "a2enconf not found. $WEB_CONF_NOTE"
            fi
        else
            # dnf/httpd: many packages ship /etc/httpd/conf.d/roundcube.conf
            if [ -f /etc/httpd/conf.d/roundcube.conf ]; then
                log_info "Found /etc/httpd/conf.d/roundcube.conf"
            else
                log_warn "Expected /etc/httpd/conf.d/roundcube.conf not found. $WEB_CONF_NOTE"
            fi
            if systemctl list-unit-files --type=service 2>/dev/null | grep -q '^httpd\.service'; then
                if ! systemctl enable httpd 2>/dev/null; then
                    log_warn "Could not enable httpd service (may already be enabled)."
                fi
                if systemctl restart httpd; then
                    log_success "httpd restarted."
                else
                    log_error "Failed to restart httpd."
                    return 1
                fi
            else
                log_warn "httpd service not found on this system."
            fi
        fi
    fi

    echo -e "\n${GREEN}${BOLD}  === Webmail Server Setup Complete! ===${RESET}"
}

# ----------------------------- Diagnostics -----------------------------------

show_status() {
    clear
    print_banner
    echo -e "${BLUE}${BOLD}  [Status] Mail Server Service Health${RESET}"
    print_separator

    if [ -z "${WEB_SVC:-}" ]; then
        detect_package_manager >/dev/null 2>&1 || true
    fi
    local services=("postfix" "dovecot")
    if [ -n "${WEB_SVC:-}" ]; then
        services+=("$WEB_SVC")
    fi
    for svc in "${services[@]}"; do
        if systemctl is-active --quiet "$svc"; then
            echo -e "  ${CYAN}$svc${RESET} : ${GREEN}RUNNING${RESET}"
        else
            echo -e "  ${CYAN}$svc${RESET} : ${RED}STOPPED${RESET}"
        fi
    done
    print_separator
}

# ----------------------------- Main Menu -------------------------------------

main() {
    check_root
    detect_package_manager

    while true; do
        clear
        print_banner
        echo -e "  ${BOLD}Webmail Server Management Menu${RESET}"
        print_separator
        echo -e "  ${CYAN}1${RESET}) Full Automated Setup (Wizard)"
        echo -e "  ${CYAN}2${RESET}) Check Service Status"
        echo -e "  ${CYAN}3${RESET}) Rollback Configuration"
        echo -e "  ${RED}0${RESET}) Exit ${DIM}(or type 'c' / 'q')${RESET}"
        print_separator
        read -p "  Enter your choice [0-3]: " choice

        case $choice in
            1)
                setup_webmail
                pause_and_clear
                ;;
            2)
                show_status
                pause_and_clear
                ;;
            3)
                do_rollback
                pause_and_clear
                ;;
            0|q|Q|c|C|exit|quit)
                log_info "Exiting Webmail Setup Tool. Goodbye!"
                exit 0
                ;;
            *)
                log_error "Invalid choice. Please enter a number between 0-3."
                sleep 1.2
                clear
                ;;
        esac
    done
}

main
