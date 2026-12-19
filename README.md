English | [Deutsch](README_DE.md)

# Paperless-ngx → ezBookkeeping Bridge

A small, self-hosted bridge service that automatically books invoices from
Paperless-ngx into ezBookkeeping. It runs entirely locally in your own
network and requires neither cloud services nor AI models.

```
Mail attachment (PDF)
      |
      v
Paperless-ngx (OCR, tag/document type "invoice")
      |  workflow webhook (Document Added)
      v
Bridge service (this script)
   |  1. load document + OCR text via the Paperless REST API
   |  2. extract amount and date from the OCR text (rules, no LLM)
   |  3. assign a category based on the correspondent
   |  4. create the booking via the ezBookkeeping REST API
      v
ezBookkeeping (expense with tag "Paperless")
```

## Features

- Python standard library only, no pip dependencies (Python ≥ 3.9)
- Idempotent: every Paperless document ID is booked exactly once (SQLite)
- Double safeguard: the document type is checked again on the bridge side
- Conservative: if no amount is found, nothing is booked, only logged
- All automatically created bookings carry a tag (default: "Paperless")
  and a comment referencing the Paperless document

## Preparation

### 1. ezBookkeeping: activate and create the API token

The API token must be created manually before configuring the bridge (or
the LXC installer):

1. Activate the API token function in the server configuration and
   restart ezBookkeeping – without this step the function is missing in
   the web UI:
   - LXC installation: in `/opt/ezbookkeeping/conf/ezbookkeeping.ini`,
     section `[security]`, add the entry `enable_generate_api_token = true`
   - Docker: set the environment variable `EBK_SECURITY_ENABLE_API_TOKEN=true`
2. In the web UI: User Settings → Security → "Generate API Token".
   The token is shown **only once** and must be copied immediately.
   It is later used as `EBK_TOKEN`.
3. Note the ID of the account the expenses should be booked to
   (`EBK_ACCOUNT_ID`). The ID is part of the URL when you open an account
   in the web UI. The LXC installer reads the account list via the API and
   lets you pick the account.

### 2. Paperless-ngx: create an API token

1. As administrator: Settings → API Access → Create Token.
   The token is later used as `PAPERLESS_TOKEN`.

### 3. Create the workflow in Paperless-ngx

Settings → Workflows → New:

- Trigger: Document Added
- Filter: document type = invoice (or your matching type/tag)
- Action: Webhook
  - URL: `http://<bridge-host>:8080/webhook/paperless`
  - Body (JSON):
    ```json
    {
      "event": "document_added",
      "id": "{{ id }}",
      "title": "{{ title }}",
      "correspondent": "{{ correspondent }}",
      "doc_url": "{{ doc_url }}"
    }
    ```
  - Header: `X-Webhook-Token: <your-webhook-token>` (same value as
    `WEBHOOK_TOKEN` in the .env)

Note: since the webhook URL is only called from your internal network, the
bridge service does not need to be publicly reachable; Paperless allows
webhooks to internal addresses by default.

## Configuration

Copy `.env.example` to `.env` and fill in your values:

| Variable | Required | Meaning |
| --- | --- | --- |
| `WEBHOOK_TOKEN` | yes | Secret for the webhook (header `X-Webhook-Token`) |
| `PAPERLESS_URL` | yes | Base URL of the Paperless-ngx instance |
| `PAPERLESS_TOKEN` | yes | Paperless API token |
| `EBK_URL` | yes | Base URL of the ezBookkeeping instance |
| `EBK_TOKEN` | yes | ezBookkeeping API token (Bearer) |
| `EBK_ACCOUNT_ID` | yes | ID of the account expenses are booked to |
| `EBK_DEFAULT_CATEGORY` | no | Category for unmatched correspondents |
| `CATEGORY_MAP` | no | JSON: correspondent keywords → category name (see below) |
| `EBK_TAG_NAME` | no | Tag for automatic bookings (default: `Paperless`; created if missing) |
| `EBK_TIMEZONE` | no | Time zone (default: `Europe/Berlin`) |
| `REQUIRED_DOCUMENT_TYPE` | no | Additional document type check on the bridge side |
| `STATE_DB` | no | Path of the SQLite idempotency database (default: `state.db`) |
| `BRIDGE_HOST` / `BRIDGE_PORT` | no | Listen address (default: `0.0.0.0:8080`) |
| `DRY_RUN` | no | `true`: log only, do not book (for testing) |
| `AMOUNT_STRICT` | no | `true` (default): only keyword-bound amounts; `false`: fall back to the largest currency amount |

Example for `CATEGORY_MAP`:

```json
[{"category": "Electricity", "match": ["Power Co", "Energy"]},
 {"category": "Internet", "match": ["Vodafone", "Telecom"]}]
```

The keywords are matched against correspondent name and document title
(case-insensitive). The category names must exist in ezBookkeeping
(sub-categories are included).

## Operation

### Proxmox LXC (installer script)

`create-bridge-lxc.sh` is run as root on the Proxmox VE host. It creates a
small unprivileged Debian 12 LXC and installs the service fully
automatically:

- all values are requested interactively (URLs, API tokens, account,
  categories) or taken from an existing `.env` via `--env-file`
- optional network scan for Paperless-ngx and ezBookkeeping in the local /24
- account selection (EBK_ACCOUNT_ID) directly via the ezBookkeeping API
- token validation against both APIs during the installation
- step-by-step instructions for creating the ezBookkeeping API token are
  shown before the token prompt (including the server-side prerequisite
  `enable_generate_api_token`); validation errors are specific:
  400/401 = token wrong, 403 = feature disabled server-side, 404 = wrong URL
- fetches the TLS certificate of the ezBookkeeping instance, checks the
  hostname against the SAN and automatically adds an `/etc/hosts` entry
  in the container on mismatch (no code change to the service needed)
- automatic connection test after installation: Paperless read access and
  a test booking of 0.01 EUR to the booking account (the test booking can
  be removed automatically right away)
- installs the service as a systemd unit (`paperless-ebk-bridge`) and
  checks `/healthz` at the end; prints step-by-step instructions for the
  Paperless workflow

```bash
bash create-bridge-lxc.sh                       # interactive
bash create-bridge-lxc.sh --env-file .env      # use an existing .env
bash create-bridge-lxc.sh --env-file .env --state-db state.db
```

Secrets end up exclusively in `/opt/paperless-ebk-bridge/.env` inside the
container (chmod 600); the installer never prints them. Use `--state-db` to
import an existing idempotency database so that already booked documents
are not booked a second time.

### Direct

```bash
python3 paperless_ebk_bridge.py
```

### systemd service (LXC/VM)

```ini
# /etc/systemd/system/paperless-ebk-bridge.service
[Unit]
Description=Paperless-ngx to ezBookkeeping bridge
After=network-online.target

[Service]
WorkingDirectory=/opt/paperless-ebk-bridge
ExecStart=/usr/bin/python3 /opt/paperless-ebk-bridge/paperless_ebk_bridge.py
Restart=on-failure
User=www-data

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now paperless-ebk-bridge
journalctl -u paperless-ebk-bridge -f
```

### Docker

```bash
docker run -d --name paperless-ebk-bridge --restart unless-stopped \
  -p 8080:8080 --env-file .env \
  -v $(pwd)/data:/data \
  python:3.12-slim python3 /app/paperless_ebk_bridge.py
```

(Mount the script into `/app` and set `STATE_DB=/data/state.db`.)

## Testing

```bash
# extraction tests (no server, no configuration needed)
python3 paperless_ebk_bridge.py --selftest

# full flow against simulated APIs (no real systems)
python3 test_bridge.py

# first run against the real systems: log only, do not book
DRY_RUN=true python3 paperless_ebk_bridge.py

# trigger the webhook manually
curl -X POST http://<bridge-host>:8080/webhook/paperless \
  -H "Content-Type: application/json" \
  -H "X-Webhook-Token: <your-webhook-token>" \
  -d '{"event": "document_added", "id": "42", "title": "Test invoice"}'
```

## Recommended practice

1. Start with `DRY_RUN=true` and send some invoices through the pipeline
   until amount and date are recognized reliably.
2. Keep the default `AMOUNT_STRICT=true`. Invoices without a recognized
   amount then deliberately do not end up in your bookkeeping, only in
   the log.
3. Before closing the month, review the bookings with the tag `Paperless`.
   The comment line contains the Paperless document ID and title, so every
   booking can be matched to its document.
4. Extend `CATEGORY_MAP` step by step with your recurring senders.

## Limits and outlook

- Amount extraction is based on OCR text and keywords ("Rechnungsbetrag",
  "Gesamtbetrag", "Total due", ...). Unusually formatted invoices may
  fail; in strict mode nothing is booked then.
- E-invoices (ZUGFeRD/Factur-X) contain the invoice data as structured
  XML. A future extension could parse that XML directly, which would make
  extraction error-free; the matching data can be brought into the
  workflow via custom fields from an e-invoice plugin for Paperless-ngx.
- Deleted Paperless documents are not automatically deleted in
  ezBookkeeping; the booking carries the reference for a manual
  reconciliation.

## License & notices

- **License:** MIT – see `LICENSE`. Use, modification and distribution with
  attribution permitted.
- **AI creation:** all contents were created with the assistance of a
  large language model (Mistral AI) at the direction of the repository
  owner and reviewed by him in a real environment – see `NOTICE`.
- **No automated AI processing:** crawling, ingestion into training data
  or model fine-tuning with these contents is expressly not permitted;
  the license applies to use by natural persons (details: `NOTICE`).
- **No warranty:** provided "as is" without liability; before production
  use run with `DRY_RUN=true` and review bookings regularly (tag
  "Paperless").
- **Not affiliated** with Paperless-ngx or ezBookkeeping; both are
  independent projects of their maintainers.
