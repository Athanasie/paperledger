#!/usr/bin/env bash
# ============================================================================
#  paperless-ebk-bridge  |  Proxmox VE LXC-Installer
# ----------------------------------------------------------------------------
#  License: MIT (see LICENSE in the repository) | use by natural persons.
#  Crawling/training by AI systems not permitted (see NOTICE). Created with
#  the assistance of an LLM (Mistral AI) at the direction of the repository
#  owner. No warranty - test with DRY_RUN first.
# ----------------------------------------------------------------------------
#  Legt einen kleinen unprivilegierten LXC an und installiert den
#  Brueckendienst Paperless-ngx -> ezBookkeeping
#  (paperless_ebk_bridge.py, nur Python-Standardbibliothek).
#
#  Run on the PVE host as root:
#      bash create-bridge-lxc.sh
#      bash create-bridge-lxc.sh --env-file /path/to/.env
#      bash create-bridge-lxc.sh --env-file .env --state-db state.db
#
#  - Without --env-file all values are requested interactively; optional
#    network scan for Paperless-ngx (ports 8000/80/443, /api/) and
#    ezBookkeeping (/server_settings.js).
#  - Secrets only end up in /opt/paperless-ebk-bridge/.env inside the
#    container (chmod 600). The installer never prints them.
#  - Afterwards the Paperless webhook must point to the new LXC:
#      http://<LXC-IP>:8080/webhook/paperless
# ============================================================================
set -uo pipefail

APP_NAME="paperless-ebk-bridge"
APP_DIR="/opt/paperless-ebk-bridge"
SERVICE_NAME="paperless-ebk-bridge"
CT_HOSTNAME_DEFAULT="paperless-ebk-bridge"
TEMPLATE="debian-12-standard"
CT_DISK_DEFAULT="2"
CT_RAM_DEFAULT="512"
CT_CORES_DEFAULT="1"
STORAGE_DEFAULT="local-lvm"
BRIDGE_DEFAULT="vmbr0"
PAPERLESS_SCAN_PORTS="8000 8080 80 443"
EBK_SCAN_PORTS="443 8080 8081 8082 8000"

YW="\e[33m"; GN="\e[32m"; RD="\e[31m"; RST="\e[0m"
msg_info(){ echo -e "${YW}INFO:${RST} $1"; }
msg_ok(){   echo -e "${GN}OK:${RST} $1"; }
msg_err(){  echo -e "${RD}FEHLER:${RST} $1" >&2; }
die(){ msg_err "$1"; exit 1; }

ENV_FILE_ARG=""
STATE_DB_ARG=""
usage(){
  cat <<USAGE
Usage: bash $0 [--env-file /path/to/.env] [--state-db /path/to/state.db]
  --env-file   use an existing .env file (instead of interactive prompts)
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
# Vorpruefungen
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
# UI-Helfer (whiptail, sonst einfache Eingabe)
# ---------------------------------------------------------------------------
abort(){ msg_err "Aborted."; exit 1; }
ui_input(){ # $1=Text $2=Vorgabe -> Wert auf stdout
  local v=""
  if [ "$HAS_WHIP" = 1 ]; then
    v=$(whiptail --backtitle "$APP_NAME Installer" --inputbox "$1" 12 76 "$2" 3>&1 1>&2 2>&3) || abort
  else
    printf '%s [%s]: ' "$1" "$2" >&2; IFS= read -r v; v="${v:-$2}"
  fi
  printf '%s' "$v"
}
ui_secret(){ # $1=Text -> Wert auf stdout (keine Vorgabe, verdeckt wenn moeglich)
  local v=""
  if [ "$HAS_WHIP" = 1 ]; then
    v=$(whiptail --backtitle "$APP_NAME Installer" --passwordbox "$1" 12 76 3>&1 1>&2 2>&3) || abort
  else
    printf '%s (Eingabe verdeckt): ' "$1" >&2; IFS= read -rs v; printf '\n' >&2
  fi
  printf '%s' "$v"
}
ui_confirm(){ # $1=Text -> 0=ja 1=nein
  if [ "$HAS_WHIP" = 1 ]; then
    whiptail --backtitle "$APP_NAME Installer" --yesno "$1" 10 76; rc=$?
    [ "$rc" -eq 255 ] && abort
    return "$rc"
  fi
  local a=""; printf '%s [j/N]: ' "$1" >&2; IFS= read -r a
  case "$a" in j|J|y|Y) return 0 ;; *) return 1 ;; esac
}
ui_msgbox(){ # $1=Ueberschrift $2=Text (Mehrzeilig erlaubt)
  if [ "$HAS_WHIP" = 1 ]; then
    whiptail --backtitle "$APP_NAME Installer" --title "$1" --msgbox "$2" 20 92 || abort
  else
    printf '\n===== %s =====\n%s\n====================\n' "$1" "$2" >&2
  fi
}
ui_menu(){ # $1=Text, $2=Hoehe, danach "tag|beschreibung" Paare -> tag auf stdout
  local title="$1" height="$2"; shift 2
  local args=() tag desc
  for pair in "$@"; do
    tag="${pair%%|*}"; desc="${pair#*|}"
    args+=("$tag" "$desc")
  done
  local sel=""
  if [ "$HAS_WHIP" = 1 ]; then
    sel=$(whiptail --backtitle "$APP_NAME Installer" --menu "$title" "$height" 76 8 "${args[@]}" 3>&1 1>&2 2>&3) || abort
  else
    printf '%s\n' "----- $title -----" >&2
    i=1
    for pair in "$@"; do printf '  %2d) %s\n' "$i" "$pair" >&2; i=$((i+1)); done
    local n=0; printf 'Auswahl (Nummer): ' >&2; IFS= read -r n
    sel=$(printf '%s\n' "$@" | sed -n "${n}p"); sel="${sel%%|*}"
  fi
  printf '%s' "$sel"
}

# ---------------------------------------------------------------------------
# 1) Anwendung konfigurieren: --env-file oder interaktiv
# ---------------------------------------------------------------------------
STAGE_ENV="$TMP/env-file"
PAPERLESS_URL=""; PAPERLESS_TOKEN=""; EBK_URL=""; EBK_TOKEN=""
EBK_ACCOUNT_ID=""; EBK_DEFAULT_CATEGORY="Andere Ausgaben"; EBK_TAG_NAME="Paperless"
EBK_TIMEZONE="Europe/Berlin"; REQUIRED_DOCUMENT_TYPE="Rechnung"
CATEGORY_MAP_DEFAULT='[{"category": "Abonnements", "match": ["twitch", "gift sub"]}]'
CATEGORY_MAP=""; WEBHOOK_TOKEN=""; DRY_RUN="false"; AMOUNT_STRICT="true"

if [ -n "$ENV_FILE_ARG" ]; then
  [ -f "$ENV_FILE_ARG" ] || die "File not found: $ENV_FILE_ARG"
  cp "$ENV_FILE_ARG" "$STAGE_ENV"
  msg_ok "Existing .env imported: $ENV_FILE_ARG"
  PAPERLESS_URL=$(grep -m1 '^PAPERLESS_URL=' "$STAGE_ENV" | cut -d= -f2-)
  EBK_URL=$(grep -m1 '^EBK_URL=' "$STAGE_ENV" | cut -d= -f2-)
else
  msg_info "Configuring the bridge service."

  # --- optionaler Netzwerk-Scan ---
  PP_CANDIDATES=(); EBK_CANDIDATES=()
  if ui_confirm "Scan the network for Paperless-ngx and ezBookkeeping?"; then
    HOST_SRC=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1)}}' | head -1)
    DEF_24="${HOST_SRC%.*}.0/24"
    SUBNET=$(ui_input "Subnet to scan (/24 only, e.g. $DEF_24)" "$DEF_24")
    case "$SUBNET" in
      *.0/24) BASE="${SUBNET%.*}" ;;
      *) die "Only /24 subnets are supported (e.g. 192.168.1.0/24)." ;;
    esac
    msg_info "Scanning $BASE.1-254 (takes a few seconds up to ~1 minute)..."
    scan_one(){
      ip="$1"; out="$2"
      for p in $PAPERLESS_SCAN_PORTS; do
        curl -sm2 -o /dev/null "http://$ip:$p/api/" 2>/dev/null && \
          curl -sm2 "http://$ip:$p/api/" 2>/dev/null | grep -q '"documents"' && echo "paperless $ip $p http" >> "$out"
        curl -km2 -s "https://$ip:$p/api/" 2>/dev/null | grep -q '"documents"' && echo "paperless $ip $p https" >> "$out"
      done
      for p in $EBK_SCAN_PORTS; do
        curl -km2 -s "https://$ip:$p/server_settings.js" 2>/dev/null | grep -q "EZBOOKKEEPING" && echo "ebk $ip $p https" >> "$out"
        curl -sm2 "http://$ip:$p/server_settings.js" 2>/dev/null | grep -q "EZBOOKKEEPING" && echo "ebk $ip $p http" >> "$out"
      done
    }
    export -f scan_one; export PAPERLESS_SCAN_PORTS EBK_SCAN_PORTS
    seq 1 254 | xargs -P 64 -I{} bash -c 'scan_one '"$BASE"'.{} "'"$TMP"'/scan.out"' 2>/dev/null
    sort -u "$TMP/scan.out" 2>/dev/null > "$TMP/scan.sorted" || true
    while read -r app hip hport hproto; do
      [ -n "${app:-}" ] || continue
      case "$app" in
        paperless) PP_CANDIDATES+=("$hproto://$hip:$hport|Paperless-ngx at $hip:$hport ($hproto)") ;;
        ebk)       EBK_CANDIDATES+=("$hproto://$hip:$hport|ezBookkeeping at $hip:$hport ($hproto)") ;;
      esac
    done < "$TMP/scan.sorted"
    msg_ok "Scan complete: ${#PP_CANDIDATES[@]} Paperless matches, ${#EBK_CANDIDATES[@]} ezBookkeeping matches."
  fi

  # --- Paperless ---
  DEF_PP="${PP_CANDIDATES[0]:-}"
  if [ "${#PP_CANDIDATES[@]}" -gt 1 ]; then
    PAPERLESS_URL=$(ui_menu "Which instance is Paperless-ngx?" "${#PP_CANDIDATES[@]}" "${PP_CANDIDATES[@]}")
  else
    PAPERLESS_URL=$(ui_input "PAPERLESS_URL (e.g. http://192.168.1.10:8000)" "$DEF_PP")
  fi
  ui_msgbox "PAPERLESS_TOKEN required" "If you do not have the API token yet, create it now in Paperless-ngx:\n\n  Settings > API Access > Create Token\n\nThe token is shown only once. Copy it and continue."

  Einstellungen > API-Zugriff > Token erstellen

Das Token wird nur einmal angezeigt. Kopieren Sie es und fahren Sie fort."
  PAPERLESS_TOKEN=$(ui_secret "PAPERLESS_TOKEN (API token from Paperless: Settings > API Access)")
  CODE=$(curl -sm8 -o /dev/null -w '%{http_code}' -H "Authorization: Token $PAPERLESS_TOKEN" "$PAPERLESS_URL/api/documents/?page_size=1" || true)
  if [ "$CODE" != "200" ]; then
    die "Paperless validation failed (HTTP $CODE).
 Check URL and token (Settings > API Access > Create Token)."
  fi

  # --- ezBookkeeping ---
  DEF_EBK="${EBK_CANDIDATES[0]:-}"
  if [ "${#EBK_CANDIDATES[@]}" -gt 1 ]; then
    EBK_URL=$(ui_menu "Which instance is ezBookkeeping?" "${#EBK_CANDIDATES[@]}" "${EBK_CANDIDATES[@]}")
  else
    EBK_URL=$(ui_input "EBK_URL (e.g. https://192.168.1.20 or https://ezbookkeeping.example.com)" "$DEF_EBK")
  fi
  ui_msgbox "EBK_TOKEN required" "The ezBookkeeping API token must be created manually beforehand:\n\n1. Server configuration (prerequisite, otherwise the function is missing in the UI):\n   - LXC installation: /opt/ezbookkeeping/conf/ezbookkeeping.ini,\n     section [security]: enable_generate_api_token = true\n   - Docker: environment variable EBK_SECURITY_ENABLE_API_TOKEN=true\n   Then restart ezBookkeeping.\n\n2. In the web UI: User Settings > Security > 'Generate API Token'. The token is shown ONLY ONCE - copy it immediately.\n\n3. Paste the token here at the prompt (or put it into a .env file beforehand and run the installer with --env-file)."

1. Server-Konfiguration (Voraussetzung, sonst fehlt die Funktion in der UI):
   - LXC-Installation: /opt/ezbookkeeping/conf/ezbookkeeping.ini,
     Abschnitt [security]: enable_generate_api_token = true
   - Docker: Umgebungsvariable EBK_SECURITY_ENABLE_API_TOKEN=true
   Danach ezBookkeeping neu starten.

2. In der Weboberflaeche: Benutzer-Einstellungen > Sicherheit >
   'API-Token generieren'. Das Token wird NUR EINMAL angezeigt -
   sofort kopieren.

3. Token hier bei der Abfrage einfuegen (oder vorab in eine .env
   schreiben und den Installer mit --env-file starten)."
  EBK_TOKEN=$(ui_secret "EBK_TOKEN (API token from ezBookkeeping: User Settings > Security)")
  CODE=$(curl -ksm8 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $EBK_TOKEN" "$EBK_URL/api/v1/users/profile/get.json" || true)
  if [ "$CODE" != "200" ]; then
    case "$CODE" in
      400|401) die "ezBookkeeping token invalid (HTTP $CODE). Generate a new token: User Settings > Security > Generate API Token." ;;
      403) die "ezBookkeeping refuses API tokens (HTTP 403). Enable enable_generate_api_token in the server configuration and restart ezBookkeeping." ;;
      404) die "ezBookkeeping URL invalid or API unreachable (HTTP 404). Check EBK_URL." ;;
      *)   die "ezBookkeeping validation failed (HTTP $CODE). Check URL and reachability." ;;
    esac
  fi

  # --- Konto-Auswahl per API ---
  EBK_ACCOUNT_ID=""
  ACC_JSON=$(curl -ksm8 -H "Authorization: Bearer $EBK_TOKEN" "$EBK_URL/api/v1/accounts/list.json" || true)
  if command -v python3 >/dev/null 2>&1 && [ -n "$ACC_JSON" ]; then
    mapfile -t ACC_MENU < <(printf '%s' "$ACC_JSON" | python3 -c '
import sys, json
try:
    data = json.load(sys.stdin).get("result") or []
except Exception:
    sys.exit(0)
for a in data:
    print("%s|%s (ID %s)" % (a.get("id"), a.get("name"), a.get("id")))
')
    if [ "${#ACC_MENU[@]}" -gt 0 ]; then
      EBK_ACCOUNT_ID=$(ui_menu "Which account should expenses be booked to? (EBK_ACCOUNT_ID)" "${#ACC_MENU[@]}" "${ACC_MENU[@]}")
    fi
  fi
  [ -n "$EBK_ACCOUNT_ID" ] && msg_ok "EBK_ACCOUNT_ID: $EBK_ACCOUNT_ID"
  while [ -z "$EBK_ACCOUNT_ID" ]; do
    EBK_ACCOUNT_ID=$(ui_input "EBK_ACCOUNT_ID (ID of the booking account)" "")
  done

  # --- Verbuchung ---
  EBK_DEFAULT_CATEGORY=$(ui_input "EBK_DEFAULT_CATEGORY (category for unmatched senders)" "Andere Ausgaben")
  CATEGORY_MAP=$(ui_input "CATEGORY_MAP (JSON: keywords -> category)" "$CATEGORY_MAP_DEFAULT")
  EBK_TAG_NAME=$(ui_input "EBK_TAG_NAME (tag for automatic transactions)" "Paperless")
  REQUIRED_DOCUMENT_TYPE=$(ui_input "REQUIRED_DOCUMENT_TYPE (additional document type check)" "Rechnung")
  EBK_TIMEZONE=$(ui_input "EBK_TIMEZONE" "Europe/Berlin")
  ui_confirm "Start first operation with DRY_RUN=true (log only, do not book)?" && DRY_RUN="true" || DRY_RUN="false"
  if ui_confirm "Generate WEBHOOK_TOKEN automatically (recommended)?"; then
    WEBHOOK_TOKEN=$(openssl rand -hex 32)
  else
    WEBHOOK_TOKEN=$(ui_secret "WEBHOOK_TOKEN (secret for the Paperless webhook)")
  fi
  [ -n "$WEBHOOK_TOKEN" ] || WEBHOOK_TOKEN=$(openssl rand -hex 32)

  cat > "$STAGE_ENV" <<ENVEOF
# generated by create-bridge-lxc.sh - contains secrets, do not share
BRIDGE_HOST=0.0.0.0
BRIDGE_PORT=8080
WEBHOOK_TOKEN=$WEBHOOK_TOKEN
STATE_DB=state.db

# --- Paperless-ngx ---
PAPERLESS_URL=$PAPERLESS_URL
PAPERLESS_TOKEN=$PAPERLESS_TOKEN

# --- ezBookkeeping ---
EBK_URL=$EBK_URL
EBK_TOKEN=$EBK_TOKEN
EBK_ACCOUNT_ID=$EBK_ACCOUNT_ID
EBK_TIMEZONE=$EBK_TIMEZONE

# --- Verbuchung ---
EBK_TAG_NAME=$EBK_TAG_NAME
EBK_DEFAULT_CATEGORY=$EBK_DEFAULT_CATEGORY
CATEGORY_MAP=$CATEGORY_MAP
REQUIRED_DOCUMENT_TYPE=$REQUIRED_DOCUMENT_TYPE

# --- Verhalten ---
DRY_RUN=$DRY_RUN
AMOUNT_STRICT=$AMOUNT_STRICT
ENVEOF
  chmod 600 "$STAGE_ENV"
  msg_ok ".env created (values are not displayed)."
fi

# Sicherheits-Check: verwende niemals Exemplare mit Platzhaltern
grep -q "^EBK_TOKEN=PENDING" "$STAGE_ENV" && die "The .env still contains a placeholder for EBK_TOKEN."

# ---------------------------------------------------------------------------
# 2) LXC-Parameter
# ---------------------------------------------------------------------------
CTID="${CTID:-$(pvesh get /cluster/nextid 2>/dev/null || echo 100)}"
CTID=$(ui_input "CTID (container ID)" "$CTID")
CT_HOSTNAME="${CT_HOSTNAME:-$CT_HOSTNAME_DEFAULT}"
CT_HOSTNAME=$(ui_input "Hostname of the container" "$CT_HOSTNAME")
STORAGE="${STORAGE:-$STORAGE_DEFAULT}"
STORAGE=$(ui_input "Storage for the container disk" "$STORAGE")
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

# Bestehende state.db?
if [ -z "$STATE_DB_ARG" ]; then
  if ui_confirm "Import an existing state.db (prevents duplicate bookings of already booked documents)?"; then
    STATE_DB_ARG=$(ui_input "Path to state.db on this host" "")
    [ -f "$STATE_DB_ARG" ] || die "state.db not found: $STATE_DB_ARG"
  fi
fi

# ---------------------------------------------------------------------------
# 3) Debian-Template sicherstellen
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
# 4) LXC anlegen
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
# 5) TLS-Zertifikat der ezBookkeeping-Instanz (falls https)
# ---------------------------------------------------------------------------
SSL_ENV_LINE=""
if grep -q "^EBK_URL=https" "$STAGE_ENV"; then
  EBK_URL_LIVE=$(grep -m1 '^EBK_URL=' "$STAGE_ENV" | cut -d= -f2-)
  EBK_HOST=$(printf '%s' "$EBK_URL_LIVE" | sed -E 's#https://([^/:]+).*#\1#')
  EBK_PORT=$(printf '%s' "$EBK_URL_LIVE" | sed -nE 's#https://[^/]+:([0-9]+).*#\1#p'); EBK_PORT="${EBK_PORT:-443}"
  if printf '%s' "$EBK_HOST" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
    EBK_ADDR="$EBK_HOST"
  else
    RESOLVED=$(getent hosts "$EBK_HOST" 2>/dev/null | awk '{print $1; exit}')
    EBK_ADDR=$(ui_input "LAN-IP von ezBookkeeping (fuer Zertifikatsabholung/hosts-Eintrag)" "${RESOLVED:-}")
  fi
  msg_info "Fetching server certificate from $EBK_ADDR:$EBK_PORT..."
  if echo | openssl s_client -connect "$EBK_ADDR:$EBK_PORT" -servername "$EBK_HOST" 2>/dev/null \
       | openssl x509 -outform PEM > "$TMP/ebk-server.pem" 2>/dev/null && [ -s "$TMP/ebk-server.pem" ]; then
    SSL_ENV_LINE="Environment=SSL_CERT_FILE=$APP_DIR/ebk-server.pem"
    SAN_TEXT=$(openssl x509 -in "$TMP/ebk-server.pem" -noout -text 2>/dev/null \
               | grep -A1 "Subject Alternative Name" | tail -1 | tr -d ' ')
    # Hostname-Pruefung: steht der URL-Host im SAN?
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
          echo "$EBK_ADDR $DNS_SAN" > "$TMP/hosts-addition"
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

# ---------------------------------------------------------------------------
# 6) Dateien im Container ablegen
# ---------------------------------------------------------------------------
pct exec "$CTID" -- mkdir -p "$APP_DIR"
msg_info "Transferring paperless_ebk_bridge.py..."
cat > "$TMP/paperless_ebk_bridge.py" <<'BRIDGE_PY_EOF'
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

Selbsttest:   python3 paperless_ebk_bridge.py --selftest
Start:        python3 paperless_ebk_bridge.py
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

LOG = logging.getLogger("paperless-ebk-bridge")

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
    server_version = "PaperlessEBKBridge/1.0"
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

pct push "$CTID" "$TMP/paperless_ebk_bridge.py" "$APP_DIR/paperless_ebk_bridge.py" || die "Upload of the service failed."

msg_info "Transferring .env (chmod 600)..."
pct push "$CTID" "$STAGE_ENV" "$APP_DIR/.env" || die "Upload of the .env failed."
pct exec "$CTID" -- chmod 600 "$APP_DIR/.env"

if [ -s "$TMP/ebk-server.pem" ]; then
  pct push "$CTID" "$TMP/ebk-server.pem" "$APP_DIR/ebk-server.pem" >/dev/null
fi
if [ -n "${STATE_DB_ARG:-}" ]; then
  msg_info "Transferring existing state.db..."
  pct push "$CTID" "$STATE_DB_ARG" "$APP_DIR/state.db" || die "Upload of state.db failed."
fi

if [ -s "$TMP/hosts-addition" ]; then
  pct push "$CTID" "$TMP/hosts-addition" "$APP_DIR/hosts-addition.tmp" >/dev/null
  pct exec "$CTID" -- sh -c "cat '$APP_DIR/hosts-addition.tmp' >> /etc/hosts && rm -f '$APP_DIR/hosts-addition.tmp'" \
    || die "Adding the /etc/hosts entry in the container failed."
  msg_ok "/etc/hosts entry added in the container."
fi

# ---------------------------------------------------------------------------
# 7) systemd-Dienst
# ---------------------------------------------------------------------------
msg_info "Installing systemd service..."
cat > "$TMP/$SERVICE_NAME.service" <<UNITEOF
[Unit]
Description=Paperless-ngx zu ezBookkeeping Bruecke
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=$APP_DIR
ExecStart=/usr/bin/python3 $APP_DIR/paperless_ebk_bridge.py
Restart=on-failure
RestartSec=5
$SSL_ENV_LINE

[Install]
WantedBy=multi-user.target
UNITEOF
pct push "$CTID" "$TMP/$SERVICE_NAME.service" "/etc/systemd/system/$SERVICE_NAME.service" || die "Upload of the unit failed."
pct exec "$CTID" -- systemctl daemon-reload
pct exec "$CTID" -- systemctl enable --now "$SERVICE_NAME" >/dev/null 2>&1 || die "Service could not be started."

# ---------------------------------------------------------------------------
# 8) Health-Check und Zusammenfassung
# ---------------------------------------------------------------------------
msg_info "Waiting for /healthz on http://$CT_IP:8080 ..."
HEALTH=""; for i in $(seq 1 30); do
  HEALTH=$(curl -sm3 "http://$CT_IP:8080/healthz" 2>/dev/null || true)
  printf '%s' "$HEALTH" | grep -q '"ok"' && break
  sleep 2
done
printf '%s' "$HEALTH" | grep -q '"ok"' && msg_ok "/healthz reports: $HEALTH" || msg_err "Service does not answer on /healthz - check the log (see below)."

# ---------------------------------------------------------------------------
# 8b) Automatischer Verbindungstest
#     - Lesezugriff auf Paperless (API)
#     - Testbuchung 0,01 EUR auf das Buchungskonto (optional automatisch loeschen)
# ---------------------------------------------------------------------------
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

ctx = ssl.create_default_context()  # SSL_CERT_FILE (falls gesetzt) wird beachtet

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

# 1. Paperless read access
try:
    st, body = call('GET', pp_url + '/api/documents/?page_size=1',
                    {'Authorization': 'Token ' + pp_tok})
    print('PAPERLESS_READ:%d' % st)
except Exception:
    print('PAPERLESS_READ:0')

# 2. Resolve the default category ID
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

# 3. Test booking of 0.01 EUR (1 cent) to the booking account
if st == 200:
    now = int(time.time())
    try:
        off = time.localtime().tm_gmtoff // 60
    except AttributeError:
        off = 0
    payload = {'type': 3, 'time': now, 'utcOffset': off,
               'sourceAccountId': acc, 'sourceAmount': 1,
               'comment': 'connection test paperless-ebk-bridge'}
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
  [ -s "$TMP/ebk-server.pem" ] && SSL_PRE="SSL_CERT_FILE=$APP_DIR/ebk-server.pem "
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

DRY_NOW=$(pct exec "$CTID" -- sh -c "grep -m1 '^DRY_RUN=' $APP_DIR/.env | cut -d= -f2")
echo
echo "==============================================================="
echo " $APP_NAME installed (LXC $CTID, IP $CT_IP)"
echo "==============================================================="
echo " DRY_RUN in the container: $DRY_NOW"
echo " Show logs     : pct exec $CTID -- journalctl -u $SERVICE_NAME -f"
echo ""
echo "---------------------------------------------------------------"
echo " Next step: create the workflow in Paperless-ngx"
echo "---------------------------------------------------------------"
echo " 1. Open Paperless-ngx: Settings > Workflows > New"
echo " 2. Trigger : 'Document Added'"
echo "    Filter  : document type (e.g. 'Rechnung') or a matching tag"
echo " 3. Action  : Webhook with the following values:"
echo "      URL    : http://$CT_IP:8080/webhook/paperless"
echo "      Body (JSON, Parameter):"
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
if [ -z "${STATE_DB_ARG:-}" ]; then
  echo " Note: No existing state.db was imported. Documents already"
  echo " booked in ezBookkeeping would be booked again if the workflow"
  echo " fires for them again. Use the trigger 'Document Added'"
  echo " or import a state.db."
fi
echo "==============================================================="
