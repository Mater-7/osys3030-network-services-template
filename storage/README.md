# Storage and File Services Guide

This directory contains example configuration for LVM-backed storage, Samba shares, and SSSD/LDAP directory authentication.

> **Automated:** [`scripts/deploy_appliance.sh`](../scripts/deploy_appliance.sh)
> provisions the storage (`vg_storage`, `lv_public`, `lv_engineering`), installs
> [`smb.conf`](./smb.conf), creates the local `alice` / `engineers` accounts and
> configures SSSD to serve them through NSS. The manual steps below remain
> useful as reference for a different topology.

## 1. Planned storage layout

The repository is a template; adjust device names and UUIDs for the installed appliance.

- LVM physical volume: `/dev/REPLACE_WITH_DISK_OR_PARTITION`
- Volume group: `vg_storage`
- Logical volumes:
  - `lv_public` mounted at `/srv/storage/public`
  - `lv_engineering` mounted at `/srv/storage/engineering`
- Filesystem: the example files use ext4

Before provisioning storage:

1. Identify disks with `lsblk -f` and `blkid`.
2. Back up any existing data.
3. Create partitions, physical volumes, volume groups, and logical volumes only after confirming the target devices.
4. Format the logical volumes and verify their UUIDs before editing `fstab`.

Example mount entries are provided in [`fstab`](./fstab). Mount entries should use stable device identifiers such as UUID values when possible.

```bash
sudo lsblk -f
sudo blkid
sudo mkdir -p /srv/storage/public /srv/storage/engineering
sudo mount -a
sudo findmnt --verify
```

## 2. Samba

[`smb.conf`](./smb.conf) is a hardened starting example rather than a complete production Samba deployment.

- Public share: `/srv/storage/public`
- Engineering share: `/srv/storage/engineering`
- The engineering share is restricted to the `@engineers` group.
- Replace the example paths and authentication model if the appliance topology differs.

Install and validate Samba:

```bash
sudo apt update
sudo apt install -y samba
sudo install -d -o root -g root -m 0755 /srv/storage/public /srv/storage/engineering
sudo testparm -s smb.conf
sudo cp smb.conf /etc/samba/smb.conf
sudo testparm -s
sudo systemctl enable --now smbd
sudo systemctl status smbd --no-pager
sudo ufw allow in on ens37 to any port 445 proto tcp comment 'Samba SMB'
```

Remove or change the public guest share if guest access is not explicitly required.

## 3. SSSD and LDAP

[`sssd.conF`](./sssd.conF) contains the LDAP/SSSD example. Rename it to `/etc/sssd/sssd.conf` during deployment and protect it from group/other access.

Before deployment:

- Replace `ldap://10.20.1.153:389` with the approved LDAP endpoint.
- Replace `innovate.lab` and `dc=innovate,dc=lab` with the actual directory values.
- Do not use `ldap_tls_reqcert = never` in production; install the CA certificate and enable certificate verification.
- Use LDAPS or StartTLS rather than plaintext LDAP where supported.

```bash
sudo apt install -y sssd sssd-tools libnss-sss libpam-sss
sudo install -o root -g root -m 0600 sssd.conF /etc/sssd/sssd.conf
sudo systemctl enable --now sssd
sudo sss_cache -E
sudo getent passwd
```

## 4. Verification

```bash
sudo findmnt /srv/storage/public
sudo findmnt /srv/storage/engineering
sudo samba-tool testparm
sudo testparm -s
sudo systemctl is-active smbd sssd
sudo ss -ltn | grep ':445 '
sudo journalctl -u smbd -u sssd --no-pager -n 50
```
