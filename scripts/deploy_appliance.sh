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
ENABLE_VPN=0

usage() {
  cat <<'USAGE'
Usage: sudo ./scripts/deploy_appliance.sh [--yes] [--vpn]

Deploys SSH, BIND9, Kea DHCPv4, Nginx web vhosts, UFW/NAT configuration, and
the Phase 2 services: LVM storage at /srv/storage, the Samba shares, a local
SSSD directory (user alice), SNMPv3 monitoring, an rsyslog collector on
TCP/UDP 514, and nginx HTTPS with a self-signed certificate on TCP 443.
Environment overrides: WAN_IF, LAN_IF, LAN_SUBNET, LAN_ADDRESS, SSH_PORT,
SSH_ALLOWED_FROM (default: any source on WAN; preferably set a management CIDR),
VPN_ENDPOINT (default: the WAN IPv4 address plus the tunnel's UDP port),
LVM_DEVICE (whole disk to initialise as vg_storage; default: auto-detect an
unused disk, otherwise a loop-backed image), LVM_LOOP_SIZE (default: 4G).
Every secret is generated on the target host into a root-only file (Samba
password, SNMPv3 credentials, TLS private key); none is read from this
repository, printed to the log, or safe to commit.

Options:
  --yes   Non-interactive: keep the WAN_IF/LAN_IF (and other) defaults instead
          of prompting. Without it the available network interfaces are listed
          and you choose the WAN and LAN adapters from that list.
  --vpn   Deploy WireGuard from vpn/wg0.conf without prompting: install
          wireguard-tools, fill locally generated keys into
          /etc/wireguard/wg0.conf (0600), open its UDP listen port, start
          wg-quick@wg0, and write /etc/wireguard/wg0-client.conf for a Windows
          client to import. Interactive runs ask Y/N for this instead.
USAGE
}
while (($#)); do
  case "$1" in
    --yes) ASSUME_YES=1 ;;
    --vpn) ENABLE_VPN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
log() { printf '[deploy] %s\n' "$*"; }
die() { printf '[deploy] ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die 'Run as root (sudo).'
command -v python3 >/dev/null 2>&1 || die 'python3 is required for address/pool validation but was not found.'
valid_token() { [[ $1 =~ ^[[:alnum:]_.:-]+$ ]]; }

# Interactive runs pick the adapters from a live interface listing; --yes keeps
# the WAN_IF/LAN_IF environment values so automation is unaffected. Must run
# before the interface existence check below, otherwise a host whose adapters do
# not match the defaults would be rejected before the operator can choose.
select_adapters() {
  local dev reply choice def n label
  local devs=() picks=()
  for dev in /sys/class/net/*; do
    dev="${dev##*/}"
    [[ $dev == lo ]] && continue
    devs+=("$dev")
  done
  ((${#devs[@]})) || die 'No network interfaces found to choose from.'

  printf '\nAvailable network interfaces:\n'
  local i=1 mac state addr
  for dev in "${devs[@]}"; do
    mac=$(cat "/sys/class/net/$dev/address" 2>/dev/null || true)
    state=$(cat "/sys/class/net/$dev/operstate" 2>/dev/null || true)
    addr=$(ip -4 -o addr show dev "$dev" 2>/dev/null | awk '{print $4}' | paste -sd ',' - || true)
    printf '  [%d] %-12s %-9s %-17s %s\n' "$i" "$dev" "${state:-?}" "${mac:-?}" "${addr:-no IPv4 address}"
    i=$((i + 1))
  done

  local labels=('WAN' 'LAN')
  local defaults=("$WAN_IF" "$LAN_IF")
  for n in 0 1; do
    label="${labels[n]}"
    def="${defaults[n]}"
    [[ -d "/sys/class/net/$def" ]] || def=''
    while true; do
      if [[ -n $def ]]; then
        read -r -p "$label interface [$def]: " reply || die 'Cancelled.'
      else
        read -r -p "$label interface: " reply || die 'Cancelled.'
      fi
      # IFS excludes space globally, so trim whatever whitespace was typed.
      reply="${reply#"${reply%%[![:space:]]*}"}"
      reply="${reply%"${reply##*[![:space:]]}"}"
      reply="${reply:-$def}"
      if [[ -z $reply ]]; then
        printf 'Please choose an interface.\n' >&2
        continue
      fi
      choice="$reply"
      if [[ $reply =~ ^[0-9]+$ ]] && ((10#$reply >= 1 && 10#$reply <= ${#devs[@]})); then
        choice="${devs[10#$reply - 1]}"
      fi
      if ! valid_token "$choice" || [[ ! -d "/sys/class/net/$choice" ]]; then
        printf 'No such network interface: %s (choose a number from the list or a valid name)\n' "$reply" >&2
        continue
      fi
      if [[ $choice == lo ]]; then
        printf 'Loopback cannot be used as the %s interface.\n' "$label" >&2
        continue
      fi
      if ((n == 1)) && [[ $choice == "${picks[0]}" ]]; then
        printf 'WAN and LAN must be different interfaces.\n' >&2
        continue
      fi
      picks[n]="$choice"
      break
    done
  done
  WAN_IF="${picks[0]}"
  LAN_IF="${picks[1]}"
  printf '\n'
}

if ((ASSUME_YES == 0)); then
  [[ -t 0 ]] || die 'Non-interactive invocation requires --yes.'
  select_adapters
fi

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
# IFS excludes space (set above), so split the two space-separated values explicitly;
# otherwise POOL_START swallows the whole line and POOL_END stays empty.
IFS=' ' read -r POOL_START POOL_END < <(python3 - "$LAN_ADDRESS" "$LAN_SUBNET" <<'PY'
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
[[ -n $POOL_START && -n $POOL_END ]] || die 'Could not determine the example DHCP pool.'

# Interactive runs offer WireGuard as part of the normal deploy instead of
# requiring the --vpn flag. --yes keeps flag-only behaviour so unattended runs
# never stop for a prompt.
if ((ASSUME_YES == 0)) && ((ENABLE_VPN == 0)); then
  read -r -p 'Deploy WireGuard VPN (wg0) and write a Windows client config? [y/N] ' vpn_answer || die 'Cancelled.'
  if [[ $vpn_answer == [yY] || $vpn_answer == [yY][eE][sS] ]]; then
    ENABLE_VPN=1
  fi
fi

for path in \
  hardening/sshd_config dns/named.conf.options dns/named.conf.local dns/db.innovate.lab \
  dhcp/kea-dhcp4.conf fw/before.rules web/web.innovate.lab web/app.innovate.lab \
  storage/smb.conf; do
  [[ -s "$REPO_ROOT/$path" ]] || die "Required configuration is missing or empty: $REPO_ROOT/$path"
done
if ((ENABLE_VPN)); then
  [[ -s "$REPO_ROOT/vpn/wg0.conf" ]] || die "Required configuration is missing or empty: $REPO_ROOT/vpn/wg0.conf"
fi
[[ -d "/sys/class/net/$WAN_IF" && -d "/sys/class/net/$LAN_IF" ]] || die "Expected interfaces '$WAN_IF' and '$LAN_IF' must exist."

# --- Phase 2 storage planning ------------------------------------------------
# The appliance exposes two LVM-backed shares. Preference order:
#   1. an existing vg_storage (from an earlier run or an operator),
#   2. LVM_DEVICE, when the operator names a disk explicitly,
#   3. an unused whole disk with no filesystem, partition table or partitions,
#   4. a loop-backed image, so a lab machine without a spare disk still has
#      both shares (and verify_appliance.sh still sees a real mount).
# Anything that already carries data is left strictly alone.
readonly STORAGE_VG=vg_storage
STORAGE_STRATEGY=''
STORAGE_PV=''
STORAGE_PLAN=''
LVM_LOOP_SIZE="${LVM_LOOP_SIZE:-4G}"
[[ $LVM_LOOP_SIZE =~ ^[0-9]+[KMGT]?$ ]] || die "Invalid LVM_LOOP_SIZE: $LVM_LOOP_SIZE"

# Print the first whole disk that is safe to initialise, or return 1.
find_unused_disk() {
  local name type dev size
  # An explicit IFS: the script-wide IFS excludes spaces, which would put the
  # whole lsblk line into $name and never match the TYPE column.
  while IFS=$' \t' read -r name type _; do
    [[ $type == disk ]] || continue
    dev="/dev/$name"
    [[ -b $dev ]] || continue
    # Never touch the disk that backs the root filesystem.
    if lsblk -sno NAME "$(readlink -f "$(findmnt -n -o SOURCE /)")" 2>/dev/null | grep -qx "$name"; then
      continue
    fi
    # A partition table, a partition or a filesystem all mean "not ours to wipe".
    [[ -z $(lsblk -no PARTTYPE "$dev" 2>/dev/null | tr -d '[:space:]') ]] || continue
    [[ -z $(blkid -s PTTYPE -o value "$dev" 2>/dev/null) ]] || continue
    [[ -z $(blkid -s TYPE -o value "$dev" 2>/dev/null) ]] || continue
    size="$(blockdev --getsize64 "$dev" 2>/dev/null || printf 0)"
    [[ $size =~ ^[0-9]+$ ]] || continue
    ((size >= 1073741824)) || continue
    printf '%s\n' "$dev"
    return 0
  done < <(lsblk -dn -o NAME,TYPE 2>/dev/null)
  return 1
}

# Decide (without changing anything) how storage will be provisioned, so the
# confirmation below can name the exact disk before it is initialised.
plan_storage() {
  local dev
  if vgs "$STORAGE_VG" >/dev/null 2>&1; then
    STORAGE_STRATEGY=existing
    STORAGE_PLAN="existing volume group $STORAGE_VG is reused; missing logical volumes are created."
    return 0
  fi
  if [[ -n ${LVM_DEVICE:-} ]]; then
    [[ -b $LVM_DEVICE ]] || die "LVM_DEVICE is not a block device: $LVM_DEVICE"
    if [[ -n $(blkid -s TYPE -o value "$LVM_DEVICE" 2>/dev/null) ||
          -n $(blkid -s PTTYPE -o value "$LVM_DEVICE" 2>/dev/null) ]]; then
      die "LVM_DEVICE $LVM_DEVICE already holds a filesystem or partition table; wipe it first (wipefs -a $LVM_DEVICE) if that is intended."
    fi
    STORAGE_STRATEGY=disk
    STORAGE_PV="$LVM_DEVICE"
    STORAGE_PLAN="$LVM_DEVICE is initialised as $STORAGE_VG (named explicitly by LVM_DEVICE)."
    return 0
  fi
  if dev="$(find_unused_disk)"; then
    STORAGE_STRATEGY=disk
    STORAGE_PV="$dev"
    STORAGE_PLAN="$dev is initialised as $STORAGE_VG (unused: no filesystem, partition table or partitions)."
    return 0
  fi
  STORAGE_STRATEGY=loop
  STORAGE_PV="/var/lib/network-appliance/storage.img"
  STORAGE_PLAN="no unused disk found: a ${LVM_LOOP_SIZE} loop-backed $STORAGE_VG is created under /var/lib/network-appliance (set LVM_DEVICE to use a real disk)."
}
plan_storage

cat <<WARNING
This installs/replaces SSH, BIND9, Kea DHCPv4, Nginx vhosts, UFW/NAT settings,
and the Phase 2 services (storage, Samba, SSSD, SNMP, syslog, HTTPS).
Keep console/out-of-band access available. SSH TCP/$SSH_PORT on $WAN_IF, source: $SSH_ALLOWED_FROM.
LAN: $LAN_ADDRESS on $LAN_IF; subnet: $LAN_SUBNET; DHCP pool: $POOL_START-$POOL_END.
Storage: $STORAGE_PLAN
WAN Netplan configuration is left unchanged. Backups will be stored under $BACKUP_ROOT.
If $WAN_IF uses DHCP, netplan apply can change its address and drop this session;
run under nohup/screen (or the console) for unattended deployments.
WARNING
if ((ENABLE_VPN)); then
  printf 'WireGuard: vpn/wg0.conf -> /etc/wireguard/wg0.conf (0600), opened on its UDP ListenPort.\n'
  printf 'A Windows client config is generated at /etc/wireguard/wg0-client.conf.\n'
fi
if ((ASSUME_YES == 0)); then
  [[ -t 0 ]] || die 'Non-interactive invocation requires --yes.'
  read -r -p 'Continue? [y/N] ' answer || die 'Cancelled.'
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
  /etc/wireguard/wg0.conf /etc/wireguard/client.key /etc/wireguard/wg0-client.conf \
  /etc/nginx/sites-available/web.innovate.lab /etc/nginx/sites-available/app.innovate.lab \
  /etc/nginx/sites-available/innovate-lab-ssl.conf \
  /etc/ssl/private/innovate.lab.key /etc/ssl/certs/innovate.lab.pem \
  /etc/samba/smb.conf /etc/samba/alice-smb-password \
  /etc/sssd/sssd.conf /etc/snmp/snmpd.conf \
  /etc/rsyslog.d/90-network-appliance-collector.conf \
  /etc/nsswitch.conf /etc/fstab; do
  backup_file "$target"
done

log 'Installing required packages.'
export DEBIAN_FRONTEND=noninteractive
vpn_pkg=()
if ((ENABLE_VPN)); then vpn_pkg=(wireguard-tools); fi
apt-get update
apt-get install -y --no-install-recommends \
  python3 openssh-server bind9 bind9-utils dnsutils kea-dhcp4-server ufw iptables netplan.io nginx \
  samba sssd sssd-tools libnss-sss libpam-sss snmpd rsyslog lvm2 openssl \
  ${vpn_pkg[@]+"${vpn_pkg[@]}"}

if ((ENABLE_VPN)); then
  command -v wg >/dev/null 2>&1 || die '--vpn requires wireguard-tools, but wg was not found after install.'
  command -v wg-quick >/dev/null 2>&1 || die '--vpn requires wireguard-tools, but wg-quick was not found after install.'
fi

kea_group=''
if getent group _kea >/dev/null; then kea_group='_kea'
elif getent group kea >/dev/null; then kea_group='kea'
else die 'Kea service group (_kea or kea) was not created.'; fi

install -d -o root -g bind -m 0750 /etc/bind /etc/bind/zones
install -d -o root -g "$kea_group" -m 0750 /etc/kea
install -d -o root -g root -m 0755 /etc/ssh /etc/ssh/sshd_config.d /etc/ufw /etc/sysctl.d /etc/netplan \
  /etc/samba /etc/sssd /etc/snmp /etc/rsyslog.d
# Never loosen an existing private-key directory; only create one when absent.
[[ -d /etc/ssl/private ]] || install -d -o root -g root -m 0700 /etc/ssl/private
install -d -o root -g root -m 0755 /var/www/web.innovate.lab /var/www/app.innovate.lab
install -d -o www-data -g www-data -m 0755 /var/www/web.innovate.lab/html /var/www/app.innovate.lab/html
# Minimal landing pages, so the HTTP and HTTPS vhosts answer instead of 404ing
# an empty document root. Existing content is never overwritten.
if [[ ! -e /var/www/web.innovate.lab/html/index.html ]]; then
  cat > /var/www/web.innovate.lab/html/index.html <<'WEBINDEX'
<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><title>web.innovate.lab</title></head>
<body>
<h1>OSYS3030 network appliance</h1>
<p>Served by nginx for <strong>web.innovate.lab</strong>.</p>
</body>
</html>
WEBINDEX
  chown www-data:www-data /var/www/web.innovate.lab/html/index.html
  chmod 0644 /var/www/web.innovate.lab/html/index.html
fi
if [[ ! -e /var/www/app.innovate.lab/html/index.html ]]; then
  cat > /var/www/app.innovate.lab/html/index.html <<'APPINDEX'
<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><title>app.innovate.lab</title></head>
<body>
<h1>OSYS3030 application vhost</h1>
<p>Served by nginx for <strong>app.innovate.lab</strong> on TCP/8080.</p>
</body>
</html>
APPINDEX
  chown www-data:www-data /var/www/app.innovate.lab/html/index.html
  chmod 0644 /var/www/app.innovate.lab/html/index.html
fi
if ((ENABLE_VPN)); then
  # 0700: wg0.conf below holds the endpoint private key.
  install -d -o root -g root -m 0700 /etc/wireguard
fi

tmpdir="$(mktemp -d)"
trap 'rm -rf -- "$tmpdir"' EXIT
install -m 0600 "$REPO_ROOT/hardening/sshd_config" "$tmpdir/sshd_config"
install -m 0640 "$REPO_ROOT/dns/named.conf.local" "$tmpdir/named.conf.local"
install -m 0640 "$REPO_ROOT/dns/db.innovate.lab" "$tmpdir/db.innovate.lab"
install -m 0640 "$REPO_ROOT/dhcp/kea-dhcp4.conf" "$tmpdir/kea-dhcp4.conf"
install -m 0640 "$REPO_ROOT/fw/before.rules" "$tmpdir/before.rules"

# --- WireGuard helpers -------------------------------------------------------
# The template's [REDACTED] placeholders are filled with keys generated on this
# host, so a Windows client can be provisioned without anyone hand-editing
# secrets. The endpoint's own key lives in /etc/wireguard/appliance.key and the
# client's in /etc/wireguard/client.key; neither private key is ever echoed.

# Print the address the Windows peer should use: host+2 of the config's first
# IPv4 Address, e.g. 10.100.0.2/24. Fails when no usable address is found.
vpn_client_address() {
  python3 - "$1" <<'PY'
import ipaddress, re, sys
try:
    text = open(sys.argv[1]).read()
except OSError:
    raise SystemExit(1)
for value in re.findall(r'^\s*Address\s*=\s*(.+)$', text, re.M):
    for item in value.split(','):
        try:
            iface = ipaddress.ip_interface(item.strip())
        except ValueError:
            continue
        if iface.version != 4:
            continue
        # First usable host that is not the server's own address.
        for candidate in iface.network.hosts():
            if candidate != iface.ip:
                print('%s/%d' % (candidate, iface.network.prefixlen))
                raise SystemExit(0)
raise SystemExit(1)
PY
}

# Replace any [REDACTED] placeholders in a wg0 config with locally generated
# keys and keep the peer's AllowedIPs in step with the client address above, so
# the server always accepts the source address handed to the Windows client.
fill_vpn_placeholders() {
  local file="$1" key client_pub client_ip
  if grep -q 'PrivateKey[[:space:]]*=[[:space:]]*\[REDACTED\]' "$file"; then
    if [[ ! -s /etc/wireguard/appliance.key ]]; then
      wg genkey > /etc/wireguard/appliance.key
      chmod 0600 /etc/wireguard/appliance.key
    fi
    key="$(< /etc/wireguard/appliance.key)"
    [[ -n $key ]] || die 'The generated WireGuard private key is empty.'
    sed -i -E "s|(PrivateKey[[:space:]]*=[[:space:]]*)\[REDACTED\]|\1$key|" "$file"
  fi
  if grep -q 'PublicKey[[:space:]]*=[[:space:]]*\[REDACTED\]' "$file"; then
    if [[ ! -s /etc/wireguard/client.key ]]; then
      wg genkey > /etc/wireguard/client.key
      chmod 0600 /etc/wireguard/client.key
    fi
    key="$(< /etc/wireguard/client.key)"
    [[ -n $key ]] || die 'The generated WireGuard client private key is empty.'
    client_pub="$(printf '%s\n' "$key" | wg pubkey)" || die 'Could not derive the WireGuard client public key.'
    [[ -n $client_pub ]] || die 'Could not derive the WireGuard client public key.'
    sed -i -E "s|(PublicKey[[:space:]]*=[[:space:]]*)\[REDACTED\]|\1$client_pub|" "$file"
    client_ip="$(vpn_client_address "$file" || true)"
    if [[ -n $client_ip ]]; then
      sed -i -E "s|^[[:space:]]*AllowedIPs[[:space:]]*=.*|AllowedIPs = ${client_ip%/*}/32|" "$file"
    fi
  fi
}

# Build the Windows peer config from the keys and the installed server config.
# Only written when this host's generated client key is the peer configured in
# wg0.conf, so an operator-managed tunnel is never paired with a fresh key
# behind its back. Prints nothing: the file holds the client's private key.
write_windows_client_conf() {
  local server_conf=/etc/wireguard/wg0.conf
  [[ -s $server_conf && -s /etc/wireguard/client.key ]] || return 0
  local client_priv client_pub server_pub peer_pub client_addr vpn_net_local endpoint wan_ip
  client_priv="$(< /etc/wireguard/client.key)"
  client_pub="$(printf '%s\n' "$client_priv" | wg pubkey 2>/dev/null || true)"
  [[ -n $client_pub ]] || return 0
  peer_pub="$(sed -nE 's/^[[:space:]]*PublicKey[[:space:]]*=[[:space:]]*//p' "$server_conf" | tr -d '\r' | head -n 1)"
  [[ $client_pub == "$peer_pub" ]] || return 0
  server_pub=''
  if [[ -s /etc/wireguard/appliance.key ]]; then
    server_pub="$(wg pubkey < /etc/wireguard/appliance.key 2>/dev/null || true)"
  fi
  [[ -n $server_pub ]] || return 0
  client_addr="$(vpn_client_address "$server_conf" || true)"
  if [[ -z $client_addr ]]; then
    log 'WARNING: could not derive the client tunnel address; skipping the Windows client config.'
    return 0
  fi
  vpn_net_local="$(python3 - "$client_addr" <<'PY'
import ipaddress, sys
print(ipaddress.ip_interface(sys.argv[1]).network)
PY
)"
  endpoint="${VPN_ENDPOINT:-}"
  if [[ -z $endpoint ]]; then
    wan_ip="$(ip -4 -o addr show dev "$WAN_IF" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1)"
    if [[ -n $wan_ip ]]; then endpoint="$wan_ip:$vpn_port"; fi
  fi
  {
    printf '[Interface]\n'
    printf 'PrivateKey = %s\n' "$client_priv"
    printf 'Address = %s\n' "$client_addr"
    printf 'DNS = %s\n' "$DNS_ADDRESS"
    printf '\n[Peer]\n'
    printf 'PublicKey = %s\n' "$server_pub"
    if [[ -n $endpoint ]]; then
      printf 'Endpoint = %s\n' "$endpoint"
    fi
    printf 'AllowedIPs = %s, %s\n' "$vpn_net_local" "$LAN_SUBNET"
    printf 'PersistentKeepalive = 25\n'
  } > /etc/wireguard/wg0-client.conf
  chmod 0600 /etc/wireguard/wg0-client.conf
}

# vpn/wg0.conf is a sanitized template: its PrivateKey is [REDACTED] and must
# never be committed with a real secret. Fill in this endpoint's own key, which
# is generated locally, stored 0600 and never echoed to the log.
vpn_ready=0
vpn_port=51820
vpn_conf=''
if ((ENABLE_VPN)); then
  install -m 0600 "$REPO_ROOT/vpn/wg0.conf" "$tmpdir/wg0.conf"
  # A checkout made on Windows (autocrlf) yields CRLF, and WireGuard keeps the
  # CR as part of key values; normalise before filling secrets in.
  sed -i 's/\r$//' "$tmpdir/wg0.conf"
  fill_vpn_placeholders "$tmpdir/wg0.conf"
  # Re-runs keep an operator-filled /etc/wireguard/wg0.conf, so remember which
  # file ends up installed: the NAT rule below must match that config, not the
  # template staged in $tmpdir.
  if [[ -e /etc/wireguard/wg0.conf ]]; then
    vpn_conf=/etc/wireguard/wg0.conf
  else
    vpn_conf="$tmpdir/wg0.conf"
  fi
fi
# A later re-run that omits --vpn still rewrites /etc/ufw/before.rules below.
# Keep the tunnel's NAT rule for as long as a tunnel config exists, otherwise an
# active wg0 silently loses internet egress; a stale rule for an unused subnet
# matches no traffic and is harmless.
if [[ -z $vpn_conf && -e /etc/wireguard/wg0.conf ]]; then
  vpn_conf=/etc/wireguard/wg0.conf
fi
# Derive the tunnel's IPv4 subnet from the config that will actually be used.
# It feeds both the NAT masquerade below and BIND's allow lists: a Windows
# client points its DNS at the appliance, so queries sourced from the tunnel
# must be allowed to resolve and recurse or the client silently loses names.
vpn_net=''
if [[ -n $vpn_conf ]]; then
  vpn_net="$(python3 - "$vpn_conf" <<'PY'
import ipaddress, re, sys
try:
    text = open(sys.argv[1]).read()
except OSError:
    raise SystemExit(0)
for value in re.findall(r'^\s*Address\s*=\s*(.+)$', text, re.M):
    for item in value.split(','):
        try:
            net = ipaddress.ip_interface(item.strip()).network
        except ValueError:
            continue
        if net.version == 4:
            print(net)
            raise SystemExit(0)
PY
)"
fi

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
    allow-query { localhost; $LAN_SUBNET${vpn_net:+; $vpn_net}; };
    recursion yes;
    allow-recursion { localhost; $LAN_SUBNET${vpn_net:+; $vpn_net}; };
    allow-query-cache { localhost; $LAN_SUBNET${vpn_net:+; $vpn_net}; };
    forwarders { 1.1.1.1; 8.8.8.8; };
};
BIND

sed -i -E 's/"interfaces"[[:space:]]*:[[:space:]]*\[[^]]*\]/"interfaces": [ "'"$LAN_IF"'" ]/' "$tmpdir/kea-dhcp4.conf"
# Use '|' as the delimiter: LAN_SUBNET is a CIDR and contains '/'.
sed -i -E 's|"subnet"[[:space:]]*:[[:space:]]*"[^"]+"|"subnet": "'"$LAN_SUBNET"'"|' "$tmpdir/kea-dhcp4.conf"
sed -i -E 's/"pool"[[:space:]]*:[[:space:]]*"[^"]+"/"pool": "'"$POOL_START"' - '"$POOL_END"'"/' "$tmpdir/kea-dhcp4.conf"
# Use one appliance DNS address and the actual DNS search suffix for clients.
sed -i 's/10\.115\.0\.250, 1\.1\.1\.1/'"$DNS_ADDRESS"'/g; s/10\.115\.0\.250/'"$DNS_ADDRESS"'/g' "$tmpdir/kea-dhcp4.conf"
sed -i -E '/"code"[[:space:]]*:[[:space:]]*15,/,/}/ s/"data"[[:space:]]*:[[:space:]]*"[^"]*"/"data": "innovate.lab"/' "$tmpdir/kea-dhcp4.conf"
sed -i -E "s#-s[[:space:]]+[0-9.]+/[0-9]+[[:space:]]+-o[[:space:]]+[[:alnum:]_.:-]+#-s $LAN_SUBNET -o $WAN_IF#" "$tmpdir/before.rules"
# A client with AllowedIPs = 0.0.0.0/0 egresses with its tunnel source address,
# which upstream routers drop. Masquerade the VPN subnet toward the WAN exactly
# like the LAN subnet; vpn_net was derived above from the config that will
# actually be installed, so an operator-adjusted Address cannot drift from this
# rule. Injected before COMMIT (the marker line sits after it) while this file
# is still just the repository fragment, i.e. exactly once per run before the
# merge below.
if [[ -n $vpn_net ]]; then
  sed -i "/^COMMIT\$/i -A POSTROUTING -s $vpn_net -o $WAN_IF -j MASQUERADE" "$tmpdir/before.rules"
fi
# UFW's before.rules also carries the *filter chains and rules the firewall depends
# on (loopback, established/related, ICMP, ufw-not-local), so merge our NAT block
# into it instead of overwriting the file with a *nat-only fragment.
ufw_base="$tmpdir/before.rules.base"
# cp -L (not -a): /usr/share/ufw/before.rules is a symlink and must be dereferenced.
if [[ -s /etc/ufw/before.rules ]] && grep -q '^[[:space:]]*\*filter[[:space:]]*$' /etc/ufw/before.rules; then
  cp -L /etc/ufw/before.rules "$ufw_base"
elif [[ -s /usr/share/ufw/before.rules ]]; then
  log 'Existing /etc/ufw/before.rules has no *filter table; using the packaged UFW default.'
  cp -L /usr/share/ufw/before.rules "$ufw_base"
else
  die 'No UFW before.rules containing a *filter table was found to merge into.'
fi
# Drop any previously deployed block so re-runs stay idempotent.
sed -i '/^# BEGIN network-appliance NAT$/,/^# END network-appliance NAT$/d' "$ufw_base"
cat "$tmpdir/before.rules" "$ufw_base" > "$tmpdir/before.rules.merged"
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

# --- Phase 2: file services, directory, observability and TLS ----------------
# Every secret below is minted on this host with openssl and written straight
# to a root-only file: nothing is read from the repository, echoed to the log,
# or safe to commit.

# $1 -> that many random alphanumeric characters.
random_secret() {
  local n="$1" raw
  raw="$(openssl rand -base64 $((n + 24)) | tr -dc 'A-Za-z0-9')"
  raw="${raw:0:n}"
  ((${#raw} == n)) || die 'Could not generate a random secret.'
  printf '%s' "$raw"
}

# The directory side is local: alice and the engineers group live in
# /etc/passwd and /etc/group and are served to NSS by SSSD. No LDAP endpoint
# is configured, so the lab stays self-contained (storage/sssd.conF remains a
# template for a real directory server).
ensure_directory_accounts() {
  getent group engineers >/dev/null || groupadd engineers
  if ! getent passwd alice >/dev/null; then
    useradd --create-home --shell /bin/bash alice
    log 'Created the local directory account alice.'
  fi
  usermod -aG engineers alice
}

# Provision alice's SMB password once, then keep the stored copy and Samba's
# database in step on re-runs. The password lives in a root-only file and is
# never printed.
ensure_samba_credentials() {
  local cred=/etc/samba/alice-smb-password pass
  if [[ -s $cred ]]; then
    pass="$(< "$cred")"
  else
    pass="$(random_secret 20)"
    printf '%s\n' "$pass" > "$cred"
    chmod 0600 "$cred"
    log 'Generated a Samba password for alice (stored in /etc/samba/alice-smb-password, mode 0600).'
  fi
  [[ -n $pass ]] || die 'The stored Samba password for alice is empty.'
  # smbpasswd reads the secret once for an existing account and twice for a
  # new one; supplying it twice satisfies both without prompting.
  printf '%s\n%s\n' "$pass" "$pass" | smbpasswd -a -s alice >/dev/null
}

# Register the sss module *after* files in nsswitch.conf, so a stopped or
# broken sssd can never break local lookups (root's own included).
nss_add_sss() {
  local svc
  for svc in passwd group; do
    if grep -qE "^${svc}:[[:space:]]*.*[[:space:]]sss([[:space:]]|$)" /etc/nsswitch.conf; then
      continue
    fi
    if grep -qE "^${svc}:[[:space:]]*files" /etc/nsswitch.conf; then
      sed -i -E "s|^(${svc}:[[:space:]]*files)|\1 sss|" /etc/nsswitch.conf
    else
      log "WARNING: could not add sss to the ${svc} line of /etc/nsswitch.conf."
    fi
  done
}

# Self-signed certificate for the appliance's HTTPS vhost. Regenerated only
# when it is missing or no longer covers the current addresses, so re-runs do
# not invalidate a certificate clients have already accepted.
ensure_tls_cert() {
  local cert=/etc/ssl/certs/innovate.lab.pem key=/etc/ssl/private/innovate.lab.key
  local wan_ip='' need=0
  wan_ip="$(ip -4 -o addr show dev "$WAN_IF" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1)"
  if [[ -s $cert && -s $key ]]; then
    openssl x509 -checkhost web.innovate.lab -in "$cert" >/dev/null 2>&1 || need=1
    openssl x509 -checkhost app.innovate.lab -in "$cert" >/dev/null 2>&1 || need=1
    openssl x509 -checkip "$DNS_ADDRESS" -in "$cert" >/dev/null 2>&1 || need=1
  fi
  if ((need)) || [[ ! -s $cert || ! -s $key ]]; then
    log 'Generating the self-signed TLS certificate for web.innovate.lab.'
    openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 825 \
      -keyout "$key" -out "$cert" \
      -subj "/O=OSYS3030 Lab/CN=web.innovate.lab" \
      -addext "subjectAltName=DNS:innovate.lab,DNS:web.innovate.lab,DNS:app.innovate.lab,DNS:ns1.innovate.lab,DNS:${HOSTNAME:-appliance},IP:127.0.0.1,IP:$DNS_ADDRESS${wan_ip:+,IP:$wan_ip}" \
      >/dev/null 2>&1 || die 'Could not generate the TLS certificate.'
    chmod 0600 "$key"
    chmod 0644 "$cert"
  fi
}

# Samba: the repository's smb.conf, normalised for a Windows checkout.
install -m 0644 "$REPO_ROOT/storage/smb.conf" "$tmpdir/smb.conf"
sed -i 's/\r$//' "$tmpdir/smb.conf"

# SSSD serving the local passwd/group files through NSS. The proxy provider
# reads passwd/group directly; authentication stays with the local
# passwd/shadow pair and Samba, so no PAM target is configured.
cat > "$tmpdir/sssd.conf" <<'SSSD'
[sssd]
services = nss
domains = local

[domain/local]
id_provider = proxy
proxy_lib_name = files
auth_provider = none
access_provider = permit
enumerate = true
min_id = 0
max_id = 60000
SSSD

# SNMPv3 authPriv. Credentials are generated here, stored only in
# /etc/snmp/snmpd.conf (0640 root:snmp) and never logged.
snmp_staged=0
if [[ -s /etc/snmp/snmpd.conf ]] && grep -qE '^[[:space:]]*createUser[[:space:]]' /etc/snmp/snmpd.conf; then
  log 'Keeping the existing /etc/snmp/snmpd.conf (SNMPv3 credentials already provisioned).'
else
  snmp_user='snmpadmin'
  snmp_auth="$(random_secret 20)"
  snmp_priv="$(random_secret 20)"
  cat > "$tmpdir/snmpd.conf" <<EOF
# Generated by scripts/deploy_appliance.sh. Read-only SNMPv3 (authPriv) access
# for the management station; the credentials in this file are local secrets.
agentAddress udp:161

createUser $snmp_user SHA-256 $snmp_auth AES-256 $snmp_priv
rouser $snmp_user priv

sysLocation  OSYS3030 lab appliance
sysContact   admin@innovate.lab
EOF
  snmp_staged=1
  log 'Generated SNMPv3 authPriv credentials in /etc/snmp/snmpd.conf (0640 root:snmp).'
fi

# rsyslog: accept remote logs on TCP/UDP 514. The writer is scoped to a
# ruleset used only by those listeners, so local logging is untouched.
cat > "$tmpdir/90-network-appliance-collector.conf" <<'RSYSLOG'
module(load="imtcp")
module(load="imudp")

template(name="RemoteLogs" type="string" string="/var/log/remote/%FROMHOST%/%PROGRAMNAME%.log")

ruleset(name="remote_logs") {
    action(type="omfile" dynaFile="RemoteLogs" createDirs="on")
}

input(type="imtcp" port="514" ruleset="remote_logs")
input(type="imudp" port="514" ruleset="remote_logs")
RSYSLOG

# nginx: terminate TLS for the appliance vhosts with the locally minted
# certificate written by ensure_tls_cert.
cat > "$tmpdir/innovate-lab-ssl.conf" <<NGINX
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name web.innovate.lab app.innovate.lab ns1.innovate.lab;

    ssl_certificate     /etc/ssl/certs/innovate.lab.pem;
    ssl_certificate_key /etc/ssl/private/innovate.lab.key;
    ssl_protocols TLSv1.2 TLSv1.3;

    root /var/www/web.innovate.lab/html;
    index index.html index.htm;

    access_log /var/log/nginx/ssl_access.log;
    error_log  /var/log/nginx/ssl_error.log;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
NGINX

install -o root -g root -m 0600 "$tmpdir/sshd_config" /etc/ssh/sshd_config
install -o root -g root -m 0600 "$tmpdir/00-network-appliance.conf" "$SSH_DROPIN"
install -o root -g bind -m 0640 "$tmpdir/named.conf.options" /etc/bind/named.conf.options
install -o root -g bind -m 0640 "$tmpdir/named.conf.local" /etc/bind/named.conf.local
install -o bind -g bind -m 0640 "$tmpdir/db.innovate.lab" /etc/bind/db.innovate.lab
install -o root -g "$kea_group" -m 0640 "$tmpdir/kea-dhcp4.conf" /etc/kea/kea-dhcp4.conf
install -o root -g root -m 0640 "$tmpdir/before.rules.merged" /etc/ufw/before.rules
install -o root -g root -m 0600 "$tmpdir/99-network-appliance-lan.yaml" "$NETPLAN_FILE"
install -o root -g root -m 0644 "$tmpdir/web.innovate.lab" /etc/nginx/sites-available/web.innovate.lab
install -o root -g root -m 0644 "$tmpdir/app.innovate.lab" /etc/nginx/sites-available/app.innovate.lab
ln -sfn /etc/nginx/sites-available/web.innovate.lab /etc/nginx/sites-enabled/web.innovate.lab
ln -sfn /etc/nginx/sites-available/app.innovate.lab /etc/nginx/sites-enabled/app.innovate.lab

# Phase 2 configuration.
install -o root -g root -m 0644 "$tmpdir/smb.conf" /etc/samba/smb.conf
install -o root -g root -m 0600 "$tmpdir/sssd.conf" /etc/sssd/sssd.conf
if ((snmp_staged)); then
  # The secret-bearing file is only readable by root and the snmp group.
  snmp_group='root'
  getent group Debian-snmp >/dev/null && snmp_group='Debian-snmp'
  install -o root -g "$snmp_group" -m 0640 "$tmpdir/snmpd.conf" /etc/snmp/snmpd.conf
fi
install -o root -g root -m 0644 "$tmpdir/90-network-appliance-collector.conf" /etc/rsyslog.d/90-network-appliance-collector.conf
install -o root -g root -m 0644 "$tmpdir/innovate-lab-ssl.conf" /etc/nginx/sites-available/innovate-lab-ssl.conf
ln -sfn /etc/nginx/sites-available/innovate-lab-ssl.conf /etc/nginx/sites-enabled/innovate-lab-ssl.conf

if ((ENABLE_VPN)); then
  if [[ -e /etc/wireguard/wg0.conf ]]; then
    if grep -q '\[REDACTED\]' /etc/wireguard/wg0.conf; then
      # A config still carrying placeholders was never usable; fill it in place
      # so a re-run upgrades it to a working tunnel without losing any other
      # operator edits (Address, ListenPort, extra peers).
      log 'Filling [REDACTED] placeholders in the existing /etc/wireguard/wg0.conf.'
      fill_vpn_placeholders /etc/wireguard/wg0.conf
    else
      # A re-run must not clobber a config the operator has already filled in.
      log 'Keeping the existing /etc/wireguard/wg0.conf (it contains local secrets).'
    fi
  else
    install -o root -g root -m 0600 "$tmpdir/wg0.conf" /etc/wireguard/wg0.conf
  fi
  chmod 0600 /etc/wireguard/wg0.conf
  # Anything still redacted is not a usable tunnel: install it, but do not start it.
  if grep -q '\[REDACTED\]' /etc/wireguard/wg0.conf; then
    vpn_ready=0
  else
    vpn_ready=1
  fi
  vpn_port="$(sed -nE 's/^[[:space:]]*ListenPort[[:space:]]*=[[:space:]]*([0-9]+).*/\1/p' /etc/wireguard/wg0.conf | head -n 1)"
  if ! [[ $vpn_port =~ ^[0-9]+$ ]] || ((vpn_port < 1 || vpn_port > 65535)); then
    vpn_port=51820
  fi
fi

# Add (or refresh) a UUID-based fstab entry and mount it. Re-runs must not
# stack duplicate lines or remount an already-mounted filesystem.
ensure_mount() {
  local dev="$1" mnt="$2" uuid
  uuid="$(blkid -s UUID -o value "$dev")"
  [[ -n $uuid ]] || die "The filesystem on $dev has no UUID."
  if grep -qE "[[:space:]]${mnt}[[:space:]]" /etc/fstab; then
    sed -i -E "s|^UUID=[^[:space:]]+[[:space:]]+${mnt}[[:space:]].*|UUID=${uuid}\t${mnt}\text4\tdefaults\t0\t2|" /etc/fstab
  else
    printf 'UUID=%s\t%s\text4\tdefaults\t0\t2\n' "$uuid" "$mnt" >> /etc/fstab
  fi
  if ! mountpoint -q "$mnt"; then
    mount "$mnt" || die "Could not mount $mnt."
  fi
  mountpoint -q "$mnt" || die "$mnt is not mounted."
}

# Execute the storage plan decided above: volume group, logical volumes,
# filesystems, fstab entries and mounts. Every step is skipped when it already
# holds, so a re-run neither reformats nor stacks fstab lines.
provision_storage() {
  local vg=$STORAGE_VG
  local pub_lv="/dev/$vg/lv_public" eng_lv="/dev/$vg/lv_engineering"
  local img=/var/lib/network-appliance/storage.img

  case $STORAGE_STRATEGY in
    existing) ;;
    disk)
      log "Storage: initialising $STORAGE_PV as volume group $vg."
      pvcreate -ff -y "$STORAGE_PV"
      vgcreate "$vg" "$STORAGE_PV"
      ;;
    loop)
      log "Storage: creating the ${LVM_LOOP_SIZE} loop-backed image $img."
      install -d -o root -g root -m 0700 "$(dirname "$img")"
      if [[ ! -e $img ]]; then
        truncate -s "$LVM_LOOP_SIZE" "$img"
      fi
      # LVM needs a block device; pvcreate does not accept a plain file here.
      local loop_dev
      loop_dev="$(losetup -j "$img" 2>/dev/null | cut -d: -f1 | head -n 1)"
      [[ -n $loop_dev ]] || loop_dev="$(losetup --find --show "$img")"
      [[ -b $loop_dev ]] || die "Could not attach a loop device to $img."
      pvcreate -ff -y "$loop_dev"
      vgcreate "$vg" "$loop_dev"
      # fstab mounts the LVs at boot, so re-attach the image and activate the
      # group before local-fs is mounted; otherwise the shares fail to mount.
      cat > /etc/systemd/system/network-appliance-storage.service <<UNIT
[Unit]
Description=Re-attach the loop-backed storage volume group
DefaultDependencies=no
After=systemd-udevd.service
Before=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'dev=\$(losetup -j $img | cut -d: -f1 | head -n 1); [ -n "\$dev" ] || dev=\$(losetup --find --show $img); vgchange --activate y $vg'

[Install]
WantedBy=local-fs.target
UNIT
      systemctl daemon-reload
      systemctl enable network-appliance-storage.service >/dev/null
      ;;
    *) die "Unknown storage strategy: $STORAGE_STRATEGY" ;;
  esac
  vgs "$vg" >/dev/null 2>&1 || die "Volume group $vg is not available after provisioning."

  # A tenth of the group for the public share, everything left for engineering.
  if ! lvs "$pub_lv" >/dev/null 2>&1; then
    lvcreate -l '10%VG' -n lv_public "$vg"
  fi
  if ! lvs "$eng_lv" >/dev/null 2>&1; then
    lvcreate -l '100%FREE' -n lv_engineering "$vg"
  fi

  local lv
  for lv in "$pub_lv" "$eng_lv"; do
    [[ -b $lv ]] || die "Expected logical volume $lv is missing."
    if [[ -z $(blkid -s TYPE -o value "$lv" 2>/dev/null) ]]; then
      mkfs.ext4 -F -L "${lv##*/}" "$lv" >/dev/null
    fi
  done

  install -d -o root -g root -m 0755 /srv/storage /srv/storage/public /srv/storage/engineering
  ensure_mount "$pub_lv" /srv/storage/public
  ensure_mount "$eng_lv" /srv/storage/engineering
  # The mount replaces the directories' ownership, so set it afterwards:
  # engineering is group-writable for @engineers and public is guest-writable,
  # exactly as storage/smb.conf declares.
  chown root:engineers /srv/storage/engineering
  chmod 0775 /srv/storage/engineering
  chown root:root /srv/storage/public
  chmod 0777 /srv/storage/public
}

# Phase 2 execution. Order matters: alice and the engineers group must exist
# before the shares are chown'ed, and sssd.conf must be installed before
# nsswitch.conf starts consulting the sss module.
ensure_directory_accounts
ensure_samba_credentials
provision_storage
ensure_tls_cert
nss_add_sss

cat > /etc/sysctl.d/99-appliance-forwarding.conf <<SYSCTL
net.ipv4.ip_forward=1
SYSCTL
chown root:root /etc/sysctl.d/99-appliance-forwarding.conf
chmod 0644 /etc/sysctl.d/99-appliance-forwarding.conf

log 'Validating Netplan, SSH, BIND, Kea, firewall, and Nginx configurations.'
# netplan writes /run/systemd/network/*.network as root:systemd-network mode 0640,
# but systemd-networkd runs as User=systemd-network and cannot read a stricter
# mode. The umask 077 set above (for backup privacy) would make netplan's output
# 0600, so networkd gets EACCES, falls back to the initramfs DHCP config and the
# LAN address is silently never applied. Scope a permissive umask to netplan only.
( umask 0022; netplan generate )
/usr/sbin/sshd -t -f /etc/ssh/sshd_config
/usr/sbin/sshd -t
named-checkconf -z
named-checkzone innovate.lab /etc/bind/db.innovate.lab
kea-dhcp4 -t /etc/kea/kea-dhcp4.conf
iptables-restore --test < /etc/ufw/before.rules
nginx -t
# Phase 2 syntax checks, run against the files that were just installed.
testparm -s /etc/samba/smb.conf >/dev/null
sssctl config-check
# Validates the merged /etc/rsyslog.conf including the collector drop-in.
rsyslogd -N1 >/dev/null
if ((snmp_staged)); then
  # snmpd has no offline config checker, so start a throwaway instance on a
  # spare loopback port: it either keeps running (config accepted) or exits.
  snmpd_check="$tmpdir/snmpd-check.conf"
  sed -E 's/^agentAddress[[:space:]]+udp:161/agentAddress udp:127.0.0.1:1161/' "$tmpdir/snmpd.conf" > "$snmpd_check"
  check_rc=0
  timeout 3 snmpd -f -Lo -C -c "$snmpd_check" >/dev/null 2>&1 || check_rc=$?
  if ((check_rc != 124)); then
    die 'SNMP configuration was rejected by snmpd (run: snmpd -f -Lo -C -c /etc/snmp/snmpd.conf).'
  fi
fi
if ((ENABLE_VPN)) && ((vpn_ready)); then
  # Syntax-checks the installed tunnel config before anything depends on it.
  wg-quick strip wg0 >/dev/null
fi

# Same umask scoping as netplan generate above: apply regenerates the same files.
( umask 0022; netplan apply )
sysctl --system >/dev/null

# netplan apply can return before networkd finishes configuring the LAN device.
# Confirm the address is really in place so a silent failure is not mistaken for
# a successful deployment (and so services do not bind to a missing address).
lan_ip="${LAN_ADDRESS%/*}"
lan_ready=0
for ((i = 0; i < 30; i++)); do
  if ip -4 -o addr show dev "$LAN_IF" 2>/dev/null | grep -qF " inet $lan_ip/"; then
    lan_ready=1
    break
  fi
  sleep 1
done
((lan_ready)) || die "LAN address $lan_ip was not applied to $LAN_IF by netplan."
log "LAN address $lan_ip is configured on $LAN_IF."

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
ufw allow in on "$LAN_IF" to any port 443 proto tcp comment 'Nginx HTTPS'
ufw allow in on "$LAN_IF" to any port 445 proto tcp comment 'Samba SMB'
ufw allow in on "$LAN_IF" to any port 161 proto udp comment 'SNMP monitoring'
ufw allow in on "$LAN_IF" to any port 514 proto tcp comment 'Syslog collector TCP'
ufw allow in on "$LAN_IF" to any port 514 proto udp comment 'Syslog collector UDP'
if ((ENABLE_VPN)); then
  # Listener on the WAN side plus traffic arriving from the tunnel. The LAN
  # rule matters for clients behind the appliance: a LAN host dialling the
  # appliance's WAN address has its packets delivered locally and they arrive
  # on the LAN interface, so a WAN-only rule would drop them before wg0.
  ufw allow in on "$WAN_IF" to any port "$vpn_port" proto udp comment 'WireGuard VPN'
  ufw allow in on "$LAN_IF" to any port "$vpn_port" proto udp comment 'WireGuard VPN (LAN clients)'
  ufw allow in on wg0 comment 'WireGuard tunnel'
fi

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
# These daemons were possibly started by the package install with the
# distribution defaults, before this run replaced their configuration. Enabling
# alone would leave the old config loaded, so restart them explicitly: smbd to
# publish the new shares, sssd to pick up the local-proxy domain, snmpd to
# accept the freshly generated SNMPv3 user.
systemctl enable smbd sssd snmpd rsyslog >/dev/null 2>&1
systemctl restart smbd
systemctl restart sssd
# Unconditional: an earlier run may have staged the SNMPv3 user while snmpd
# was still running the package default, and a restart is harmless otherwise.
systemctl restart snmpd
# A restart (not a reload) so the imtcp/imudp listeners are opened.
systemctl restart rsyslog
if ((ENABLE_VPN)) && ((vpn_ready)); then
  systemctl enable wg-quick@wg0
  # Do not fail the whole deploy over the tunnel: the rest of the appliance is
  # already configured and reachable at this point.
  if ! systemctl restart wg-quick@wg0; then
    log 'WARNING: wg-quick@wg0 did not start; run: journalctl -u wg-quick@wg0 --no-pager'
  fi
fi
ufw --force enable
# `ufw enable` is a no-op when the firewall is already active, so reload to make
# sure a re-run picks up the merged before.rules and any changed allow rules.
# UFW re-applies before.rules without flushing the nat table, which would stack
# another identical MASQUERADE on every run; UFW itself adds nothing to
# POSTROUTING, so clear that chain first to keep re-runs idempotent.
iptables -t nat -F POSTROUTING
ufw --force reload

log 'Deployment complete; UFW is enabled.'
log "LAN: $LAN_ADDRESS on $LAN_IF; DHCP pool: $POOL_START-$POOL_END"
log "SSH: TCP/$SSH_PORT on $WAN_IF; source: $SSH_ALLOWED_FROM"
log "DNS ns1.innovate.lab: $DNS_ADDRESS; web ports: TCP/80, TCP/8080 and TCP/443"
log "HTTPS: https://web.innovate.lab/ with a self-signed certificate (/etc/ssl/certs/innovate.lab.pem)"
log "Storage: /srv/storage/public and /srv/storage/engineering on volume group $STORAGE_VG ($STORAGE_STRATEGY)"
log "Samba: TCP/445, shares [Public] and [Engineering] (@engineers); alice's password is in /etc/samba/alice-smb-password (0600)"
log 'Directory: SSSD answers NSS from the local accounts; alice is a member of engineers.'
log 'SNMP: UDP/161, SNMPv3 authPriv user snmpadmin; credentials are in /etc/snmp/snmpd.conf (0640 root:snmp)'
log 'Syslog: collector on TCP+UDP/514, remote files under /var/log/remote/'
if ((ENABLE_VPN)); then
  write_windows_client_conf
  vpn_pub=''
  if [[ -s /etc/wireguard/appliance.key ]]; then
    vpn_pub="$(wg pubkey < /etc/wireguard/appliance.key 2>/dev/null || true)"
  fi
  if [[ -n $vpn_pub ]]; then
    log "VPN endpoint public key (register it on the peer): $vpn_pub"
  fi
  if ((vpn_ready)); then
    log "VPN: wg0 is up and listening on UDP/$vpn_port."
  else
    log 'VPN: /etc/wireguard/wg0.conf still contains [REDACTED] placeholders; set the peer, then run:'
    log '  systemctl enable --now wg-quick@wg0 && wg show'
  fi
  if [[ -s /etc/wireguard/wg0-client.conf ]]; then
    log 'VPN: Windows client config written to /etc/wireguard/wg0-client.conf (0600; contains the client private key).'
    log '  Retrieve it with: sudo cat /etc/wireguard/wg0-client.conf'
    log '  On Windows: save it as wg0.conf, then import it in the WireGuard app.'
  elif ((vpn_ready)); then
    log 'VPN: no Windows client config was written; wg0.conf pairs a peer this script does not manage.'
  fi
fi
log "Backup: $backup_dir"
log 'Run sudo scripts/verify_appliance.sh'
