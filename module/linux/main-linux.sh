#!/usr/bin/env bash

# ==============================================================================
# LINUX SCRIPT MANAGEMENT TOOL
# Central dispatcher for modular system configuration and setup scripts.
#
# Features:
#   * Root enforcement and safety checks.
#   * Automatic path resolution for nested module directories.
#   * Unified UI with consistent coloring and banners.
#   * Robust script execution with exit code tracking.
# ==============================================================================

set -euo pipefail

# ----------------------------- UI Colors & Formatting -------------------------
CYAN=$'\033[0;36m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
RESET=$'\033[0m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
RED=$'\033[0;31m'
BLUE=$'\033[0;34m'

print_banner() {
    printf '%s\n' \
        "${CYAN}${BOLD}╔═══════════════════════════════════════════════════════════════════╗${RESET}" \
        "${CYAN}${BOLD}║              LINUX SCRIPT MANAGEMENT TOOL                         ║${RESET}" \
        "${CYAN}${BOLD}╚═══════════════════════════════════════════════════════════════════╝${RESET}" \
        ""
}

print_separator() {
    printf '%s\n' "${DIM}─────────────────────────────────────────────────────────────────────${RESET}"
}

log_info()    { printf '  %s%s[INFO]%s    %s\n' "${CYAN}" "${BOLD}" "${RESET}" "$1"; }
log_success() { printf '  %s%s[OK]%s      %s\n' "${GREEN}" "${BOLD}" "${RESET}" "$1"; }
log_warn()    { printf '  %s%s[WARN]%s    %s\n' "${YELLOW}" "${BOLD}" "${RESET}" "$1"; }
log_error()   { printf '  %s%s[ERROR]%s   %s\n' "${RED}" "${BOLD}" "${RESET}" "$1"; }

clear_screen() {
    clear 2>/dev/null || true
}

# ----------------------------- Safety & Path Resolution -----------------------

check_root() {
    if [[ "$EUID" -ne 0 ]]; then
        log_error "This script must be run as root. Use: sudo bash \"$0\""
        exit 1
    fi
}

# Resolve the project root based on this script's location
# SCRIPT_DIR is .../system-setup/module/linux
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Run a script, supporting both direct siblings and scripts in subdirectories
# Usage: run_script "relative/path/to/script.sh" "Friendly description"
run_script() {
    local relative_path="$1"
    local label="$2"
    local full_path="${SCRIPT_DIR}/${relative_path}"
    local rc=0

    if [[ ! -f "$full_path" ]]; then
        log_error "Script not found: ${relative_path}"
        log_warn  "Expected at: ${full_path}"
        return 1
    fi

    log_info "Launching ${label}..."
    printf '\n'

    # Execute the script. We use bash explicitly to ensure compatibility.
    # `|| rc=$?` keeps `set -e` from killing the dispatcher on failure.
    bash "$full_path" || rc=$?

    printf '\n'
    if [[ "$rc" -eq 0 ]]; then
        log_success "${label} finished successfully (exit 0)."
    else
        log_warn "${label} exited with code ${rc}."
    fi
    return "$rc"
}

print_menu() {
    printf '%s\n' "${BOLD}  Available actions:${RESET}"

    # --- System & Networking Modules ---
    printf '\n  %s%sNetworking%s\n' "${BLUE}" "${BOLD}" "${RESET}"
    printf '%s\n' \
        "    1) Hostname Setup" \
        "    2) Configure Static IP" \
        "    3) DHCP Setup Wizard (ISC DHCP)" \
        "    4) Kea DHCPv4/DHCPv6 Setup" \
        "    5) BIND Internal DNS Setup" \
        "    6) Enable NAT Gateway" \
        "    7) WireGuard VPN Setup" \
        "    8) Configure SSH Server"

    # --- Mail & Certificate Modules ---
    printf '\n  %s%sMail & Certificates%s\n' "${BLUE}" "${BOLD}" "${RESET}"
    printf '%s\n' \
        "    9)  Mail Server Setup (Postfix + Dovecot)" \
        "    10) Webmail Server Setup (Roundcube)" \
        "    11) Root CA & Certificates Setup"

    printf '\n%s\n' "    0) Exit"
    print_separator
}

# Pause before returning to the menu; EOF (Ctrl-D / closed stdin) exits cleanly.
pause() {
    printf '\n'
    read -r -p "  Press [Enter] to return to the menu..." _ || true
}

# ----------------------------- Main Logic -------------------------------------

main() {
    check_root

    local choice=""
    while true; do
        clear_screen
        print_banner
        print_separator
        print_menu

        if ! read -r -p "  Enter your choice [0-11]: " choice; then
            printf '\nExiting...\n'
            exit 0
        fi

        case "$choice" in
            1)  clear_screen; print_banner; run_script "networking/hostname-setup.sh"  "Hostname setup"              || true ;;
            2)  clear_screen; print_banner; run_script "networking/static-ip-setup.sh" "Static IP setup"             || true ;;
            3)  clear_screen; print_banner; run_script "networking/dhcp-setup.sh"      "DHCP setup wizard"           || true ;;
            4)  clear_screen; print_banner; run_script "networking/kea-dhcp-setup.sh"  "Kea DHCP setup"              || true ;;
            5)  clear_screen; print_banner; run_script "networking/dns-setup.sh"       "BIND (internal DNS) setup"   || true ;;
            6)  clear_screen; print_banner; run_script "networking/nat.sh"             "NAT enabler"                 || true ;;
            7)  clear_screen; print_banner; run_script "networking/wireguard.sh"       "WireGuard setup"             || true ;;
            8)  clear_screen; print_banner; run_script "networking/ssh.sh"             "SSH server setup"            || true ;;
            9)  clear_screen; print_banner; run_script "networking/mail.sh"            "Mail server setup"           || true ;;
            10) clear_screen; print_banner; run_script "networking/webmail.sh"         "Webmail setup"               || true ;;
            11) clear_screen; print_banner; run_script "networking/root-cert.sh"       "Root CA & certificates setup" || true ;;
            0)  clear_screen; printf '%s\n' "Exiting..."; exit 0 ;;
            *)  clear_screen; print_banner; printf '%s\n' "${RED}  Invalid choice. Please try again.${RESET}" ;;
        esac

        pause
    done
}

main "$@"
