# Security Policy

## Supported versions

| Version | Supported |
| ------- | --------- |
| latest stable release (`main`, tagged) | yes |
| `nightly` builds | best effort, not supported |

## Reporting a vulnerability

Please use GitHub's **private vulnerability reporting**: on the repository
page, choose *Security* -> *Report a vulnerability*. If that is not
available, contact the repository owner through their GitHub profile.

Please do **not** open a public issue for security problems. Include a
description, affected file(s) or endpoint(s), reproduction steps if
possible, and your assessment of the impact. You will get an acknowledgement
within a few days; fixes are shipped with the next nightly and, for serious
issues, a stable release.

## Scope

In scope: the code in this repository - the bridge (`paperledger.py`),
the setup server (`setup_server.py`), the LXC installer and the `update`
command.

Out of scope:

- Vulnerabilities in **Paperless-ngx**, **ezBookkeeping** or
  **SparkyBudget** themselves - report those upstream.
- Your infrastructure (Proxmox VE, LXC, reverse proxies, DNS, firewall
  configuration).
- Attacks that require physical access, a compromised Proxmox host or
  already-leaked API tokens.

## Trust model (what the software does and does not protect)

- API tokens live only in `/opt/paperledger/.env` inside the container
  (chmod 600); the software never prints them into logs and never sends
  them anywhere except to your own Paperless-ngx and ezBookkeeping
  instances.
- The setup page is protected by a login (PBKDF2, rate limited after 5
  failed attempts) and is meant to stay inside your LAN. Serve it over
  HTTPS (self-signed or Proxmox host certificate - the installer offers
  both).
- The bridge accepts webhook calls only with the configured
  `X-Webhook-Token`; booked amounts are anchored to keywords on the
  document text (`AMOUNT_STRICT`), and every booking carries the
  `Paperless` tag for review.
- Updates are downloaded from this GitHub repository via the GitHub
  contents API; the update verifies syntax, creates a backup and rolls
  back automatically if the health check fails.
- The bridge itself is read-only toward Paperless-ngx and only creates
  (never modifies or deletes) data in ezBookkeeping; the setup page
  removes only the 0.01 EUR test booking it created itself.
