#!/bin/bash

# ==============================================================================
# NAT GATEWAY SETUP TOOL (built from zero)
# Backend: nftables (recommended) or iptables - user-selectable, with
# automatic detection of what is available.
#
# Features:
#   * Backend picker: choose nftables or iptables (only installed ones offered)
#   * Auto-detects network interfaces (WAN / LAN / DMZ candidates) + IP ranges
#   * Interactive wizard with confirmation before ANY change
#   * Applies: IP forwarding, NAT/masquerade rule, optional DHCP-safe
#     forward policy between LAN and WAN
#   * Manifest-based rollback: run with --rollback to undo everything,
#     including restoring sysctl forwarding if we enabled it. The manifest is
#     APPEND-ONLY across runs so rules from earlier sessions are covered too.
#
# Persistence (DEFAULT-ON):
#   * After applying rules the wizard asks "persist across reboot?" with
#     Enter = YES, so NAT survives reboots out of the box.
#   * nftables backend: table dumped to /etc/nftables.d/nat-tool.conf,
#     nftables.service enabled, and the include line wired into
#     /etc/nftables.conf automatically (backed up for rollback).
#   * iptables backend: saved via netfilter-persistent (Debian) or an
#     iptables-restore file + systemd oneshot unit (other distros).
#   * All persistence artifacts are fully removed by --rollback.
#
# Usage:
#   sudo bash nat.sh             interactive main menu
#   sudo bash nat.sh --rollback  undo all changes recorded by this script
#   sudo bash nat.sh --status    show current NAT rules for this tool
#   sudo bash nat.sh --help      show usage
# ==============================================================================

set -o pipefail

# ----------------------------- UI Colors --------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'
DIM='\033[2m'; RESET='\033[0m'

BACKEND=""            # "nft" or "ipt"
HAS_NFT=0             # backend availability flags (set by detect_available_backends)
HAS_IPT=0
MANIFEST="/var/lib/nat-tool-manifest"
BACKUP_DIR="/var/lib/nat-tool-backup"
WAN_IFACE=""
LAN_IFACE=""
DMZ_IFACES=""

# Persistence locations (per backend)
NFT_PERSIST_FILE="/etc/nftables.d/nat-tool.conf"
IPT_PERSIST_DIR="/etc/nat-tool"
IPT_RESTORE_FILE="$IPT_PERSIST_DIR/rules.v4"
IPT_UNIT_FILE="/etc/systemd/system/nat-tool-restore.service"
SYSCTL_PERSIST_FILE="/etc/sysctl.d/99-nat-tool.conf"

APPLY_NFT_BACKUP=""
APPLY_IPT_BACKUP=""
APPLY_FORWARDING_CHANGED=0
APPLY_MANIFEST_LINES=0

cleanup_apply_temp() {
    [ -n "$APPLY_NFT_BACKUP" ] && rm -f "$APPLY_NFT_BACKUP"
    [ -n "$APPLY_IPT_BACKUP" ] && rm -f "$APPLY_IPT_BACKUP"
    APPLY_NFT_BACKUP=""
    APPLY_IPT_BACKUP=""
}

print_banner() {
    echo -e "${CYAN}${BOLD}╔═══════════════════════════════════════════════════════════════════╗${RESET}"
    echo -e "${CYAN}${BOLD}║                      NAT GATEWAY SETUP TOOL                       ║${RESET}"
    echo -e "${CYAN}${BOLD}╚═══════════════════════════════════════════════════════════════════╝${RESET}"
    echo ""
}
print_separator() { echo -e "${DIM}─────────────────────────────────────────────────────────────────────${RESET}"; }
log_info()    { echo -e "  ${BLUE}${BOLD}[INFO]${RESET}    $1"; }
log_success() { echo -e "  ${GREEN}${BOLD}[OK]${RESET}      $1"; }
log_warn()    { echo -e "  ${YELLOW}${BOLD}[WARN]${RESET}    $1"; }
log_error()   { echo -e "  ${RED}${BOLD}[ERROR]${RESET}   $1"; }

print_usage() {
    cat <<USAGE
Usage: sudo bash $0 [options]

Options:
  (no options)     Interactive main menu (setup wizard, status, rollback)
  --rollback       Undo all changes recorded in $MANIFEST, then exit
  --status         Show NAT rules currently applied by this tool
  --help, -h       Show this help and exit

Root is required for --rollback, --status and the interactive wizard.
USAGE
}

is_cancel() { [[ "$1" =~ ^(c|cancel|C|CANCEL|q|quit|Q|QUIT)$ ]]; }

# ask VAR PROMPT - guarded read used for every wizard prompt.
# BUG FIX: a bare 'read' returns nonzero on EOF/Ctrl-D, leaving VAR empty.
# In the pickers that meant an infinite "Invalid selection" spin; in the
# multi-picker EOF was indistinguishable from Enter (silent zone skip).
# Every ask() call site sits BEFORE any disk/service mutation, so exiting
# here is always safe.
ask() {
    if ! read -r -p "$2" "$1"; then
        echo ""
        log_warn "Input closed (EOF) - aborting safely."
        exit 1
    fi
}

pause_menu() {
    echo ""
    read -r -p "  Press [Enter] to return to the main menu..." _ || true
}

# ----------------------------- Root check -------------------------------------
check_root() {
    if [ "$EUID" -ne 0 ]; then
        log_error "This script must be run as root. Use: sudo bash $0"
        exit 1
    fi
}

# ----------------------------- Manifest engine --------------------------------
# BUG FIX: the old init TRUNCATED the manifest on every run, but iptables -A
# appends duplicate rules on re-run. Live rules from the previous run then had
# no rollback records left -> '--rollback' orphaned them. The manifest is now
# append-only across runs (rollback tolerates already-deleted entries).
manifest_init()  { mkdir -p "$(dirname "$MANIFEST")"; [ -f "$MANIFEST" ] || : > "$MANIFEST"; }
record()         { printf '%s\n' "$1|$2" >> "$MANIFEST"; }

# Preserve a file's original contents before this tool changes it. A missing
# backup means the file did not exist before nat-tool and should be removed on
# rollback. The manifest entry is recorded only once across repeated runs.
backup_file_once() {
    local file="$1" backup
    backup="$BACKUP_DIR/$(basename "$file").bak"

    mkdir -p "$BACKUP_DIR" || return 1
    if grep -Fq "file_backup|$file" "$MANIFEST" 2>/dev/null \
        || grep -Fq "conf_backup|$file" "$MANIFEST" 2>/dev/null; then
        return 0
    fi
    if [ -e "$file" ]; then
        cp -p "$file" "$backup" || return 1
    fi
    record file_backup "$file"
}

restore_backed_up_files() {
    # Runs in the current shell (process substitution, not a pipeline) so
    # failures are visible to the caller. The destination parent is
    # recreated first: remove_persistence may have rmdir'd it (e.g.
    # /etc/nat-tool) after deleting the generated file.
    local entry action file backup failures=0
    while IFS= read -r entry; do
        action="${entry%%|*}"
        file="${entry#*|}"
        backup="$BACKUP_DIR/$(basename "$file").bak"
        if [ -f "$backup" ]; then
            if ! mkdir -p "$(dirname "$file")"; then
                log_error "FAILED to create directory for $file"
                failures=$((failures+1))
            elif cp -p "$backup" "$file"; then
                log_success "Restored $file from backup"
            else
                log_error "FAILED to restore $file from $backup"
                failures=$((failures+1))
            fi
        else
            if rm -f "$file"; then
                log_success "Removed generated $file"
            else
                log_error "FAILED to remove generated $file"
                failures=$((failures+1))
            fi
        fi
    done < <(grep -E '^(file_backup|conf_backup)\|' "$MANIFEST" 2>/dev/null)
    [ "$failures" -eq 0 ]
}

restore_file_backup() {
    local file="$1" backup
    backup="$BACKUP_DIR/$(basename "$file").bak"
    if [ -f "$backup" ]; then
        cp -p "$backup" "$file"
    else
        rm -f "$file"
    fi
}

do_rollback() {
    print_banner
    if [ ! -s "$MANIFEST" ]; then
        log_warn "Nothing recorded in $MANIFEST - nothing to roll back."
        return 0
    fi
    log_info "Rolling back NAT changes (reverse order)..."

    # Process entries in the current shell (reverse iteration over a
    # snapshot array) so failures can be tracked. The manifest is only
    # truncated when EVERY item was undone; on any failure it is kept
    # intact so --rollback can simply be retried (all undo steps are
    # idempotent: already-absent tables/rules are treated as done).
    local -a entries=()
    local entry line
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] && entries+=("$line")
        line=""
    done < "$MANIFEST"

    local failures=0
    local i action value
    for (( i=${#entries[@]}-1; i>=0; i-- )); do
        entry="${entries[i]}"
        action="${entry%%|*}"; value="${entry#*|}"
        case "$action" in
            nft_table)
                if nft list table ip nat_tool >/dev/null 2>&1; then
                    if nft delete table ip nat_tool >/dev/null 2>&1; then
                        log_success "Removed nftables table 'nat_tool'"
                    else
                        log_error "FAILED to remove nftables table 'nat_tool'"
                        failures=$((failures+1))
                    fi
                else
                    log_info "nftables table 'nat_tool' already absent."
                fi ;;
            ipt_rule)
                # value = full iptables args (with -D), delete the exact rule.
                # If the rule is already gone that is success, not failure.
                # shellcheck disable=SC2086 # word splitting of recorded args is intended
                local -a rule_parts=($value) check_parts=() replaced=0 tok
                for tok in "${rule_parts[@]}"; do
                    if [ "$tok" = "-D" ] && [ "$replaced" -eq 0 ]; then
                        check_parts+=("-C"); replaced=1
                    else
                        check_parts+=("$tok")
                    fi
                done
                if [ "$replaced" -eq 0 ]; then
                    log_error "FAILED to revert iptables rule (no -D in record): $value"
                    failures=$((failures+1))
                elif ! iptables "${check_parts[@]}" >/dev/null 2>&1; then
                    log_info "iptables rule already absent: $value"
                # shellcheck disable=SC2086 # word splitting of recorded args is intended
                elif iptables $value >/dev/null 2>&1; then
                    log_success "Reverted iptables: $value"
                else
                    log_error "FAILED to revert iptables rule: $value"
                    failures=$((failures+1))
                fi ;;
            sysctl_forward)
                # value = previous value (0 or 1); restore it
                if [ -n "$value" ]; then
                    if sysctl -w net.ipv4.ip_forward="$value" >/dev/null 2>&1; then
                        log_success "Restored ip_forward=$value"
                    else
                        log_error "FAILED to restore ip_forward=$value"
                        failures=$((failures+1))
                    fi
                else
                    # previous value unreadable -> remove our override
                    sed -i '/nat-tool:/d' /etc/sysctl.conf 2>/dev/null
                    if sysctl -w net.ipv4.ip_forward=0 >/dev/null 2>&1; then
                        log_success "Disabled ip_forward (was off)"
                    else
                        log_error "FAILED to disable ip_forward"
                        failures=$((failures+1))
                    fi
                fi ;;
            nft_service_was_disabled)
                # persist_nft enabled nftables.service; it was disabled
                # before nat-tool ran, so disable it again.
                if command -v systemctl >/dev/null 2>&1; then
                    if systemctl disable nftables >/dev/null 2>&1; then
                        log_success "Disabled nftables.service (was disabled before nat-tool)"
                    else
                        log_error "FAILED to disable nftables.service"
                        failures=$((failures+1))
                    fi
                fi ;;
            nft_service_was_enabled)
                # Service was already enabled before nat-tool; leave it.
                ;;
            sysctl_persist)
                # Kept only for compatibility with manifests from older versions.
                # Do not remove broad ip_forward entries owned by other tools.
                log_warn "Legacy sysctl persistence entry left unchanged: $value" ;;
            file_backup|conf_backup)
                # Restored after managed persistence files are removed below.
                ;;
            nft_persist_file|ipt_restore_file|ipt_unit_file|ipt_netfilter_persist)
                # Handled collectively by remove_persistence below
                ;;
        esac
    done

    if ! remove_persistence; then
        failures=$((failures+1))
    fi
    if ! restore_backed_up_files; then
        failures=$((failures+1))
    fi
    command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload >/dev/null 2>&1 || true

    print_separator
    if [ "$failures" -eq 0 ]; then
        : > "$MANIFEST"
        log_success "Rollback complete."
        return 0
    fi
    log_error "Rollback INCOMPLETE: $failures step(s) failed (see above). Manifest retained at $MANIFEST - fix the cause and re-run --rollback."
    return 1
}

# NOTE: no early dispatch here. do_rollback calls remove_persistence which is
# defined further down; dispatching before all function definitions caused
# "remove_persistence: command not found" and left persistence files behind.

# ----------------------------- Backend selection ------------------------------
# NEW FEATURE: the user can now choose between nftables and iptables.
detect_available_backends() {
    HAS_NFT=0; HAS_IPT=0
    if command -v nft >/dev/null 2>&1 && nft list tables >/dev/null 2>&1; then
        HAS_NFT=1
    fi
    if command -v iptables >/dev/null 2>&1; then
        HAS_IPT=1
    fi
    if [ "$HAS_NFT" -eq 0 ] && [ "$HAS_IPT" -eq 0 ]; then
        log_error "Neither nftables nor iptables found."
        log_info "Install one of: apt install nftables | dnf install nftables"
        return 1
    fi
    return 0
}

choose_backend() {
    # Sets BACKEND to the user's choice (default: nftables when available).
    local ans
    if [ "$HAS_NFT" -eq 1 ] && [ "$HAS_IPT" -eq 1 ]; then
        echo ""
        echo -e "  ${BOLD}Firewall backend:${RESET}"
        echo -e "    ${CYAN}[1]${RESET} nftables ${DIM}(recommended)${RESET}"
        echo -e "    ${CYAN}[2]${RESET} iptables"
        while true; do
            ask ans "  Select backend [1-2] (Enter = nftables): "
            case "$ans" in
                ""|1) BACKEND="nft"; break ;;
                2)    BACKEND="ipt"; break ;;
                *) log_error "Invalid choice." ;;
            esac
        done
    elif [ "$HAS_NFT" -eq 1 ]; then
        BACKEND="nft"
        log_info "Only nftables available - using it."
    else
        BACKEND="ipt"
        log_info "Only iptables available - using it."
    fi
    if [ "$BACKEND" = "ipt" ] && iptables --version 2>/dev/null | grep -q nf_tables; then
        log_info "(iptables-nft shim detected - rules work through nft core)"
    fi
}

# Auto-detect only (no prompting) - used by --status.
detect_backend() {
    if command -v nft >/dev/null 2>&1 && nft list tables >/dev/null 2>&1; then
        BACKEND="nft"
        log_success "Firewall backend: ${GREEN}nftables${RESET}"
    elif command -v iptables >/dev/null 2>&1; then
        BACKEND="ipt"
        log_success "Firewall backend: ${GREEN}iptables${RESET}"
        # Warn if iptables is actually nft-backed
        if iptables --version 2>/dev/null | grep -q nf_tables; then
            log_info "(iptables-nft shim detected - rules work through nft core)"
        fi
    else
        log_error "Neither nftables nor iptables found."
        log_info "Install one of: apt install nftables | dnf install nftables"
        exit 1
    fi
}

# ----------------------------- Interface detection ----------------------------
# Lists candidate interfaces (name, state, IPv4) excluding loopback.
list_interfaces() {
    local -a out=()
    local name state ip4
    if command -v ip >/dev/null 2>&1; then
        while read -r name; do
            [ "$name" = "lo" ] && continue
            state="DOWN"
            ip link show "$name" 2>/dev/null | grep -qE "state (UP|UNKNOWN)" && state="UP"
            ip4=$(ip -4 addr show "$name" 2>/dev/null | grep -oP 'inet \K[\d.]+' | head -1)
            out+=("$name|$state|${ip4:--}")
        done < <(ls /sys/class/net 2>/dev/null)
    fi
    # BUG FIX: guard against empty array (printf would print one blank line)
    if [ ${#out[@]} -gt 0 ]; then
        printf '%s\n' "${out[@]}"
    fi
}

# First IPv4 address of an interface in CIDR form (e.g. 192.168.1.5/24).
# Empty output if the interface has no IPv4 address.
subnet_of() {
    ip -4 addr show "$1" 2>/dev/null | awk '/inet /{print $2; exit}'
}

# ALL IPv4 CIDRs of an interface, space-separated (one per line in ip
# output; secondary addresses included). Used by the iptables backend,
# whose MASQUERADE rules are source-restricted per subnet - with only
# the first CIDR, traffic from secondary subnets on the same interface
# would not be masqueraded. Empty output if the interface has no IPv4.
subnets_of() {
    ip -4 -o addr show "$1" 2>/dev/null | awk '{print $4}' | tr '\n' ' '
}

pick_wan() {
    local -a ifaces
    mapfile -t ifaces < <(list_interfaces)
    # BUG FIX: all display output MUST go to stderr (>&2). This function runs
    # inside $(...) command substitution; without >&2 the whole table was
    # captured into the return variable instead of shown to the user.
    {
        echo ""
        echo -e "  ${BOLD}Detected interfaces:${RESET}"
        print_separator
        if [ ${#ifaces[@]} -eq 0 ]; then
            log_error "No network interfaces found."
        fi
        local i n s a
        for i in "${!ifaces[@]}"; do
            IFS='|' read -r n s a <<< "${ifaces[$i]}"
            printf "   [${CYAN}%d${RESET}] ${BOLD}%-15s${RESET}  State: %-6s IP: %s\n" "$((i+1))" "$n" "$s" "$a"
        done
        print_separator
    } >&2
}

choose_interface() {
    local role="$1"  # WAN or LAN
    local -a ifaces
    mapfile -t ifaces < <(list_interfaces)
    pick_wan
    # BUG FIX (stdout pollution): this function runs inside $(...) command
    # substitution - ALL display output must go to stderr, only the chosen
    # name may touch stdout.
    if [ ${#ifaces[@]} -eq 0 ]; then
        { log_error "Cannot select ${role}: no network interfaces detected."; } >&2
        return 1
    fi
    while true; do
        ask sel "  Select ${role} interface [1-${#ifaces[@]}] (or 'c' to cancel): "
        is_cancel "$sel" && return 1
        if [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le "${#ifaces[@]}" ]; then
            IFS='|' read -r _n _s _a <<< "${ifaces[$((10#$sel-1))]}"
            printf '%s' "$_n"
            return 0
        fi
        { log_error "Invalid selection."; } >&2
    done
}

# ----------------------------- Multi-select picker ----------------------------
# Lets the user pick ONE OR MORE interfaces for a role (LAN / DMZ).
# Accepts numbers ("1", "1 3", "1,2") and/or names ("eth1 eth2"), de-duplicated.
# Output: space-separated names on stdout; returns 1 on cancel/empty.
choose_interfaces_multi() {
    local role="$1"
    local -a ifaces
    mapfile -t ifaces < <(list_interfaces)
    pick_wan   # displays the table (stderr)
    if [ ${#ifaces[@]} -eq 0 ]; then
        { log_error "Cannot select ${role}: no network interfaces detected."; } >&2
        return 1
    fi

    local input tok resolved picked=""
    while true; do
        ask input "  Select ${role} interface(s), one or more [1-${#ifaces[@]}, names ok] (or 'c' to cancel): "
        is_cancel "$input" && return 1

        if [ -z "$input" ]; then
            # BUG FIX (debug run): this log went to stdout and got captured
            # into the caller's variable, producing garbage firewall rules.
            # All display output must go to stderr; only names on stdout.
            { log_info "No interfaces selected for ${role} - skipping."; } >&2
            printf '%s' ""
            return 0
        fi

        picked=""
        for tok in ${input//,/ }; do
            resolved=""
            if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] 2>/dev/null \
               && [ "$tok" -le "${#ifaces[@]}" ] 2>/dev/null; then
                IFS='|' read -r resolved _s _a <<< "${ifaces[$((10#$tok-1))]}"
            else
                # BUG FIX: unknown names were accepted verbatim, so a typo
                # produced bogus firewall rules. Validate against the
                # detected interface list instead.
                local known=0 kn
                for kn in "${ifaces[@]}"; do
                    [ "${kn%%|*}" = "$tok" ] && { known=1; break; }
                done
                if [ "$known" -eq 0 ]; then
                    { log_error "'$tok' is not a detected interface."; } >&2
                    picked=""
                    break
                fi
                resolved="$tok"
            fi
            case " $picked " in
                *" $resolved "*) ;;                       # de-duplicate
                *) picked+="${picked:+ }$resolved" ;;
            esac
        done

        if [ -z "$picked" ]; then
            { log_error "Nothing usable parsed from '$input'. Try again."; } >&2
            continue
        fi
        printf '%s' "$picked"
        return 0
    done
}

# Validates that no interface appears in two roles.
check_no_overlap() {
    local label_a="$1" list_a="$2" label_b="$3" list_b="$4"
    local a b
    for a in $list_a; do
        for b in $list_b; do
            if [ "$a" = "$b" ]; then
                log_error "Interface '$a' cannot be both ${label_a} and ${label_b}."
                return 1
            fi
        done
    done
    return 0
}

# ------------------------------------------------------------------------------#
# ----------------------------- IP forwarding ----------------------------------#
#-------------------------------------------------------------------------------#
enable_forwarding() {
    local cur
    cur=$(sysctl -n net.ipv4.ip_forward 2>/dev/null)
    if [ "$cur" = "1" ]; then
        log_success "IP forwarding already enabled."
        return 0
    fi
    # Record previous state so rollback can restore it
    record sysctl_forward "$cur"
    if sysctl -w net.ipv4.ip_forward=1 >/dev/null; then
        APPLY_FORWARDING_CHANGED=1
        log_success "IP forwarding enabled."
    else
        log_error "Failed to enable ip_forward."
        return 1
    fi
    return 0
}

persist_forwarding() {
    local tmp_file
    backup_file_once "$SYSCTL_PERSIST_FILE" || {
        log_error "Could not back up $SYSCTL_PERSIST_FILE."
        return 1
    }
    mkdir -p "$(dirname "$SYSCTL_PERSIST_FILE")" || return 1
    tmp_file=$(mktemp "${SYSCTL_PERSIST_FILE}.tmp.XXXXXX") || return 1
    if ! printf '# Managed by nat-tool\nnet.ipv4.ip_forward = 1\n' > "$tmp_file"; then
        rm -f "$tmp_file"
        return 1
    fi
    chmod 644 "$tmp_file" || { rm -f "$tmp_file"; return 1; }
    if ! mv -f "$tmp_file" "$SYSCTL_PERSIST_FILE"; then
        rm -f "$tmp_file"
        return 1
    fi
    log_success "Saved IP forwarding persistence in $SYSCTL_PERSIST_FILE."
}

# ----------------------------- Persistence ------------------------------------
# Makes rules survive reboot. ON by default (prompt defaults to YES);
# fully undone by --rollback.

# NEW: wires 'include "/etc/nftables.d/*.conf"' into /etc/nftables.conf so the
# dumped table is actually loaded at boot. Previously this was only a warning,
# meaning persistence silently did nothing on default installs. The original
# config is backed up once and restored by --rollback (file_backup action).
ensure_nft_include() {
    local conf="/etc/nftables.conf" tmp_conf
    mkdir -p "$(dirname "$conf")" || return 1
    mkdir -p "$(dirname "$NFT_PERSIST_FILE")" || return 1
    if [ ! -f "$conf" ]; then
        log_info "$conf missing - creating standard nftables configuration..."
        backup_file_once "$conf" || return 1
        if ! printf '#!/usr/sbin/nft -f\n\nflush ruleset\ninclude "/etc/nftables.d/*.conf"\n' > "$conf"; then
            log_error "Could not create $conf."
            return 1
        fi
        chmod 644 "$conf" || return 1
        log_success "Created $conf with drop-in include."
        return 0
    fi
    # Only an uncommented glob include counts as wired: a commented-out
    # line or a specific-file include does not load nat-tool.conf.
    if grep -Eq '^[[:space:]]*include[[:space:]]+"?/etc/nftables\.d/\*\.conf"?[[:space:]]*(#.*)?$' "$conf" 2>/dev/null; then return 0; fi
    backup_file_once "$conf" || return 1
    tmp_conf=$(mktemp "${conf}.tmp.XXXXXX") || return 1
    if ! cat "$conf" > "$tmp_conf" || ! printf '\n# nat-tool: load saved NAT rules\ninclude "/etc/nftables.d/*.conf"\n' >> "$tmp_conf"; then
        rm -f "$tmp_conf"; return 1
    fi
    # Validate the candidate before replacing the live configuration file.
    if ! nft -c -f "$tmp_conf" >/dev/null 2>&1; then
        rm -f "$tmp_conf"
        log_error "Updated /etc/nftables.conf failed nftables validation."
        return 1
    fi
    chmod 644 "$tmp_conf" || true
    if ! mv -f "$tmp_conf" "$conf"; then
        rm -f "$tmp_conf"; return 1
    fi
    log_success "Wired include line into /etc/nftables.conf."
    return 0
}

persist_nft() {
    local tmp_file manifest_before nft_dir
    manifest_before=$(wc -l < "$MANIFEST" 2>/dev/null || echo 0)
    nft_dir="$(dirname "$NFT_PERSIST_FILE")"
    mkdir -p "$nft_dir" || {
        log_error "Could not create directory '$nft_dir' for nftables persistence."; return 1; }
    tmp_file=$(mktemp "${NFT_PERSIST_FILE}.tmp.XXXXXX") || {
        log_error "Could not create temporary nftables persistence file."; return 1; }
    if ! nft list table ip nat_tool > "$tmp_file" 2>/dev/null; then
        rm -f "$tmp_file"; log_error "Could not dump nftables table for persistence."; return 1
    fi
    if ! nft -c -f "$tmp_file" >/dev/null 2>&1; then
        rm -f "$tmp_file"; log_error "Generated nftables persistence file failed validation."; return 1
    fi
    chmod 644 "$tmp_file" || { rm -f "$tmp_file"; return 1; }
    backup_file_once "$NFT_PERSIST_FILE" || { rm -f "$tmp_file"; return 1; }
    if ! mv -f "$tmp_file" "$NFT_PERSIST_FILE"; then
        rm -f "$tmp_file"; log_error "Could not install nftables persistence file."; return 1
    fi
    record nft_persist_file "$NFT_PERSIST_FILE"
    if ! ensure_nft_include; then
        restore_file_backup "$NFT_PERSIST_FILE"
        head -n "$manifest_before" "$MANIFEST" > "${MANIFEST}.tmp" && mv -f "${MANIFEST}.tmp" "$MANIFEST"
        log_error "Could not wire nftables drop-in include."; return 1
    fi
    if command -v systemctl >/dev/null 2>&1; then
        # Record the prior enabled state so --rollback can restore it
        # instead of leaving the service enabled by this tool forever.
        if systemctl is-enabled nftables >/dev/null 2>&1; then
            record nft_service_was_enabled "nftables"
        else
            record nft_service_was_disabled "nftables"
        fi
        if systemctl enable nftables >/dev/null 2>&1; then
            log_success "nftables.service enabled (loads $NFT_PERSIST_FILE at boot)."
        else
            log_error "Could not enable nftables.service automatically."; return 1
        fi
    else
        log_error "systemctl is unavailable; cannot enable nftables persistence service."; return 1
    fi
    return 0
}

# ------------------------------------------------------------------------------#
# ------------------------------ PERSIST IPT ---------------------------------#
# ------------------------------------------------------------------------------#
persist_ipt() {
    local wan="$1" lan="$2" dmz="$3"
    local tmp_rules tmp_unit restore_bin ifc subnet l d seen_subnets=" "

    mkdir -p "$IPT_PERSIST_DIR" || return 1

    # Pre-validate BEFORE creating the temp file: every internal
    # interface needs at least one IPv4 address. (Previously this check
    # ran inside the redirected generation block, where 'return' exited
    # the function before the block's cleanup handler could remove the
    # temp file, leaking rules.v4.tmp.* files.)
    for ifc in $lan $dmz; do
        if [ -z "$(subnets_of "$ifc")" ]; then
            log_error "Interface $ifc has no IPv4 address."
            return 1
        fi
    done

    tmp_rules=$(mktemp "${IPT_RESTORE_FILE}.tmp.XXXXXX") || return 1
    {
        # --noflush lets iptables-restore add only nat-tool's rules at boot,
        # without replacing firewall rules owned by other services.
        echo '*nat'
        for ifc in $lan $dmz; do
            # One MASQUERADE per IPv4 subnet of the interface, de-duplicated
            # across interfaces (two zones sharing a subnet get one rule).
            for subnet in $(subnets_of "$ifc"); do
                case "$seen_subnets" in
                    *" $subnet "*) continue ;;
                esac
                seen_subnets+="$subnet "
                printf '%s\n' "-A POSTROUTING -o $wan -s $subnet -j MASQUERADE"
            done
        done
        if [ -z "$lan$dmz" ]; then
            printf '%s\n' "-A POSTROUTING -o $wan -j MASQUERADE"
        fi
        echo 'COMMIT'

        if [ -n "$lan$dmz" ]; then
            echo '*filter'
            for l in $lan; do
                printf '%s\n' "-A FORWARD -i $l -o $wan -j ACCEPT"
                printf '%s\n' "-A FORWARD -i $wan -o $l -m state --state RELATED,ESTABLISHED -j ACCEPT"
            done
            for d in $dmz; do
                printf '%s\n' "-A FORWARD -i $d -o $wan -j ACCEPT"
                # Return traffic for DMZ-initiated outbound flows (mirror
                # of the LAN rule above; without it DMZ outbound breaks
                # on hosts whose FORWARD policy is DROP).
                printf '%s\n' "-A FORWARD -i $wan -o $d -m state --state RELATED,ESTABLISHED -j ACCEPT"
                for l in $lan; do
                    printf '%s\n' "-A FORWARD -i $l -o $d -j DROP"
                    printf '%s\n' "-A FORWARD -i $d -o $l -j DROP"
                done
            done
            echo 'COMMIT'
        fi
    } > "$tmp_rules" || { rm -f "$tmp_rules"; return 1; }
    chmod 600 "$tmp_rules" || { rm -f "$tmp_rules"; return 1; }
    restore_bin=$(command -v iptables-restore 2>/dev/null) || { rm -f "$tmp_rules"; log_error "iptables-restore not found."; return 1; }
    if ! "$restore_bin" --test --noflush < "$tmp_rules"; then
        rm -f "$tmp_rules"
        log_error "Generated iptables persistence rules failed validation."
        return 1
    fi
    mkdir -p "$(dirname "$IPT_UNIT_FILE")" || { rm -f "$tmp_rules"; return 1; }
    tmp_unit=$(mktemp "${IPT_UNIT_FILE}.tmp.XXXXXX") || { rm -f "$tmp_rules"; return 1; }
    cat > "$tmp_unit" <<EOF
[Unit]
Description=NAT Tool - restore iptables rules at boot
After=network-pre.target
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=$restore_bin --noflush $IPT_RESTORE_FILE

[Install]
WantedBy=multi-user.target
EOF
    chmod 600 "$tmp_unit" || { rm -f "$tmp_rules" "$tmp_unit"; return 1; }
    backup_file_once "$IPT_RESTORE_FILE" || { rm -f "$tmp_rules" "$tmp_unit"; return 1; }
    backup_file_once "$IPT_UNIT_FILE" || { rm -f "$tmp_rules" "$tmp_unit"; return 1; }
    if ! mv -f "$tmp_rules" "$IPT_RESTORE_FILE"; then
        rm -f "$tmp_rules" "$tmp_unit"
        log_error "Could not install iptables restore file."
        return 1
    fi
    if ! mv -f "$tmp_unit" "$IPT_UNIT_FILE"; then
        # Only remove the tmp_unit file, not the successfully moved rules file
        rm -f "$tmp_unit"
        log_error "Could not install iptables restore unit."
        return 1
    fi
    record ipt_restore_file "$IPT_RESTORE_FILE"
    record ipt_unit_file "$IPT_UNIT_FILE"
    if command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload >/dev/null 2>&1 && systemctl enable nat-tool-restore >/dev/null 2>&1; then
        log_success "nat-tool-restore.service enabled (restores rules at boot)."
    else
        log_error "Could not enable restore unit automatically."; return 1
    fi
    return 0
}

#------------------------------#
#     REMOVE PERSISTENCE       #
#------------------------------#

remove_persistence() {
    local removed=0 failures=0
    if [ -f "$NFT_PERSIST_FILE" ]; then
        if rm -f "$NFT_PERSIST_FILE"; then
            log_success "Removed $NFT_PERSIST_FILE"; removed=1
        else
            log_error "FAILED to remove $NFT_PERSIST_FILE"; failures=$((failures+1))
        fi
    fi
    if [ -d "$(dirname "$NFT_PERSIST_FILE")" ] && ! grep -qE '^[[:space:]]*include[[:space:]]+"?/etc/nftables\.d/\*\.conf"?[[:space:]]*(#.*)?$' /etc/nftables.conf 2>/dev/null; then
        rmdir "$(dirname "$NFT_PERSIST_FILE")" 2>/dev/null || true
    fi
    if [ -f "$IPT_RESTORE_FILE" ]; then
        if rm -f "$IPT_RESTORE_FILE"; then
            log_success "Removed $IPT_RESTORE_FILE"; removed=1
        else
            log_error "FAILED to remove $IPT_RESTORE_FILE"; failures=$((failures+1))
        fi
    fi
    if [ -d "$IPT_PERSIST_DIR" ]; then
        rmdir "$IPT_PERSIST_DIR" 2>/dev/null || true
    fi
    if [ -f "$IPT_UNIT_FILE" ]; then
        if command -v systemctl >/dev/null 2>&1; then
            systemctl disable nat-tool-restore >/dev/null 2>&1 \
                || log_warn "systemctl disable nat-tool-restore failed (unit file still removed)."
        fi
        if rm -f "$IPT_UNIT_FILE"; then
            log_success "Removed $IPT_UNIT_FILE"; removed=1
        else
            log_error "FAILED to remove $IPT_UNIT_FILE"; failures=$((failures+1))
        fi
        command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    if [ -f "$SYSCTL_PERSIST_FILE" ]; then
        if rm -f "$SYSCTL_PERSIST_FILE"; then
            log_success "Removed $SYSCTL_PERSIST_FILE"; removed=1
        else
            log_error "FAILED to remove $SYSCTL_PERSIST_FILE"; failures=$((failures+1))
        fi
    fi
    [ "$failures" -eq 0 ]
}

# ----------------------------- Apply rules ------------------------------------
nft_delete_nat_tool_if_present() {
    if nft list table ip nat_tool >/dev/null 2>&1; then
        nft delete table ip nat_tool >/dev/null 2>&1
    else
        return 0
    fi
}

apply_nft() {
    local wan="$1"
    local lan="$2"
    local dmz="$3"
    local candidate
    local ifc
    local l
    local d
    local old_exists=0

    mkdir -p "$BACKUP_DIR" || return 1

    APPLY_NFT_BACKUP=$(mktemp "$BACKUP_DIR/nat-tool-nft-apply.XXXXXX") || return 1

    if nft list table ip nat_tool > "$APPLY_NFT_BACKUP" 2>/dev/null; then
        old_exists=1
    else
        : > "$APPLY_NFT_BACKUP"
    fi

    candidate=$(mktemp "$BACKUP_DIR/nat-tool-nft-candidate.XXXXXX") || {
        cleanup_apply_temp
        return 1
    }

    {
        #------------------------------------------------------------#
        # Replace the existing nat_tool table in one nft transaction.   #
        #                                                            #
        # This avoids a window where the table does not exist between  #
        # separate "delete" and "add" nft commands.                  #
        #------------------------------------------------------------#

        if [ "$old_exists" -eq 1 ]; then
            echo 'delete table ip nat_tool'
        fi

        echo 'add table ip nat_tool'

        #------------------------------------------------------------#
        #------------------------- NAT ------------------------------#
        #------------------------------------------------------------#

        echo 'add chain ip nat_tool postrouting { type nat hook postrouting priority srcnat ; }'

        # LAN/DMZ -> WAN
        for ifc in $lan $dmz; do
            printf \
                'add rule ip nat_tool postrouting oifname "%s" iifname "%s" masquerade\n' \
                "$wan" \
                "$ifc"
        done

        # If neither LAN nor DMZ was specified, provide a generic
        # WAN masquerade rule.
        if [ -z "$lan$dmz" ]; then
            printf \
                'add rule ip nat_tool postrouting oifname "%s" masquerade\n' \
                "$wan"
        fi

        #
        # FORWARD FIREWALL
        #
        if [ -n "$lan$dmz" ]; then

            #------------------------------------------------------------#
            #---- Keep the host's existing forwarding policy intact. ----#
            #------------------------------------------------------------#
            # A base-chain policy applies to every forwarded packet, not
            # merely this tool's zones. Explicit isolation rules below are
            # sufficient to block LAN <-> DMZ traffic without breaking VPN,
            # DNAT, or other firewall-managed forwarding paths.
            echo 'add chain ip nat_tool forward { type filter hook forward priority filter ; policy accept ; }'

            #------------------------------------------------------------#
            #-------------- Stateful return traffic --------------------#
            #------------------------------------------------------------#

            #------------------------------------------------------------#
            # This must be added only once. It is not dependent on       #
            # LAN/DMZ interface count.                                   #
            # NOTE: placed first, so already-established flows are       #
            # accepted even between zones; the LAN<->DMZ drop rules      #
            # below apply to new flows. Unconfigured interfaces are      #
            # governed by the chain policy (accept) above - see the      #
            # wizard review note.                                        #
            #------------------------------------------------------------#

            echo 'add rule ip nat_tool forward ct state established,related accept'

            #------------------------------------------------------------#
            #------------------------ LAN -> WAN ------------------------#
            #------------------------------------------------------------#
            for l in $lan; do
                printf \
                    'add rule ip nat_tool forward iifname "%s" oifname "%s" accept\n' \
                    "$l" \
                    "$wan"
            done

            #
            # DMZ -> WAN
            #
            for d in $dmz; do
                printf \
                    'add rule ip nat_tool forward iifname "%s" oifname "%s" accept\n' \
                    "$d" \
                    "$wan"
            done

            #------------------------------------------------------------#
            #------------------ LAN <-> DMZ isolation--------------------#
            #------------------------------------------------------------#
            for l in $lan; do
                for d in $dmz; do

                    # LAN -> DMZ
                    printf \
                        'add rule ip nat_tool forward iifname "%s" oifname "%s" drop\n' \
                        "$l" \
                        "$d"

                    #------------------------------------------------------------#
                    #                     DMZ -> LAN                             #
                    #------------------------------------------------------------#

                    printf \
                        'add rule ip nat_tool forward iifname "%s" oifname "%s" drop\n' \
                        "$d" \
                        "$l"

                done
            done
        fi

    } > "$candidate" || {
        rm -f "$candidate"
        cleanup_apply_temp
        return 1
    }

    #-------------------------------------------------------------------#
    # Validate the generated ruleset before changing the live firewall.  #
    #-------------------------------------------------------------------#
    if ! nft -c -f "$candidate" >/dev/null 2>&1; then
        rm -f "$candidate"
        log_error "Generated nftables rules failed validation; nothing was changed."
        cleanup_apply_temp
        return 1
    fi

    #
    # Apply the complete candidate ruleset as one nft transaction.
    #
    if ! nft -f "$candidate" >/dev/null 2>&1; then
        log_error "nftables apply failed; restoring previous nat_tool table."

        #------------------------------------------------------------#
        # Remove the partially applied nat_tool table, if it exists. #
        #------------------------------------------------------------#
        if nft list table ip nat_tool >/dev/null 2>&1; then
            if ! nft_delete_nat_tool_if_present; then
                log_error "Could not remove failed nat_tool table."
            fi
        fi

        #--------------------------------------------#
        # Restore the previous table if one existed. #
        #--------------------------------------------#
        if [ "$old_exists" -eq 1 ]; then
            if ! nft -f "$APPLY_NFT_BACKUP" >/dev/null 2>&1; then
                log_error "CRITICAL: failed to restore the previous nat_tool table."
            fi
        fi

        rm -f "$candidate"
        cleanup_apply_temp
        return 1
    fi

    #------------------------------------------------#
    # Cleanup candidate file after successful apply. #
    #------------------------------------------------#
    rm -f "$candidate"

    #
    # Register the managed nftables table for rollback/manifest handling.
    #
    record nft_table "ip/nat_tool"

    cleanup_apply_temp
    return 0
}

ipt_delete_if_exists() {
    local table_args=() chain
    if [ "$1" = "-t" ]; then table_args=("$1" "$2"); shift 2; fi
    chain="$1"; shift
    if iptables "${table_args[@]}" -C "$chain" "$@" >/dev/null 2>&1; then
        iptables "${table_args[@]}" -D "$chain" "$@" || return 1
    fi
    return 0
}

# Add one iptables rule given its DELETION spec (e.g. "-t nat -D
# POSTROUTING -o eth0 -j MASQUERADE" or "-D FORWARD -i eth1 -o eth0 -j
# ACCEPT"): the -A form is derived by replacing the -D token.
# If an identical rule already exists, it is left completely untouched
# and NOT recorded in the manifest - it is not ours to roll back.
# (Previously the old rule was deleted and replaced with an identical
# one of ours, so rollback left one fewer copy than before nat-tool ran.)
ipt_apply_rule() {
    local delete_spec="$1"
    # Word splitting of the recorded spec is intended.
    # shellcheck disable=SC2206
    local -a parts=($delete_spec) check_parts=() add_parts=()
    local tok replaced=0
    for tok in "${parts[@]}"; do
        if [ "$tok" = "-D" ] && [ "$replaced" -eq 0 ]; then
            check_parts+=("-C"); add_parts+=("-A"); replaced=1
        else
            check_parts+=("$tok"); add_parts+=("$tok")
        fi
    done
    if [ "$replaced" -eq 0 ]; then
        log_error "ipt_apply_rule: no -D token in spec: $delete_spec"
        return 1
    fi
    if iptables "${check_parts[@]}" >/dev/null 2>&1; then
        log_info "Rule already present (left untouched): $delete_spec"
        return 0
    fi
    iptables "${add_parts[@]}" || return 1
    record ipt_rule "$delete_spec"
    return 0
}

apply_ipt() {
    local wan="$1" lan="$2" dmz="$3" ifc subnet l d
    mkdir -p "$BACKUP_DIR" || return 1
    APPLY_IPT_BACKUP=$(mktemp "$BACKUP_DIR/nat-tool-ipt-apply.XXXXXX") || return 1
    if ! iptables-save > "$APPLY_IPT_BACKUP"; then log_error "Could not snapshot current iptables rules."; cleanup_apply_temp; return 1; fi
    for ifc in $lan $dmz; do
        # One MASQUERADE per IPv4 subnet of the interface (secondary
        # subnets included; duplicates are left untouched by
        # ipt_apply_rule's existence check).
        local -a if_subnets=($(subnets_of "$ifc"))
        if [ ${#if_subnets[@]} -eq 0 ]; then log_error "Interface $ifc has no IPv4 address - cannot build MASQUERADE rule."; return 1; fi
        for subnet in "${if_subnets[@]}"; do
            ipt_apply_rule "-t nat -D POSTROUTING -o $wan -s $subnet -j MASQUERADE" || return 1
        done
    done
    if [ -z "$lan$dmz" ]; then
        ipt_apply_rule "-t nat -D POSTROUTING -o $wan -j MASQUERADE" || return 1
    fi
    if [ -n "$lan" ]; then
        for l in $lan; do
            ipt_apply_rule "-D FORWARD -i $l -o $wan -j ACCEPT" || return 1
            ipt_apply_rule "-D FORWARD -i $wan -o $l -m state --state RELATED,ESTABLISHED -j ACCEPT" || return 1
        done
    fi
    if [ -n "$dmz" ]; then
        for d in $dmz; do
            ipt_apply_rule "-D FORWARD -i $d -o $wan -j ACCEPT" || return 1
            # Return traffic for DMZ-initiated outbound flows (mirror of
            # the LAN rule above; without it DMZ outbound breaks on hosts
            # whose FORWARD policy is DROP).
            ipt_apply_rule "-D FORWARD -i $wan -o $d -m state --state RELATED,ESTABLISHED -j ACCEPT" || return 1
            if [ -n "$lan" ]; then
                for l in $lan; do
                    ipt_apply_rule "-D FORWARD -i $l -o $d -j DROP" || return 1
                    ipt_apply_rule "-D FORWARD -i $d -o $l -j DROP" || return 1
                done
            fi
        done
    fi
    cleanup_apply_temp
    return 0
}

restore_forwarding_after_failed_apply() {
    if [ "$APPLY_FORWARDING_CHANGED" -eq 1 ]; then
        local previous
        previous=$(tac "$MANIFEST" 2>/dev/null | awk -F'\|' '$1=="sysctl_forward" {print $2; exit}')
        if [ -n "$previous" ]; then
            if sysctl -w net.ipv4.ip_forward="$previous" >/dev/null 2>&1; then log_success "Restored ip_forward=$previous after failed apply."; else log_error "Could not restore ip_forward=$previous after failed apply."; fi
        else
            # Previous value was unreadable; we turned forwarding on, so
            # turn it back off rather than silently leaving it enabled.
            if sysctl -w net.ipv4.ip_forward=0 >/dev/null 2>&1; then log_success "Disabled ip_forward after failed apply (previous value unknown)."; else log_error "Could not disable ip_forward after failed apply."; fi
        fi
        APPLY_FORWARDING_CHANGED=0
    fi
}

# NEW: derives WAN and internal-zone interfaces from the rules actually
# active on the system (not from WAN_IFACE/LAN_IFACE/DMZ_IFACES, which are
# only set during an interactive wizard run and are empty when --status
# runs standalone).
#
# NOTE: apply_nft/apply_ipt generate a symmetric drop pair for every LAN<->
# DMZ combination (iifname L oifname D drop, iifname D oifname L drop), so
# a LAN interface and a DMZ interface end up structurally indistinguishable
# from the rules alone - both accept to WAN, both appear in drop rules.
# Rather than guess and risk mislabeling a zone, this lists every internal
# interface plus which pairs are mutually isolated, which is everything the
# live rules actually encode.
show_config() {
    echo -e "  ${BOLD}Configured zones:${RESET}"
    local wan="" internal_set="" drop_pairs=""

    if [ "$BACKEND" = "nft" ]; then
        if ! nft list table ip nat_tool >/dev/null 2>&1; then
            echo -e "      ${DIM}no nat_tool table present - nothing configured${RESET}"
            return 0
        fi
        local dump
        dump=$(nft list table ip nat_tool 2>/dev/null)
        wan=$(printf '%s\n' "$dump" | grep 'masquerade' | grep -oP 'oifname "\K[^"]+' | head -1)
        internal_set=$(printf '%s\n' "$dump" | grep 'accept' | grep "oifname \"$wan\"" | grep -oP 'iifname "\K[^"]+' | sort -u)
        drop_pairs=$(printf '%s\n' "$dump" | grep ' drop$' | sed -nE 's/.*iifname "([^"]+)" oifname "([^"]+)" drop/\1 -x- \2/p' | sort -u)
    else
        if ! iptables -t nat -L POSTROUTING -n 2>/dev/null | grep -q MASQUERADE; then
            echo -e "      ${DIM}no MASQUERADE rules present - nothing configured${RESET}"
            return 0
        fi
        wan=$(iptables -t nat -S POSTROUTING 2>/dev/null | grep MASQUERADE | grep -oP -- '-o \K\S+' | head -1)
        internal_set=$(iptables -S FORWARD 2>/dev/null | grep -- "-j ACCEPT" | grep -- "-o $wan" | grep -oP -- '-i \K\S+' | sort -u)
        drop_pairs=$(iptables -S FORWARD 2>/dev/null | grep -- "-j DROP" | sed -nE 's/.*-i ([^ ]+) -o ([^ ]+).*/\1 -x- \2/p' | sort -u)
    fi

    [ -n "$wan" ] && echo -e "      WAN      : ${GREEN}$wan${RESET} (masquerade)" \
                  || echo -e "      WAN      : ${DIM}not detected${RESET}"
    if [ -n "$internal_set" ]; then
        echo -e "      Internal :$(printf ' %s' $internal_set) -> $wan forwarding"
    else
        echo -e "      Internal : ${DIM}none${RESET}"
    fi
    if [ -n "$drop_pairs" ]; then
        echo -e "      Isolated pairs (traffic dropped both ways):"
        # de-duplicate A-x-B / B-x-A into one line per unordered pair
        printf '%s\n' "$drop_pairs" | awk '{ if ($1 < $3) print $1" <-x-> "$3; else print $3" <-x-> "$1 }' | sort -u \
            | while IFS= read -r pair; do echo -e "          $pair"; done
    fi
}

show_status() {
    clear; print_banner
    echo -e "${BLUE}${BOLD}  Current NAT Rules (as applied by this tool)${RESET}"
    print_separator
    detect_backend
    echo ""
    if [ "$BACKEND" = "nft" ]; then
        nft list table ip nat_tool 2>/dev/null || log_warn "No nat_tool table present."
    else
        iptables -t nat -L POSTROUTING -nv 2>/dev/null | grep -E "MASQUERADE|target" || log_warn "No MASQUERADE rules found."
    fi
    # Stale rules from the OTHER backend (earlier runs) are not shown
    # above - call that out instead of silently implying they are gone.
    if [ "$BACKEND" = "nft" ]; then
        if command -v iptables >/dev/null 2>&1 \
           && iptables -t nat -S POSTROUTING 2>/dev/null | grep -q MASQUERADE; then
            log_warn "iptables MASQUERADE rules are also present (from an earlier iptables run)."
        fi
    else
        if nft list table ip nat_tool >/dev/null 2>&1; then
            log_warn "nftables table 'nat_tool' is also present (from an earlier nftables run)."
        fi
    fi
    print_separator
    show_config
    print_separator
    echo -e "  ${BOLD}ip_forward:${RESET} $(sysctl -n net.ipv4.ip_forward 2>/dev/null)"
    echo -e "  ${BOLD}Persistence:${RESET}"
    [ -f "$NFT_PERSIST_FILE" ]  && echo -e "      nft conf   : $NFT_PERSIST_FILE (present)"
    [ -f "$IPT_RESTORE_FILE" ]  && echo -e "      ipt file   : $IPT_RESTORE_FILE (present)"
    [ -f "$SYSCTL_PERSIST_FILE" ] && echo -e "      sysctl conf: $SYSCTL_PERSIST_FILE (present)"
    if [ -f "$IPT_UNIT_FILE" ]; then
        if command -v systemctl >/dev/null 2>&1 && systemctl is-enabled nat-tool-restore >/dev/null 2>&1; then
            echo -e "      ipt unit   : enabled"
        elif command -v systemctl >/dev/null 2>&1; then
            echo -e "      ipt unit   : present but NOT enabled"
        else
            echo -e "      ipt unit   : present (systemctl unavailable)"
        fi
    fi
    if [ -f "$NFT_PERSIST_FILE" ] && [ -f "$IPT_RESTORE_FILE" ]; then
        echo -e "      ${DIM}note: persistence files for BOTH backends are present${RESET}"
    fi
    if [ ! -f "$NFT_PERSIST_FILE" ] && [ ! -f "$IPT_RESTORE_FILE" ]; then
        echo -e "      ${DIM}not saved - rules will not survive reboot${RESET}"
    fi
}

# ----------------------------- Main wizard ------------------------------------
main_wizard() {
    clear; print_banner
    echo -e "${BLUE}${BOLD}  NAT Gateway Configuration Wizard${RESET}"
    print_separator

    # Return (not exit) on failure so the main menu regains control.
    detect_available_backends || return 1
    manifest_init

    # NEW FEATURE: pick nftables or iptables (Enter = nftables when both exist)
    choose_backend
    log_success "Firewall backend: ${GREEN}${BACKEND}${RESET}"

    WAN_IFACE=$(choose_interface "WAN (internet-facing)") || { log_warn "Cancelled."; return 1; }
    log_success "WAN interface: ${GREEN}$WAN_IFACE${RESET}"

    ask want_zones "  Configure internal zones (LAN / DMZ)? [y/N/c]: "
    is_cancel "$want_zones" && { log_warn "Cancelled."; return 1; }
    LAN_IFACE=""
    DMZ_IFACES=""
    if [[ "$want_zones" =~ ^[Yy]$ ]]; then
        echo ""
        echo -e "  ${BOLD}Zone assignment:${RESET}"
        echo "    LAN = trusted internal network (full outbound access)"
        echo "    DMZ = isolated zone (outbound to WAN only, cut off from LAN)"
        echo ""
        # --- Multi-select LAN ---
        while true; do
            LAN_IFACE=$(choose_interfaces_multi "LAN") || { log_warn "Cancelled."; return 1; }
            [ -z "$LAN_IFACE" ] && break
            check_no_overlap "WAN" "$WAN_IFACE" "LAN" "$LAN_IFACE" && break
        done
        if [ -n "$LAN_IFACE" ]; then
            log_success "LAN interface(s): ${GREEN}$LAN_IFACE${RESET}"
        fi
        # --- Multi-select DMZ ---
        while true; do
            DMZ_IFACES=$(choose_interfaces_multi "DMZ") || { log_warn "Cancelled."; return 1; }
            [ -z "$DMZ_IFACES" ] && break
            check_no_overlap "WAN" "$WAN_IFACE" "DMZ" "$DMZ_IFACES" \
                && check_no_overlap "LAN" "$LAN_IFACE" "DMZ" "$DMZ_IFACES" && break
        done
        if [ -n "$DMZ_IFACES" ]; then
            log_success "DMZ interface(s): ${GREEN}$DMZ_IFACES${RESET}"
        fi
    fi

    # ---- Review & Confirm ----
    echo ""
    echo -e "${CYAN}${BOLD}  Review configuration:${RESET}"
    echo -e "      Backend : $BACKEND"
    echo -e "      WAN     : $WAN_IFACE (masquerade)"
    [ -n "$LAN_IFACE" ] && echo -e "      LAN     : $LAN_IFACE -> $WAN_IFACE forwarding"
    [ -n "$DMZ_IFACES" ] && {
        echo -e "      DMZ     : $DMZ_IFACES (isolated: no LAN<->DMZ traffic)"
        [ -z "$LAN_IFACE" ] && echo -e "      ${DIM}note: DMZ without LAN - only outbound to WAN${RESET}"
    }
    if [ -n "$LAN_IFACE$DMZ_IFACES" ]; then
        echo -e "      ${DIM}note: only LAN<->DMZ pairs are isolated; forwarding involving unconfigured interfaces follows the host firewall policy${RESET}"
    fi
    print_separator
    ask confirm "  Apply this NAT setup? [y/N/c]: "
    # BUG FIX: was a mixed ||/&& chain (left-associative in bash) that only
    # worked by accident - now an explicit if, matching dns-setup.sh style.
    if is_cancel "$confirm" || [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        log_warn "Cancelled. Nothing changed."
        return 1
    fi

    APPLY_MANIFEST_LINES=$(wc -l < "$MANIFEST" 2>/dev/null || echo 0)
    enable_forwarding || return 1

    echo ""
    log_info "Applying firewall rules..."
    # BUG FIX: capture the return code directly instead of relying on $?
    # after an if/else block (which reflects the last command run inside it).
    local apply_rc=0
    if [ "$BACKEND" = "nft" ]; then
        apply_nft "$WAN_IFACE" "$LAN_IFACE" "$DMZ_IFACES" || apply_rc=$?
    else
        apply_ipt "$WAN_IFACE" "$LAN_IFACE" "$DMZ_IFACES" || apply_rc=$?
    fi

    if [ $apply_rc -eq 0 ]; then
        log_success "NAT gateway is ACTIVE. Manifest: $MANIFEST"
        # ---- Persistence prompt (DEFAULT = YES so NAT survives reboots) ----
        # NOTE: at this point the rules are already applied, so 'c' here
        # cancels only the persistence step (use --rollback to undo the
        # applied rules). Unrecognized answers are reprompted, not
        # silently treated as yes.
        echo ""
        local persist_choice=""
        while true; do
            ask persist_answer "  Make rules persist across reboot? [Y/n/c]: "
            if is_cancel "$persist_answer"; then
                log_warn "Persistence cancelled (rules stay active until reboot only; use --rollback to undo them now)."
                break
            elif [[ "$persist_answer" =~ ^[Nn]$ ]]; then
                log_info "Skipping persistence - rules are active for this session only."
                break
            elif [[ "$persist_answer" =~ ^([Yy]|)$ ]]; then
                persist_choice="yes"
                break
            else
                log_warn "Please answer y, n or c (Enter = y)."
            fi
        done
        if [ "$persist_choice" = "yes" ]; then
            # Report each persistence step separately: a sysctl failure
            # must not claim the firewall persistence failed (or vice
            # versa), and vice versa.
            if [ "$BACKEND" = "nft" ]; then
                if persist_nft; then
                    log_success "Firewall persistence saved - rules will be restored at next boot."
                else
                    log_error "Firewall persistence step FAILED (see above; artifacts are recorded in the manifest for --rollback)."
                fi
            else
                if persist_ipt "$WAN_IFACE" "$LAN_IFACE" "$DMZ_IFACES"; then
                    log_success "Firewall persistence saved - rules will be restored at next boot."
                else
                    log_error "Firewall persistence step FAILED (see above; artifacts are recorded in the manifest for --rollback)."
                fi
            fi
            if persist_forwarding; then
                log_success "IP forwarding persistence saved."
            else
                log_error "IP forwarding persistence step FAILED (see above)."
            fi
        fi

        log_info "Undo anytime with: sudo bash $0 --rollback"
    else
        log_error "Rule application failed - restoring pre-apply state..."
        local ipt_restore_failed=0
        if [ "$BACKEND" = "ipt" ] && [ -n "$APPLY_IPT_BACKUP" ] && [ -s "$APPLY_IPT_BACKUP" ]; then
            if iptables-restore < "$APPLY_IPT_BACKUP"; then
                log_success "Restored previous iptables rules."
            else
                ipt_restore_failed=1
                log_error "CRITICAL: failed to restore previous iptables rules from snapshot $APPLY_IPT_BACKUP (snapshot and manifest retained for manual recovery)."
            fi
        fi
        if [ "$ipt_restore_failed" -eq 1 ]; then
            # Preserve the snapshot file and the manifest: deleting the
            # snapshot and truncating the manifest here would orphan the
            # partially-applied rules with no way to recover or roll back.
            APPLY_IPT_BACKUP=""
            cleanup_apply_temp
            restore_forwarding_after_failed_apply
            log_error "Rule application failed; pre-apply state was NOT fully restored - see CRITICAL message above."
            return 1
        fi
        cleanup_apply_temp
        restore_forwarding_after_failed_apply
        if [ -f "$MANIFEST" ]; then
            head -n "$APPLY_MANIFEST_LINES" "$MANIFEST" > "${MANIFEST}.tmp" && mv -f "${MANIFEST}.tmp" "$MANIFEST"
        fi
        log_error "Rule application failed."
        return 1
    fi
}

# ----------------------------- Main menu --------------------------------------
# Interactive entry point (no CLI option): pick an action, it runs, then
# control returns here. The --rollback / --status / --help options bypass
# the menu entirely (see dispatch below).
main_menu() {
    local choice=""
    while true; do
        clear
        print_banner

        echo -e "${BOLD}  Main Menu:${RESET}"
        echo "    1) Setup NAT Gateway"
        echo "    2) Show Current NAT Rules"
        echo "    3) Rollback All NAT Changes"
        echo "    4) Exit"
        print_separator
        if command -v sysctl >/dev/null 2>&1; then
            echo -e "  ${BOLD}ip_forward:${RESET} $(sysctl -n net.ipv4.ip_forward 2>/dev/null)"
            print_separator
        fi

        read -r -p "  Please choose an option [1-4]: " choice || { echo ""; log_warn "End of input received; exiting."; break; }

        case "$choice" in
            1) main_wizard; pause_menu ;;
            2) show_status; pause_menu ;;
            3) do_rollback; pause_menu ;;
            4) clear; echo "Exiting script. Goodbye!"; return 0 ;;
            *)
                clear
                print_banner
                log_error "Invalid option. Please select a number between 1 and 4."
                sleep 1
                ;;
        esac
    done
}

# -------------------------------------------------------------#
#                Command Line Status                           #
#--------------------------------------------------------------#

# Strict dispatch: exactly zero or one known option. Unknown options are
# an error (exit 2), never a fallthrough into the wizard.
if [ $# -gt 1 ]; then
    echo "nat.sh: expected at most one option, got: $*" >&2
    echo "Run 'sudo bash $0 --help' for usage." >&2
    exit 2
fi
case "${1:-}" in
    --rollback) check_root; do_rollback; exit $? ;;
    --status)   check_root; show_status ;;
    --help|-h|help) print_usage ;;
    "")         check_root; main_menu ;;
    *)
        echo "nat.sh: unknown option: $1" >&2
        echo "Run 'sudo bash $0 --help' for usage." >&2
        exit 2
        ;;
esac
