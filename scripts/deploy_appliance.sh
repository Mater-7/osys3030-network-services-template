#!/usr/bin/env bash
# Deploy the Ubuntu 24.04 network appliance configuration from this repository.
# Review interface/subnet settings and keep console access available.
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
readonly BACKUP_ROOT="/var/backups/network-appliance"
readonly NETPLAN_FILE="/etc/netplan/99-network-appliance-lan.yaml"
readonly SSH_DROPIN="/etc/ssh/sshd_config.d/00-network-appliance.conf"

WAN_IF="${WAN_IF:-ens33}"
LAN_IF="${LAN_IF:-ens37}"
LAN_SUBNET="${LAN_SUBNET:-10.115.0.0/24}"
LAN_ADDRESS="${LAN_ADDRESS:-10.115.0.250/24}"
SSH_PORT="${SSH_PORT:-2222}"
# Set SSH_ALLOWED_FROM to a management IP/CIDR to restrict SSH ingress.
SSH_ALLOWED_FROM="${SSH_ALLOWED_FROM:-any}"
ASSUME_YES=0

usage() {
  cat <<'USAGE'
Usage: sudo ./scripts/deploy_appliance.sh [--yes]

Deploys SSH, BIND9, Kea DHCPv4, Nginx web vhosts, and UFW/NAT configuration.
Environment overrides: WAN_IF, LAN_IF, LAN_SUBNET, LAN_ADDRESS, SSH_PORT,
SSH_ALLOWED_FROM (default: any source on WAN; preferably set a management CIDR).
Storage/LVM, SSSD, WireGuard and observability examples are not enabled because
they require environment-specific credentials, devices, secrets or policy review.
USAGE
}
while (($#)); do
  case "$1" in
    --yes) ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
log() { printf '[deploy] %s\n' "$*"; }
die() { printf '[deploy] ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die 'Run as root (sudo).'
valid_token() { [[ $1 =~ ^[[:alnum:]_.:-]+$ ]]; }
valid_token "$WAN_IF" || die "Invalid WAN_IF: $WAN_IF"
valid_token "$LAN_IF" || die "Invalid LAN_IF: $LAN_IF"
[[ $WAN_IF != "$LAN_IF" ]] || die 'WAN_IF and LAN_IF must be different.'
[[ $LAN_SUBNET =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || die "Invalid LAN_SUBNET: $LAN_SUBNET"
[[ $LAN_ADDRESS =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || die "Invalid LAN_ADDRESS: $LAN_ADDRESS"
[[ $SSH_PORT =~ ^[0-9]+$ ]] && ((SSH_PORT >= 1 && SSH_PORT <= 65535)) || die "Invalid SSH_PORT: $SSH_PORT"
if [[ $SSH_ALLOWED_FROM != any ]]; then
  python3 - "$SSH_ALLOWED_FROM" <<'PY' || die 'SSH_ALLOWED_FROM must be a valid IPv4/IPv6 address or CIDR, or any.'
import ipaddress, sys
try:
    ipaddress.ip_network(sys.argv[1], strict=False)
except ValueError:
    raise SystemExit(1)
PY
fi

DNS_ADDRESS="${LAN_ADDRESS%/*}"
read -r POOL_START POOL_END < <(python3 - "$LAN_ADDRESS" "$LAN_SUBNET" <<'PY'
import ipaddress, sys
try:
    interface = ipaddress.ip_interface(sys.argv[1])
    network = ipaddress.ip_network(sys.argv[2], strict=False)
    if interface.version != 4 or network.version != 4 or interface.network != network:
        raise ValueError("address and network do not match")
    if interface.ip == network.network_address or (network.num_addresses > 2 and interface.ip == network.broadcast_address):
        raise ValueError("LAN address is not usable")
    first = int(network.network_address) + 10
    last = min(int(network.network_address) + 200, int(network.broadcast_address) - 1)
    gateway = int(interface.ip)
    if first > last:
        raise ValueError("subnet is too small for the example DHCP pool")
    if first <= gateway <= last:
        if gateway == first:
            first += 1
        elif gateway == last:
            last -= 1
        else:
            raise ValueError("LAN address falls inside the DHCP pool; adjust LAN_ADDRESS")
    if first > last:
        raise ValueError("no usable addresses remain in the DHCP pool")
    print(ipaddress.ip_address(first), ipaddress.ip_address(last))
except ValueError as exc:
    print(exc, file=sys.stderr)
    raise SystemExit(1)
PY
) || die 'LAN_ADDRESS/LAN_SUBNET are inconsistent or cannot support the example DHCP pool.'

for path in \
  hardening/sshd_config dns/named.conf.options dns/named.conf.local dns/db.innovate.lab \
  dhcp/kea-dhcp4.conf fw/before.rules web/web.innovate.lab web/app.innovate.lab; do
  [[ -s "$REPO_ROOT/$path" ]] || die "Required configuration is missing or empty: $REPO_ROOT/$path"
done
[[ -d "/sys/class/net/$WAN_IF" && -d "/sys/class/net/$LAN_IF" ]] || die "Expected interfaces '$WAN_IF' and '$LAN_IF' must exist."

cat <<WARNING
This installs/replaces SSH, BIND9, Kea DHCPv4, Nginx vhosts, and UFW/NAT settings.
Keep console/out-of-band access available. SSH TCP/$SSH_PORT on $WAN_IF, source: $SSH_ALLOWED_FROM.
LAN: $LAN_ADDRESS on $LAN_IF; subnet: $LAN_SUBNET; DHCP pool: $POOL_START-$POOL_END.
WAN Netplan configuration is left unchanged. Backups will be stored under $BACKUP_ROOT.
WARNING
if ((ASSUME_YES == 0)); then
  [[ -t 0 ]] || die 'Non-interactive invocation requires --yes.'
  read -r -p 'Continue? [y/N] ' answer
  [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || die 'Cancelled.'
fi

backup_dir="$BACKUP_ROOT/$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir -p -m 0700 "$backup_dir"
readonly backup_dir manifest="$backup_dir/manifest.tsv"
: > "$manifest"; chmod 0600 "$manifest"
backup_file() {
  local target="$1" rel="${1#/}"
  if [[ -e $target || -L $target ]]; then
    mkdir -p "$backup_dir/$(dirname -- "$rel")"
    cp -a -- "$target" "$backup_dir/$rel"
    printf 'present\t%s\n' "$rel" >> "$manifest"
  else
    printf 'absent\t%s\n' "$rel" >> "$manifest"
  fi
}
for target in \
  /etc/ssh/sshd_config /etc/ssh/sshd_config.d/00-network-appliance.conf \
  /etc/bind/named.conf.options /etc/bind/named.conf.local /etc/bind/db.innovate.lab \
  /etc/kea/kea-dhcp4.conf /etc/ufw/before.rules /etc/default/ufw \
  /etc/sysctl.d/99-appliance-forwarding.conf "$NETPLAN_FILE" \
  /etc/nginx/sites-available/web.innovate.lab /etc/nginx/sites-available/app.innovate.lab; do
  backup_file "$target"
done

log 'Installing required packages.'
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  openssh-server bind9 bind9-utils dnsutils kea-dhcp4-server ufw iptables netplan.io nginx

kea_group=''
if getent group _kea >/dev/null; then kea_group='_kea'
elif getent group kea >/dev/null; then kea_group='kea'
else die 'Kea service group (_kea or kea) was not created.'; fi

install -d -o root -g bind -m 0750 /etc/bind /etc/bind/zones
install -d -o root -g "$kea_group" -m 0750 /etc/kea
install -d -o root -g root -m 0755 /etc/ssh /etc/ssh/sshd_config.d /etc/ufw /etc/sysctl.d /etc/netplan
install -d -o www-data -g www-data -m 0755 /var/www/web.innovate.lab/html /var/www/app.innovate.lab/html

tmpdir="$(mktemp -d)"
trap 'rm -rf -- "$tmpdir"' EXIT
install -m 0600 "$REPO_ROOT/hardening/sshd_config" "$tmpdir/sshd_config"
install -m 0640 "$REPO_ROOT/dns/named.conf.local" "$tmpdir/named.conf.local"
install -m 0640 "$REPO_ROOT/dns/db.innovate.lab" "$tmpdir/db.innovate.lab"
install -m 0640 "$REPO_ROOT/dhcp/kea-dhcp4.conf" "$tmpdir/kea-dhcp4.conf"
install -m 0640 "$REPO_ROOT/fw/before.rules" "$tmpdir/before.rules"

# A first-sorted sshd drop-in overrides distro/cloud-init settings consistently.
cat > "$tmpdir/00-network-appliance.conf" <<SSH
Port $SSH_PORT
AddressFamily inet
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
X11Forwarding no
SSH

# Restrict recursive DNS to loopback and the appliance LAN; do not create an open resolver.
cat > "$tmpdir/named.conf.options" <<BIND
options {
    directory "/var/cache/bind";
    listen-on { 127.0.0.1; $DNS_ADDRESS; };
    listen-on-v6 { none; };
    allow-query { localhost; $LAN_SUBNET; };
    recursion yes;
    allow-recursion { localhost; $LAN_SUBNET; };
    allow-query-cache { localhost; $LAN_SUBNET; };
    forwarders { 1.1.1.1; 8.8.8.8; };
};
BIND

sed -i -E 's/"interfaces"[[:space:]]*:[[:space:]]*\[[^]]*\]/"interfaces": [ "'"$LAN_IF"'" ]/' "$tmpdir/kea-dhcp4.conf"
sed -i -E 's/"subnet"[[:space:]]*:[[:space:]]*"[^"]+"/"subnet": "'"$LAN_SUBNET"'"/' "$tmpdir/kea-dhcp4.conf"
sed -i -E 's/"pool"[[:space:]]*:[[:space:]]*"[^"]+"/"pool": "'"$POOL_START' - '$POOL_END'"/' "$tmpdir/kea-dhcp4.conf"
# Use one appliance DNS address and the actual DNS search suffix for clients.
sed -i 's/10\.115\.0\.250, 1\.1\.1\.1/'"$DNS_ADDRESS"'/g; s/10\.115\.0\.250/'"$DNS_ADDRESS"'/g' "$tmpdir/kea-dhcp4.conf"
sed -i -E '/"code"[[:space:]]*:[[:space:]]*15,/,/}/ s/"data"[[:space:]]*:[[:space:]]*"[^"]*"/"data": "innovate.lab"/' "$tmpdir/kea-dhcp4.conf"
sed -i -E "s#-s[[:space:]]+[0-9.]+/[0-9]+[[:space:]]+-o[[:space:]]+[[:alnum:]_.:-]+#-s $LAN_SUBNET -o $WAN_IF#" "$tmpdir/before.rules"
# The old zone points ns1 and its aliases at a stale WAN IP and ::1. Use the LAN IP.
sed -i -E "s/(IN[[:space:]]+A[[:space:]]+)[0-9.]+/\\1$DNS_ADDRESS/" "$tmpdir/db.innovate.lab"
sed -i -E '/^[[:space:]]*ns1[[:space:]]+IN[[:space:]]+AAAA[[:space:]]/d' "$tmpdir/db.innovate.lab"
sed -i -E "s/^[[:space:]]*[0-9]+[[:space:]]*;[[:space:]]*Serial/                              $(date -u +%Y%m%d%H) ; Serial/" "$tmpdir/db.innovate.lab"

cat > "$tmpdir/99-network-appliance-lan.yaml" <<NETPLAN
network:
  version: 2
  ethernets:
    "$LAN_IF":
      dhcp4: false
      addresses:
        - $LAN_ADDRESS
NETPLAN

# Use service-owned web roots rather than the non-portable workstation home path.
sed -E \
  -e 's#root[[:space:]]+/home/[^/]+/app\.innovate\.lab/html;#root /var/www/app.innovate.lab/html;#' \
  -e 's#access_log[[:space:]]+/home/[^;]+;#access_log /var/log/nginx/app_access.log;#' \
  -e 's#error_log[[:space:]]+/home/[^;]+;#error_log /var/log/nginx/app_error.log;#' \
  "$REPO_ROOT/web/app.innovate.lab" > "$tmpdir/app.innovate.lab"
install -m 0644 "$REPO_ROOT/web/web.innovate.lab" "$tmpdir/web.innovate.lab"

install -o root -g root -m 0600 "$tmpdir/sshd_config" /etc/ssh/sshd_config
install -o root -g root -m 0600 "$tmpdir/00-network-appliance.conf" "$SSH_DROPIN"
install -o root -g bind -m 0640 "$tmpdir/named.conf.options" /etc/bind/named.conf.options
install -o root -g bind -m 0640 "$tmpdir/named.conf.local" /etc/bind/named.conf.local
install -o bind -g bind -m 0640 "$tmpdir/db.innovate.lab" /etc/bind/db.innovate.lab
install -o root -g "$kea_group" -m 0640 "$tmpdir/kea-dhcp4.conf" /etc/kea/kea-dhcp4.conf
install -o root -g root -m 0640 "$tmpdir/before.rules" /etc/ufw/before.rules
install -o root -g root -m 0600 "$tmpdir/99-network-appliance-lan.yaml" "$NETPLAN_FILE"
install -o root -g root -m 0644 "$tmpdir/web.innovate.lab" /etc/nginx/sites-available/web.innovate.lab
install -o root -g root -m 0644 "$tmpdir/app.innovate.lab" /etc/nginx/sites-available/app.innovate.lab
ln -sfn /etc/nginx/sites-available/web.innovate.lab /etc/nginx/sites-enabled/web.innovate.lab
ln -sfn /etc/nginx/sites-available/app.innovate.lab /etc/nginx/sites-enabled/app.innovate.lab

cat > /etc/sysctl.d/99-appliance-forwarding.conf <<SYSCTL
net.ipv4.ip_forward=1
SYSCTL
chown root:root /etc/sysctl.d/99-appliance-forwarding.conf
chmod 0644 /etc/sysctl.d/99-appliance-forwarding.conf

log 'Validating Netplan, SSH, BIND, Kea, firewall, and Nginx configurations.'
netplan generate
/usr/sbin/sshd -t -f /etc/ssh/sshd_config
/usr/sbin/sshd -t
named-checkconf -z
named-checkzone innovate.lab /etc/bind/db.innovate.lab
kea-dhcp4 -t /etc/kea/kea-dhcp4.conf
iptables-restore --test < /etc/ufw/before.rules
nginx -t

netplan apply
sysctl --system >/dev/null

# Set routed policy and explicit service allowlist before turning the firewall on.
ufw default deny incoming
ufw default allow outgoing
ufw default allow routed
if [[ $SSH_ALLOWED_FROM == any ]]; then
  ufw allow in on "$WAN_IF" to any port "$SSH_PORT" proto tcp comment 'SSH Admin'
else
  ufw allow in on "$WAN_IF" from "$SSH_ALLOWED_FROM" to any port "$SSH_PORT" proto tcp comment 'SSH Admin'
fi
ufw allow in on "$LAN_IF" to any port 53 comment 'BIND9 DNS TCP UDP'
ufw allow in on "$LAN_IF" to any port 67 proto udp comment 'Kea DHCPv4'
ufw allow in on "$LAN_IF" to any port 80 proto tcp comment 'Nginx web'
ufw allow in on "$LAN_IF" to any port 8080 proto tcp comment 'Nginx app'

# Disable socket activation so sshd uses the configured service port.
if systemctl list-unit-files ssh.socket --no-legend 2>/dev/null | grep -q '^ssh\.socket'; then
  systemctl disable --now ssh.socket || true
fi
systemctl enable --now named
systemctl restart named
systemctl enable --now kea-dhcp4-server
systemctl restart kea-dhcp4-server
systemctl enable ssh
systemctl restart ssh
systemctl enable --now nginx
systemctl reload nginx
ufw --force enable

log 'Deployment complete; UFW is enabled.'
log "LAN: $LAN_ADDRESS on $LAN_IF; DHCP pool: $POOL_START-$POOL_END"
log "SSH: TCP/$SSH_PORT on $WAN_IF; source: $SSH_ALLOWED_FROM"
log "DNS ns1.innovate.lab: $DNS_ADDRESS; web ports: TCP/80 and TCP/8080"
log "Backup: $backup_dir"
log 'Run sudo scripts/verify_appliance.sh'
