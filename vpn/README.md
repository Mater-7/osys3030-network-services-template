# WireGuard notes

`wg0.conf.example` is a sanitized template. The private key is explicitly redacted; never put a real private key, preshared key, or other secret in version control.

## Deployment

- Generate and install keys on the endpoint using the system's WireGuard tooling; store private keys with permissions restricted to root (for example, mode `0600`).
- Replace example addresses, peer public keys, and allowed IP ranges with the planned VPN topology.
- Review routing, firewall rules, and any forwarding/NAT requirements for your environment before bringing up the interface.
- Validate peer configuration and connectivity using your approved operational process.
