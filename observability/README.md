# Observability configuration examples for SNMPv3 and rsyslog.

> **Automated:** [`scripts/deploy_appliance.sh`](../scripts/deploy_appliance.sh)
> installs `snmpd` with a generated SNMPv3 `authPriv` user and an rsyslog
> collector listening on TCP/UDP 514. The SNMPv3 user and passwords are
> generated on the appliance and written to `/etc/snmp/snmpd.conf`
> (0640 `root:snmp`); they are never printed or committed. Examples in this
> directory remain as reference for a different deployment.

## Security and deployment notes

- Use SNMPv3 `authPriv`; replace every placeholder with unique, high-entropy credentials provisioned securely on the host. Do not commit real credentials.
- Restrict SNMP and syslog traffic to trusted management networks with host and network firewalls.
- Configure the collector to listen only on intended interfaces and monitor disk usage, retention, and access to logs.
- Validate configuration with the relevant service's check/test command before applying it.
