# Web services

Nginx server-block examples and operational notes for reverse proxying and TLS.

## Deployment notes

- Copy a reviewed server block into `/etc/nginx/sites-available/` and enable it using your distribution's normal mechanism.
- Replace all example hostnames and upstream addresses with values for your environment.
- Obtain and renew certificates using your chosen certificate-management process. The TLS paths below are placeholders; do not commit private keys or certificates.
- Validate configuration with `nginx -t` before reloading Nginx.
- Keep TLS protocol and cipher settings aligned with current organizational policy and supported clients.
