# Observability configuration examples for SNMPv3 and rsyslog.

## Security and deployment notes

- Use SNMPv3 `authPriv`; replace every placeholder with unique, high-entropy credentials provisioned securely on the host. Do not commit real credentials.
- Restrict SNMP and syslog traffic to trusted management networks with host and network firewalls.
- Configure the collector to listen only on intended interfaces and monitor disk usage, retention, and access to logs.
- Validate configuration with the relevant service's check/test command before applying it.
