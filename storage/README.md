# Storage configuration notes

This directory documents a sample LVM-backed storage layout, mount entries, and Samba/SSSD configuration templates.

## Example layout

- Physical volume: `/dev/REPLACE_WITH_DISK_OR_PARTITION`
- Volume group: `vg_storage`
- Logical volume: `lv_shares`
- Filesystem: ext4 (choose and verify the filesystem appropriate for your environment)
- Mount point: `/srv/shares`

The examples are templates, not an instruction to run destructive disk commands. Identify devices carefully, back up data, and verify the LVM/filesystem plan before provisioning. Replace UUIDs, domain details, share paths, and access controls before deployment. Keep secrets out of this repository.
