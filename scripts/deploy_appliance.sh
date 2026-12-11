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

Deploys SSH, BIND9, Kea DHCPv4, Nginx web vhosts, and UFW/NAT configuration.
Environment overrides: WAN_IF, LAN_IF, LAN_SUBNET, LAN_ADDRESS, SSH_PORT,
SSH_ALLOWED_FROM (default: any source on WAN; preferably set a management CIDR),
VPN_ENDPOINT (default: the WAN IPv4 address plus the tunnel's UDP port).
Storage/LVM, SSSD and observability examples are not enabled because they
require environment-specific credentials, devices, secrets or policy review.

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
  dhcp/kea-dhcp4.conf fw/before.rules web/web.innovate.lab web/app.innovate.lab; do
  [[ -s "$REPO_ROOT/$path" ]] || die "Required configuration is missing or empty: $REPO_ROOT/$path"
done
if ((ENABLE_VPN)); then
  [[ -s "$REPO_ROOT/vpn/wg0.conf" ]] || die "Required configuration is missing or empty: $REPO_ROOT/vpn/wg0.conf"
fi
[[ -d "/sys/class/net/$WAN_IF" && -d "/sys/class/net/$LAN_IF" ]] || die "Expected interfaces '$WAN_IF' and '$LAN_IF' must exist."

cat <<WARNING
This installs/replaces SSH, BIND9, Kea DHCPv4, Nginx vhosts, and UFW/NAT settings.
Keep console/out-of-band access available. SSH TCP/$SSH_PORT on $WAN_IF, source: $SSH_ALLOWED_FROM.
LAN: $LAN_ADDRESS on $LAN_IF; subnet: $LAN_SUBNET; DHCP pool: $POOL_START-$POOL_END.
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
  /etc/nginx/sites-available/web.innovate.lab /etc/nginx/sites-available/app.innovate.lab; do
  backup_file "$target"
done

log 'Installing required packages.'
export DEBIAN_FRONTEND=noninteractive
vpn_pkg=()
if ((ENABLE_VPN)); then vpn_pkg=(wireguard-tools); fi
apt-get update
apt-get install -y --no-install-recommends \
  python3 openssh-server bind9 bind9-utils dnsutils kea-dhcp4-server ufw iptables netplan.io nginx \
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
install -d -o root -g root -m 0755 /etc/ssh /etc/ssh/sshd_config.d /etc/ufw /etc/sysctl.d /etc/netplan
install -d -o www-data -g www-data -m 0755 /var/www/web.innovate.lab/html /var/www/app.innovate.lab/html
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
if ((ENABLE_VPN)); then
  # Listener on the WAN side plus traffic arriving from the tunnel.
  ufw allow in on "$WAN_IF" to any port "$vpn_port" proto udp comment 'WireGuard VPN'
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
log "DNS ns1.innovate.lab: $DNS_ADDRESS; web ports: TCP/80 and TCP/8080"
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
