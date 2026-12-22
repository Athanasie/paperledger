> **STATUS: BETA (v0.1.0) — IN TESTING.** The core features work, but this
> project is still in beta. The bridge may create wrong, missing or duplicate
> bookings — review the bookings with the tags "paperledger" and their
> source ("paperless"/"mail") before closing the month. No warranty — see `LICENSE` and `NOTICE`.

English | [Deutsch](README_DE.md) | [Changelog](CHANGELOG.md)

# Paperledger

A small, self-hosted service that automatically books invoices and receipts
from document management into your bookkeeping — currently from
Paperless-ngx into ezBookkeeping or SparkyBudget (selectable booking
target). It runs entirely locally in your own network and requires
neither cloud services nor AI models.

**Community:** Join the [Paperledger Discord](https://discord.gg/xyuwy6znat) —
questions, bug reports and everything around the project.

```
Mail inbox (IMAP) ──────────────┐  invoice mails: mail text or PDF
                                |  attachment (also via Paperless)
Paperless-ngx (OCR, tag/        |
document type "invoice")       |
      |  workflow webhook       |
      v                         v
Bridge service (this script)
   |  1. load document + OCR text via the Paperless REST API
   |     or fetch the mail via IMAP
   |  2. extract amount and date from the text (rules, no LLM)
   |  3. assign a category based on the correspondent
   |  4. create the booking (ezBookkeeping REST API and/or
   |     SparkyBudget - per instance and per sender)
      v
ezBookkeeping / SparkyBudget (expense, category per correspondent)
```

## Features

- Python standard library only, no pip dependencies (Python ≥ 3.9)
- Two sources: the Paperless-ngx webhook and a direct mail import
  (IMAP) — either or both; PDF attachments can go to Paperless-ngx
  first (OCR + webhook) or be booked straight from the mail text;
  mails that are ignored stay unread in the mailbox
- Selectable booking target per instance AND per sender: ezBookkeeping,
  SparkyBudget or Firefly III — individually or in parallel
- Idempotent: every Paperless document and every mail is booked exactly
  once (SQLite)
- Double safeguard: the document type is checked again on the bridge side
- Conservative: if no amount is found, nothing is booked, only logged;
  an optional per-booking limit (`MAX_BOOKING_EUR`) rejects implausible
  amounts
- All automatically created bookings carry two tags — the base tag
  (default: "paperledger") plus the source tag ("paperless" or "mail") —
  and a comment referencing the document or mail
- Setup page with e-mail login, optional 2FA (TOTP), multiple accounts
  with fine-grained permissions, backups, automatic updates, a reset
  and an optional periodic info mail (booked invoices, statistics,
  updates, warnings from the log)

## Screenshots

**Login: e-mail + password (optional 2FA); the account is created on the
first visit**
![Login](docs/img/login.png)

**Initial setup: pick the services you use, enter URLs and tokens -
everything is validated live**
![Initial setup](docs/img/setup-initial.png)

**Main page of a configured instance: connection test with a 0.01 EUR
test booking, history and the activity log**
![Main page](docs/img/main-page.png)

**Connection test: Paperless-ngx read access, 0.01 EUR test booking and
the workflow instructions**
![Connection test](docs/img/connection-test.png)

**History: the last bookings made by the bridge**
![History](docs/img/history.png)

**Settings - general: language, appearance, token expiry warning and the
booking behaviour (time zone, per-booking limit, demo mode, strict
amounts, receipt attachments)**
![Settings: general](docs/img/settings-general.png)

**Settings - services -> selection: pick the sources (Paperless-ngx,
mail import) and the booking targets (ezBookkeeping, SparkyBudget,
Firefly III) - several targets simply book in parallel; a freshly
ticked service shows its sub page immediately**
![Settings: services](docs/img/settings-booking.png)

**Settings - account: own e-mail/password, 2FA and further accounts
with their permissions**
![Settings: account](docs/img/settings-account.png)

**Settings - mail account: SMTP for sending (password reset mails and
the periodic info mail), IMAP for the invoice import, with a
send/receive test - plus the info mail with frequency and content
checkboxes**
![Settings: mail](docs/img/settings-mail.png)

**Settings - services -> mail import: check interval, blacklist,
subject keywords and a dry analysis without booking**
![Settings: mail import](docs/img/settings-mailimport.png)

**Settings - services -> Paperless-ngx: optional, toggleable without
losing the stored data**
![Settings: Paperless-ngx](docs/img/settings-paperless.png)

**Settings - services -> assignment: category, account and booking
target per sender - recognized from Paperless-ngx correspondents and
already processed mails**
![Settings: assignment](docs/img/settings-booking.png)

**Settings - backups: create, restore, rename and delete - and the
reset (signal red) that wipes the service configuration**
![Settings: backups](docs/img/settings-backups.png)

**Settings - updates: channel, one-click update, automatic updates with
frequency and time**
![Settings: updates](docs/img/settings-updates.png)

**Workflow instructions for the Paperless-ngx webhook (with copyable
placeholders)**
![Workflow instructions for Paperless-ngx](docs/img/workflow-instructions.png)

**Activity log: webhooks received, documents processed, bookings and
update runs - nothing is read from Paperless-ngx or ezBookkeeping**
![Activity log](docs/img/activity-log.png)

## Setup reference

**Nothing has to be prepared before the installation.** The LXC installer
asks only for Proxmox details (CT ID, storage, network). All URLs, API tokens
and booking options are entered afterwards on the setup web page
(`http(s)://<LXC-IP>:8081`, protected by an e-mail + password login), which
validates each value live against your services and shows where to find it.
The steps below are the reference for that phase — do them when the
setup page asks for the values. Which of them apply depends on what you
selected on the first page: **ezBookkeeping** only as a booking target
(step 1), **Paperless-ngx** for the document path (steps 2–3),
**SparkyBudget** needs no preparation at all — it has no API tokens; the
setup page logs in with the web credentials and reads accounts and
sub-categories from the web UI. The **mail account** (SMTP for sending,
IMAP for the mail import) is configured on the settings page — no
preparation needed there either.

### 1. ezBookkeeping (only if it is one of your booking targets): activate and create the API token

The API token is created manually; the setup page asks for it as `EBK_TOKEN`:

1. Activate the API token function in the server configuration and
   restart ezBookkeeping – without this step the function is missing in
   the web UI:
   - LXC installation: in `/opt/ezbookkeeping/conf/ezbookkeeping.ini`,
     section `[security]`, add the entry `enable_generate_api_token = true`
   - Docker: set the environment variable `EBK_SECURITY_ENABLE_API_TOKEN=true`
2. In the web UI: Settings → Security → section "Device sessions" →
   "Generate token". The token is shown **only once** and must be copied
   immediately. Validity is 1–365 days; there is no permanent token.
   Enter the expiry date on the setup page as well — it then shows a
   countdown and warns you in time to generate a new token.
3. Note the ID of the account the expenses should be booked to
   (`EBK_ACCOUNT_ID`). The setup page reads the account list via the API
   and lets you pick the account.
4. Note: ezBookkeeping only accepts **sub-categories** for bookings. The
   category pickers on the setup page therefore only list expense
   sub-categories (with their full path). Bookings and `CATEGORY_MAP`
   entries must use sub-category names.

### Receipt attachments (ezBookkeeping)

Paperledger can attach the invoice to every ezBookkeeping booking as a
picture — switch it on under Settings → General (`EBK_ATTACHMENTS`):

- What gets attached: the pages of the invoice PDF (documents and mail
  attachments, up to 3) or, for text-only mails, a rendering of the mail
  (subject, sender, date, text). ezBookkeeping accepts images only, so
  PDFs are rendered as JPEG (quality 85, 110 DPI — small enough for
  reverse proxy body limits); `poppler-utils` is installed by the
  installer and the `update` command.
- Requirements: the ezBookkeeping address must be **https** (receipts are
  never sent unencrypted, not even in the LAN), and ezBookkeeping must
  have `[features] enable_transaction_picture = true` in its
  `ezbookkeeping.ini` (off by default).
- Best effort: if anything fails (proxy, feature disabled, PDF without
  text), the booking still goes through — without the receipt.
- If the pictures upload fine but ezBookkeeping shows "Bild konnte nicht
  geladen werden": check ezBookkeeping's own `domain`/`root_url`
  configuration — it must point to the external https URL. Uploads
  dropped mid-way with a misleading SSL error usually mean a small
  `client_max_body_size` on a reverse proxy (a 413 is named in the log).

### 2. Paperless-ngx: create an API token
1. Click your username (top right) → "My profile" → "API authentication
   token". Copy the token (or regenerate it) — it remains permanently
   visible in your profile and can be copied at any time; regenerating
   invalidates the old token. There are no separate tokens; this one is
   used as `PAPERLESS_TOKEN`.

### 3. Create the workflow in Paperless-ngx

This step comes after the setup page: at the end it shows these instructions
again, with the actual webhook URL and token of your installation.

In the left sidebar: Workflows → Add workflow:

- Name (e.g. `Paperledger`), sort order (e.g. `1`), Enabled on
- Trigger: Add trigger → type **Document added**. Optional filter:
  Advanced filters → "Has any of these tags" → e.g. your invoice tag
- Action: Add action → type **Webhook**
  - Webhook URL: `http://<bridge-ip>:8080/webhook/paperless`
    (**http**, not https, port **8080** — the bridge service, not the
    setup page on port 8081)
  - Enable "Use parameters for webhook content" and
    "Send webhook payload as JSON"
  - Webhook parameters (individual key/value pairs — there is no JSON
    input field). The placeholders must be named exactly as shown
    (`{{ doc_id }}`, **not** `{{ id }}` — unknown placeholders make
    Paperless discard the whole payload and the bridge rejects it):
    | Key | Value |
    | --- | --- |
    | `event` | `document_added` |
    | `id` | `{{ doc_id }}` |
    | `title` | `{{ doc_title }}` |
    | `correspondent` | `{{ correspondent }}` |
    | `doc_url` | `{{ doc_url }}` |
  - Webhook header: `X-Webhook-Token: <your-webhook-token>` (same value as
    `WEBHOOK_TOKEN` in the .env)

"Document added" only fires for **new** documents; existing ones can be
processed with the manual `curl` command shown on the setup page.

Note: since the webhook URL is only called from your internal network, the
bridge service does not need to be publicly reachable; Paperless allows
webhooks to internal addresses by default.

## Configuration

Copy `.env.example` to `.env` and fill in your values:

| Variable | Required | Meaning |
| --- | --- | --- |
| `WEBHOOK_TOKEN` | yes | Secret for the webhook (header `X-Webhook-Token`) |
| `BOOKING_TARGET` | no | Primary target (default for senders without their own assignment): `ebk` (default), `sparky` or `firefly`; parallel bookings are set per sender (combined values like `both`/`all` remain valid in the sender rules) |
| `ACTIVE_TARGETS` | no | Comma-separated list of active targets (e.g. `ebk,sparky,firefly`): which services are selectable; the setup page maintains it |
| `PAPERLESS_ENABLED` | no | `false`: run as a pure mail import without Paperless-ngx (the webhook stays inactive) |
| `PAPERLESS_URL` | yes\*\* | Base URL of the Paperless-ngx instance |
| `PAPERLESS_TOKEN` | yes\*\* | Paperless API token |
| `EBK_URL` | yes\* | Base URL of the ezBookkeeping instance |
| `EBK_TOKEN` | yes\* | ezBookkeeping API token (Bearer) |
| `EBK_TOKEN_EXPIRY` | no | Expiry date (YYYY-MM-DD) of the EBK token; the setup page shows a countdown and warns in time |
| `EBK_ACCOUNT_ID` | yes\* | ID of the account expenses are booked to |
| `EBK_DEFAULT_CATEGORY` | no | Category for unmatched correspondents |
| `SPARKY_URL` | yes\* | Base URL of the SparkyBudget instance |
| `SPARKY_USER` / `SPARKY_PASS` | yes\* | SparkyBudget web login (SparkyBudget has no API tokens) |
| `SPARKY_ACCOUNT_ID` | yes\* | SparkyBudget account (AccountID) expenses are booked to |
| `SPARKY_ACCOUNT_NAME` | no | Display name of that account (filled automatically) |
| `SPARKY_DEFAULT_CATEGORY` | no | SparkyBudget sub-category for unmatched senders |
| `FIREFLY_URL` | yes\* | Base URL of the Firefly III instance |
| `FIREFLY_TOKEN` | yes\* | Firefly III Personal Access Token (user menu top right -> "Remote access and tokens" -> "Create new token"; shown only once) |
| `FIREFLY_ACCOUNT_ID` | yes\* | Firefly III asset account expenses are booked to |
| `FIREFLY_DEFAULT_CATEGORY` | no | Firefly III category for unmatched senders |
| `CATEGORY_MAP` | no | JSON: sender rules with category (and, if needed, account, target and Sparky category); generated by the setup page from the per-correspondent assignment (see below) |
| `EBK_TAG_NAME` | no | Base tag for automatic bookings (default: `paperledger`; created if missing); every booking also gets the source tag `paperless` or `mail`; the old default "Paperless" is migrated automatically |
| `EBK_TIMEZONE` | no | Time zone (default: `Europe/Berlin`) |
| `REQUIRED_DOCUMENT_TYPE` | no | Additional document type check on the bridge side |
| `MAX_BOOKING_EUR` | no | Upper limit per booking (default `0` = off); larger amounts are only logged |
| `MAILIMPORT_ENABLED` | no | `true`: book invoice mails directly from the mailbox (IMAP) |
| `MAILIMPORT_INTERVAL` | no | Mail check interval in seconds (default `300`, minimum 60) |
| `MAILIMPORT_MODE` | no | `auto` (default: PDF attachment to Paperless-ngx, otherwise book from the mail text), `text` (mail text only) or `pdf` (only PDF attachments) |
| `MAILIMPORT_SINCE_DAYS` | no | How many days back the mailbox is scanned (default `7`) |
| `MAILIMPORT_UNSEEN_ONLY` | no | `true` (default): only unread mails are considered; ignored mails stay unread and are checked again on the next run |
| `MAILIMPORT_BLOCKED` | no | Blacklist: comma-separated senders/domains that are never booked (empty = all allowed) |
| `MAILIMPORT_SUBJECTS` | no | Comma-separated subject keywords; empty = the default terms (Rechnung, Invoice, ...) |
| `DIGEST_FREQ` | no | Periodic info mail to the `notify_to` address: `never` (default), `daily`, `weekly` or `monthly` |
| `DIGEST_BOOKINGS` | no | `true`: info mail includes the invoices booked since the last mail |
| `DIGEST_STATS` | no | `true`: info mail includes booking statistics and the error counter |
| `DIGEST_UPDATES` | no | `true`: info mail includes version, channel, the last update and the update journal |
| `DIGEST_LOG` | no | `true`: info mail includes warnings and errors from the log |
| `STATE_DB` | no | Path of the SQLite idempotency database (default: `state.db`) |
| `BRIDGE_HOST` / `BRIDGE_PORT` | no | Listen address (default: `0.0.0.0:8080`) |
| `DRY_RUN` | no | `true`: log only, do not book (for testing) |
| `AMOUNT_STRICT` | no | `true` (default): only keyword-bound amounts; `false`: fall back to the largest currency amount |
| `UPDATE_CHANNEL` | no | Branch for the `update` command: `main` (default) or `nightly` — set on the setup page |
| `AUTO_UPDATE` | no | `true`: a systemd timer installs new versions automatically (backup + rollback like a manual update) |
| `AUTO_UPDATE_FREQ` | no | `daily` (default), `weekly` (Mondays) or `monthly` (1st) |
| `AUTO_UPDATE_TIME` | no | Update time in the local time zone (default `04:30`) |
| `AUTO_UPDATE_NIGHTLY` | no | `true`: the timer also installs nightly builds (off by default) |

\* required for the selected booking target only; the credentials of the
other target stay stored, so you can switch back and forth without data
loss.

\*\* required only while Paperless-ngx is enabled.

Example for `CATEGORY_MAP`:

```json
[{"category": "Electricity", "match": ["Power Co", "Energy"]},
 {"category": "Internet", "match": ["Vodafone", "Telecom"]},
 {"category": "SAV1", "target": "sparky", "sparky_category": "SAV1",
  "match": ["Streaming Service"]}]
```

The keywords are matched against correspondent name and document title
(case-insensitive). The category names must exist in ezBookkeeping
(sub-categories are included); a rule with `"target": "sparky"` books to
SparkyBudget with its own category instead.

You do not have to write this JSON yourself: under Settings → Services
→ Assignment the "Detect senders" button lists every correspondent from
all sources (Paperless-ngx and already processed mails) with a category
dropdown — pre-filled by name similarity — and generates exactly this
map from the selection (per-sender target and category included).

## Operation

### Proxmox LXC (installer script)

`paperledger-installer.sh` is run as root on the Proxmox VE host. It creates a
small unprivileged Debian 12 LXC and installs everything:

- entry menu like the Proxmox VE community scripts: **Default Install**
  (recommended settings — only the storage is asked), **Advanced Install**
  (step-by-step wizard with Next/Back navigation: container type, root
  password, ID, hostname, disk, CPU, RAM, storage, bridge, IPv4 incl. a
  free-IP range scan, IPv6, TLS certificate) or **User Defaults** (the
  settings saved by a previous install); everything else is configured
  afterwards in a login-protected setup web page at
  `http(s)://<LXC-IP>:8081` — the login (e-mail address and password) is
  created on the **first visit** of the page and stored only as a PBKDF2
  hash in the container (change later with `setup_server.py --set-login`)
- the setup page can be served with HTTPS: choose during installation
  between an automatically generated self-signed certificate (recommended
  in the LAN), the certificate of the Proxmox host, or plain HTTP behind
  your own reverse proxy (e.g. Nginx Proxy Manager)
- the setup page (`setup_server.py`, Python stdlib only) guides through
  the whole configuration with hints where to find each API token:
  - browser language is detected automatically (German/English), with a
    settings panel for language and appearance (light/dark/system)
  - optional /24 network scan for Paperless-ngx and ezBookkeeping
  - live validation of both services with specific errors (wrong token,
    API tokens disabled server-side, wrong URL)
  - account and category pickers fed directly from the ezBookkeeping API
    (only expense sub-categories — ezBookkeeping rejects primary
    categories for bookings)
  - optional expiry date for the ezBookkeeping API token with countdown
    and warning reminder
  - TLS handling for self-signed certificates (certificate bundle plus an
    automatic /etc/hosts mapping - no code change to the service)
  - writes the .env, starts the bridge service and checks /healthz
  - connection test with a 0.01 EUR test booking (auto-removable)
  - per-sender rules: correspondents/senders are loaded from
    Paperless-ngx or the mailbox, categories are pre-selected by name
    and adjustable per sender — including the booking target
    (ezBookkeeping, SparkyBudget or both) per sender; the CATEGORY_MAP
    is generated from the selection
  - mail import: IMAP access, blacklist, subject keywords, check
    interval and a dry analysis without booking
  - updates panel: installed version with update-check button, update
    channel (Main/Nightly), one-click update, "Switch to the latest
    Main release" with a confirmation dialog and automatic updates
    (systemd timer with frequency and time)
  - backups: create, restore, rename and delete the application data
  - accounts: multiple logins with fine-grained permissions, optional
    2FA (TOTP) with backup codes, password reset by mail
  - reset: wipe the whole service configuration and return to the
    first-run setup (accounts stay; opt-ins for mail account, booking
    history, backups and the auto-update timer)
  - activity log: the bridge service's own journal (journalctl) — webhooks
    received, documents processed or skipped, bookings/demo-mode notes and
    errors; nothing is read from Paperless-ngx or ezBookkeeping
  - step-by-step instructions for the Paperless-ngx workflow
- headless alternative: `--env-file .env` deploys an existing .env and
  offers a terminal connection test

One-liner on the Proxmox host:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Athanasie/paperledger/main/paperledger-installer.sh)
```

Or download and run it step by step:

```bash
curl -fsSL -o paperledger-installer.sh https://raw.githubusercontent.com/Athanasie/paperledger/main/paperledger-installer.sh
bash -n paperledger-installer.sh   # optional: syntax check first
bash paperledger-installer.sh
```

Note: the well-known `bash -c "$(curl ...)"` form does **not** work here —
Linux limits a single argument to 128 KB and the installer is larger
(everything is in one file). Process substitution as above avoids the
limit.

Only if you download from your own **private** copy of this repository:
add a fine-grained PAT with "Contents: Read-only" as the `Authorization`
header to the curl calls above.

```bash
bash paperledger-installer.sh                       # web-based setup
bash paperledger-installer.sh --env-file .env      # headless with existing .env
bash paperledger-installer.sh --env-file .env --state-db state.db
```

Secrets end up exclusively in `/opt/paperledger/.env` inside the
container (chmod 600); neither the installer nor the setup page prints them
into logs. Use `--state-db` to import an existing idempotency database so
that already booked documents are not booked a second time. The setup page
stays available for later adjustments (stop it with
`systemctl stop paperledger-setup` inside the container if you really
want to).

### Updating an installed LXC

The installer places an `update` command inside the container. It
downloads the latest `paperledger.py`, `setup_server.py`, `VERSION` and
the update command itself from this repository (via the GitHub contents
API), verifies their syntax, prints the duration of each download, backs
up the previous version to `/opt/paperledger/backup/`, restarts the
services and rolls back automatically if the health check fails:

```bash
pct exec <CTID> -- update   # or run 'update' in the container console
```

The update channel is selected on the setup page (options panel):
`Main` for stable releases, `Nightly` for test builds. The nightly
channel never downgrades — it follows `main` as soon as `main` is newer.
The way back to the stable release is prepared with the "Switch to the
latest Main release" button (confirmation dialog) and carried out by the
next `update` run.

The `.env`, the login account and the idempotency database are not
touched. Only if you keep your own **private** copy of this repository:
store a read-only fine-grained GitHub token ("Contents: Read") in
`/root/.paperledger_github_token` inside the container first.


### Direct

```bash
python3 paperledger.py
```

### systemd service (LXC/VM)

```ini
# /etc/systemd/system/paperledger.service
[Unit]
Description=Paperless-ngx to ezBookkeeping bridge
After=network-online.target

[Service]
WorkingDirectory=/opt/paperledger
ExecStart=/usr/bin/python3 /opt/paperledger/paperledger.py
Restart=on-failure
User=www-data

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now paperledger
journalctl -u paperledger -f
```

### Docker

```bash
docker run -d --name paperledger --restart unless-stopped \
  -p 8080:8080 --env-file .env \
  -v $(pwd)/data:/data \
  python:3.12-slim python3 /app/paperledger.py
```

(Mount the script into `/app` and set `STATE_DB=/data/state.db`.)

## Testing

```bash
# extraction tests (no server, no configuration needed)
python3 paperledger.py --selftest

# full flow against simulated APIs (no real systems)
python3 test_paperledger.py

# first run against the real systems: log only, do not book
DRY_RUN=true python3 paperledger.py

# trigger the webhook manually
curl -X POST http://<bridge-host>:8080/webhook/paperless \
  -H "Content-Type: application/json" \
  -H "X-Webhook-Token: <your-webhook-token>" \
  -d '{"event": "document_added", "id": "42", "title": "Test invoice"}'
```

## Troubleshooting (FAQ)

**The webhook fails with "400 Bad Request" and the bridge log shows
nothing.**
The "Send webhook payload as JSON" toggle in the Paperless workflow
action is off. Without it Paperless sends form data instead of JSON,
and the bridge rejects that silently. Both toggles in the webhook
action must be on ("Use parameters for webhook content" and "Send
webhook payload as JSON").

**The webhook fails with 400 and the log says "no usable document ID".**
The placeholders. Paperless-ngx 3.x knows `{{ doc_id }}` and
`{{ doc_title }}` - `{{ id }}` and `{{ title }}` do not exist and are
sent as empty values. Copy the parameters exactly from the setup page
(step 4).

**The webhook fails, but which URL is the right one?**
The workflow must call the **bridge** at
`http://<container-ip>:8080/webhook/paperless` - plain HTTP, port 8080.
The setup page (8081, HTTPS) is a different service and does not accept
webhooks.

**Existing documents are not booked.**
The "Document added" trigger fires only for documents added AFTER the
workflow was created. For existing documents use the manual test
(curl command) from the setup page.

**`bash -c "$(curl ...)"` fails with "Argument list too long".**
Linux limits a single argument to 128 KB and the installer is one big
self-contained file. Use the one-liner from this README
(`bash <(curl -fsSL <url>)`) or download the file first and run it.

**Updates are extremely slow or stall.**
DNS-based ad and privacy filters commonly throttle or block
`raw.githubusercontent.com`. PaperLedger downloads via the GitHub
contents API (`api.github.com`) instead - but if your DNS filter
interferes with that too, downloads crawl. Check the download times in
the update log; every download prints its duration.

**ezBookkeeping: the "Generate token" button does not appear.**
`enable_api_token = true` must be under `[security]` in the
`ezbookkeeping.ini`, followed by a service restart. The button
visibility comes from `server_settings.js`, which the ezBookkeeping
PWA caches **per origin** - the hostname and the IP address are two
separate caches. If the button appears via the IP but not via the
hostname: hard reload or unregister the service worker
(F12 -> Application -> Service Workers -> Unregister).

**Bookings or the 0.01 EUR test booking fail with HTTP 422.**
ezBookkeeping only accepts **sub-categories** for bookings. The
setup page shows the full path for clarity ("Verschiedenes > Andere
Ausgaben") but saves the plain sub-category name - selecting a
top-level category cannot work.

**Which instance did I just update?**
With more than one container (test and productive), check the IP in the
setup page URL or run `cat /opt/paperledger/VERSION` in the container
console before and after - the console prompt alone does not tell the
instances apart.

**Can I book into ezBookkeeping and SparkyBudget at the same time?**
Yes. Set the booking target to **both** - globally on the Booking
settings page or per sender in the sender table. Both targets receive
the same booking (amount, date, category, comment with the document or
mail reference). The targets are booked independently: if one fails,
the successful one stays booked. The bridge remembers which targets are
done and books only the missing ones on the next attempt, so retries
never create duplicates.

**Can I book one specific sender to a different target?**
Settings → Booking: load the senders (from Paperless-ngx or the
mailbox) and use the **Target** column of the sender table. "Like
default" follows the global booking target; the other options
(ezBookkeeping, SparkyBudget, both) override it for exactly that
sender. The selection is stored in the sender rule.

**SparkyBudget has no API token - how does Paperledger authenticate?**
SparkyBudget has no API system. Paperledger logs in with your regular
web credentials (username + password), exactly like the browser, and
reads accounts and sub-categories from the web UI. There is no token
expiry to manage - unlike ezBookkeeping's tokens (1-365 days).

## Recommended practice

1. Start with `DRY_RUN=true` and send some invoices through the pipeline
   until amount and date are recognized reliably.
2. Keep the default `AMOUNT_STRICT=true`. Invoices without a recognized
   amount then deliberately do not end up in your bookkeeping, only in
   the log.
3. Before closing the month, review the bookings with the tag `paperledger`
   (and their source tag `paperless`/`mail`).
   The comment line contains the Paperless document ID and title, so every
   booking can be matched to its document.
4. Assign categories to your recurring senders under Settings → Services
   → Assignment ("Detect senders") — the `CATEGORY_MAP` is generated
   from the selection.

## Limits and outlook

- Amount extraction is based on OCR text and keywords ("Rechnungsbetrag",
  "Gesamtbetrag", "Total due", ...). Unusually formatted invoices may
  fail; in strict mode nothing is booked then.
- E-invoices (ZUGFeRD/Factur-X) contain the invoice data as structured
  XML. A future extension could parse that XML directly, which would make
  extraction error-free; the matching data can be brought into the
  workflow via custom fields from an e-invoice plugin for Paperless-ngx.
- Deleted Paperless documents are not automatically deleted in the
  booking target(s); the booking carries the reference for a manual
  reconciliation.

## License & notices

- **License:** MIT – see `LICENSE`. Use, modification and distribution with
  attribution permitted.
- **AI creation:** all code and documentation were written entirely by
  Mistral Vibe (an AI coding agent by Mistral AI). The repository owner
  contributed the ideas, requirements and real-world testing – not code.
  See `NOTICE`.
- **No automated AI processing:** crawling, ingestion into training data
  or model fine-tuning with these contents is expressly not permitted;
  the license applies to use by natural persons (details: `NOTICE`).
- **No warranty:** provided "as is" without liability; before production
  use run with `DRY_RUN=true` and review bookings regularly (tag
  "paperledger").
- **Not affiliated** with Paperless-ngx or ezBookkeeping; both are
  independent projects of their maintainers.
