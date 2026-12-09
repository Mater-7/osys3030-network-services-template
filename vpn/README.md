# WireGuard VPN Guide

[`wg0.conf`](./wg0.conf) is a sanitized template. It contains a redacted private key and must not be committed with real secrets.

## 1. Generate endpoint credentials

On the appliance or VPN endpoint:

```bash
sudo apt update
sudo apt install -y wireguard
wg genkey | sudo tee /etc/wireguard/appliance.key >/dev/null
sudo chmod 0600 /etc/wireguard/appliance.key
sudo cat /etc/wireguard/appliance.key | wg pubkey
```

Never expose the private key in shell history, repository files, logs, or support screenshots.

## 2. Prepare the interface

- Replace `Address` with the VPN endpoint address and prefix.
- Replace `ListenPort` if the default UDP port is unsuitable.
- Replace the peer public key, endpoint, allowed IPs, and persistent keepalive values.
- Set `Table = off` only if you are implementing policy routing deliberately.
- Restrict key access to `root:root` with mode `0600`.

Example deployment:

```bash
sudo install -d -o root -g root -m 0700 /etc/wireguard
sudo install -o root -g root -m 0600 wg0.conf /etc/wireguard/wg0.conf
sudo wg-quick strip wg0 >/tmp/wg0.normalized.conf
sudo wg-quick up wg0
sudo systemctl enable wg-quick@wg0
```

## 3. Firewall and routing

Add only the required UDP listener and forwarded destinations:

```bash
sudo ufw allow in on ens33 to any port 51820 proto udp comment 'WireGuard VPN'
sudo ufw allow in on wg0
sudo sysctl -w net.ipv4.ip_forward=1
```

If VPN clients access the LAN through this appliance, define route and forwarding rules specifically for the VPN subnet. The address, interface, and peer values must match the reviewed network design.

## 4. Verification

```bash
sudo wg show
sudo wg-quick down wg0
sudo wg-quick up wg0
sudo journalctl -u wg-quick@wg0 --no-pager -n 50
```

Test from an authorized client:

```bash
ping -c 3 <VPN_PEER_ADDRESS>
ping -c 3 10.115.0.250
```
