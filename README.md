# OSYS3030 - Linux Network Appliance Documentation

> **Student Name:** Carter W
> **Student ID / VMID:** w0521289
> **Repository:** [Link](https://github.com/Mater-7/osys3030-network-services-template)
> **Instructor:** Matt Redmond  
> **Course:** OSYS3030 - Network Services Using Linux  

---

## 1. Appliance Overview
A high-level summary of your multi-homed Linux server appliance, its purpose, and its role as a gateway/router for the private internal network.

* **Operating System:** Ubuntu Server 24.04 LTS (Noble Numbat)
* **Hostname:** 'ubuntuserver-cw'
* **Primary Roles:**
  * Router & Firewall (UFW + iptables NAT masquerading)
  * Recursive & Authoritative DNS (BIND9)
  * Dynamic Host Configuration Protocol (Kea DHCPv4)
  * Secure Remote Administration (OpenSSH)

---

## 2. Network Topology & Interfaces

```text
              +------------------------------------------------+
              |           WAN / outer Network / my network      |
              |            192.168.81.134                      |
              +---------------------+--------------------------+
                                    |
                                    | (DHCP / Static IP)
                                 [ens33]
                       +------------+------------+
                       |   OSYS3030 Linux Server |
                       |                         |
                       +------------+------------+
                                 [ens37]
                                    | (10.115.0.250/24)
                                    |
              +---------------------+--------------------+
              |        Isolated Private VLAN (vmbr5)      |
              |             10.115.0.0/24               |
              +---------------------+--------------------+
                                    |
                                    | (DHCP: 10.115.0.10 - .200)
                                 [eth0]
                       +------------+------------+
                       |    windows Client VM     |
                       |       (testerJester)       |
                       +-------------------------+
```

| Interface | Network Zone | IP Address / Subnet | Purpose |
| :--- | :--- | :--- | :--- |
| `ens33` | WAN / External | `192.168.81.134` | Upstream internet & SSH management |
| `ens37` | LAN / Internal | `10.115.0.250/24` | Default gateway & service binding for clients |

---

## 3. Implemented Services

| Directory | Service | Daemon | Listening Ports | Description |
| :--- | :--- | :--- | :--- | :--- |
| [`hardening/`](./hardening/) | SSH / Host Security | `sshd` | TCP 2222 | Hardened SSH configuration, root restrictions |
| [`dns/`](./dns/) | BIND9 DNS | `named` | UDP/TCP 53 | Authoritative for `innovate.lab` & recursive forwarder |
| [`dhcp/`](./dhcp/) | Kea DHCPv4 | `kea-dhcp4` | UDP 67 | Scoped dynamic IP lease allocation for LAN |
| [`fw/`](./fw/) | UFW Firewall & NAT | `ufw` / `iptables` | N/A | State-tracking firewall & packet masquerading |
| [`web/`](./web/) | Nginx web services | `nginx` | TCP 80, 443, 8080 | Appliance vhosts plus HTTPS with a self-signed certificate |
| [`storage/`](./storage/) | LVM storage & Samba | `smbd` | TCP 445 | `vg_storage` shares mounted at `/srv/storage` |
| [`storage/`](./storage/) | Directory (SSSD) | `sssd` | N/A | NSS identity for the local `alice` / `engineers` accounts |
| [`observability/`](./observability/) | SNMP | `snmpd` | UDP 161 | SNMPv3 `authPriv` monitoring |
| [`observability/`](./observability/) | Syslog collector | `rsyslog` | TCP/UDP 514 | Remote logs stored under `/var/log/remote` |
| [`vpn/`](./vpn/) | WireGuard VPN | `wg-quick@wg0` | UDP 51820 | Optional tunnel with a generated Windows client config |
| [`scripts/`](./scripts/) | Automation | Bash | N/A | Automated deployment and verification scripts |

---

## 4. Base OS & Netplan Prerequisites
Update your system using sudo apt update && sudo apt upgrade -y 
Then ensure that your ip addressing is the same as mine, I used Vmware Workstation Pro, so my results will be different!


---

## 5. Automated Recovery & Verification

This appliance includes automated deployment and verification scripts located in [`scripts/`](./scripts/):

* **Deployment / Disaster Recovery:**
  ```bash
  sudo ./scripts/deploy_appliance.sh
  ```
* **Automated Health Check & Verification:**
  ```bash
  sudo ./scripts/verify_appliance.sh
  ```
* **Observability proof (SNMPv3 + live rsyslog):**
  ```bash
  sudo ./scripts/observability_proof.sh 10.115.0.250
  ```
  Reads the SNMPv3 credentials from `/etc/snmp/snmpd.conf`, walks the agent
  with `snmpwalk -v3 -l authPriv`, then sends a uniquely tagged event to the
  rsyslog collector and shows it in both `journalctl` and `/var/log/remote`.

`deploy_appliance.sh` installs every service in the table above, including the
Phase 2 set:

* **Storage:** reuses an existing `vg_storage`, otherwise initialises an unused
  disk (`LVM_DEVICE=/dev/sdX` to choose one), otherwise a loop-backed image.
  Both shares are mounted through UUID `fstab` entries.
* **Samba:** the [`storage/smb.conf`](./storage/smb.conf) shares, with user
  `alice` added to the `engineers` group.
* **SSSD:** serves the local `passwd`/`group` files through NSS (marked after
  `files` in `nsswitch.conf`, so a stopped SSSD never breaks local logins).
* **SNMP / syslog:** SNMPv3 `authPriv` on UDP 161 and an rsyslog collector on
  TCP/UDP 514.
* **HTTPS:** nginx terminates TLS on TCP 443 with a generated self-signed
  certificate for `web.innovate.lab`, `app.innovate.lab` and the appliance IPs.

Generated secrets never appear in this repository or in the deployment log;
they are created on the target host and stored root-only:

| Secret | Location |
| :--- | :--- |
| Samba password for `alice` | `/etc/samba/alice-smb-password` (0600) |
| SNMPv3 credentials | `/etc/snmp/snmpd.conf` (0640 root:snmp) |
| TLS private key | `/etc/ssl/private/innovate.lab.key` (0600) |
| WireGuard keys | `/etc/wireguard/*.key`, `/etc/wireguard/wg0.conf` (0600) |

Retrieve them with `sudo cat` on the appliance when a client needs them.

See [`AI_AUDIT.md`](./AI_AUDIT.md) for documentation on how these scripts were generated using AI and audited for accuracy.

---

## 6. Peer Review Audit

* **Audited Classmate:** Eric W 
* **Classmate Appliance Subnet:** `10.unknown.0.0/24`
* **Audit Summary:** I already had him added from the last project, and there wasn't any changes to his git repo yet, but I assume he will add his stuff later, as he is a very studious student!
