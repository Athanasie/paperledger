#!/usr/bin/env bash
# ============================================================================
#  paperledger  |  Proxmox VE LXC installer
# ----------------------------------------------------------------------------
#  License: MIT (see LICENSE in the repository) | use by natural persons.
#  Crawling/training by AI systems not permitted (see NOTICE). Created with
#  the assistance of an LLM (Mistral AI) at the direction of the repository
#  owner. No warranty - test with DRY_RUN first.
# ----------------------------------------------------------------------------
#  Creates a small unprivileged LXC and installs the paperledger service
#  (paperledger.py, Python stdlib only), which books documents from
#  Paperless-ngx into ezBookkeeping.
#
#  Run on the PVE host as root:
#      bash paperledger-installer.sh
#      bash paperledger-installer.sh --env-file /path/to/.env
#      bash paperledger-installer.sh --env-file .env --state-db state.db
#
#  Default flow (no --env-file): the installer sets up the container and
#  starts a login-protected setup web page (e-mail + password, chosen
#  during installation; the password is stored only as a PBKDF2 hash).
#  HTTPS is optional: provide a certificate + key from this host, or leave
#  the page on HTTP behind your own reverse proxy (e.g. Nginx Proxy
#  Manager).
#      http(s)://<LXC-IP>:8081
#  All URLs, API tokens and booking options are entered there, validated
#  live against both services, and saved to the .env inside the container.
#
#  With --env-file: fully headless; the given .env is deployed directly and
#  a terminal connection test is offered.
#
#  Secrets only ever end up in /opt/paperledger/.env inside the
#  container (chmod 600). The installer never prints them.
# ============================================================================
set -uo pipefail

APP_NAME="paperledger"
APP_DIR="/opt/paperledger"
SERVICE_NAME="paperledger"
SETUP_SERVICE="paperledger-setup"
CT_HOSTNAME_DEFAULT="paperledger"
TEMPLATE="debian-12-standard"
CT_DISK_DEFAULT="2"
CT_RAM_DEFAULT="512"
CT_CORES_DEFAULT="1"
STORAGE_DEFAULT="local-lvm"
BRIDGE_DEFAULT="vmbr0"

YW="\e[33m"; GN="\e[32m"; RD="\e[31m"; RST="\e[0m"
msg_info(){ echo -e "${YW}INFO:${RST} $1"; }
msg_ok(){   echo -e "${GN}OK:${RST} $1"; }
msg_err(){  echo -e "${RD}ERROR:${RST} $1" >&2; }
die(){ msg_err "$1"; exit 1; }

ENV_FILE_ARG=""
STATE_DB_ARG=""
usage(){
  cat <<USAGE
Usage: bash $0 [--env-file /path/to/.env] [--state-db /path/to/state.db]
  --env-file   deploy an existing .env (headless mode). Default without this
               option: web-based setup page at http://<LXC-IP>:8081
  --state-db   import an existing idempotency database into the LXC
               (prevents duplicate bookings of already booked documents)
Optional environment variables: CTID, CT_HOSTNAME, STORAGE, NET_BRIDGE,
  NET_IP (e.g. 192.168.1.50/24), NET_GW, NET_DHCP=1
USAGE
  exit 0
}
while [ $# -gt 0 ]; do
  case "$1" in
    --env-file) ENV_FILE_ARG="$2"; shift 2 ;;
    --state-db) STATE_DB_ARG="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) die "Unknown option: $1 (see --help for usage)" ;;
  esac
done

# ---------------------------------------------------------------------------
# Banner + ALPHA notice - this project is in early testing
# ---------------------------------------------------------------------------
VERSION="0.0.1-alpha"
echo
echo -e "${GN}"
cat <<'BANNER'
 ____          ____   _____  ____   _      _____  ____    ____  _____  ____
|  _ \    ___  |  _ \ | ____||  _ \ | |    | ____||  _ \  / ___|| ____||  _ \
| |_) |  / _ \ | |_) ||  _|  | |_) || |    |  _|  | | | || |  _ |  _|  | |_) |
|  __/  | | | ||  __/ | |___ |  _ < | |___ | |___ | |_| || |_| || |___ |  _ <
|_|     | |_| ||_|    |_____||_| \_\|_____||_____||____/  \____||_____||_| \_\
        \___/
BANNER
echo -e "${RST}"
echo " PaperLedger  |  Proxmox VE LXC installer  |  ${VERSION}"
echo
echo -e "${RD}=============================================================${RST}"
echo -e "${RD} ALPHA SOFTWARE (${VERSION}) - NOT READY FOR PRODUCTION USE ${RST}"
echo -e "${RD}-------------------------------------------------------------${RST}"
echo    " This project is in early testing. Features may be incomplete or"
echo    " broken, and the bridge may create wrong, missing or duplicate"
echo    " bookings. Do NOT use it with real bookkeeping data."
echo -e "${RD}=============================================================${RST}"
printf 'Continue anyway? [y/N] '
ALPHA_ANSWER=""
IFS= read -r ALPHA_ANSWER
case "$ALPHA_ANSWER" in
  y|Y|j|J) echo -e "${GN}OK:${RST} continuing at your own risk." ;;
  *) echo "Aborted."; exit 1 ;;
esac

# ---------------------------------------------------------------------------
# Pre-flight checks
# ---------------------------------------------------------------------------
[ "$(id -u)" -eq 0 ] || die "Please run as root on the Proxmox host."
command -v pct >/dev/null 2>&1 || die "pct not found - is this a Proxmox host?"
for c in curl openssl ip; do
  command -v "$c" >/dev/null 2>&1 || die "Required tool missing: $c"
done
HAS_WHIP=0; command -v whiptail >/dev/null 2>&1 && HAS_WHIP=1
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------------------
# UI helpers (whiptail, plain read otherwise)
# ---------------------------------------------------------------------------
abort(){ msg_err "Aborted."; exit 1; }
ui_input(){ # $1=text $2=default -> value on stdout
  local v=""
  if [ "$HAS_WHIP" = 1 ]; then
    v=$(whiptail --backtitle "$APP_NAME installer" --inputbox "$1" 12 76 "$2" 3>&1 1>&2 2>&3) || abort
  else
    printf '%s [%s]: ' "$1" "$2" >&2; IFS= read -r v; v="${v:-$2}"
  fi
  printf '%s' "$v"
}
ui_confirm(){ # $1=text -> 0=yes 1=no
  if [ "$HAS_WHIP" = 1 ]; then
    whiptail --backtitle "$APP_NAME installer" --yesno "$1" 10 76; rc=$?
    [ "$rc" -eq 255 ] && abort
    return "$rc"
  fi
  local a=""; printf '%s [y/N]: ' "$1" >&2; IFS= read -r a
  case "$a" in j|J|y|Y) return 0 ;; *) return 1 ;; esac
}
ui_password(){ # $1=text -> value on stdout (hidden input)
  local v=""
  if [ "$HAS_WHIP" = 1 ]; then
    v=$(whiptail --backtitle "$APP_NAME installer" --passwordbox "$1" 12 76 3>&1 1>&2 2>&3) || abort
  else
    printf '%s' "$1" >&2; IFS= read -rs v; echo >&2
  fi
  printf '%s' "$v"
}
ui_menu(){ # $1=title $2=description, then options -> chosen index on stdout
  local title="$1"; shift
  local desc="$1"; shift
  if [ "$HAS_WHIP" = 1 ]; then
    local args=(--backtitle "$APP_NAME installer" --title "$title" --menu "$desc" 16 76 6)
    local i=0
    for opt in "$@"; do
      i=$((i+1))
      args+=("$i" "$opt")
    done
    whiptail "${args[@]}" 3>&1 1>&2 2>&3 || abort
  else
    echo "  $title" >&2
    echo "  $desc" >&2
    local i=0
    for opt in "$@"; do
      i=$((i+1))
      echo "  $i) $opt" >&2
    done
    local n=""
    while :; do
      printf '  Choice [1-%d]: ' "$#" >&2
      IFS= read -r n || abort
      case "$n" in ''|*[!0-9]*) continue ;; esac
      [ "$n" -ge 1 ] && [ "$n" -le "$#" ] && break
    done
    printf '%s' "$n"
  fi
}

# ---------------------------------------------------------------------------
# 1) Configuration mode: web setup (default) or --env-file (headless)
# ---------------------------------------------------------------------------
STAGE_ENV="$TMP/env-file"
WEB_MODE=1
if [ -n "$ENV_FILE_ARG" ]; then
  WEB_MODE=0
  [ -f "$ENV_FILE_ARG" ] || die "File not found: $ENV_FILE_ARG"
  cp "$ENV_FILE_ARG" "$STAGE_ENV"
  msg_ok "Existing .env imported: $ENV_FILE_ARG"
  grep -q "^EBK_TOKEN=PENDING" "$STAGE_ENV" && die "The .env still contains a placeholder for EBK_TOKEN."
fi

# ---------------------------------------------------------------------------
# 2) LXC parameters
# ---------------------------------------------------------------------------
CTID="${CTID:-$(pvesh get /cluster/nextid 2>/dev/null || echo 100)}"
CTID=$(ui_input "CTID (container ID)" "$CTID")
CT_HOSTNAME="${CT_HOSTNAME:-$CT_HOSTNAME_DEFAULT}"
CT_HOSTNAME=$(ui_input "Hostname of the container" "$CT_HOSTNAME")
STORAGE="${STORAGE:-}"
if [ -n "$STORAGE" ]; then
  msg_ok "Storage preset via environment: $STORAGE"
else
  # detect storages that can hold container disks (content includes rootdir)
  mapfile -t STORAGE_ARR < <(pvesh get /storage --output json 2>/dev/null | python3 -c '
import sys, json
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for s in data:
    if "rootdir" in (s.get("content") or []):
        print(s.get("storage"))
' 2>/dev/null)
  if [ "${#STORAGE_ARR[@]}" -eq 0 ]; then
    STORAGE=$(ui_input "Storage for the container disk (none detected - enter name)" "$STORAGE_DEFAULT")
  elif [ "${#STORAGE_ARR[@]}" -eq 1 ]; then
    STORAGE="${STORAGE_ARR[0]}"
    msg_ok "Only one suitable storage found: $STORAGE"
  else
    STORAGE_IDX=$(ui_menu "Storage" "Select the storage for the container disk:" "${STORAGE_ARR[@]}")
    STORAGE="${STORAGE_ARR[$((STORAGE_IDX-1))]}"
    msg_ok "Storage: $STORAGE"
  fi
fi
NET_BRIDGE="${NET_BRIDGE:-$BRIDGE_DEFAULT}"
NET_BRIDGE=$(ui_input "Network bridge" "$NET_BRIDGE")

NET_DHCP="${NET_DHCP:-}"
NET_IP="${NET_IP:-}"
NET_GW="${NET_GW:-}"
if [ -z "$NET_IP" ] && [ -z "$NET_DHCP" ]; then
  if ui_confirm "Obtain the IP address via DHCP?"; then
    NET_DHCP=1
  else
    HOST_GW=$(ip -4 route | awk '/default/{print $3; exit}')
    NET_IP=$(ui_input "Static IP with prefix (e.g. 192.168.1.60/24)" "")
    NET_GW=$(ui_input "Gateway" "${HOST_GW}")
    [ -n "$NET_IP" ] || die "No static IP provided."
  fi
fi

# ---------------------------------------------------------------------------
# 2b) Setup page login + optional TLS certificate (web mode only)
# ---------------------------------------------------------------------------
SETUP_SCHEME="http"
SETUP_UNIT_TLS=""
if [ "$WEB_MODE" = 1 ]; then
  SETUP_EMAIL=""
  while [ -z "$SETUP_EMAIL" ]; do
    SETUP_EMAIL=$(ui_input "E-mail address for the setup page login" "")
    if ! printf '%s' "$SETUP_EMAIL" | grep -qE '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'; then
      msg_err "Please enter a valid e-mail address."
      SETUP_EMAIL=""
    fi
  done
  SETUP_PASS=""
  while [ ${#SETUP_PASS} -lt 8 ]; do
    SETUP_PASS=$(ui_password "Password for the setup page login (min. 8 characters)")
    if [ ${#SETUP_PASS} -lt 8 ]; then
      msg_err "Password too short (min. 8 characters)."
    fi
  done
  SETUP_PASS2=$(ui_password "Repeat the password")
  [ "$SETUP_PASS" = "$SETUP_PASS2" ] || die "Passwords do not match."

  TLS_CHOICE=$(ui_menu "Setup page (TLS)" "How should the setup web page be served?" \
    "HTTPS with an automatically generated self-signed certificate (recommended in the LAN)" \
    "HTTPS with the certificate of this Proxmox host (/etc/pve/local/pve-ssl.pem)" \
    "No HTTPS - plain HTTP (e.g. behind your own reverse proxy / Nginx Proxy Manager)")
  case "$TLS_CHOICE" in
    1) SETUP_SCHEME="https"; SETUP_TLS_SOURCE="selfsigned" ;;
    2) SETUP_SCHEME="https"; SETUP_TLS_SOURCE="pve" ;;
    *) SETUP_SCHEME="http";  SETUP_TLS_SOURCE="" ;;
  esac
  if [ "$SETUP_TLS_SOURCE" = "pve" ]; then
    [ -f /etc/pve/local/pve-ssl.pem ] && [ -f /etc/pve/local/pve-ssl.key ] \
      || die "Proxmox host certificate not found (/etc/pve/local/pve-ssl.pem)."
    msg_ok "Using the certificate of the Proxmox host."
  fi
  if [ "$SETUP_SCHEME" = "https" ]; then
    SETUP_UNIT_TLS="Environment=SETUP_TLS_CERT=$APP_DIR/setup-cert.pem
Environment=SETUP_TLS_KEY=$APP_DIR/setup-key.pem"
  fi
fi

if [ -z "$STATE_DB_ARG" ]; then
  if ui_confirm "Import an existing state.db (prevents duplicate bookings of already booked documents)?"; then
    STATE_DB_ARG=$(ui_input "Path to state.db on this host" "")
    [ -f "$STATE_DB_ARG" ] || die "state.db not found: $STATE_DB_ARG"
  fi
fi

# ---------------------------------------------------------------------------
# 3) Ensure the Debian template
# ---------------------------------------------------------------------------
pveam update >/dev/null 2>&1 || true
TEMPLATE_FILE=$(pveam list local 2>/dev/null | grep -E "$TEMPLATE" | grep -oE '[^ ]*vztmpl/[^ ]*' | sort -V | tail -1)
if [ -z "$TEMPLATE_FILE" ]; then
  msg_info "Downloading template $TEMPLATE..."
  AVAIL=$(pveam available 2>/dev/null | grep -E "$TEMPLATE" | grep -oE '[^ ]*debian-12-standard[^ ]*' | sort -V | tail -1)
  [ -n "$AVAIL" ] || die "No Debian template found. Please download one manually with 'pveam download local <template>'."
  pveam download local "$AVAIL" >/dev/null 2>&1 || die "Template download failed."
  TEMPLATE_FILE=$(pveam list local 2>/dev/null | grep -E "$TEMPLATE" | grep -oE '[^ ]*vztmpl/[^ ]*' | sort -V | tail -1)
fi
[ -n "$TEMPLATE_FILE" ] || die "Could not determine the template."
msg_ok "Template: $TEMPLATE_FILE"

# ---------------------------------------------------------------------------
# 4) Create the LXC
# ---------------------------------------------------------------------------
CT_DISK="${CT_DISK:-$CT_DISK_DEFAULT}"; CT_RAM="${CT_RAM:-$CT_RAM_DEFAULT}"; CT_CORES="${CT_CORES:-$CT_CORES_DEFAULT}"
if [ -n "$NET_DHCP" ]; then
  NET0="name=eth0,bridge=${NET_BRIDGE},ip=dhcp"
else
  NET0="name=eth0,bridge=${NET_BRIDGE},ip=${NET_IP},gw=${NET_GW}"
fi
msg_info "Creating LXC $CTID ($CT_HOSTNAME, ${CT_CORES} core(s), ${CT_RAM} MB RAM, ${CT_DISK} GB)..."
pct create "$CTID" "$TEMPLATE_FILE" \
  --hostname "$CT_HOSTNAME" \
  --cores "$CT_CORES" --memory "$CT_RAM" --swap 0 \
  --rootfs "${STORAGE}:${CT_DISK}" \
  --net0 "$NET0" \
  --unprivileged 1 \
  --onboot 1 \
  --start 1 >/dev/null || die "pct create failed."
msg_ok "LXC $CTID created and started."

msg_info "Waiting for container network..."
CT_IP=""
for i in $(seq 1 60); do
  CT_IP=$(pct exec "$CTID" -- sh -c 'ip -4 -o addr show dev eth0 2>/dev/null' | awk '{print $4}' | cut -d/ -f1 | head -1)
  [ -n "$CT_IP" ] && break
  sleep 2
done
[ -n "$CT_IP" ] || die "Container did not get an IP address."
msg_ok "Container IP: $CT_IP"

msg_info "Installing python3 in the container (waiting for network)..."
APT_OK=""
for i in $(seq 1 6); do
  if pct exec "$CTID" -- sh -c 'apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq python3 >/dev/null 2>&1'; then APT_OK=1; break; fi
  msg_info "apt not ready yet, waiting..."; sleep 10
done
[ -n "$APT_OK" ] || die "python3 installation in the container failed."
msg_ok "python3 ready in the container."

# ---------------------------------------------------------------------------
# 5) Stage all files
# ---------------------------------------------------------------------------
msg_info "Staging files..."
mkdir -p "$TMP/stage"

cat > "$TMP/stage/paperledger.py" <<'BRIDGE_PY_EOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Paperless-ngx -> ezBookkeeping Brueckendienst
=============================================

Empfaengt Workflow-Webhooks von Paperless-ngx (Dokumenttyp/Tag "Rechnung"),
liest das Dokument samt OCR-Text ueber die Paperless-REST-API, extrahiert
Rechnungsbetrag und Rechnungsdatum und legt die Buchung ueber die
ezBookkeeping-REST-API an ("transactions/add.json").

Designziele:
  * Nur Python-Standardbibliothek (keine pip-Abhaengigkeiten, Python >= 3.9)
  * Vollstaendig lokal betreibbar (keine Cloud, kein LLM)
  * Idempotent: jede Paperless-Dokument-ID wird nur einmal gebucht (SQLite)
  * Konservativ: im Zweifel wird nicht gebucht, sondern geloggt

Konfiguration erfolgt ausschliesslich ueber Umgebungsvariablen (.env wird
ebenfalls gelesen), siehe README.md.

Selbsttest:   python3 paperledger.py --selftest
Start:        python3 paperledger.py
"""

import argparse
import hmac
import json
import logging
import os
import re
import sqlite3
import sys
import threading
from datetime import datetime, date
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib import request as urlreq
from urllib.error import HTTPError, URLError
from zoneinfo import ZoneInfo

LOG = logging.getLogger("paperledger")

# ---------------------------------------------------------------------------
# Konfiguration
# ---------------------------------------------------------------------------

DEFAULT_ENV_FILE = ".env"


def load_env_file(path: str = DEFAULT_ENV_FILE) -> None:
    """Laedt eine einfache .env-Datei (KEY=VALUE) in os.environ, falls vorhanden."""
    if not os.path.exists(path):
        return
    with open(path, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, _, value = line.partition("=")
            key = key.strip()
            value = value.strip().strip('"').strip("'")
            if key and key not in os.environ:
                os.environ[key] = value


class ConfigError(Exception):
    pass


class Config:
    """Alle Einstellungen aus Umgebungsvariablen."""

    def __init__(self) -> None:
        self.host = os.environ.get("BRIDGE_HOST", "0.0.0.0")
        self.port = int(os.environ.get("BRIDGE_PORT", "8080"))
        self.webhook_token = self._req("WEBHOOK_TOKEN")
        self.paperless_url = self._req("PAPERLESS_URL").rstrip("/")
        self.paperless_token = self._req("PAPERLESS_TOKEN")
        self.ebk_url = self._req("EBK_URL").rstrip("/")
        self.ebk_token = self._req("EBK_TOKEN")
        self.ebk_timezone = os.environ.get("EBK_TIMEZONE", "Europe/Berlin")
        self.ebk_account_id = self._req("EBK_ACCOUNT_ID")
        self.default_category = os.environ.get("EBK_DEFAULT_CATEGORY", "").strip()
        self.tag_name = os.environ.get("EBK_TAG_NAME", "Paperless").strip() or "Paperless"
        self.required_document_type = os.environ.get("REQUIRED_DOCUMENT_TYPE", "").strip()
        self.state_db = os.environ.get("STATE_DB", "state.db")
        self.dry_run = os.environ.get("DRY_RUN", "").strip().lower() in ("1", "true", "yes", "on")
        self.strict_amount = os.environ.get("AMOUNT_STRICT", "true").strip().lower() not in ("0", "false", "no", "off")
        self.category_map = self._parse_category_map(os.environ.get("CATEGORY_MAP", "").strip())
        if not self.default_category and not self.category_map:
            raise ConfigError("Weder EBK_DEFAULT_CATEGORY noch CATEGORY_MAP konfiguriert.")

    @staticmethod
    def _req(name: str) -> str:
        value = os.environ.get(name, "").strip()
        if not value:
            raise ConfigError("Erforderliche Umgebungsvariable %s ist nicht gesetzt." % name)
        return value

    @staticmethod
    def _parse_category_map(raw: str):
        if not raw:
            return []
        try:
            data = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise ConfigError("CATEGORY_MAP enthaelt kein gueltiges JSON: %s" % exc)
        rules = []
        if isinstance(data, dict):
            data = [{"category": cat, "match": matches} for cat, matches in data.items()]
        for entry in data:
            category = str(entry.get("category", "")).strip()
            matches = entry.get("match", [])
            if isinstance(matches, str):
                matches = [matches]
            matches = [str(m).strip().lower() for m in matches if str(m).strip()]
            if category and matches:
                rules.append({"category": category, "match": matches})
        return rules

    def match_category(self, haystack: str) -> str:
        """Liefert den Kategorienamen fuer einen Absender-/Titeltext oder ''."""
        haystack = (haystack or "").lower()
        for rule in self.category_map:
            if any(m in haystack for m in rule["match"]):
                return rule["category"]
        return ""


# ---------------------------------------------------------------------------
# HTTP-Hilfsfunktionen (nur Standardbibliothek)
# ---------------------------------------------------------------------------

def http_json(method: str, url: str, headers=None, payload=None, timeout: int = 20):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urlreq.Request(url, data=data, method=method)
    req.add_header("Content-Type", "application/json")
    req.add_header("Accept", "application/json")
    for key, value in (headers or {}).items():
        req.add_header(key, value)
    with urlreq.urlopen(req, timeout=timeout) as resp:
        body = resp.read().decode("utf-8", "replace")
    if not body.strip():
        return {}
    parsed = json.loads(body)
    if isinstance(parsed, dict) and parsed.get("success") is False:
        raise RuntimeError("API-Fehlerantwort: %s" % parsed.get("errorMessage", parsed))
    return parsed


# ---------------------------------------------------------------------------
# ezBookkeeping-Client
# ---------------------------------------------------------------------------

class EzBookkeeping:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.base = cfg.ebk_url + "/api/v1"
        self._categories = None
        self._tags = None

    @property
    def _auth(self):
        return {
            "Authorization": "Bearer %s" % self.cfg.ebk_token,
            "X-Timezone-Name": self.cfg.ebk_timezone,
        }

    def _get(self, path: str):
        return http_json("GET", self.base + "/" + path, headers=self._auth)

    def _post(self, path: str, payload: dict):
        return http_json("POST", self.base + "/" + path, headers=self._auth, payload=payload)

    def categories(self) -> dict:
        """Kategorienamen (kleingeschrieben) -> ID, inkl. Unterkategorien."""
        if self._categories is None:
            result = self._get("transaction/categories/list.json").get("result") or []
            if isinstance(result, dict):
                # ezBookkeeping liefert Kategorien gruppiert nach Transaktionstyp
                lists = list(result.values())
            else:
                lists = [result]
            flat = {}

            def walk(items):
                for item in items or []:
                    name = str(item.get("name", "")).strip()
                    if name:
                        flat[name.lower()] = str(item.get("id"))
                    walk(item.get("subCategories"))

            for lst in lists:
                walk(lst)
            self._categories = flat
        return self._categories

    def tags(self) -> dict:
        if self._tags is None:
            result = self._get("transaction/tags/list.json").get("result") or []
            self._tags = {
                str(t.get("name", "")).strip().lower(): str(t.get("id"))
                for t in result or []
                if t.get("name")
            }
        return self._tags

    def ensure_tag(self, name: str) -> str:
        """Liefert die Tag-ID; legt das Tag an, falls es nicht existiert."""
        tag_id = self.tags().get(name.lower())
        if tag_id:
            return tag_id
        result = self._post("transaction/tags/add.json", {"name": name})
        tag_id = None
        if isinstance(result, dict):
            inner = result.get("result")
            if isinstance(inner, dict):
                tag_id = inner.get("id")
        if not tag_id:
            raise RuntimeError("Tag '%s' konnte nicht erzeugt werden: %s" % (name, result))
        self._tags = None  # Cache neu laden
        LOG.info("Tag '%s' in ezBookkeeping angelegt (ID %s).", name, tag_id)
        return str(tag_id)

    def add_expense(self, amount_cents: int, when: datetime, category_id: str,
                    account_id: str, tag_ids, comment: str) -> str:
        payload = {
            "type": 3,  # Expense
            "time": int(when.timestamp()),
            "utcOffset": int(when.utcoffset().total_seconds() // 60),
            "sourceAccountId": str(account_id),
            "sourceAmount": int(amount_cents),
            "categoryId": str(category_id),
            "comment": comment,
        }
        if tag_ids:
            payload["tagIds"] = [str(t) for t in tag_ids]
        result = self._post("transactions/add.json", payload)
        tx_id = None
        if isinstance(result, dict):
            inner = result.get("result")
            if isinstance(inner, dict):
                tx_id = inner.get("id")
        return str(tx_id) if tx_id else ""


# ---------------------------------------------------------------------------
# Paperless-ngx-Client
# ---------------------------------------------------------------------------

class Paperless:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.base = cfg.paperless_url

    def _get(self, path: str):
        return http_json("GET", self.base + path, headers={
            "Authorization": "Token %s" % self.cfg.paperless_token,
        })

    def get_document(self, doc_id: int) -> dict:
        return self._get("/api/documents/%d/" % doc_id)

    def get_correspondent_name(self, correspondent_id) -> str:
        if not correspondent_id:
            return ""
        try:
            data = self._get("/api/correspondents/%s/" % correspondent_id)
            return str(data.get("name", "") or "")
        except (HTTPError, URLError, RuntimeError, ValueError) as exc:
            LOG.warning("Absender %s konnte nicht geladen werden: %s", correspondent_id, exc)
            return ""

    def get_document_type_name(self, document_type_id) -> str:
        if not document_type_id:
            return ""
        try:
            data = self._get("/api/document_types/%s/" % document_type_id)
            return str(data.get("name", "") or "")
        except (HTTPError, URLError, RuntimeError, ValueError) as exc:
            LOG.warning("Dokumenttyp %s konnte nicht geladen werden: %s", document_type_id, exc)
            return ""


# ---------------------------------------------------------------------------
# Extraktion: Betrag und Datum aus OCR-Text
# ---------------------------------------------------------------------------

# Stichworte in Prioritaetsreihenfolge (erste Treffer gewinnen)
AMOUNT_KEYWORDS = [
    "zu zahlender betrag", "zahlungsbetrag", "amount due", "total due",
    "grand total", "gesamtbetrag", "gesamtsumme", "endbetrag",
    "rechnungsbetrag", "rechnungssumme", "balance due", "fällig",
    "faellig", "summe", "total",
]

CURRENCY_RE = re.compile(r"(€|\$|£|EUR|USD|GBP|CHF|Euro)", re.IGNORECASE)
DATE_DE_RE = re.compile(r"\b(\d{1,2})\.(\d{1,2})\.(\d{4})\b")
DATE_ISO_RE = re.compile(r"\b(\d{4})-(\d{1,2})-(\d{1,2})\b")
# Deutsche Formate (1.234,56 / 89,00), englische Formate (1,234.56 / 89.00)
AMOUNT_RE = re.compile(
    r"\d{1,3}(?:\.\d{3})+,\d{2}"
    r"|\d{1,3}(?:,\d{3})+\.\d{2}"
    r"|\d+,\d{2}"
    r"|\d+\.\d{2}"
)


def _strip_dates(line: str) -> str:
    line = DATE_DE_RE.sub(" ", line)
    return DATE_ISO_RE.sub(" ", line)


def _parse_amount_to_cents(raw: str):
    raw = raw.strip()
    has_comma = "," in raw
    has_dot = "." in raw
    if has_comma and has_dot:
        if raw.rfind(",") > raw.rfind("."):  # 1.234,56
            raw = raw.replace(".", "").replace(",", ".")
        else:  # 1,234.56
            raw = raw.replace(",", "")
    elif has_comma:  # 89,00
        raw = raw.replace(",", ".")
    # nur Punkt: 89.00 -> bereits Punkt als Dezimaltrenner
    try:
        return int(round(float(raw) * 100))
    except ValueError:
        return None


def _amounts_in_line(line: str):
    """Alle Betraege einer Zeile als Cent-Werte; Datumsmuster werden entfernt."""
    amounts = []
    for match in AMOUNT_RE.findall(_strip_dates(line)):
        cents = _parse_amount_to_cents(match)
        if cents is not None:
            amounts.append(cents)
    return amounts


def extract_amount_cents(text: str, strict: bool = True):
    """
    Ermittelt den Rechnungsbetrag in Cent.
    Strategie: Zeilen mit Stichworten (Rechnungsbetrag, Gesamtbetrag, ...)
    in Prioritaetsreihenfolge; dort zaehlt der letzte Betrag der Zeile.
    Im Nicht-Strict-Modus faellt die Suche auf die groesste Summe in
    waehrungsmarkierten Zeilen zurueck.
    """
    lines = [ln.strip() for ln in (text or "").splitlines() if ln.strip()]
    for keyword in AMOUNT_KEYWORDS:
        for line in lines:
            if keyword in line.lower():
                amounts = _amounts_in_line(line)
                if amounts:
                    return amounts[-1]
    if strict:
        return None
    candidates = []
    for line in lines:
        if CURRENCY_RE.search(line):
            candidates.extend(_amounts_in_line(line))
    return max(candidates) if candidates else None


def extract_invoice_date(text: str):
    """Ermittelt das Rechnungsdatum; Rueckgabe datetime.date oder None."""
    lines = [ln.strip() for ln in (text or "").splitlines() if ln.strip()]
    for keyword in ("rechnungsdatum", "datum", "date"):
        for line in lines:
            if keyword in line.lower():
                found = _first_date_in_text(line)
                if found:
                    return found
    return _first_date_in_text(text or "")


def _first_date_in_text(text: str):
    match = DATE_DE_RE.search(text)
    if match:
        day, month, year = (int(g) for g in match.groups())
        try:
            return date(year, month, day)
        except ValueError:
            pass
    match = DATE_ISO_RE.search(text)
    if match:
        year, month, day = (int(g) for g in match.groups())
        try:
            return date(year, month, day)
        except ValueError:
            pass
    return None


# ---------------------------------------------------------------------------
# Zustand (Idempotenz)
# ---------------------------------------------------------------------------

class State:
    def __init__(self, path: str):
        self.conn = sqlite3.connect(path, check_same_thread=False)
        self.lock = threading.Lock()
        with self.lock:
            self.conn.execute(
                "CREATE TABLE IF NOT EXISTS bookings ("
                " paperless_id INTEGER PRIMARY KEY,"
                " ebk_transaction_id TEXT,"
                " title TEXT,"
                " amount_cents INTEGER,"
                " category TEXT,"
                " booked_at TEXT)"
            )
            self.conn.commit()

    def already_booked(self, paperless_id: int) -> bool:
        with self.lock:
            row = self.conn.execute(
                "SELECT 1 FROM bookings WHERE paperless_id = ?", (paperless_id,)
            ).fetchone()
        return row is not None

    def record(self, paperless_id: int, ebk_id: str, title: str,
               amount_cents: int, category: str) -> None:
        with self.lock:
            self.conn.execute(
                "INSERT OR REPLACE INTO bookings VALUES (?, ?, ?, ?, ?, ?)",
                (paperless_id, ebk_id, title, amount_cents, category,
                 datetime.now().isoformat(timespec="seconds")),
            )
            self.conn.commit()


# ---------------------------------------------------------------------------
# Verarbeitungslogik
# ---------------------------------------------------------------------------

class ProcessingError(Exception):
    def __init__(self, message: str, http_status: int = 422):
        super().__init__(message)
        self.http_status = http_status


def process_document(cfg: Config, state: State, ebk: EzBookkeeping,
                     paperless: Paperless, doc_id: int, doc_url: str = "") -> dict:
    if state.already_booked(doc_id):
        return {"status": "duplicate", "document_id": doc_id}

    doc = paperless.get_document(doc_id)
    title = str(doc.get("title") or "Dokument %d" % doc_id)
    content = str(doc.get("content") or "")

    # Sicherheitsabfrage Dokumenttyp (der Workflow filtert bereits,
    # dies ist die zweite Kontrolle auf Seiten der Bruecke).
    if cfg.required_document_type:
        type_name = paperless.get_document_type_name(doc.get("document_type"))
        if type_name.lower() != cfg.required_document_type.lower():
            LOG.info("Dokument %d uebersprungen: Dokumenttyp '%s' != '%s'.",
                     doc_id, type_name, cfg.required_document_type)
            return {"status": "skipped", "document_id": doc_id, "reason": "document_type"}

    correspondent = paperless.get_correspondent_name(doc.get("correspondent"))

    amount_cents = extract_amount_cents(content, strict=cfg.strict_amount)
    if amount_cents is None or amount_cents <= 0:
        raise ProcessingError(
            "Kein Rechnungsbetrag im OCR-Text von Dokument %d gefunden "
            "(AMOUNT_STRICT=%s). Nicht gebucht." % (doc_id, cfg.strict_amount))

    invoice_date = extract_invoice_date(content)
    fallback_date = None
    for field in ("created", "added"):
        raw = doc.get(field)
        if raw:
            found = _first_date_in_text(str(raw))
            if found:
                fallback_date = found
                break
    use_date = invoice_date or fallback_date
    if use_date is None:
        raise ProcessingError("Weder Rechnungsdatum noch Paperless-Datum "
                               "fuer Dokument %d ermittelbar." % doc_id)
    when = datetime(use_date.year, use_date.month, use_date.day,
                    tzinfo=ZoneInfo(cfg.ebk_timezone))

    # Kategorie bestimmen
    category_name = cfg.match_category("%s %s" % (correspondent, title))
    if not category_name:
        category_name = cfg.default_category
    categories = ebk.categories()
    category_id = categories.get(category_name.lower())
    if not category_id:
        raise ProcessingError(
            "Kategorie '%s' existiert nicht in ezBookkeeping "
            "(vorhanden: %s)." % (category_name, ", ".join(sorted(categories)) or "-"))

    tag_id = ebk.ensure_tag(cfg.tag_name)
    comment = "Paperless #%d: %s | %s" % (
        doc_id, title, correspondent or "unbekannter Absender")
    if doc_url:
        comment += " | " + doc_url

    if cfg.dry_run:
        LOG.info("[DRY-RUN] Wuerde buchen: %.2f am %s, Kategorie '%s', "
                 "Kommentar '%s'", amount_cents / 100.0, when.date().isoformat(),
                 category_name, comment)
        return {"status": "dry_run", "document_id": doc_id,
                "amount_cents": amount_cents, "date": when.date().isoformat(),
                "category": category_name}

    ebk_id = ebk.add_expense(
        amount_cents=amount_cents, when=when, category_id=category_id,
        account_id=cfg.ebk_account_id, tag_ids=[tag_id], comment=comment)
    state.record(doc_id, ebk_id, title, amount_cents, category_name)
    LOG.info("Dokument %d gebucht: %.2f in Kategorie '%s' (ezBookkeeping-ID %s).",
             doc_id, amount_cents / 100.0, category_name, ebk_id or "?")
    return {"status": "booked", "document_id": doc_id,
            "transaction_id": ebk_id, "amount_cents": amount_cents,
            "date": when.date().isoformat(), "category": category_name}


# ---------------------------------------------------------------------------
# HTTP-Server
# ---------------------------------------------------------------------------

class BridgeHandler(BaseHTTPRequestHandler):
    server_version = "Paperledger/1.0"
    cfg = None       # wird von serve() gesetzt
    state = None
    ebk = None
    paperless = None

    def log_message(self, fmt, *args):  # noqa: A003
        LOG.debug("HTTP: " + fmt, *args)

    def _send(self, status: int, payload: dict):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):  # noqa: N802
        if self.path == "/healthz":
            self._send(200, {"status": "ok"})
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self):  # noqa: N802
        if self.path != "/webhook/paperless":
            self._send(404, {"error": "not found"})
            return
        expected = self.cfg.webhook_token.encode("utf-8")
        received = (self.headers.get("X-Webhook-Token") or "").encode("utf-8")
        if not expected or not hmac.compare_digest(expected, received):
            LOG.warning("Webhook mit ungueltigem Token abgewiesen (%s).",
                        self.client_address[0])
            self._send(401, {"error": "unauthorized"})
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
            payload = json.loads(self.rfile.read(length).decode("utf-8", "replace"))
        except (ValueError, json.JSONDecodeError) as exc:
            self._send(400, {"error": "invalid payload: %s" % exc})
            return
        try:
            result = handle_webhook(self.cfg, self.state, self.ebk,
                                    self.paperless, payload)
            self._send(200, result)
        except ProcessingError as exc:
            LOG.warning("Verarbeitung abgelehnt: %s", exc)
            self._send(exc.http_status, {"status": "error", "error": str(exc)})
        except (HTTPError, URLError, RuntimeError, ValueError, KeyError) as exc:
            LOG.exception("Fehler bei der Verarbeitung: %s", exc)
            self._send(502, {"status": "error", "error": str(exc)})


def handle_webhook(cfg: Config, state: State, ebk: EzBookkeeping,
                   paperless: Paperless, payload: dict) -> dict:
    doc_id = payload.get("id", payload.get("document_id"))
    try:
        doc_id = int(str(doc_id).strip())
    except (TypeError, ValueError):
        raise ProcessingError("Webhook enthaelt keine brauchbare Dokument-ID: %r" % doc_id,
                              http_status=400)
    LOG.info("Webhook fuer Dokument %d empfangen (event=%s).",
             doc_id, payload.get("event", "?"))
    return process_document(cfg, state, ebk, paperless, doc_id,
                            doc_url=str(payload.get("doc_url") or ""))


def serve(cfg: Config) -> None:
    state = State(cfg.state_db)
    ebk = EzBookkeeping(cfg)
    paperless = Paperless(cfg)
    BridgeHandler.cfg = cfg
    BridgeHandler.state = state
    BridgeHandler.ebk = ebk
    BridgeHandler.paperless = paperless
    httpd = ThreadingHTTPServer((cfg.host, cfg.port), BridgeHandler)
    LOG.info("Brueckendienst laeuft auf %s:%d (Dry-Run: %s).",
             cfg.host, cfg.port, cfg.dry_run)
    LOG.info("Paperless: %s | ezBookkeeping: %s | Zeitzone: %s",
             cfg.paperless_url, cfg.ebk_url, cfg.ebk_timezone)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        LOG.info("Beendet.")


# ---------------------------------------------------------------------------
# Selbsttest
# ---------------------------------------------------------------------------

SAMPLE_INVOICE = """
Stadtwerke Musterstadt GmbH
Kundennummer: 123456
Rechnungsdatum: 15.03.2026
Verbrauchszeitraum: 01.01.2026 - 28.02.2026

Position 1: Grundpreis            12,90 EUR
Position 2: Verbrauch 4.500 kWh  108,00 EUR
Zwischensumme                   120,90 EUR
Umsatzsteuer 19 %                 22,97 EUR
Rechnungsbetrag                 143,87 EUR
Zahlbar bis: 28.03.2026
"""

SAMPLE_INVOICE_DOT = """
ACME Corp
Invoice Date: 2026-04-02
Subtotal: 45.10
Total due: 1,234.56 EUR
"""

SAMPLE_NO_AMOUNT = "Beispieltext ohne jeden Betrag. Datum: 01.02.2026"


def selftest() -> int:
    failures = []

    def check(name, actual, expected):
        if actual != expected:
            failures.append("%s: erwartet %r, erhalten %r" % (name, expected, actual))
            print("FAIL  %s: erwartet %r, erhalten %r" % (name, expected, actual))
        else:
            print("OK    %s" % name)

    check("Betrag deutsch (Rechnungsbetrag)",
          extract_amount_cents(SAMPLE_INVOICE), 14387)
    check("Betrag englisch (Total due, Punkt-Dezimal)",
          extract_amount_cents(SAMPLE_INVOICE_DOT), 123456)
    check("Kein Betrag -> None (strict)",
          extract_amount_cents(SAMPLE_NO_AMOUNT, strict=True), None)
    check("Datum deutsch", extract_invoice_date(SAMPLE_INVOICE).isoformat(), "2026-03-15")
    check("Datum ISO", extract_invoice_date(SAMPLE_INVOICE_DOT).isoformat(), "2026-04-02")
    check("Tausenderpunkt deutsch", _parse_amount_to_cents("1.234,56"), 123456)
    check("Komma ohne Waehrung", _parse_amount_to_cents("89,00"), 8900)
    check("Englische Tausender", _parse_amount_to_cents("1,234.56"), 123456)
    check("Datum wird nicht als Betrag gelesen",
          _amounts_in_line("Datum: 15.03.2026 Betrag 10,00 EUR"), [1000])
    check("Fallback groesster Betrag (non-strict)",
          extract_amount_cents("Zeile A: 5,00 EUR\nZeile B: 7,00 EUR",
                               strict=False), 700)

    # Kategorie-Zuordnung
    os.environ.setdefault("WEBHOOK_TOKEN", "t")
    os.environ.setdefault("PAPERLESS_URL", "http://localhost")
    os.environ.setdefault("PAPERLESS_TOKEN", "t")
    os.environ.setdefault("EBK_URL", "http://localhost")
    os.environ.setdefault("EBK_TOKEN", "t")
    os.environ.setdefault("EBK_ACCOUNT_ID", "1")
    os.environ["CATEGORY_MAP"] = json.dumps(
        [{"category": "Strom", "match": ["Stadtwerke", "Energie"]},
         {"category": "Internet", "match": ["Vodafone", "Telekom"]}])
    os.environ.pop("EBK_DEFAULT_CATEGORY", None)
    cfg = Config()
    check("Kategorie Stadtwerke", cfg.match_category("Stadtwerke Musterstadt GmbH"), "Strom")
    check("Kategorie unbekannt -> Standard", cfg.match_category("Unbekannt X"), "")

    if failures:
        print("\n%d Test(s) fehlgeschlagen." % len(failures))
        return 1
    print("\nAlle Tests bestanden.")
    return 0


# ---------------------------------------------------------------------------
# Einsprungspunkt
# ---------------------------------------------------------------------------

def main() -> int:
    parser = argparse.ArgumentParser(description="Paperless-ngx -> ezBookkeeping Bruecke")
    parser.add_argument("--selftest", action="store_true", help="Extraktionstests ausfuehren und beenden")
    parser.add_argument("--env-file", default=DEFAULT_ENV_FILE, help="Pfad zur .env-Datei")
    args = parser.parse_args()

    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
        stream=sys.stdout,
    )
    load_env_file(args.env_file)

    if args.selftest:
        return selftest()

    try:
        cfg = Config()
    except ConfigError as exc:
        LOG.error("Konfigurationsfehler: %s", exc)
        return 2
    serve(cfg)
    return 0


if __name__ == "__main__":
    sys.exit(main())
BRIDGE_PY_EOF


cat > "$TMP/stage/setup_server.py" <<'SETUP_PY_EOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Web-based setup for paperledger.

Serves a single setup page and a small JSON API that validates the user
input against Paperless-ngx and ezBookkeeping, writes the .env, starts the
bridge service and runs a connection test. Python standard library only.

The page requires a login (e-mail + password). The credentials are stored
only as a PBKDF2 hash in setup.auth, created by the installer or with
  python3 setup_server.py --set-login
A successful login creates a server-side session (HttpOnly cookie).
Failed attempts are rate limited (5 tries, then 15 minutes lockout).

Endpoints (JSON, guarded by the session cookie):
  POST /api/login          e-mail + password -> session cookie
  POST /api/logout         invalidate the session
  GET  /api/state          configured? bridge running?
  POST /api/scan           optional /24 network scan for both services
  POST /api/check/paperless
  POST /api/check/ebk      returns accounts + categories on success
  POST /api/save           write .env, enable+start bridge, health check
  POST /api/test           connection test incl. 0.01 EUR test booking
  POST /api/reveal         returns the WEBHOOK_TOKEN from the .env
  POST /api/finish         stop and disable this setup server
"""

import hashlib
import hmac
import json
import os
import re
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import urllib.error
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

APP_DIR = os.environ.get("BRIDGE_APP_DIR", "/opt/paperledger")
ENV_PATH = os.path.join(APP_DIR, ".env")
AUTH_PATH = os.path.join(APP_DIR, "setup.auth")
BUNDLE_PATH = os.path.join(APP_DIR, "server-certs.pem")
SETUP_SERVICE = "paperledger-setup"
BRIDGE_SERVICE = "paperledger"
BRIDGE_PORT = 8080
SETUP_PORT = int(os.environ.get("SETUP_PORT", "8081"))
SERVICE_NAME = "paperledger"

LOG = lambda *a: print(time.strftime("%Y-%m-%d %H:%M:%S"), *a, file=sys.stdout, flush=True)


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# login (e-mail + password, PBKDF2), sessions, rate limiting
# ---------------------------------------------------------------------------

PBKDF2_ITERATIONS = 240000
SESSION_TTL = 12 * 3600
SESSION_COOKIE = "plsetup_session"
MAX_FAILS = 5
LOCKOUT_SECONDS = 900

SESSIONS = {}
SESSIONS_LOCK = threading.Lock()
FAILED = {}
FAILED_LOCK = threading.Lock()
TLS_ON = False


def norm_email(email):
    return (email or "").strip().lower()


def hash_password(password, salt_hex, iterations=PBKDF2_ITERATIONS):
    return hashlib.pbkdf2_hmac("sha256", (password or "").encode("utf-8"),
                               bytes.fromhex(salt_hex), iterations).hex()


def load_auth():
    try:
        with open(AUTH_PATH, "r", encoding="utf-8") as fh:
            a = json.load(fh)
        if a.get("email") and a.get("salt") and a.get("hash"):
            return a
    except (OSError, ValueError):
        pass
    return None


def check_login(email, password):
    """Constant-time check; always runs the hash to avoid timing leaks."""
    a = load_auth()
    if not a:
        time.sleep(0.5)
        return False
    calc = hash_password(password, a["salt"], int(a.get("iterations") or PBKDF2_ITERATIONS))
    return (hmac.compare_digest(norm_email(email), a["email"])
            and hmac.compare_digest(calc, a["hash"]))


def create_session():
    tok = secrets.token_hex(32)
    now = time.time()
    with SESSIONS_LOCK:
        for k in [k for k, v in SESSIONS.items() if v < now]:
            del SESSIONS[k]
        SESSIONS[tok] = now + SESSION_TTL
    return tok


def session_valid(tok):
    with SESSIONS_LOCK:
        exp = SESSIONS.get(tok)
        if exp is not None and exp > time.time():
            SESSIONS[tok] = time.time() + SESSION_TTL
            return True
    return False


def drop_session(tok):
    with SESSIONS_LOCK:
        SESSIONS.pop(tok, None)


def fail_lockout_left(ip):
    with FAILED_LOCK:
        rec = FAILED.get(ip)
        if rec and rec[1] > time.time():
            return int(rec[1] - time.time())
    return 0


def fail_register(ip):
    with FAILED_LOCK:
        rec = FAILED.get(ip) or [0, 0.0]
        rec[0] += 1
        if rec[0] >= MAX_FAILS:
            rec = [0, time.time() + LOCKOUT_SECONDS]
        FAILED[ip] = rec


def fail_reset(ip):
    with FAILED_LOCK:
        FAILED.pop(ip, None)


def read_password():
    pf = os.environ.get("SETUP_PASS_FILE")
    if pf:
        with open(pf, "r", encoding="utf-8") as fh:
            return fh.read().strip("\r\n")
    return os.environ.get("SETUP_PASS") or ""


def cmd_set_login():
    """Create or replace the login credentials (setup.auth)."""
    import getpass
    email = norm_email(os.environ.get("SETUP_EMAIL"))
    password = read_password()
    if not email or not password:
        while True:
            email = norm_email(input("E-mail address for the setup login: "))
            if re.match(r"^[^@\s]+@[^@\s]+\.[^@\s]+$", email):
                break
            print("Please enter a valid e-mail address.")
        while True:
            password = getpass.getpass("Password (min. 8 characters): ")
            if len(password) >= 8:
                break
            print("Password too short (min. 8 characters).")
        if getpass.getpass("Repeat password: ") != password:
            print("Passwords do not match.")
            return 1
    if len(password) < 8:
        print("Password too short (min. 8 characters).")
        return 1
    if not re.match(r"^[^@\s]+@[^@\s]+\.[^@\s]+$", email):
        print("Invalid e-mail address.")
        return 1
    salt = secrets.token_hex(16)
    rec = {"email": email, "salt": salt,
           "hash": hash_password(password, salt),
           "iterations": PBKDF2_ITERATIONS}
    with open(AUTH_PATH, "w", encoding="utf-8") as fh:
        json.dump(rec, fh)
    os.chmod(AUTH_PATH, 0o600)
    print("Login credentials written to %s" % AUTH_PATH)
    return 0


def container_ip():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(2)
        s.connect(("1.1.1.1", 53))
        ip = s.getsockname()[0]
        s.close()
        if ip and not ip.startswith("127."):
            return ip
    except OSError:
        pass
    try:
        out = subprocess.run(["ip", "-4", "-o", "addr", "show", "dev", "eth0"],
                             capture_output=True, text=True, timeout=5).stdout
        m = re.search(r"inet (\d+\.\d+\.\d+\.\d+)", out)
        if m:
            return m.group(1)
    except Exception:
        pass
    return "127.0.0.1"


def get_ctx():
    if os.path.exists(BUNDLE_PATH):
        os.environ["SSL_CERT_FILE"] = BUNDLE_PATH
    return ssl.create_default_context()


def call_api(method, url, headers=None, payload=None, timeout=15, relaxed=False):
    h = dict(headers or {})
    data = json.dumps(payload).encode() if payload is not None else None
    if data:
        h["Content-Type"] = "application/json"
    r = urllib.request.Request(url, data=data, method=method, headers=h)
    ctx = None
    if urllib.parse.urlparse(url).scheme == "https":
        if relaxed:
            ctx = ssl._create_unverified_context()
        else:
            ctx = get_ctx()
    try:
        with urllib.request.urlopen(r, timeout=timeout, context=ctx) as resp:
            body = resp.read().decode("utf-8", "replace") or "{}"
            try:
                return resp.status, json.loads(body)
            except json.JSONDecodeError:
                return resp.status, {"raw": body[:200]}
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read().decode("utf-8", "replace"))
        except Exception:
            return e.code, {}
    except Exception as e:
        return 0, {"error": str(e)}


def sans_from_pem(pem):
    try:
        with tempfile.NamedTemporaryFile("w", suffix=".pem", delete=False) as fh:
            fh.write(pem)
            path = fh.name
        try:
            info = ssl._ssl._test_decode_cert(path)
        finally:
            os.unlink(path)
        dns, ips = [], []
        for kind, value in info.get("subjectAltName") or []:
            if kind == "DNS":
                dns.append(value)
            elif kind == "IP Address":
                ips.append(value)
        return dns, ips
    except Exception:
        return [], []


def append_to_bundle(pem):
    existing = ""
    try:
        with open(BUNDLE_PATH, "r", encoding="utf-8") as fh:
            existing = fh.read()
    except OSError:
        pass
    if pem.strip() not in existing:
        with open(BUNDLE_PATH, "a", encoding="utf-8") as fh:
            fh.write(pem.strip() + "\n")
    os.environ["SSL_CERT_FILE"] = BUNDLE_PATH


def add_hosts_entry(ip, name):
    try:
        with open("/etc/hosts", "r", encoding="utf-8") as fh:
            hosts = fh.read()
        if name not in hosts:
            with open("/etc/hosts", "a", encoding="utf-8") as fh:
                fh.write("%s %s\n" % (ip, name))
        return True
    except OSError:
        return False


def resolve_tls(url):
    """
    Make https endpoints work with self-signed certificates without
    changing the bridge code:
      - if the certificate already verifies: nothing to do
      - otherwise: fetch the server certificate; if the URL host is covered
        by the SAN, store the certificate in the bundle (SSL_CERT_FILE)
      - if not: use the first DNS SAN instead, add an /etc/hosts mapping
        and rewrite the URL to that hostname.
    Returns (url, notes).
    """
    p = urllib.parse.urlparse(url)
    if p.scheme != "https":
        return url, []
    host, port = p.hostname, p.port or 443
    notes = []
    try:
        with socket.create_connection((host, port), timeout=8):
            pass
        probe = ssl.create_default_context()
        with socket.create_connection((host, port), timeout=8) as sock:
            with probe.wrap_socket(sock, server_hostname=host):
                pass
    except ssl.SSLCertVerificationError:
        try:
            pem = ssl.get_server_certificate((host, port))
        except Exception as e:
            return url, ["Could not fetch the server certificate: %s" % e]
        dns, ips = sans_from_pem(pem)
        if host in dns or host in ips:
            append_to_bundle(pem)
            notes.append("Server certificate stored for TLS verification.")
        else:
            if dns:
                chosen = dns[0]
                # connect address: resolve host (or use it directly if it is an IP)
                addr = host if re.match(r"^\d+\.\d+\.\d+\.\d+$", host) else \
                    socket.gethostbyname(host)
                if add_hosts_entry(addr, chosen):
                    new_netloc = chosen if p.port is None else "%s:%d" % (chosen, p.port)
                    url = urllib.parse.urlunparse((p.scheme, new_netloc, p.path,
                                                   p.params, p.query, p.fragment))
                    append_to_bundle(pem)
                    notes.append("URL rewritten to https://%s (hosts entry added)." % chosen)
                else:
                    notes.append("Could not add the /etc/hosts entry for %s." % chosen)
            else:
                notes.append("Certificate has no DNS SAN - TLS verification will fail.")
    except OSError as e:
        notes.append("Connection problem: %s" % e)
    return url, notes


def env_read(key):
    try:
        with open(ENV_PATH, "r", encoding="utf-8") as fh:
            for line in fh:
                m = re.match(r"^%s=(.*)$" % re.escape(key), line.strip())
                if m:
                    return m.group(1).strip()
    except OSError:
        pass
    return ""


def env_write(cfg):
    lines = [
        "# generated by the setup web UI - contains secrets, do not share",
        "BRIDGE_HOST=0.0.0.0",
        "BRIDGE_PORT=%d" % BRIDGE_PORT,
        "WEBHOOK_TOKEN=%s" % cfg["webhook_token"],
        "STATE_DB=state.db",
        "",
        "# --- Paperless-ngx ---",
        "PAPERLESS_URL=%s" % cfg["paperless_url"],
        "PAPERLESS_TOKEN=%s" % cfg["paperless_token"],
        "",
        "# --- ezBookkeeping ---",
        "EBK_URL=%s" % cfg["ebk_url"],
        "EBK_TOKEN=%s" % cfg["ebk_token"],
        "EBK_ACCOUNT_ID=%s" % cfg["account_id"],
        "EBK_TIMEZONE=%s" % cfg["timezone"],
        "",
        "# --- booking ---",
        "EBK_TAG_NAME=%s" % cfg["tag_name"],
        "EBK_DEFAULT_CATEGORY=%s" % cfg["default_category"],
        "CATEGORY_MAP=%s" % cfg["category_map"],
        "REQUIRED_DOCUMENT_TYPE=%s" % cfg["required_document_type"],
        "",
        "# --- behaviour ---",
        "DRY_RUN=%s" % ("true" if cfg["dry_run"] else "false"),
        "AMOUNT_STRICT=%s" % ("true" if cfg["amount_strict"] else "false"),
    ]
    with open(ENV_PATH, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")
    os.chmod(ENV_PATH, 0o600)


def systemctl(*args):
    try:
        r = subprocess.run(["systemctl"] + list(args), capture_output=True, text=True, timeout=60)
        return r.returncode == 0
    except Exception:
        return False


def service_active(name):
    try:
        r = subprocess.run(["systemctl", "is-active", name], capture_output=True, text=True, timeout=10)
        return r.stdout.strip() == "active"
    except Exception:
        return False


def bridge_healthz():
    st, body = call_api("GET", "http://127.0.0.1:%d/healthz" % BRIDGE_PORT)
    return st == 200


# ---------------------------------------------------------------------------
# actions
# ---------------------------------------------------------------------------

def do_scan(subnet):
    if not re.match(r"^\d+\.\d+\.\d+\.0/24$", subnet or ""):
        return {"error": "Subnet must look like 192.168.1.0/24"}
    base = subnet[:-4]
    found = {"paperless": [], "ebk": []}
    lock = threading.Lock()

    def probe(ip):
        for port in (8000, 8080, 80, 443):
            st, body = call_api("GET", "http://%s:%d/api/" % (ip, port), timeout=2)
            if st == 200 and "documents" in json.dumps(body):
                with lock:
                    found["paperless"].append("http://%s:%d" % (ip, port))
                break
            st, body = call_api("GET", "https://%s:%d/api/" % (ip, port), timeout=2, relaxed=True)
            if st == 200 and "documents" in json.dumps(body):
                with lock:
                    found["paperless"].append("https://%s:%d" % (ip, port))
                break
        for port in (443, 8080, 8081, 8082, 8000, 80):
            st, body = call_api("GET", "https://%s:%d/server_settings.js" % (ip, port), timeout=2, relaxed=True)
            if st == 200 and "EZBOOKKEEPING" in json.dumps(body):
                with lock:
                    found["ebk"].append("https://%s:%d" % (ip, port))
                break
            st, body = call_api("GET", "http://%s:%d/server_settings.js" % (ip, port), timeout=2)
            if st == 200 and "EZBOOKKEEPING" in json.dumps(body):
                with lock:
                    found["ebk"].append("http://%s:%d" % (ip, port))
                break

    threads = []
    for i in range(1, 255):
        t = threading.Thread(target=probe, args=(base + str(i),), daemon=True)
        t.start()
        threads.append(t)
        while len([x for x in threads if x.is_alive()]) > 128:
            time.sleep(0.02)
    for t in threads:
        t.join(timeout=10)
    return found


def do_check_paperless(url, token):
    if not url:
        return {"ok": False, "error": "URL is required"}
    if not url.startswith("http"):
        url = "http://" + url
    url = url.rstrip("/")
    url, notes = resolve_tls(url)
    st, body = call_api("GET", url + "/api/documents/?page_size=1",
                        {"Authorization": "Token " + (token or "")})
    if st == 200:
        return {"ok": True, "url": url, "notes": notes,
                "count": body.get("count", "?")}
    if st in (401, 403):
        return {"ok": False, "url": url, "notes": notes,
                "error": "Token rejected (HTTP %d). Create a token: Settings > API Access > Create Token." % st}
    if st == 0:
        return {"ok": False, "url": url, "notes": notes,
                "error": "Unreachable: %s" % body.get("error", "")}
    return {"ok": False, "url": url, "notes": notes,
            "error": "Unexpected HTTP %d" % st}


def do_check_ebk(url, token):
    if not url:
        return {"ok": False, "error": "URL is required"}
    if not url.startswith("http"):
        url = "https://" + url
    url = url.rstrip("/")
    url, notes = resolve_tls(url)
    auth = {"Authorization": "Bearer " + (token or "")}
    st, body = call_api("GET", url + "/api/v1/users/profile/get.json", auth)
    if st != 200:
        if st in (400, 401):
            return {"ok": False, "url": url, "notes": notes,
                    "error": "Token invalid (HTTP %d). User Settings > Security > Generate API Token." % st}
        if st == 403:
            return {"ok": False, "url": url, "notes": notes,
                    "error": "API tokens disabled server-side. Set enable_generate_api_token=true and restart ezBookkeeping."}
        if st == 404:
            return {"ok": False, "url": url, "notes": notes,
                    "error": "API not found (HTTP 404). Check the URL."}
        if st == 0:
            return {"ok": False, "url": url, "notes": notes,
                    "error": "Unreachable: %s" % body.get("error", "")}
        return {"ok": False, "url": url, "notes": notes, "error": "Unexpected HTTP %d" % st}
    accounts = []
    st2, body = call_api("GET", url + "/api/v1/accounts/list.json", auth)
    if st2 == 200:
        for a in body.get("result") or []:
            accounts.append({"id": str(a.get("id")), "name": a.get("name")})
    categories = []
    st3, body = call_api("GET", url + "/api/v1/transaction/categories/list.json", auth)
    if st3 == 200:
        res = body.get("result")
        lists = res.values() if isinstance(res, dict) else [res]
        def walk(items):
            for it in items or []:
                if isinstance(it, dict):
                    categories.append({"id": str(it.get("id")), "name": it.get("name")})
                    walk(it.get("subCategories"))
        for lst in lists:
            walk(lst)
    return {"ok": True, "url": url, "notes": notes,
            "accounts": accounts, "categories": categories}


def do_save(cfg):
    required = ["paperless_url", "paperless_token", "ebk_url", "ebk_token",
               "account_id", "webhook_token"]
    for key in required:
        if not cfg.get(key):
            return {"ok": False, "error": "Missing value: %s" % key}
    try:
        json.loads(cfg.get("category_map") or "[]")
    except json.JSONDecodeError as e:
        return {"ok": False, "error": "CATEGORY_MAP is not valid JSON: %s" % e}
    if not cfg["paperless_url"].startswith("http"):
        cfg["paperless_url"] = "http://" + cfg["paperless_url"]
    if not cfg["ebk_url"].startswith("http"):
        cfg["ebk_url"] = "https://" + cfg["ebk_url"]
    cfg["paperless_url"] = cfg["paperless_url"].rstrip("/")
    cfg["ebk_url"] = cfg["ebk_url"].rstrip("/")
    cfg.setdefault("tag_name", "Paperless")
    cfg.setdefault("default_category", "")
    cfg.setdefault("category_map", "[]")
    cfg.setdefault("required_document_type", "")
    cfg.setdefault("timezone", "Europe/Berlin")
    cfg.setdefault("dry_run", True)
    cfg.setdefault("amount_strict", True)
    env_write(cfg)
    if os.path.exists(BUNDLE_PATH):
        override_dir = "/etc/systemd/system/%s.service.d" % BRIDGE_SERVICE
        try:
            os.makedirs(override_dir, exist_ok=True)
            with open(os.path.join(override_dir, "override.conf"), "w") as fh:
                fh.write("[Service]\nEnvironment=SSL_CERT_FILE=%s\n" % BUNDLE_PATH)
        except OSError:
            pass
    systemctl("daemon-reload")
    started = systemctl("enable", "--now", BRIDGE_SERVICE) and \
        systemctl("restart", BRIDGE_SERVICE)
    healthz = False
    if started:
        for _ in range(20):
            if bridge_healthz():
                healthz = True
                break
            time.sleep(1)
    return {"ok": True, "service_started": started, "healthz": healthz,
            "webhook_url": "http://%s:%d/webhook/paperless" % (container_ip(), BRIDGE_PORT),
            "dry_run": cfg["dry_run"]}


def do_test(keep):
    pp_url = env_read("PAPERLESS_URL")
    pp_tok = env_read("PAPERLESS_TOKEN")
    ebk_url = env_read("EBK_URL")
    ebk_tok = env_read("EBK_TOKEN")
    acc = env_read("EBK_ACCOUNT_ID")
    def_cat = env_read("EBK_DEFAULT_CATEGORY")
    tz = env_read("EBK_TIMEZONE") or "Europe/Berlin"
    result = {}
    st, body = call_api("GET", pp_url + "/api/documents/?page_size=1",
                        {"Authorization": "Token " + pp_tok})
    result["paperless_read"] = (st == 200)
    if st != 200:
        result["error"] = "Paperless read failed (HTTP %s)" % st
        return result
    auth = {"Authorization": "Bearer " + ebk_tok, "X-Timezone-Name": tz}
    cat_id = None
    st, body = call_api("GET", ebk_url + "/api/v1/transaction/categories/list.json", auth)
    if st == 200:
        res = body.get("result")
        lists = res.values() if isinstance(res, dict) else [res]
        names = {}
        def walk(items):
            for it in items or []:
                names[str(it.get("name", "")).lower()] = str(it.get("id"))
                walk(it.get("subCategories"))
        for lst in lists:
            walk(lst)
        cat_id = names.get(def_cat.lower())
    try:
        off = time.localtime().tm_gmtoff // 60
    except AttributeError:
        off = 0
    payload = {"type": 3, "time": int(time.time()), "utcOffset": off,
               "sourceAccountId": acc, "sourceAmount": 1,
               "comment": "paperledger connection test"}
    if cat_id:
        payload["categoryId"] = cat_id
    st, body = call_api("POST", ebk_url + "/api/v1/transactions/add.json", auth, payload)
    if st != 200 or not (body.get("result") or {}).get("id"):
        result["error"] = "Test booking failed (HTTP %s)" % st
        return result
    txid = body["result"]["id"]
    result["booked_id"] = txid
    if not keep:
        st, body = call_api("POST", ebk_url + "/api/v1/transactions/delete.json", auth,
                            {"id": txid})
        result["deleted"] = bool(st == 200 and body.get("success"))
    return result


def do_finish():
    def later():
        time.sleep(1)
        systemctl("stop", SETUP_SERVICE)
        systemctl("disable", SETUP_SERVICE)
    threading.Timer(1.0, later).start()
    return {"ok": True}


# ---------------------------------------------------------------------------
# HTML
# ---------------------------------------------------------------------------

PAGE = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Paperledger - Setup</title>
<style>
:root{--bg:#0f1115;--card:#171a21;--line:#262b36;--tx:#e8eaf0;--dim:#9aa3b2;
--acc:#4f8cff;--ok:#3fb96e;--err:#e05555;--warn:#e0a34f}
*{box-sizing:border-box}
body{margin:0;font:15px/1.5 system-ui,Segoe UI,Roboto,sans-serif;background:var(--bg);color:var(--tx)}
.wrap{max-width:880px;margin:0 auto;padding:24px 16px 80px}
h1{font-size:22px;margin:0 0 4px}
h1 small{color:var(--dim);font-weight:400;font-size:14px}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;
padding:20px;margin:16px 0}
.card h2{font-size:16px;margin:0 0 12px;color:var(--acc)}
.card h3{font-size:14px;margin:16px 0 8px}
label{display:block;margin:10px 0 4px;color:var(--dim);font-size:13px}
input[type=text],input[type=password],select,textarea{width:100%;padding:9px 11px;
border:1px solid var(--line);border-radius:8px;background:#101318;color:var(--tx);
font:inherit}
textarea{min-height:70px;resize:vertical}
button{padding:9px 16px;border:0;border-radius:8px;background:var(--acc);
color:#fff;font:inherit;cursor:pointer;margin-top:10px}
button.sec{background:#232a37;color:var(--tx)}
button:disabled{opacity:.5;cursor:default}
.hint{background:#101724;border:1px solid #23364f;border-left:3px solid var(--acc);
border-radius:8px;padding:10px 14px;color:var(--dim);font-size:13px;margin-top:8px}
.hint b{color:var(--tx)}
.hint code{background:#0c0e12;padding:1px 5px;border-radius:4px}
.status{margin-top:8px;font-size:14px;min-height:20px}
.ok{color:var(--ok)}.err{color:var(--err)}.warn{color:var(--warn)}
.row{display:flex;gap:12px;flex-wrap:wrap}
.row>div{flex:1;min-width:220px}
.tag{display:inline-block;background:#232a37;border-radius:6px;padding:2px 8px;
margin:2px 4px 2px 0;font-size:13px;cursor:pointer}
.tag:hover{background:var(--acc)}
.check{display:flex;align-items:center;gap:8px;margin-top:12px;color:var(--tx);font-size:14px}
.check input{width:auto}
.mono{font-family:ui-monospace,Consolas,monospace;background:#0c0e12;
padding:8px 10px;border-radius:6px;overflow:auto;font-size:13px}
.steps{display:flex;gap:8px;margin:18px 0 0;flex-wrap:wrap}
.steps span{flex:1;text-align:center;padding:6px;border-bottom:2px solid var(--line);
color:var(--dim);font-size:13px;min-width:100px}
.steps span.on{border-color:var(--acc);color:var(--tx)}
.hidden{display:none}
.alpha{background:#3a1414;border:1px solid #7a2020;border-left:4px solid var(--err);
border-radius:8px;padding:12px 16px;margin:14px 0;color:#ffb3b3;font-size:14px;
font-weight:600}
hr{border:0;border-top:1px solid var(--line);margin:18px 0}
</style>
</head>
<body><div class="wrap">
<div class="alpha">ALPHA SOFTWARE (v0.0.1) &mdash; NOT READY FOR USE. This project is
in early testing. The bridge may create wrong, missing or duplicate bookings.
Do not use it with real bookkeeping data.</div>
<h1>Paperledger <small>&#183; setup (Paperless-ngx &#8594; ezBookkeeping)</small></h1>
<div id="app"></div>
</div>
<script>
"use strict";
const app = document.getElementById("app");
let data = {accounts: [], categories: [], pp: {}, ebk: {}};

async function api(path, body) {
  const res = await fetch(path, {
    method: body ? "POST" : "GET",
    headers: {"Content-Type": "application/json"},
    body: body ? JSON.stringify(body) : undefined
  });
  if (res.status === 401) { showLogin(""); throw new Error("not logged in"); }
  return res.json();
}
function esc(s){const d=document.createElement("div");d.textContent=s==null?"":s;return d.innerHTML;}

function showLogin(errMsg){
  app.innerHTML =
  '<div class="card"><h2>Log in</h2>' +
  (errMsg ? '<div class="status err">' + esc(errMsg) + '</div>' : '') +
  '<label>E-mail address</label>' +
  '<input type="text" id="lemail" autocomplete="username">' +
  '<label>Password</label>' +
  '<input type="password" id="lpass" autocomplete="current-password">' +
  '<button id="go">Log in</button>' +
  '<div class="hint">Use the e-mail address and password you chose during the installation. ' +
  'After 5 failed attempts the login locks for 15 minutes.</div></div>';
  document.getElementById("go").onclick = async () => {
    const res = await fetch("/api/login", {
      method: "POST",
      headers: {"Content-Type": "application/json"},
      body: JSON.stringify({email: document.getElementById("lemail").value.trim(),
                            password: document.getElementById("lpass").value})
    });
    if (res.status === 200) { render(); }
    else if (res.status === 429) { showLogin((await res.json()).error); }
    else { showLogin("E-mail or password is wrong."); }
  };
  document.getElementById("lemail").focus();
}

async function logout(){
  await fetch("/api/logout", {method: "POST"});
  showLogin("");
}

function stepNav(n){
  return '<div class="steps">' +
   [1,2,3,4].map(i => "<span class='" + (i<=n?"on":"") + "'>Step " +
   ["Services","Booking","Save","Test &amp; workflow"][i-1] + "</span>").join("") +
   '</div>';
}

function render(){
  app.innerHTML =
  '<div class="card"><h2>1 &#183; Services</h2>' +
   '<button class="sec" id="scan">Scan network (optional)</button>' +
   '<div id="scanout" class="status"></div><hr>' +
   '<h3>Paperless-ngx</h3>' +
   '<div class="row"><div><label>URL</label><input type="text" id="ppUrl" placeholder="http://192.168.1.10:8000"></div>' +
   '<div><label>API token</label><input type="password" id="ppTok"></div></div>' +
   '<div class="hint"><b>Where to find the token:</b> Paperless-ngx &#8594; Settings &#8594; API Access &#8594; Create Token. ' +
   'The token is shown only once.</div>' +
   '<button id="ppTest">Test connection</button><div id="ppStatus" class="status"></div><hr>' +
   '<h3>ezBookkeeping</h3>' +
   '<div class="row"><div><label>URL</label><input type="text" id="ebkUrl" placeholder="https://192.168.1.20 or https://ezbookkeeping.example.com"></div>' +
   '<div><label>API token</label><input type="password" id="ebkTok"></div></div>' +
   '<div class="hint"><b>Where to find the token:</b> web UI &#8594; User Settings &#8594; Security &#8594; Generate API Token. ' +
   'If that button is missing, set <code>enable_generate_api_token = true</code> in the ezBookkeeping configuration ' +
   '(LXC: <code>/opt/ezbookkeeping/conf/ezbookkeeping.ini</code>, section <code>[security]</code>; ' +
   'Docker: <code>EBK_SECURITY_ENABLE_API_TOKEN=true</code>) and restart ezBookkeeping first.</div>' +
   '<button id="ebkTest">Test connection</button><div id="ebkStatus" class="status"></div>' +
  '</div>' +
  '<div class="card"><h2>2 &#183; Booking</h2>' +
   '<div class="row"><div><label>Account for expenses (EBK_ACCOUNT_ID)</label><select id="acc"></select></div>' +
   '<div><label>Default category for unmatched senders</label><select id="defcat"></select></div></div>' +
   '<label>CATEGORY_MAP (JSON, keywords &#8594; category)</label>' +
   '<textarea id="catmap">[{"category": "Abonnements", "match": ["twitch", "gift sub"]}]</textarea>' +
   '<div class="hint">Keywords are matched against correspondent and title (case-insensitive). ' +
   'Category names must exist in ezBookkeeping.</div>' +
   '<div class="row"><div><label>Tag for automatic bookings</label><input type="text" id="tag" value="Paperless"></div>' +
   '<div><label>Required document type (optional)</label><input type="text" id="reqtype" placeholder="Rechnung"></div>' +
   '<div><label>Timezone</label><input type="text" id="tz" value="Europe/Berlin"></div></div>' +
   '<div class="row"><div><label>Webhook token</label><input type="text" id="wtok"></div></div>' +
   '<button class="sec" id="wgen">Generate webhook token</button>' +
   '<div class="check"><input type="checkbox" id="dry" checked><label style="margin:0" for="dry">Start with DRY_RUN=true (log only, no bookings)</label></div>' +
   '<div class="check"><input type="checkbox" id="strict" checked><label style="margin:0" for="strict">AMOUNT_STRICT (only keyword-bound amounts)</label></div>' +
  '</div>' +
  '<div class="card"><h2>3 &#183; Save</h2>' +
   '<div id="sum" class="mono"></div>' +
   '<button id="save">Save and start the bridge service</button>' +
   '<div id="saveStatus" class="status"></div>' +
  '</div>' +
  '<div class="card hidden" id="wf"><h2>4 &#183; Test &amp; workflow</h2>' +
   '<div class="check"><input type="checkbox" id="delTest" checked><label style="margin:0" for="delTest">Delete the 0.01 EUR test booking afterwards</label></div>' +
   '<button id="ctest">Run connection test (Paperless read + 0.01 EUR test booking)</button>' +
   '<div id="testStatus" class="status"></div><hr>' +
   '<h3>Workflow in Paperless-ngx</h3>' +
   '<div>1. Settings &#8594; Workflows &#8594; New<br>' +
   '2. Trigger: <b>Document Added</b><br>' +
   '3. Filter: document type (e.g. your invoice type) or a matching tag<br>' +
   '4. Action: <b>Webhook</b> with:<div class="mono" id="curl"></div></div>' +
   '<div class="hint">Header: <code>X-Webhook-Token</code> &#8594; value of <code>WEBHOOK_TOKEN</code> in the .env. ' +
   '<button class="sec" id="reveal">Show webhook token</button> <span id="tokOut" class="mono"></span></div>' +
   '<div class="hint">Manual test for existing documents (Document Added only fires for new ones):' +
   '<div class="mono" id="curl2"></div></div>' +
   '<hr><button class="sec" id="finish">Finish and disable this setup server</button>' +
  ' <button class="sec" id="logoutBtn">Log out</button>' +
   '<div class="hint">The setup page is no longer needed afterwards. You can re-enable it later with ' +
   '<code>systemctl start paperledger-setup</code>.</div>' +
  '</div>' +
  stepNav(3);

  document.getElementById("scan").onclick = scanNet;
  document.getElementById("ppTest").onclick = testPp;
  document.getElementById("ebkTest").onclick = testEbk;
  document.getElementById("wgen").onclick = genTok;
  document.getElementById("save").onclick = save;
  document.getElementById("ctest").onclick = ctest;
  document.getElementById("reveal").onclick = reveal;
  document.getElementById("finish").onclick = finish;
  document.getElementById("logoutBtn").onclick = logout;
  if (data.pp.url) document.getElementById("ppUrl").value = data.pp.url;
  if (data.ebk.url) document.getElementById("ebkUrl").value = data.ebk.url;
  updateSummary();
  ["ppUrl","ppTok","ebkUrl","ebkTok","acc","defcat","catmap","tag","reqtype","tz","wtok","dry","strict"]
    .forEach(id => { const el = document.getElementById(id); if (el) el.onchange = updateSummary; });
}

function fillSelect(id, items, noneLabel){
  const s = document.getElementById(id);
  s.innerHTML = (noneLabel ? "<option value=''>" + noneLabel + "</option>" : "") +
    items.map(i => "<option value='" + esc(i.id) + "'>" + esc(i.name) + "</option>").join("");
}

async function scanNet(){
  const out = document.getElementById("scanout");
  out.textContent = "Scanning the local /24 network ...";
  const r = await api("/api/scan", {});
  if (r.error){ out.className = "status err"; out.textContent = r.error; return; }
  let html = "";
  (r.paperless||[]).forEach(u => html += "<span class='tag' onclick='pick(\"pp\",\"" + u + "\")'>" + esc(u) + " &#183; Paperless</span>");
  (r.ebk||[]).forEach(u => html += "<span class='tag' onclick='pick(\"ebk\",\"" + u + "\")'>" + esc(u) + " &#183; ezBookkeeping</span>");
  out.className = "status";
  out.innerHTML = html ? "Click a result to use it:<br>" + html : "No services found.";
}
window.pick = (svc, url) => {
  document.getElementById(svc === "pp" ? "ppUrl" : "ebkUrl").value = url;
};

async function testPp(){
  const st = document.getElementById("ppStatus");
  st.textContent = "Testing ...";
  const r = await api("/api/check/paperless",
    {url: document.getElementById("ppUrl").value.trim(),
     token: document.getElementById("ppTok").value.trim()});
  if (r.ok){
    data.pp = {url: r.url, token: document.getElementById("ppTok").value.trim()};
    document.getElementById("ppUrl").value = r.url;
    st.className = "status ok";
    st.textContent = "OK - connection works (" + r.count + " documents)." +
      (r.notes && r.notes.length ? " " + r.notes.join(" ") : "");
  } else {
    st.className = "status err";
    st.textContent = r.error || "failed";
  }
  updateSummary();
}

async function testEbk(){
  const st = document.getElementById("ebkStatus");
  st.textContent = "Testing ...";
  const r = await api("/api/check/ebk",
    {url: document.getElementById("ebkUrl").value.trim(),
     token: document.getElementById("ebkTok").value.trim()});
  if (r.ok){
    data.ebk = {url: r.url, token: document.getElementById("ebkTok").value.trim()};
    document.getElementById("ebkUrl").value = r.url;
    data.accounts = r.accounts || [];
    data.categories = r.categories || [];
    fillSelect("acc", data.accounts, "(choose account)");
    fillSelect("defcat", data.categories, "(none)");
    st.className = "status ok";
    st.textContent = "OK - token works, " + data.accounts.length + " accounts, " +
      data.categories.length + " categories loaded." +
      (r.notes && r.notes.length ? " " + r.notes.join(" ") : "");
  } else {
    st.className = "status err";
    st.textContent = r.error || "failed";
  }
  updateSummary();
}

function genTok(){
  const a = new Uint8Array(32);
  crypto.getRandomValues(a);
  document.getElementById("wtok").value =
    Array.from(a).map(b => b.toString(16).padStart(2, "0")).join("");
  updateSummary();
}

function cfg(){
  return {
    paperless_url: document.getElementById("ppUrl").value.trim(),
    paperless_token: document.getElementById("ppTok").value.trim(),
    ebk_url: document.getElementById("ebkUrl").value.trim(),
    ebk_token: document.getElementById("ebkTok").value.trim(),
    account_id: document.getElementById("acc").value,
    default_category: (document.getElementById("defcat").selectedOptions[0] || {}).text || "",
    category_map: document.getElementById("catmap").value.trim() || "[]",
    tag_name: document.getElementById("tag").value.trim() || "Paperless",
    required_document_type: document.getElementById("reqtype").value.trim(),
    timezone: document.getElementById("tz").value.trim() || "Europe/Berlin",
    webhook_token: document.getElementById("wtok").value.trim(),
    dry_run: document.getElementById("dry").checked,
    amount_strict: document.getElementById("strict").checked
  };
}

function updateSummary(){
  const c = cfg();
  document.getElementById("sum").textContent =
    "Paperless:    " + c.paperless_url + "\n" +
    "ezBookkeeping: " + c.ebk_url + "\n" +
    "Account ID:   " + c.account_id + "\n" +
    "Dry-Run:      " + (c.dry_run ? "yes" : "no") + "\n" +
    "Webhook token: " + (c.webhook_token ? "(set)" : "(missing)");
}

async function save(){
  const st = document.getElementById("saveStatus");
  const c = cfg();
  if (!c.webhook_token){ st.className = "status err"; st.textContent = "Generate a webhook token first."; return; }
  st.textContent = "Saving and starting ...";
  const r = await api("/api/save", c);
  if (r.ok){
    st.className = "status " + (r.healthz ? "ok" : "err");
    st.textContent = (r.service_started ? "Service started. " : "Service start reported: " + r.service_started + ". ") +
      (r.healthz ? "Health check passed." : "Health check FAILED - check the logs.");
    const wf = document.getElementById("wf");
    wf.classList.remove("hidden");
    document.getElementById("curl").textContent =
      "URL:  " + r.webhook_url + "\n" +
      'Body: {"event":"document_added","id":"{{ id }}","title":"{{ title }}",' +
      '"correspondent":"{{ correspondent }}","doc_url":"{{ doc_url }}"}';
    document.getElementById("curl2").textContent =
      "curl -X POST " + r.webhook_url + " \\\n" +
      "  -H 'Content-Type: application/json' \\\n" +
      "  -H 'X-Webhook-Token: <WEBHOOK_TOKEN>' \\\n" +
      '  -d \'{"event":"document_added","id":"<DOCUMENT-ID>"}\'';
    wf.scrollIntoView({behavior: "smooth"});
  } else {
    st.className = "status err";
    st.textContent = r.error || "failed";
  }
}

async function ctest(){
  const st = document.getElementById("testStatus");
  st.textContent = "Running connection test ...";
  const r = await api("/api/test", {keep: !document.getElementById("delTest").checked});
  if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
  let msg = "Paperless read: " + (r.paperless_read ? "OK" : "FAILED") + " | ";
  msg += "Test booking: " + (r.booked_id ? "created (" + r.booked_id + ")" : "FAILED");
  if (r.deleted !== undefined) msg += " | deleted again: " + (r.deleted ? "yes" : "NO (please delete manually)");
  st.className = "status " + (r.paperless_read && r.booked_id ? "ok" : "err");
  st.textContent = msg;
}

async function reveal(){
  const r = await api("/api/reveal", {});
  document.getElementById("tokOut").textContent = r.token || "(not configured yet)";
}

async function finish(){
  if (!confirm("Disable the setup server now?")) return;
  await api("/api/finish", {});
  app.innerHTML = '<div class="card"><h2>Setup finished</h2>' +
   '<p>The setup server has been disabled. The bridge keeps running as ' +
   '<code>paperledger</code>.</p></div>';
}

(async function init(){
  try { await api("/api/state"); render(); }
  catch (e) { showLogin(""); }
})();
</script>
</body>
</html>
"""


# ---------------------------------------------------------------------------
# HTTP server
# ---------------------------------------------------------------------------

class Handler(BaseHTTPRequestHandler):
    server_version = "PaperledgerSetup/1.0"

    def log_message(self, fmt, *args):
        LOG("HTTP " + (fmt % args))

    def _json(self, status, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _session_token(self):
        for part in (self.headers.get("Cookie") or "").split(";"):
            k, _, v = part.strip().partition("=")
            if k == SESSION_COOKIE:
                return v
        return ""

    def _authed(self):
        tok = self._session_token()
        return bool(tok) and session_valid(tok)

    def _body(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
            return json.loads(self.rfile.read(length).decode("utf-8", "replace") or "{}")
        except Exception:
            return {}

    def do_GET(self):
        if self.path == "/" or self.path.startswith("/index"):
            body = PAGE.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/api/state":
            if not self._authed():
                self._json(401, {"error": "not logged in"})
                return
            self._json(200, {"configured": os.path.exists(ENV_PATH),
                             "bridge_running": service_active(BRIDGE_SERVICE)})
        else:
            self._json(404, {"error": "not found"})

    def do_POST(self):
        if self.path == "/api/login":
            ip = self.client_address[0]
            left = fail_lockout_left(ip)
            if left:
                self._json(429, {"error": "Too many failed attempts. "
                                          "Try again in %d seconds." % left})
                return
            payload = self._body()
            if check_login(payload.get("email", ""), payload.get("password", "")):
                fail_reset(ip)
                tok = create_session()
                body = json.dumps({"ok": True}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                cookie = "%s=%s; HttpOnly; SameSite=Lax; Path=/" % (SESSION_COOKIE, tok)
                if TLS_ON:
                    cookie += "; Secure"
                self.send_header("Set-Cookie", cookie)
                self.end_headers()
                self.wfile.write(body)
            else:
                fail_register(ip)
                time.sleep(0.5)
                self._json(401, {"error": "E-mail or password is wrong."})
            return
        if self.path == "/api/logout":
            tok = self._session_token()
            if tok:
                drop_session(tok)
            cookie = "%s=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0" % SESSION_COOKIE
            body = json.dumps({"ok": True}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Set-Cookie", cookie)
            self.end_headers()
            self.wfile.write(body)
            return
        if not self._authed():
            self._json(401, {"error": "not logged in"})
            return
        payload = self._body()
        if self.path == "/api/scan":
            subnet = payload.get("subnet") or (container_ip().rsplit(".", 1)[0] + ".0/24")
            self._json(200, do_scan(subnet))
        elif self.path == "/api/check/paperless":
            self._json(200, do_check_paperless(payload.get("url", ""), payload.get("token", "")))
        elif self.path == "/api/check/ebk":
            self._json(200, do_check_ebk(payload.get("url", ""), payload.get("token", "")))
        elif self.path == "/api/save":
            self._json(200, do_save(payload))
        elif self.path == "/api/test":
            self._json(200, do_test(bool(payload.get("keep"))))
        elif self.path == "/api/reveal":
            self._json(200, {"token": env_read("WEBHOOK_TOKEN")})
        elif self.path == "/api/finish":
            self._json(200, do_finish())
        else:
            self._json(404, {"error": "not found"})


def main():
    if "--set-login" in sys.argv:
        sys.exit(cmd_set_login())
    global TLS_ON
    if load_auth() is None:
        LOG("No login credentials found (%s)." % AUTH_PATH)
        LOG("Create them first: python3 setup_server.py --set-login")
        sys.exit(1)
    host = os.environ.get("SETUP_HOST", "0.0.0.0")
    cert = os.environ.get("SETUP_TLS_CERT") or ""
    key = os.environ.get("SETUP_TLS_KEY") or ""
    scheme = "http"
    httpd = ThreadingHTTPServer((host, SETUP_PORT), Handler)
    if cert and key and os.path.exists(cert) and os.path.exists(key):
        try:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(cert, key)
            httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
            scheme = "https"
            TLS_ON = True
        except (ssl.SSLError, OSError) as exc:
            LOG("TLS setup failed (%s) - falling back to HTTP." % exc)
    LOG("Setup server listening on %s://%s:%d (login: e-mail + password)"
        % (scheme, container_ip(), SETUP_PORT))
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
SETUP_PY_EOF


if [ "$SETUP_SCHEME" = "https" ]; then
  if [ "$SETUP_TLS_SOURCE" = "selfsigned" ]; then
    msg_info "Generating a self-signed certificate for $CT_HOSTNAME ($CT_IP)..."
    openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
      -keyout "$TMP/stage/setup-key.pem" -out "$TMP/stage/setup-cert.pem" \
      -subj "/CN=$CT_HOSTNAME" -addext "subjectAltName=DNS:$CT_HOSTNAME,IP:$CT_IP" \
      >/dev/null 2>&1 || die "Certificate generation failed (openssl)."
    msg_ok "Self-signed certificate created (valid 10 years, SAN: $CT_HOSTNAME, $CT_IP)."
  else
    cp /etc/pve/local/pve-ssl.pem "$TMP/stage/setup-cert.pem"
    cp /etc/pve/local/pve-ssl.key "$TMP/stage/setup-key.pem"
    msg_ok "Proxmox host certificate staged."
  fi
fi

cat > "$TMP/stage/$SERVICE_NAME.service" <<UNITEOF
[Unit]
Description=Paperledger - automatic bookings (Paperless-ngx to ezBookkeeping)
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=$APP_DIR
ExecStart=/usr/bin/python3 $APP_DIR/paperledger.py
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNITEOF

cat > "$TMP/stage/$SETUP_SERVICE.service" <<UNIT2EOF
[Unit]
Description=Paperledger setup web UI
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=$APP_DIR
ExecStart=/usr/bin/python3 $APP_DIR/setup_server.py
Restart=on-failure
RestartSec=5
$SETUP_UNIT_TLS

[Install]
WantedBy=multi-user.target
UNIT2EOF

# headless mode: TLS handling for the ezBookkeeping certificate
HOSTS_ADDITION=""
CERT_STAGE=""
if [ "$WEB_MODE" = 0 ] && grep -q "^EBK_URL=https" "$STAGE_ENV"; then
  EBK_URL_LIVE=$(grep -m1 '^EBK_URL=' "$STAGE_ENV" | cut -d= -f2-)
  EBK_HOST=$(printf '%s' "$EBK_URL_LIVE" | sed -E 's#https://([^/:]+).*#\1#')
  EBK_PORT=$(printf '%s' "$EBK_URL_LIVE" | sed -nE 's#https://[^/]+:([0-9]+).*#\1#p'); EBK_PORT="${EBK_PORT:-443}"
  if printf '%s' "$EBK_HOST" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
    EBK_ADDR="$EBK_HOST"
  else
    RESOLVED=$(getent hosts "$EBK_HOST" 2>/dev/null | awk '{print $1; exit}')
    EBK_ADDR=$(ui_input "LAN IP of ezBookkeeping (for certificate fetch / hosts entry)" "${RESOLVED:-}")
  fi
  msg_info "Fetching server certificate from $EBK_ADDR:$EBK_PORT..."
  if echo | openssl s_client -connect "$EBK_ADDR:$EBK_PORT" -servername "$EBK_HOST" 2>/dev/null \
       | openssl x509 -outform PEM > "$TMP/stage/ebk-server.pem" 2>/dev/null && [ -s "$TMP/stage/ebk-server.pem" ]; then
    CERT_STAGE="$TMP/stage/ebk-server.pem"
    SSL_ENV_LINE="Environment=SSL_CERT_FILE=$APP_DIR/ebk-server.pem"
    SAN_TEXT=$(openssl x509 -in "$CERT_STAGE" -noout -text 2>/dev/null \
               | grep -A1 "Subject Alternative Name" | tail -1 | tr -d ' ')
    if printf '%s' "$SAN_TEXT" | grep -q "DNS:$EBK_HOST," \
       || printf '%s' "$SAN_TEXT" | grep -q ",DNS:$EBK_HOST\$" \
       || printf '%s' "$SAN_TEXT" | grep -q "DNS:$EBK_HOST\$" \
       || printf '%s' "$SAN_TEXT" | grep -q "IPAddress:$EBK_HOST"; then
      msg_ok "Certificate matches the hostname ($EBK_HOST)."
    else
      DNS_SAN=$(printf '%s' "$SAN_TEXT" | grep -oE 'DNS:[^,]+' | head -1 | cut -d: -f2)
      if [ -n "$DNS_SAN" ]; then
        if ui_confirm "Certificate does not cover '$EBK_HOST', but '$DNS_SAN'. Add a hostname mapping via /etc/hosts in the container (recommended)?"; then
          NEW_EBK_URL=$(printf '%s' "$EBK_URL_LIVE" | sed "s#$EBK_HOST#$DNS_SAN#")
          sed -i "s#^EBK_URL=.*#EBK_URL=$NEW_EBK_URL#" "$STAGE_ENV"
          echo "$EBK_ADDR $DNS_SAN" > "$TMP/stage/hosts-addition"
          msg_ok "EBK_URL in the container will be $NEW_EBK_URL (with /etc/hosts entry)."
        else
          msg_info "Without this change the TLS validation of the service will likely fail."
        fi
      else
        msg_err "Certificate contains no DNS name in its SAN - the TLS validation of the service will fail."
      fi
    fi
  else
    msg_err "Could not fetch the certificate (openssl). Check the HTTPS connection of the service!"
  fi
fi
if [ -n "${SSL_ENV_LINE:-}" ]; then
  mkdir -p "$TMP/stage/$SERVICE_NAME.service.d"
  printf '[Service]\n%s\n' "$SSL_ENV_LINE" > "$TMP/stage/$SERVICE_NAME.service.d/override.conf"
fi

# ---------------------------------------------------------------------------
# 6) Push everything into the container
# ---------------------------------------------------------------------------
msg_info "Transferring files..."
pct exec "$CTID" -- mkdir -p "$APP_DIR"
pct push "$CTID" "$TMP/stage/paperledger.py" "$APP_DIR/paperledger.py" || die "Upload of the service failed."
pct push "$CTID" "$TMP/stage/setup_server.py" "$APP_DIR/setup_server.py" || die "Upload of the setup server failed."

if [ "$WEB_MODE" = 1 ]; then
  msg_info "Creating the setup page login (PBKDF2 hash)..."
  SETUP_PASS_FILE="$TMP/setup-pass"
  printf '%s' "$SETUP_PASS" > "$SETUP_PASS_FILE"; chmod 600 "$SETUP_PASS_FILE"
  pct push "$CTID" "$SETUP_PASS_FILE" /tmp/setup-pass >/dev/null
  pct exec "$CTID" -- env SETUP_EMAIL="$SETUP_EMAIL" SETUP_PASS_FILE=/tmp/setup-pass \
    python3 "$APP_DIR/setup_server.py" --set-login >/dev/null \
    || die "Could not create the setup page login."
  pct exec "$CTID" -- rm -f /tmp/setup-pass
  rm -f "$SETUP_PASS_FILE"
  msg_ok "Setup page login created (user: $SETUP_EMAIL)."
fi

if [ "$SETUP_SCHEME" = "https" ]; then
  pct push "$CTID" "$TMP/stage/setup-cert.pem" "$APP_DIR/setup-cert.pem" >/dev/null || die "Upload of the certificate failed."
  pct push "$CTID" "$TMP/stage/setup-key.pem" "$APP_DIR/setup-key.pem" >/dev/null || die "Upload of the key failed."
  pct exec "$CTID" -- chmod 600 "$APP_DIR/setup-key.pem"
  msg_ok "TLS certificate installed - the setup page uses HTTPS."
fi

if [ -n "$CERT_STAGE" ]; then
  pct push "$CTID" "$CERT_STAGE" "$APP_DIR/ebk-server.pem" >/dev/null
fi
if [ -n "$STATE_DB_ARG" ]; then
  msg_info "Transferring existing state.db..."
  pct push "$CTID" "$STATE_DB_ARG" "$APP_DIR/state.db" || die "Upload of state.db failed."
fi

if [ "$WEB_MODE" = 0 ]; then
  msg_info "Transferring .env (chmod 600)..."
  pct push "$CTID" "$STAGE_ENV" "$APP_DIR/.env" || die "Upload of the .env failed."
  pct exec "$CTID" -- chmod 600 "$APP_DIR/.env"
fi

pct push "$CTID" "$TMP/stage/$SERVICE_NAME.service" "/etc/systemd/system/$SERVICE_NAME.service" || die "Upload of the bridge unit failed."
pct push "$CTID" "$TMP/stage/$SETUP_SERVICE.service" "/etc/systemd/system/$SETUP_SERVICE.service" || die "Upload of the setup unit failed."
if [ -d "$TMP/stage/$SERVICE_NAME.service.d" ]; then
  pct push "$CTID" "$TMP/stage/$SERVICE_NAME.service.d/override.conf" "/etc/systemd/system/$SERVICE_NAME.service.d/override.conf" >/dev/null
fi
pct exec "$CTID" -- systemctl daemon-reload

# ---------------------------------------------------------------------------
# 7) Enable services
# ---------------------------------------------------------------------------
if [ "$WEB_MODE" = 1 ]; then
  pct exec "$CTID" -- systemctl enable --now "$SETUP_SERVICE" >/dev/null 2>&1 \
    || die "Could not start the setup server."
  SETUP_OK=""
  SETUP_CURL_OPTS="-s -m 3"
  [ "$SETUP_SCHEME" = "https" ] && SETUP_CURL_OPTS="-s -m 3 -k"
  for i in $(seq 1 20); do
    curl $SETUP_CURL_OPTS -o /dev/null "$SETUP_SCHEME://$CT_IP:8081/" && SETUP_OK=1 && break
    sleep 2
  done
  [ -n "$SETUP_OK" ] && msg_ok "Setup web page is up: $SETUP_SCHEME://$CT_IP:8081/" \
    || msg_err "Setup web page did not answer - check: pct exec $CTID -- systemctl status $SETUP_SERVICE"
else
  pct exec "$CTID" -- systemctl enable --now "$SERVICE_NAME" >/dev/null 2>&1 \
    || die "Service could not be started."
fi

# ---------------------------------------------------------------------------
# 8) Headless mode: health check + optional connection test
# ---------------------------------------------------------------------------
if [ "$WEB_MODE" = 0 ]; then
  msg_info "Waiting for /healthz on http://$CT_IP:8080 ..."
  HEALTH=""; for i in $(seq 1 30); do
    HEALTH=$(curl -sm3 "http://$CT_IP:8080/healthz" 2>/dev/null || true)
    printf '%s' "$HEALTH" | grep -q '"ok"' && break
    sleep 2
  done
  printf '%s' "$HEALTH" | grep -q '"ok"' && msg_ok "/healthz reports: $HEALTH" || msg_err "Service does not answer on /healthz - check the log (see below)."

  if ui_confirm "Run connection test (Paperless read access + test booking of 0.01 EUR)?"; then
    KEEP_ARG="--keep"
    if ui_confirm "Remove the test booking automatically after the test (recommended)?"; then
      KEEP_ARG=""
    fi
    cat > "$TMP/connection-test.py" <<'CT_EOF'
#!/usr/bin/env python3
# Connection test inside the container: reads the values from the .env (path
# as arg 1), checks Paperless read access, creates a test booking of 0.01 EUR
# on the booking account and optionally deletes it again (unless --keep).
import sys, os, re, ssl, json, time, urllib.request, urllib.error

envfile = sys.argv[1]
keep = '--keep' in sys.argv[2:]

def val(key, default=''):
    for line in open(envfile, encoding='utf-8'):
        m = re.match(r'^' + re.escape(key) + r'=(.*)$', line.strip())
        if m:
            return m.group(1).strip()
    return default

pp_url = val('PAPERLESS_URL').rstrip('/')
pp_tok = val('PAPERLESS_TOKEN')
ebk_url = val('EBK_URL').rstrip('/')
ebk_tok = val('EBK_TOKEN')
acc = val('EBK_ACCOUNT_ID')
def_cat = val('EBK_DEFAULT_CATEGORY')
tz = val('EBK_TIMEZONE', 'Europe/Berlin')

ctx = ssl.create_default_context()  # honors SSL_CERT_FILE if set

def call(method, url, headers=None, payload=None):
    h = dict(headers or {})
    data = json.dumps(payload).encode() if payload is not None else None
    if data:
        h['Content-Type'] = 'application/json'
    r = urllib.request.Request(url, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(r, timeout=20, context=ctx) as resp:
            body = resp.read().decode('utf-8', 'replace') or '{}'
            return resp.status, json.loads(body)
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read().decode('utf-8', 'replace'))
        except Exception:
            return e.code, {}

try:
    st, body = call('GET', pp_url + '/api/documents/?page_size=1',
                    {'Authorization': 'Token ' + pp_tok})
    print('PAPERLESS_READ:%d' % st)
except Exception:
    print('PAPERLESS_READ:0')

cat_id = None
st, body = call('GET', ebk_url + '/api/v1/transaction/categories/list.json',
                {'Authorization': 'Bearer ' + ebk_tok, 'X-Timezone-Name': tz})
if st == 200:
    res = body.get('result')
    lists = res.values() if isinstance(res, dict) else [res]
    names = {}
    def walk(items):
        for it in items or []:
            names[str(it.get('name', '')).lower()] = str(it.get('id'))
            walk(it.get('subCategories'))
    for lst in lists:
        walk(lst)
    cat_id = names.get(def_cat.lower())
    print('EBK_CATEGORY:%s' % (cat_id or ''))
else:
    print('EBK_CATEGORY_ERROR:%d' % st)

if st == 200:
    now = int(time.time())
    try:
        off = time.localtime().tm_gmtoff // 60
    except AttributeError:
        off = 0
    payload = {'type': 3, 'time': now, 'utcOffset': off,
               'sourceAccountId': acc, 'sourceAmount': 1,
               'comment': 'paperledger connection test'}
    if cat_id:
        payload['categoryId'] = cat_id
    st2, body = call('POST', ebk_url + '/api/v1/transactions/add.json',
                     {'Authorization': 'Bearer ' + ebk_tok, 'X-Timezone-Name': tz}, payload)
    txid = None
    if st2 == 200:
        txid = (body.get('result') or {}).get('id')
    print('EBK_BOOKED:%s' % (txid or ''))
    if txid and not keep:
        st3, body = call('POST', ebk_url + '/api/v1/transactions/delete.json',
                         {'Authorization': 'Bearer ' + ebk_tok, 'X-Timezone-Name': tz},
                         {'id': txid})
        ok = 1 if (st3 == 200 and body.get('success')) else 0
        print('EBK_DELETED:%d' % ok)
CT_EOF
    pct push "$CTID" "$TMP/connection-test.py" "$APP_DIR/connection-test.py" >/dev/null
    SSL_PRE=""
    [ -s "$CERT_STAGE" ] && SSL_PRE="SSL_CERT_FILE=$APP_DIR/ebk-server.pem "
    msg_info "Running connection test in the container..."
    CT_OUT=$(pct exec "$CTID" -- sh -c "$SSL_PRE python3 $APP_DIR/connection-test.py $APP_DIR/.env $KEEP_ARG" 2>&1 || true)
    PP_CODE=$(printf '%s\n' "$CT_OUT" | sed -n 's/^PAPERLESS_READ://p')
    EBK_TX=$(printf '%s\n' "$CT_OUT" | sed -n 's/^EBK_BOOKED://p')
    EBK_DEL=$(printf '%s\n' "$CT_OUT" | sed -n 's/^EBK_DELETED://p')
    if [ "$PP_CODE" = "200" ]; then
      msg_ok "Paperless read access: OK"
    else
      msg_err "Paperless read access failed (HTTP ${PP_CODE:-no response})."
    fi
    if [ -n "$EBK_TX" ]; then
      msg_ok "EBK test booking created (0.01 EUR, transaction ID $EBK_TX)."
      if [ -z "$KEEP_ARG" ]; then
        if [ "$EBK_DEL" = "1" ]; then
          msg_ok "Test booking removed again."
        else
          msg_err "Could not remove the test booking - please delete it manually in ezBookkeeping."
        fi
      fi
    else
      msg_err "EBK test booking failed. Test output:"
      printf '%s\n' "$CT_OUT" | sed 's/^/    /'
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 9) Summary
# ---------------------------------------------------------------------------
DRY_NOW=$(pct exec "$CTID" -- sh -c "grep -m1 '^DRY_RUN=' $APP_DIR/.env 2>/dev/null | cut -d= -f2" || true)
echo
echo "==============================================================="
echo " $APP_NAME installed (LXC $CTID, IP $CT_IP)"
echo "==============================================================="
if [ "$WEB_MODE" = 1 ]; then
  echo ""
  echo " NEXT STEP - configure in your browser:"
  echo ""
  echo "   1. Open:  $SETUP_SCHEME://$CT_IP:8081/"
  echo "   2. Log in with the e-mail address you configured:"
  echo "        $SETUP_EMAIL"
  echo "      (the password was set during installation and is stored"
  echo "       only as a hash in the container)"
  echo "   3. The page validates Paperless-ngx and ezBookkeeping (URLs,"
  echo "      API tokens, optional network scan), lets you pick the booking"
  echo "      account, writes the .env, starts the bridge service and runs"
  echo "      the 0.01 EUR connection test."
  echo "   4. At the end the page shows the exact webhook configuration"
  echo "      for the Paperless-ngx workflow."
  echo ""
  echo " The setup server can be disabled from the page itself."
  echo " Re-enable it later with:"
  echo "   pct exec $CTID -- systemctl start $SETUP_SERVICE"
  echo ""
  echo " Change the setup page password later with:"
  echo "   pct exec $CTID -- python3 $APP_DIR/setup_server.py --set-login"
  echo ""
  echo " Show bridge logs:"
  echo "   pct exec $CTID -- journalctl -u $SERVICE_NAME -f"
else
  echo " DRY_RUN in the container: ${DRY_NOW:-not set}"
  echo " Show logs     : pct exec $CTID -- journalctl -u $SERVICE_NAME -f"
  echo ""
  echo " The setup web page is installed but disabled. To use it later,"
  echo " first create a login, then start it:"
  echo "   pct exec $CTID -- python3 $APP_DIR/setup_server.py --set-login"
  echo "   pct exec $CTID -- systemctl enable --now $SETUP_SERVICE"
  echo ""
  echo "---------------------------------------------------------------"
  echo " Next step: create the workflow in Paperless-ngx"
  echo "---------------------------------------------------------------"
  echo " 1. Open Paperless-ngx: Settings > Workflows > New"
  echo " 2. Trigger : 'Document Added'"
  echo "    Filter  : document type (e.g. 'Rechnung') or a matching tag"
  echo " 3. Action  : Webhook with the following values:"
  echo "      URL    : http://$CT_IP:8080/webhook/paperless"
  echo "      Body (JSON, parameters):"
  echo '        {"event":"document_added","id":"{{ id }}","title":"{{ title }}","correspondent":"{{ correspondent }}","doc_url":"{{ doc_url }}"}'
  echo "      Header : X-Webhook-Token = value of WEBHOOK_TOKEN from the .env"
  echo "               inside the container (show with):"
  echo "               pct exec $CTID -- grep ^WEBHOOK_TOKEN= $APP_DIR/.env"
  echo " 4. Save the workflow. It fires for EVERY NEW document matching"
  echo "    the filter ('Document Added' does not fire for existing"
  echo "    documents)."
  echo " 5. Manual test (process existing documents):"
  echo "      curl -X POST http://$CT_IP:8080/webhook/paperless \\"
  echo "        -H 'Content-Type: application/json' \\"
  echo "        -H 'X-Webhook-Token: <WEBHOOK_TOKEN from the .env>' \\"
  echo "        -d '{\"event\":\"document_added\",\"id\":\"<DOCUMENT-ID>\"}'"
  echo "    Document IDs can be found in Paperless via search or from the"
  echo "    document URL (the number at the end)."
  echo " 6. Watch the container log afterwards:"
  echo "      pct exec $CTID -- journalctl -u $SERVICE_NAME -f"
  echo "---------------------------------------------------------------"
  if [ "$DRY_NOW" != "false" ] 2>/dev/null; then
    echo " Note: The service starts in dry-run mode. After successful test"
    echo " runs set DRY_RUN=false in the .env and restart:"
    echo "   pct exec $CTID -- sed -i 's/^DRY_RUN=.*/DRY_RUN=false/' $APP_DIR/.env"
    echo "   pct exec $CTID -- systemctl restart $SERVICE_NAME"
  fi
  if [ -z "$STATE_DB_ARG" ]; then
    echo " Note: No existing state.db was imported. Documents already"
    echo " booked in ezBookkeeping would be booked again if the workflow"
    echo " fires for them again. Use the trigger 'Document Added'"
    echo " or import a state.db."
  fi
fi
echo "==============================================================="
