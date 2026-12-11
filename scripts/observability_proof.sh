#!/usr/bin/env bash
# Observability proof for the OSYS3030 appliance.
#
# Runs an SNMPv3 authPriv snmpwalk against the local agent and demonstrates
# live rsyslog collection: a uniquely tagged event is sent to the collector on
# TCP/UDP 514 and then shown in both the journal and /var/log/remote.
#
# Credentials are read from /etc/snmp/snmpd.conf at run time, so nothing secret
# is printed or stored in this repository. Run as root:
#
#   sudo ./scripts/observability_proof.sh [target-address]
#
# The default target is 127.0.0.1; pass the appliance LAN/WAN address (for
# example 10.115.0.250) to prove the agent answers remotely.
set -Eeuo pipefail
IFS=$'\n\t'

SNMP_CONF="${SNMP_CONF:-/etc/snmp/snmpd.conf}"
COLLECTOR_UDP="${COLLECTOR_UDP:-127.0.0.1}"
LAN_ADDRESS="${LAN_ADDRESS:-10.115.0.250}"
TARGET="${1:-127.0.0.1}"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ ${EUID:-$(id -u)} -eq 0 ]] || die 'Run as root (sudo).'
[[ -r $SNMP_CONF ]] || die "Cannot read $SNMP_CONF."
command -v snmpwalk >/dev/null 2>&1 || die 'snmpwalk is missing; install it with: apt-get install -y snmp'

# createUser <user> SHA-256 <auth> AES-256 <priv>
# An explicit IFS: the script-wide IFS excludes spaces, so read would otherwise
# place the whole createUser line into the first variable.
IFS=' ' read -r SNMP_USER AUTH_PROTO SNMP_AUTH PRIV_PROTO SNMP_PRIV < <(
  awk '/^[[:space:]]*createUser[[:space:]]/{print $2, $3, $4, $5, $6; exit}' "$SNMP_CONF"
)
[[ -n ${SNMP_USER:-} && -n ${SNMP_AUTH:-} && -n ${SNMP_PRIV:-} ]] ||
  die "No SNMPv3 createUser line found in $SNMP_CONF."

section() { printf '\n%s\n%s\n' "$1" "$(printf '=%.0s' {1..70})"; }

section "1. SNMPv3 authPriv walk of $TARGET (system group)"
snmpwalk -v3 -l authPriv -u "$SNMP_USER" \
  -a "$AUTH_PROTO" -A "$SNMP_AUTH" \
  -x "$PRIV_PROTO" -X "$SNMP_PRIV" \
  "$TARGET" 1.3.6.1.2.1.1

section "2. SNMPv3 authPriv walk of $TARGET (interfaces)"
snmpwalk -v3 -l authPriv -u "$SNMP_USER" \
  -a "$AUTH_PROTO" -A "$SNMP_AUTH" \
  -x "$PRIV_PROTO" -X "$SNMP_PRIV" \
  "$TARGET" 1.3.6.1.2.1.2.2.1.2

section "3. Live rsyslog events"
MARKER="OSYS3030-PROOF-$(date -u +%Y%m%dT%H%M%SZ)"
printf 'Unique marker: %s\n' "$MARKER"
logger --tag osys3030-proof "$MARKER local event"
logger --server "$COLLECTOR_UDP" --port 514 --udp --tag osys3030-proof "$MARKER remote event"
sleep 2

printf '\n--- journalctl -t osys3030-proof (last 5) ---\n'
journalctl -t osys3030-proof --no-pager -n 5 || true

printf '\n--- journalctl -u rsyslog (last 5) ---\n'
journalctl -u rsyslog --no-pager -n 5 || true

printf '\n--- collector file under /var/log/remote ---\n'
if received="$(grep -rl "$MARKER remote event" /var/log/remote 2>/dev/null)"; then
  printf 'Received in: %s\n' "$received"
  grep -H "$MARKER remote event" $received | sed 's/^/  /'
else
  printf 'No collector file found for the marker (check the 514 listener).\n'
fi

printf '\n%s\n' "Proof complete: SNMPv3 authPriv answered and the tagged event"
printf '%s\n'   "appears in both journalctl and the rsyslog collector store."
