#!/usr/bin/env bash
# Read-only health checks for the appliance services (Phase 1 and Phase 2).
set -uo pipefail
WAN_IF="${WAN_IF:-ens33}"
LAN_IF="${LAN_IF:-ens37}"
LAN_SUBNET="${LAN_SUBNET:-10.115.0.0/24}"
LAN_ADDRESS="${LAN_ADDRESS:-10.115.0.250/24}"
SSH_PORT="${SSH_PORT:-2222}"
DNS_NAME="${DNS_NAME:-ns1.innovate.lab}"
DNS_ADDRESS="${LAN_ADDRESS%/*}"
PASS_COLOR=''; FAIL_COLOR=''; RESET_COLOR=''
if [[ -t 1 ]]; then PASS_COLOR=$'\033[0;32m'; FAIL_COLOR=$'\033[0;31m'; RESET_COLOR=$'\033[0m'; fi
FAIL_COUNT=0
pass() { printf '  %-58s [ %sPASS%s ]\n' "$1" "$PASS_COLOR" "$RESET_COLOR"; }
fail() { printf '  %-58s [ %sFAIL%s ]\n' "$1" "$FAIL_COLOR" "$RESET_COLOR"; ((FAIL_COUNT+=1)); }
check() { local description="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$description"; else fail "$description"; fi; }
valid_settings() {
  [[ $WAN_IF =~ ^[[:alnum:]_.:-]+$ && $LAN_IF =~ ^[[:alnum:]_.:-]+$ && $WAN_IF != "$LAN_IF" ]] || return 1
  [[ $LAN_SUBNET =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
  [[ $LAN_ADDRESS =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
  [[ $SSH_PORT =~ ^[0-9]+$ ]] && ((SSH_PORT >= 1 && SSH_PORT <= 65535)) || return 1
  [[ $DNS_NAME =~ ^[[:alnum:]_.-]+$ ]]
}
check_root() { [[ ${EUID:-$(id -u)} -eq 0 ]]; }
check_service() { systemctl is-active --quiet "$1"; }
check_named_config() { command -v named-checkconf >/dev/null && named-checkconf -z /etc/bind/named.conf; }
check_kea_config() { command -v kea-dhcp4 >/dev/null && kea-dhcp4 -t /etc/kea/kea-dhcp4.conf; }
check_ssh_config() { command -v sshd >/dev/null && sshd -t; }
check_nginx_config() { command -v nginx >/dev/null && nginx -t; }
listening() {
  local protocol="$1" port="$2"
  command -v ss >/dev/null || return 1
  if [[ $protocol == udp ]]; then
    ss -H -lun | awk -v p="$port" '{a=$4; sub(/^.*:/,"",a); if(a==p) found=1} END{exit !found}'
  else
    ss -H -ltn | awk -v p="$port" '{a=$4; sub(/^.*:/,"",a); if(a==p) found=1} END{exit !found}'
  fi
}
ufw_active() { command -v ufw >/dev/null && ufw status | grep -q '^Status: active$'; }
ufw_rule_present() {
  local port="$1" protocol="$2" iface="$3" expected
  expected="${port}${protocol:+/$protocol} on ${iface}"
  ufw status | awk -v expected="$expected" 'index($0,expected)==1 {r=substr($0,length(expected)+1); if(r~/^[[:space:]]+ALLOW([[:space:]]|$)/) found=1} END{exit !found}'
}
nat_masquerade_present() { command -v iptables >/dev/null && iptables -t nat -C POSTROUTING -s "$LAN_SUBNET" -o "$WAN_IF" -j MASQUERADE; }
dns_resolves_expected_address() {
  command -v dig >/dev/null || return 1
  local answer
  answer="$(dig +time=2 +tries=1 @127.0.0.1 "$DNS_NAME" A +short)" || return 1
  grep -Fxq "$DNS_ADDRESS" <<< "$answer"
}
ipv4_forwarding_enabled() { [[ $(sysctl -n net.ipv4.ip_forward 2>/dev/null) == 1 ]]; }
lan_address_present() { ip -4 -o addr show dev "$LAN_IF" | grep -Fq "${LAN_ADDRESS%/*}/"; }
ssh_effective_port_matches() { sshd -T | awk -v p="$SSH_PORT" '$1=="port" && $2==p {found=1} END{exit !found}'; }
check_samba_config() { command -v testparm >/dev/null && testparm -s >/dev/null 2>&1; }
check_sssd_config() { command -v sssctl >/dev/null && sssctl config-check >/dev/null 2>&1; }
directory_user_resolves() { getent passwd alice >/dev/null 2>&1; }
syslog_listening() { listening tcp 514 || listening udp 514; }
engineering_storage_mounted() {
  # The assignment's literal check (df -h) plus mountpoint, so a path that
  # merely exists on the root filesystem does not count as mounted storage.
  df -h /srv/storage/engineering >/dev/null 2>&1 || return 1
  mountpoint -q /srv/storage/engineering
}

printf '%s\n' '============================================================' '  Network Appliance Health & Verification' '============================================================'
check 'Verification settings are valid' valid_settings
if ! valid_settings; then printf '  Check WAN_IF, LAN_IF, LAN_SUBNET, LAN_ADDRESS, SSH_PORT, and DNS_NAME.\n'; exit 2; fi
check 'Run as root (required for firewall/NAT checks)' check_root

printf '\n%s\n' '--- BIND9 DNS ---'
check 'BIND9 service is active' check_service named
check 'BIND configuration and zone syntax' check_named_config
check 'DNS listening on UDP port 53' listening udp 53
check 'DNS listening on TCP port 53' listening tcp 53
check "${DNS_NAME} resolves to ${DNS_ADDRESS}" dns_resolves_expected_address

printf '\n%s\n' '--- Kea DHCPv4 ---'
check 'Kea DHCPv4 service is active' check_service kea-dhcp4-server
check 'Kea configuration syntax' check_kea_config
check 'DHCP listening on UDP port 67' listening udp 67

printf '\n%s\n' '--- OpenSSH ---'
check 'OpenSSH service is active' check_service ssh
check 'OpenSSH effective configuration syntax' check_ssh_config
check "OpenSSH effective port is ${SSH_PORT}" ssh_effective_port_matches
check "SSH listening on TCP port ${SSH_PORT}" listening tcp "$SSH_PORT"

printf '\n%s\n' '--- Nginx web services ---'
check 'Nginx service is active' check_service nginx
check 'Nginx configuration syntax' check_nginx_config
check 'Nginx web vhost listening on TCP port 80' listening tcp 80
check 'Nginx HTTPS vhost listening on TCP port 443' listening tcp 443
check 'Nginx app vhost listening on TCP port 8080' listening tcp 8080

printf '\n%s\n' '--- Firewall & Routing ---'
check 'LAN address is configured' lan_address_present
check 'UFW firewall is active' ufw_active
check 'UFW firewall service is active (systemd)' check_service ufw
check "UFW allows SSH TCP/${SSH_PORT} on ${WAN_IF}" ufw_rule_present "$SSH_PORT" tcp "$WAN_IF"
check "UFW allows DNS port 53 on ${LAN_IF}" ufw_rule_present 53 '' "$LAN_IF"
check "UFW allows DHCP UDP/67 on ${LAN_IF}" ufw_rule_present 67 udp "$LAN_IF"
check "UFW allows HTTP TCP/80 on ${LAN_IF}" ufw_rule_present 80 tcp "$LAN_IF"
check "UFW allows app TCP/8080 on ${LAN_IF}" ufw_rule_present 8080 tcp "$LAN_IF"
check 'IPv4 packet forwarding is enabled' ipv4_forwarding_enabled
check "iptables NAT MASQUERADE for ${LAN_SUBNET} via ${WAN_IF}" nat_masquerade_present

printf '\n%s\n' '--- Samba file services ---'
check 'Samba service is active' check_service smbd
check 'Samba configuration syntax (testparm)' check_samba_config
check 'Samba listening on TCP port 445' listening tcp 445

printf '\n%s\n' '--- Directory services (SSSD / OpenLDAP) ---'
check 'SSSD service is active' check_service sssd
check 'SSSD configuration syntax (sssctl)' check_sssd_config
check 'User alice resolves (getent passwd alice)' directory_user_resolves

printf '\n%s\n' '--- SNMP monitoring ---'
check 'SNMP service is active' check_service snmpd
check 'SNMP listening on UDP port 161' listening udp 161

printf '\n%s\n' '--- Syslog collection ---'
check 'rsyslog service is active' check_service rsyslog
check 'Syslog listening on TCP or UDP port 514' syslog_listening

printf '\n%s\n' '--- WireGuard VPN ---'
check 'WireGuard service is active (wg-quick@wg0)' check_service wg-quick@wg0
check 'WireGuard listening on UDP port 51820' listening udp 51820

printf '\n%s\n' '--- Storage ---'
check 'LVM storage mounted: df -h /srv/storage/engineering' engineering_storage_mounted

printf '%s\n' '============================================================'
if ((FAIL_COUNT == 0)); then printf '  %sAll appliance health checks passed.%s\n' "$PASS_COLOR" "$RESET_COLOR"; exit 0; fi
printf '  %s%d check(s) failed; review the appliance configuration.%s\n' "$FAIL_COLOR" "$FAIL_COUNT" "$RESET_COLOR"
exit 1
