# Web Services Guide

This directory contains Nginx examples for the `innovate.lab` appliance hosts.

> **Automated:** [`scripts/deploy_appliance.sh`](../scripts/deploy_appliance.sh)
> installs both vhosts, serves minimal landing pages, and terminates HTTPS on
> TCP 443 with a self-signed certificate for `web.innovate.lab`,
> `app.innovate.lab` and the appliance addresses
> (`/etc/ssl/certs/innovate.lab.pem`, private key in `/etc/ssl/private/`, mode
> 0600, generated on the host). Browsers warn until the certificate is trusted;
> that is expected for a lab.

## 1. Included files

- [`nginx-site.conf.example`](./nginx-site.conf.example): reviewable HTTP/HTTPS server-block template
- [`web.innovate.lab`](./web.innovate.lab): web virtual-host content/example
- [`app.innovate.lab`](./app.innovate.lab): application virtual-host content/example

These files are templates. Replace hostnames, upstream targets, certificate paths, and application paths before production use.

## 2. DNS prerequisites

The appliance zone should contain records pointing to the approved appliance address. For this topology, records may point to `10.115.0.250`, while WAN/DNS results depend on the network design.

```bash
dig @127.0.0.1 web.innovate.lab +short
dig @127.0.0.1 app.innovate.lab +short
```

## 3. Deployment

```bash
sudo apt update
sudo apt install -y nginx
sudo cp nginx-site.conf.example /etc/nginx/sites-available/innovate.lab
sudo ln -s /etc/nginx/sites-available/innovate.lab /etc/nginx/sites-enabled/innovate.lab
sudo nginx -t
sudo systemctl enable --now nginx
```

If the server block is intended to terminate TLS, install the reviewed certificate and private key outside the repository, set secure permissions, and configure certificate renewal.

```bash
sudo openssl dhparam -out /etc/ssl/certs/dhparam.pem 2048
sudo nginx -t
sudo systemctl reload nginx
```

## 4. Firewall

Allow HTTP/HTTPS only on interfaces and sources that require them:

```bash
sudo ufw allow in on ens37 to any port 80 proto tcp comment 'Nginx HTTP'
sudo ufw allow in on ens37 to any port 443 proto tcp comment 'Nginx HTTPS'
```

## 5. Verification

```bash
sudo nginx -t
sudo systemctl status nginx --no-pager
sudo ss -ltn | grep -E ':(80|443) '
curl -I http://127.0.0.1/
curl -I --resolve web.innovate.lab:80:10.115.0.250 http://web.innovate.lab/
```

Review Nginx access/error logs and remove default server blocks that expose unintended services.
