# 🐧 Linux System Setup & Automation Toolkit

[![OS - Linux](https://img.shields.io/badge/OS-Linux-FCC624?logo=linux&logoColor=black)](#)
[![Shell - Bash](https://img.shields.io/badge/Shell-Bash-4EAA25?logo=gnu-bash&logoColor=white)](#)
[![Status - Active](https://img.shields.io/badge/Status-Active-success)](#)

A modular collection of interactive Bash scripts for Linux system and network administration — VPN, DNS/DHCP, NAT, SSH, mail, and certificate management.

> **Work in progress.** This is an actively developed personal toolkit. Some modules are incomplete or may contain bugs, and interfaces/options can change between commits.
>
> **AI-assisted reminder:** These scripts were built with the help of an AI coding agent and have **not** been professionally audited. Always read a script before running it as root, test it on a non-production machine, and back up your configuration first. Use them at your own risk.

---

## ⚡ Quick Start

```bash
git clone https://github.com/habibatthariq-hehe/system-setup.git
cd system-setup

# Launch the central interactive menu
sudo bash module/linux/main-linux.sh

# Or run a module directly (most reliable path right now)
sudo bash module/linux/networking/nat.sh
```

> **Note:** The menu (`main-linux.sh`) dispatches to every module under `module/linux/networking/` — or run any script there directly, e.g. `sudo bash module/linux/networking/nat.sh`.

---

## 🌐 Networking Modules (`module/linux/networking/`)

The newest additions — `kea-dhcp-setup.sh`, `mail.sh`, and `root-cert.sh` — are still being hardened.

| Script | Purpose |
| :--- | :--- |
| **`dhcp-setup.sh`** | Interactive ISC DHCP server wizard: subnets, pools, interfaces, and options. |
| **`kea-dhcp-setup.sh`** | ISC Kea DHCPv4/DHCPv6 manager: subnets, reservations, interfaces, leases, service control, firewall rules, and auto-rollback. |
| **`dns-setup.sh`** | BIND9 DNS: caching/forwarder mode, forward & reverse zones, PTR records, and zone audit/verify. (BIND9 only; dnsmasq support removed.) |
| **`nat.sh`** | NAT gateway & packet forwarding via `nftables`/`iptables`, with persistence and rollback. |
| **`static-ip-setup.sh`** | Static IP configuration with config backup and `--dry-run`. |
| **`ssh.sh`** | SSH hardening & key management: keypair generation, deployment, `--dry-run`, and `--rollback`. |
| **`hostname-setup.sh`** | View and change the system hostname. |
| **`wireguard.sh`** | WireGuard VPN server/client setup, peer management, and key generation. |
| **`webmail.sh`** | All-in-one mail server: Postfix + Dovecot + Roundcube, with backups and dry-run. |
| **`mail.sh`** | Postfix + Dovecot mail setup with transactional backups, atomic writes, `--dry-run`, and `--status`. (In progress alongside `webmail.sh`.) |
| **`root-cert.sh`** | OpenSSL CA & certificate automation: root/intermediate CA, server/client certs, CRL, PKCS#12, trust-store install, `--dry-run`, and `--rollback`. |

> The former `installer/` collection (ZSH/Oh-My-Zsh, Nerd Fonts, browser installer) was removed to keep the repo focused. It may be re-added later as a separate module.

---

## 📁 Config Templates (`config/`)

- **`deb-10-sources.list` … `deb-13-sources.list`** — Debian mirror lists for Buster, Bullseye, Bookworm, and Trixie.
- **`dhcp.conf`** — Baseline ISC DHCP server configuration template.
- **`named.conf.options`** — BIND9 forwarder and access-control template.
- **`db.lks.id.conf`** — Sample DNS forward/reverse zone file.
- **`nat-iptables.txt`** — Reference iptables/NAT rules.

---

## 🛡️ Safety & Rollback Support

Several scripts support non-destructive flags where implemented. Check each script's header or run it with `--help`, since support varies.

```bash
# Preview changes without applying them
sudo bash module/linux/networking/root-cert.sh --dry-run
sudo bash module/linux/networking/static-ip-setup.sh --dry-run

# Undo changes recorded by a script
sudo bash module/linux/networking/nat.sh --rollback
sudo bash module/linux/networking/root-cert.sh --rollback

# Show currently applied state (where supported)
sudo bash module/linux/networking/nat.sh --status
sudo bash module/linux/networking/mail.sh --status
```

---

## 📂 Project Structure

```
system-setup/
├── config/                     # Templates & repository mirror lists
│   ├── deb-10-sources.list
│   ├── deb-11-sources.list
│   ├── deb-12-sources.list
│   ├── deb-13-sources.list
│   ├── dhcp.conf
│   ├── named.conf.options
│   ├── db.lks.id.conf
│   └── nat-iptables.txt
├── module/
│   └── linux/
│       ├── main-linux.sh       # Interactive menu / dispatcher
│       └── networking/         # Networking & server modules
│           ├── dhcp-setup.sh
│           ├── kea-dhcp-setup.sh
│           ├── dns-setup.sh
│           ├── nat.sh
│           ├── static-ip-setup.sh
│           ├── ssh.sh
│           ├── hostname-setup.sh
│           ├── wireguard.sh
│           ├── webmail.sh
│           ├── mail.sh
│           └── root-cert.sh
├── tests/                      # Early smoke tests (work in progress)
│   └── firewall-dry-run.sh
├── AGENTS.md                   # Agent / scripting guidelines
└── README.md
```

The `tests/` directory is just getting started: coverage is minimal, and `firewall-dry-run.sh` is an early smoke test that targets a `firewall.sh` module still in development.

---

## 📋 Prerequisites

- **Operating System:** Linux — Debian/Ubuntu, RHEL/Rocky/Alma/CentOS/Fedora, or openSUSE/SUSE families.
- **Privileges:** root or `sudo` for networking and server modules.
- **Dependencies:** `bash`, `curl`, `wget`, `git`; individual modules may also use `jq`, `openssl`, `nftables`, or `iptables`.

---

## 📄 License & Notes

Maintained for personal system administration, server provisioning, and lab automation — adapt and customize as needed. Remember: the scripts are AI-assisted and not professionally audited, so review and test before relying on them in production.
