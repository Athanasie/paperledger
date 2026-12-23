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
#  (paperledger.py, Python stdlib only), which books invoices from documents
#  (Paperless-ngx) and mails into ezBookkeeping or SparkyBudget.
#
#  Run on the PVE host as root:
#      bash paperledger-installer.sh
#      bash paperledger-installer.sh --env-file /path/to/.env
#      bash paperledger-installer.sh --env-file .env --state-db state.db
#
#  Default flow (no --env-file): the installer sets up the container and
#  starts a login-protected setup web page. The login (e-mail + password)
#  is created on the first visit of the page and stored only as a PBKDF2
#  hash. HTTPS is optional: choose a self-signed certificate generated
#  automatically, the certificate of the Proxmox host, or plain HTTP
#  behind your own reverse proxy (e.g. Nginx Proxy Manager).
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
run_capture(){
  # Runs a command and hides its output unless VERBOSE=1.
  # Warnings/errors are always shown; the exit code is preserved.
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "${VERBOSE:-0}" = "1" ]; then
    printf '%s\n' "$out"
  else
    printf '%s\n' "$out" | grep -iE 'warn|error|fail' || true
  fi
  return $rc
}

ENV_FILE_ARG=""
STATE_DB_ARG=""
usage(){
  cat <<USAGE
Usage: bash $0 [--env-file /path/to/.env] [--state-db /path/to/state.db]
  --env-file   deploy an existing .env (headless mode). Default without this
               option: web-based setup page at http://<LXC-IP>:8081
  --state-db   import an existing idempotency database into the LXC
               (prevents duplicate bookings of already booked documents)
Optional environment variables (used as defaults): CTID, CT_HOSTNAME,
  STORAGE, NET_BRIDGE, NET_IP (e.g. 192.168.1.50/24), NET_GW, CT_DISK,
  CT_CORES, CT_RAM (without NET_IP the container uses DHCP)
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
# Banner + BETA notice - this project is in beta
# ---------------------------------------------------------------------------
VERSION="0.1.1b"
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
echo -e "${RD} BETA SOFTWARE (${VERSION}) - IN TESTING, REVIEW YOUR BOOKINGS ${RST}"
echo -e "${RD}-------------------------------------------------------------${RST}"
echo    " This project is in beta: the core features work, but bugs are"
echo    " still possible. The bridge may create wrong, missing or duplicate"
echo    " bookings - review the bookings with the tag 'Paperless'."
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
mkdir -p "$TMP/stage"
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
# 2) Settings: entry menu (Default / Advanced / User Defaults) + wizard
# ---------------------------------------------------------------------------
USER_VARS="/usr/local/paperledger/default.vars"

# --- wizard helpers (Next/Back navigation like the community scripts) ------
WIZ_VALUE=""
wiz_input(){ # $1=title $2=text $3=default -> WIZ_VALUE; rc 0=next 1=back
  WIZ_VALUE=""
  if [ "$HAS_WHIP" = 1 ]; then
    if WIZ_VALUE=$(whiptail --backtitle "$APP_NAME installer [Step $WSTEP/$WMAX]" \
      --title "$1" --ok-button "Next" --cancel-button "Back" \
      --inputbox "\n$2" 12 62 "$3" 3>&1 1>&2 2>&3); then
      return 0
    else
      return 1
    fi
  fi
  echo "  [$1]" >&2
  echo "  $2" >&2
  local v=""
  printf '  Value [%s] (b=Back): ' "$3" >&2
  IFS= read -r v || return 1
  if [ "$v" = "b" ] || [ "$v" = "B" ]; then return 1; fi
  WIZ_VALUE="${v:-$3}"
  return 0
}
wiz_menu(){ # $1=title $2=text, options... -> WIZ_VALUE (index); rc 0=next 1=back
  WIZ_VALUE=""
  local cnt=$(( $# - 2 ))
  if [ "$HAS_WHIP" = 1 ]; then
    local args=(--backtitle "$APP_NAME installer [Step $WSTEP/$WMAX]" --title "$1"
      --menu "\n$2" 16 76 6 --ok-button "Next" --cancel-button "Back")
    local i=0
    local opt
    for opt in "${@:3}"; do i=$((i+1)); args+=("$i" "$opt"); done
    if WIZ_VALUE=$(whiptail "${args[@]}" 3>&1 1>&2 2>&3); then
      return 0
    fi
    return 1
  fi
  echo "  [$1] $2" >&2
  local i=0
  local opt
  for opt in "${@:3}"; do i=$((i+1)); echo "  $i) $opt" >&2; done
  local n=""
  while :; do
    printf '  Choice [1-%d, b=Back]: ' "$cnt" >&2
    IFS= read -r n || return 1
    if [ "$n" = "b" ] || [ "$n" = "B" ]; then return 1; fi
    case "$n" in ''|*[!0-9]*) continue ;; esac
    [ "$n" -ge 1 ] && [ "$n" -le "$cnt" ] && break
  done
  WIZ_VALUE="$n"
  return 0
}
wiz_yesno(){ # $1=title $2=text $3=yes|no (default) -> WIZ_VALUE yes/no; rc 1=back
  # Radiolist with Next/Back buttons (like the community scripts); a plain
  # whiptail --yesno has fixed Yes/No buttons and therefore no Back.
  WIZ_VALUE=""
  if [ "$HAS_WHIP" = 1 ]; then
    local s_yes="on" s_no="off"
    [ "$3" = "no" ] && { s_yes="off"; s_no="on"; }
    if WIZ_VALUE=$(whiptail --backtitle "$APP_NAME installer [Step $WSTEP/$WMAX]" \
      --title "$1" --ok-button "Next" --cancel-button "Back" \
      --radiolist "\n$2\n\nUse SPACE to select, ENTER for Next." 14 62 2 \
      "Yes" "" "$s_yes" \
      "No"  "" "$s_no" 3>&1 1>&2 2>&3); then
      WIZ_VALUE="$(printf '%s' "$WIZ_VALUE" | tr '[:upper:]' '[:lower:]')"
      return 0
    fi
    return 1
  fi
  echo "  [$1] $2" >&2
  local a=""
  printf '  [y/n, b=Back, default=%s]: ' "$3" >&2
  IFS= read -r a || return 1
  case "$a" in
    b|B) return 1 ;;
    j|J|y|Y) WIZ_VALUE=yes ;;
    *) WIZ_VALUE=no ;;
  esac
  return 0
}
wiz_msg(){ # $1=text (validation error)
  if [ "$HAS_WHIP" = 1 ]; then
    whiptail --backtitle "$APP_NAME installer" --title "Invalid Input" --msgbox "\n$1" 12 62
  else
    echo "  INVALID: $1" >&2
  fi
}
wiz_password(){ # $1=title $2=text -> WIZ_VALUE; rc 0=next 1=back
  WIZ_VALUE=""
  if [ "$HAS_WHIP" = 1 ]; then
    if WIZ_VALUE=$(whiptail --backtitle "$APP_NAME installer [Step $WSTEP/$WMAX]" \
      --title "$1" --ok-button "Next" --cancel-button "Back" \
      --passwordbox "\n$2" 12 62 3>&1 1>&2 2>&3); then
      return 0
    fi
    return 1
  fi
  echo "  [$1] $2" >&2
  local v=""
  printf '  Value (input hidden, b=Back): ' >&2
  IFS= read -rs v; echo >&2
  if [ "$v" = "b" ] || [ "$v" = "B" ]; then return 1; fi
  WIZ_VALUE="$v"
  return 0
}

# --- validators -------------------------------------------------------------
valid_ipv4(){
  local o
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do
    [ "$o" -le 255 ] || return 1
  done
  return 0
}
valid_cidr4(){
  [[ "$1" =~ ^(.+)/([0-9]{1,2})$ ]] || return 1
  valid_ipv4 "${BASH_REMATCH[1]}" || return 1
  [ "${BASH_REMATCH[2]}" -ge 1 ] && [ "${BASH_REMATCH[2]}" -le 32 ] || return 1
  return 0
}
gw_in_subnet(){ # $1=cidr $2=gw -> prints ok|no
  python3 -c '
import sys, ipaddress
try:
    net = ipaddress.ip_network(sys.argv[1], strict=False)
    print("ok" if ipaddress.ip_address(sys.argv[2]) in net else "no")
except Exception:
    print("no")
' "$1" "$2" 2>/dev/null || echo no
}
next_free_id(){
  pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]'
}
id_in_use(){
  pvesh get /cluster/resources --output json 2>/dev/null | python3 -c '
import sys, json
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
ids = {str(r.get("vmid")) for r in data}
sys.exit(0 if sys.argv[1] in ids else 1)
' "$1" 2>/dev/null
}

# --- detection helpers ------------------------------------------------------
detect_storages(){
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
}
detect_bridges(){
  mapfile -t BRIDGE_ARR < <(pvesh get /nodes/"$(hostname)"/network --type bridge --output json 2>/dev/null | python3 -c '
import sys, json
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for n in data:
    print(n.get("iface"))
' 2>/dev/null)
  [ "${#BRIDGE_ARR[@]}" -eq 0 ] && BRIDGE_ARR=("vmbr0")
}
ask_storage(){ # sets STORAGE (env preset honored)
  if [ -n "${STORAGE:-}" ]; then
    msg_ok "Storage preset via environment: $STORAGE"
    return 0
  fi
  detect_storages
  if [ "${#STORAGE_ARR[@]}" -eq 0 ]; then
    STORAGE=$(ui_input "Storage for the container disk (none detected - enter name)" "$STORAGE_DEFAULT")
    return 0
  fi
  local idx
  idx=$(ui_menu "Storage" "Select the storage for the container disk:" "${STORAGE_ARR[@]}")
  STORAGE="${STORAGE_ARR[$((idx-1))]}"
  msg_ok "Storage: $STORAGE"
}
ask_gateway_dns(){ # after NET_IP is set (static); sets NET_GW + NET_DNS
  while :; do
    if wiz_input "GATEWAY" "Enter the gateway IP address" "${NET_GW:-$(ip -4 route | awk '/default/{print $3; exit}')}"; then
      if valid_ipv4 "$WIZ_VALUE"; then
        if [ "$(gw_in_subnet "$NET_IP" "$WIZ_VALUE")" = "ok" ]; then
          NET_GW="$WIZ_VALUE"; break
        fi
        wiz_msg "Gateway is not in the same subnet as $NET_IP."
      else
        wiz_msg "Invalid gateway format. Example: 192.168.1.1"
      fi
    else
      NET_GW=""; return 1
    fi
  done
  if wiz_input "DNS SERVER" "Set the DNS server for the container\n(leave blank to use the gateway $NET_GW)" ""; then
    if [ -z "$WIZ_VALUE" ]; then
      NET_DNS="$NET_GW"
    elif valid_ipv4 "$WIZ_VALUE"; then
      NET_DNS="$WIZ_VALUE"
    else
      wiz_msg "Invalid DNS format - using the gateway ($NET_GW) as DNS."
      NET_DNS="$NET_GW"
    fi
  fi
  return 0
}
scan_free_ip(){ # $1=range (a.b.c.d/24-e.f.g.h/24) -> echoes free CIDR or empty
  python3 -c '
import sys, ipaddress, subprocess, concurrent.futures
try:
    lo, hi = sys.argv[1].split("-")
    lo = ipaddress.ip_network(lo, strict=False)
    hi = ipaddress.ip_network(hi, strict=False)
    lo_h = int(lo.network_address)
    hi_h = int(hi.broadcast_address)
except Exception:
    sys.exit(1)
def alive(ip):
    r = subprocess.run(["ping", "-c", "1", "-W", "1", str(ip)],
                        capture_output=True)
    return r.returncode == 0
with concurrent.futures.ThreadPoolExecutor(max_workers=32) as ex:
    for ip, is_alive in zip(range(lo_h + 1, hi_h),
                            ex.map(alive, range(lo_h + 1, hi_h))):
        if not is_alive:
            print(str(ipaddress.ip_address(ip)) + "/" + str(lo.prefixlen))
            break
' "$1" 2>/dev/null || true
}

# --- settings summary -------------------------------------------------------
echo_settings(){
  local cttype_desc="Unprivileged"
  [ "$CTTYPE" = "0" ] && cttype_desc="Privileged"
  local net_desc="DHCP"
  [ "$NET_MODE" = "static" ] && net_desc="$NET_IP gw $NET_GW"
  local dns_desc=""
  [ -n "$NET_DNS" ] && [ "$NET_MODE" = "static" ] && dns_desc=" DNS $NET_DNS"
  local ipv6_desc="auto"
  [ "$IPV6_MODE" = "static" ] && ipv6_desc="$IPV6_ADDR"
  [ "$IPV6_MODE" = "none" ] && ipv6_desc="disabled"
  local tls_desc="self-signed certificate"
  [ "$TLS_CHOICE" = "2" ] && tls_desc="Proxmox host certificate"
  [ "$TLS_CHOICE" = "3" ] && tls_desc="no HTTPS (HTTP)"
  echo -e "${GN}Creating a PaperLedger LXC using the following settings:${RST}"
  echo "  Container Type : $cttype_desc"
  echo "  Container ID   : $CTID"
  echo "  Hostname        : $HN"
  echo "  Disk           : $CT_DISK GB on $STORAGE"
  echo "  CPU / RAM      : $CT_CORES core(s) / $CT_RAM MiB"
  echo "  Bridge / IPv4  : $NET_BRIDGE / $net_desc$dns_desc"
  echo "  IPv6           : $ipv6_desc"
  echo "  Setup page TLS  : $tls_desc"
  echo "  Verbose mode    : $([ "$VERBOSE" = "1" ] && echo on || echo off)"
  echo ""
}

save_user_defaults(){
  mkdir -p "$(dirname "$USER_VARS")"
  cat > "$USER_VARS" <<UVAREOF
# PaperLedger user defaults (saved $(date '+%Y-%m-%d %H:%M:%S'))
CTTYPE=$CTTYPE
HN=$HN
CT_DISK=$CT_DISK
CT_CORES=$CT_CORES
CT_RAM=$CT_RAM
STORAGE=$STORAGE
NET_BRIDGE=$NET_BRIDGE
NET_MODE=$NET_MODE
NET_IP=$NET_IP
NET_GW=$NET_GW
NET_DNS=$NET_DNS
IPV6_MODE=$IPV6_MODE
IPV6_ADDR=$IPV6_ADDR
IPV6_GW=$IPV6_GW
TLS_CHOICE=$TLS_CHOICE
VERBOSE=$VERBOSE
UVAREOF
  chmod 600 "$USER_VARS"
  msg_ok "Settings saved as User Defaults ($USER_VARS)"
}
apply_tls_choice(){
  SETUP_SCHEME="http"
  SETUP_UNIT_TLS=""
  case "$TLS_CHOICE" in
    1) SETUP_SCHEME="https"; SETUP_TLS_SOURCE="selfsigned" ;;
    2) SETUP_SCHEME="https"; SETUP_TLS_SOURCE="pve"
       [ -f /etc/pve/local/pve-ssl.pem ] && [ -f /etc/pve/local/pve-ssl.key ] \
         || die "Proxmox host certificate not found (/etc/pve/local/pve-ssl.pem)."
       ;;
    *) SETUP_SCHEME="http"; SETUP_TLS_SOURCE="" ;;
  esac
  if [ "$SETUP_SCHEME" = "https" ]; then
    SETUP_UNIT_TLS="Environment=SETUP_TLS_CERT=$APP_DIR/setup-cert.pem
Environment=SETUP_TLS_KEY=$APP_DIR/setup-key.pem"
  fi
}
default_install(){
  CTTYPE=1
  PW=""
  CTID="${CTID:-$(next_free_id)}"
  [ -z "$CTID" ] && CTID=100
  HN="${CT_HOSTNAME:-$CT_HOSTNAME_DEFAULT}"
  CT_DISK="${CT_DISK:-$CT_DISK_DEFAULT}"
  CT_CORES="${CT_CORES:-$CT_CORES_DEFAULT}"
  CT_RAM="${CT_RAM:-$CT_RAM_DEFAULT}"
  NET_BRIDGE="${NET_BRIDGE:-$BRIDGE_DEFAULT}"
  detect_bridges
  local found=0 b
  for b in "${BRIDGE_ARR[@]}"; do
    [ "$b" = "$NET_BRIDGE" ] && found=1
  done
  [ "$found" = "0" ] && NET_BRIDGE="${BRIDGE_ARR[0]}"
  NET_MODE="dhcp"
  NET_IP=""; NET_GW=""; NET_DNS=""
  if [ -n "${NET_IP:-}" ]; then NET_MODE="static"; NET_GW="${NET_GW:-$(ip -4 route | awk '/default/{print $3; exit}')}"; fi
  IPV6_MODE="auto"; IPV6_ADDR=""; IPV6_GW=""
  TLS_CHOICE=1
  VERBOSE="${VERBOSE:-0}"
  ask_storage
  echo_settings
}
advanced_wizard(){
  WMAX=14
  local GO=1
  CTTYPE=1
  PW=""
  VERBOSE="${VERBOSE:-0}"
  CTID="${CTID:-$(next_free_id)}"
  [ -z "$CTID" ] && CTID=100
  HN="${CT_HOSTNAME:-$CT_HOSTNAME_DEFAULT}"
  CT_DISK="${CT_DISK:-$CT_DISK_DEFAULT}"
  CT_CORES="${CT_CORES:-$CT_CORES_DEFAULT}"
  CT_RAM="${CT_RAM:-$CT_RAM_DEFAULT}"
  NET_BRIDGE="${NET_BRIDGE:-$BRIDGE_DEFAULT}"
  NET_MODE="dhcp"
  NET_IP="${NET_IP:-}"; NET_GW="${NET_GW:-}"; NET_DNS=""
  if [ -n "$NET_IP" ]; then NET_MODE="static"; fi
  IPV6_MODE="auto"; IPV6_ADDR=""; IPV6_GW=""
  TLS_CHOICE=1
  while [ "$GO" -ge 1 ] && [ "$GO" -le "$WMAX" ]; do
    WSTEP=$GO
    case "$GO" in
    1)
      if wiz_yesno "CONTAINER TYPE" "Use an unprivileged container?\n(recommended for PaperLedger)" "yes"; then
        [ "$WIZ_VALUE" = "yes" ] && CTTYPE=1 || CTTYPE=0
        GO=$((GO+1))
      else
        GO=$((GO-1))
      fi
      ;;
    2)
      if wiz_password "ROOT PASSWORD" "Set Root Password (needed for console login)\n\nLeave blank for automatic login (no password)"; then
        PW="$WIZ_VALUE"
        if [ -n "$PW" ]; then
          case "$PW" in *" "*) wiz_msg "Password cannot contain spaces."; continue ;; esac
          if [ "${#PW}" -lt 5 ]; then wiz_msg "Password must be at least 5 characters."; continue; fi
          if ! wiz_password "VERIFY PASSWORD" "Verify Root Password"; then continue; fi
          if [ "$PW" != "$WIZ_VALUE" ]; then wiz_msg "Passwords do not match."; continue; fi
        fi
        GO=$((GO+1))
      else
        GO=$((GO-1))
      fi
      ;;
    3)
      if wiz_input "CONTAINER ID" "Set the container ID (next free: $CTID)" "$CTID"; then
        case "$WIZ_VALUE" in
          ''|*[!0-9]*) wiz_msg "Container ID must be a number (100 or higher)."; continue ;;
        esac
        [ "$WIZ_VALUE" -ge 100 ] || { wiz_msg "Container ID must be 100 or higher."; continue; }
        if id_in_use "$WIZ_VALUE"; then
          wiz_msg "ID $WIZ_VALUE is already in use. Next free ID: $(next_free_id)"
          continue
        fi
        CTID="$WIZ_VALUE"
        GO=$((GO+1))
      else
        GO=$((GO-1))
      fi
      ;;
    4)
      if wiz_input "HOSTNAME" "Set the hostname (e.g. host.example.com)" "$HN"; then
        if printf '%s' "$WIZ_VALUE" | grep -qE '^[a-z0-9][a-z0-9.-]*$'; then
          HN="$WIZ_VALUE"; GO=$((GO+1))
        else
          wiz_msg "Invalid hostname. Only lowercase letters, digits, dots and hyphens."
        fi
      else
        GO=$((GO-1))
      fi
      ;;
    5)
      if wiz_input "DISK SIZE" "Set the disk size in GB" "$CT_DISK"; then
        if printf '%s' "$WIZ_VALUE" | grep -qE '^[1-9][0-9]*$'; then
          CT_DISK="$WIZ_VALUE"; GO=$((GO+1))
        else
          wiz_msg "Disk size must be a positive integer."
        fi
      else
        GO=$((GO-1))
      fi
      ;;
    6)
      if wiz_input "CPU CORES" "Allocate CPU cores" "$CT_CORES"; then
        if printf '%s' "$WIZ_VALUE" | grep -qE '^[1-9][0-9]*$'; then
          CT_CORES="$WIZ_VALUE"; GO=$((GO+1))
        else
          wiz_msg "CPU core count must be a positive integer."
        fi
      else
        GO=$((GO-1))
      fi
      ;;
    7)
      if wiz_input "RAM" "Allocate RAM in MiB" "$CT_RAM"; then
        if printf '%s' "$WIZ_VALUE" | grep -qE '^[0-9]+$' && [ "$WIZ_VALUE" -ge 128 ]; then
          CT_RAM="$WIZ_VALUE"; GO=$((GO+1))
        else
          wiz_msg "RAM must be a positive integer (MiB), at least 128."
        fi
      else
        GO=$((GO-1))
      fi
      ;;
    8)
      if [ -n "${STORAGE:-}" ]; then
        msg_ok "Storage preset via environment: $STORAGE"
        GO=$((GO+1))
        continue
      fi
      detect_storages
      if [ "${#STORAGE_ARR[@]}" -eq 0 ]; then
        if wiz_input "STORAGE" "No storage detected automatically.\nEnter the storage name" "$STORAGE_DEFAULT"; then
          STORAGE="$WIZ_VALUE"; GO=$((GO+1))
        else
          GO=$((GO-1))
        fi
        continue
      fi
      if wiz_menu "STORAGE" "Select the storage for the container disk:" "${STORAGE_ARR[@]}"; then
        STORAGE="${STORAGE_ARR[$((WIZ_VALUE-1))]}"
        msg_ok "Storage: $STORAGE"
        GO=$((GO+1))
      else
        GO=$((GO-1))
      fi
      ;;
    9)
      detect_bridges
      local bdesc=()
      local b
      for b in "${BRIDGE_ARR[@]}"; do bdesc+=("$b"); done
      if wiz_menu "NETWORK BRIDGE" "Select the network bridge:" "${bdesc[@]}"; then
        NET_BRIDGE="${BRIDGE_ARR[$((WIZ_VALUE-1))]}"
        GO=$((GO+1))
      else
        GO=$((GO-1))
      fi
      ;;
    10)
      if wiz_menu "IPV4 ADDRESS" "How should the container get its IPv4 address?" \
          "DHCP (automatic from your router)" \
          "Static IP (enter address, gateway and DNS)" \
          "Scan an IP range for a free address"; then
        case "$WIZ_VALUE" in
        1)
          NET_MODE="dhcp"; NET_IP=""; NET_GW=""; NET_DNS=""
          GO=$((GO+1))
          ;;
        2)
          if wiz_input "STATIC IPV4" "Enter the static IPv4 CIDR address\n(e.g. 192.168.1.60/24)" "${NET_IP:-}"; then
            if valid_cidr4 "$WIZ_VALUE"; then
              NET_IP="$WIZ_VALUE"; NET_MODE="static"
              if ask_gateway_dns; then
                GO=$((GO+1))
              fi
            else
              wiz_msg "Invalid IPv4 CIDR format. Example: 192.168.1.60/24"
            fi
          else
            GO=$((GO-1))
          fi
          ;;
        3)
          if wiz_input "IP RANGE SCAN" "Enter the IP range to scan for a free address\n(e.g. 192.168.1.100/24-192.168.1.200/24)" ""; then
            local range="$WIZ_VALUE"
            if ! printf '%s' "$range" | grep -qE '^[0-9./]+-[0-9./]+$'; then
              wiz_msg "Invalid range format. Example: 192.168.1.100/24-192.168.1.200/24"
              continue
            fi
            msg_info "Scanning $range for a free IP ..."
            local free
            free=$(scan_free_ip "$range")
            if [ -z "$free" ]; then
              wiz_msg "No free IP found in the range (all hosts answered ping)."
              continue
            fi
            msg_ok "Free IP found: $free"
            NET_IP="$free"; NET_MODE="static"
            if ask_gateway_dns; then
              GO=$((GO+1))
            fi
          else
            GO=$((GO-1))
          fi
          ;;
        esac
      else
        GO=$((GO-1))
      fi
      ;;
    11)
      if wiz_menu "IPV6 ADDRESS" "How should the container handle IPv6?" \
          "Automatic (SLAAC, recommended if IPv6 is used)" \
          "Static IPv6 address" \
          "Disabled"; then
        case "$WIZ_VALUE" in
        1) IPV6_MODE="auto"; IPV6_ADDR=""; IPV6_GW=""; GO=$((GO+1)) ;;
        2)
          if wiz_input "STATIC IPV6" "Enter the IPv6 CIDR address\n(e.g. 2001:db8::10/64)" "${IPV6_ADDR:-}"; then
            if printf '%s' "$WIZ_VALUE" | grep -qE '^[0-9a-fA-F:]+/[0-9]{1,3}$'; then
              IPV6_MODE="static"; IPV6_ADDR="$WIZ_VALUE"
              if wiz_input "IPV6 GATEWAY" "Enter the IPv6 gateway (leave blank for none)" "${IPV6_GW:-}"; then
                IPV6_GW="$WIZ_VALUE"
              fi
              GO=$((GO+1))
            else
              wiz_msg "Invalid IPv6 CIDR format. Example: 2001:db8::10/64"
            fi
          else
            GO=$((GO-1))
          fi
          ;;
        3) IPV6_MODE="none"; IPV6_ADDR=""; IPV6_GW=""; GO=$((GO+1)) ;;
        esac
      else
        GO=$((GO-1))
      fi
      ;;
    12)
      if wiz_menu "SETUP PAGE (TLS)" "How should the setup web page be served?" \
          "HTTPS with a self-signed certificate (recommended)" \
          "HTTPS with the certificate of this Proxmox host" \
          "No HTTPS - plain HTTP (e.g. reverse proxy)"; then
        TLS_CHOICE="$WIZ_VALUE"
        GO=$((GO+1))
      else
        GO=$((GO-1))
      fi
      ;;
    13)
      if wiz_yesno "VERBOSE MODE" "Enable Verbose Mode?\n\nShows the full output of every installation step (container creation, package installation, file transfer). Otherwise only warnings and errors are shown." "no"; then
        [ "$WIZ_VALUE" = "yes" ] && VERBOSE=1 || VERBOSE=0
        GO=$((GO+1))
      else
        GO=$((GO-1))
      fi
      ;;
    14)
      local cttype_desc="Unprivileged"
      [ "$CTTYPE" = "0" ] && cttype_desc="Privileged"
      local net_desc="DHCP"
      [ "$NET_MODE" = "static" ] && net_desc="$NET_IP gw $NET_GW (DNS $NET_DNS)"
      local ipv6_desc="auto"
      [ "$IPV6_MODE" = "static" ] && ipv6_desc="$IPV6_ADDR"
      [ "$IPV6_MODE" = "none" ] && ipv6_desc="disabled"
      local pw_desc="(none - console autologin as root)"
      [ -n "$PW" ] && pw_desc="(set)"
      local tls_desc="self-signed certificate"
      [ "$TLS_CHOICE" = "2" ] && tls_desc="Proxmox host certificate"
      [ "$TLS_CHOICE" = "3" ] && tls_desc="no HTTPS (HTTP)"
      local vb_desc="off"
      [ "$VERBOSE" = "1" ] && vb_desc="on (full output)"
      local summary="Container Type: $cttype_desc
Container ID: $CTID
Hostname: $HN
Root Password: $pw_desc

Resources:
  Disk: $CT_DISK GB on $STORAGE
  CPU: $CT_CORES core(s)
  RAM: $CT_RAM MiB

Network:
  Bridge: $NET_BRIDGE
  IPv4: $net_desc
  IPv6: $ipv6_desc

Setup page: $tls_desc
Verbose mode: $vb_desc"
      if [ "$HAS_WHIP" = 1 ]; then
        if whiptail --backtitle "$APP_NAME installer [Step $WSTEP/$WMAX]" \
          --title "CONFIRM SETTINGS" --ok-button "Create LXC" --cancel-button "Back" \
          --yesno "\n$summary\n\nCreate PaperLedger LXC with these settings?" 30 76; then
          GO=$((GO+1))
        else
          GO=$((GO-1))
        fi
      else
        echo "  [CONFIRM SETTINGS]"
        echo "$summary"
        if ui_confirm "Create PaperLedger LXC with these settings?"; then
          GO=$((GO+1))
        else
          GO=$((GO-1))
        fi
      fi
      ;;
    esac
  done
  echo_settings
  if ui_confirm "Save these settings as User Defaults for future installs?"; then
    save_user_defaults
  fi
}
user_defaults_install(){
  # shellcheck disable=SC1090
  . "$USER_VARS"
  # values must still exist on this host; otherwise ask again
  detect_storages
  local present=0 s
  for s in "${STORAGE_ARR[@]}"; do [ "$s" = "$STORAGE" ] && present=1; done
  if [ "$present" = "0" ]; then
    msg_err "Saved storage '$STORAGE' no longer exists on this host."
    ask_storage
  fi
  detect_bridges
  present=0
  local b
  for b in "${BRIDGE_ARR[@]}"; do [ "$b" = "$NET_BRIDGE" ] && present=1; done
  if [ "$present" = "0" ]; then
    NET_BRIDGE="${BRIDGE_ARR[0]}"
    msg_ok "Saved bridge not found - using $NET_BRIDGE"
  fi
  PW=""
  CTID="${CTID:-$(next_free_id)}"
  [ -z "$CTID" ] && CTID=100
  msg_ok "User Defaults loaded from $USER_VARS"
  echo_settings
}

if [ "$WEB_MODE" = 1 ]; then
  # entry menu: Default / Advanced / User Defaults (analogous to the
  # community scripts; no "App Defaults" - the storage is always asked)
  MENU_ITEMS=("Default Install (recommended settings, only the storage is asked)"
              "Advanced Install (customize all settings step by step)")
  if [ -f "$USER_VARS" ]; then
    MENU_ITEMS+=("User Defaults (use the settings saved by a previous install)")
  fi
  MODE_IDX=$(ui_menu "PaperLedger Options" "Choose an option:" "${MENU_ITEMS[@]}")
  case "$MODE_IDX" in
    1) default_install ;;
    2) advanced_wizard ;;
    3) user_defaults_install ;;
    *) die "Invalid option." ;;
  esac
else
  # headless mode: defaults, only the storage question
  default_install
fi
apply_tls_choice

if [ -z "$STATE_DB_ARG" ] && [ "$WEB_MODE" = 1 ] && [ "$MODE_IDX" = "2" ]; then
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
CT_HOSTNAME="$HN"
if [ "$NET_MODE" = "dhcp" ]; then
  NET0="name=eth0,bridge=${NET_BRIDGE},ip=dhcp"
else
  NET0="name=eth0,bridge=${NET_BRIDGE},ip=${NET_IP},gw=${NET_GW}"
  [ -n "$NET_DNS" ] && NET0="$NET0,nameserver=$NET_DNS"
fi
case "$IPV6_MODE" in
  static) NET0="$NET0,ip6=${IPV6_ADDR}"
          [ -n "$IPV6_GW" ] && NET0="$NET0,gw6=${IPV6_GW}" ;;
  auto)   NET0="$NET0,ip6=auto" ;;
  none)   : ;;
esac
PCT_PW_ARGS=()
if [ -n "$PW" ]; then
  PCT_PW_ARGS=(--password "$PW")
fi
msg_info "Creating LXC $CTID ($HN, ${CT_CORES} core(s), ${CT_RAM} MiB RAM, ${CT_DISK} GB on $STORAGE)..."
if ! run_capture pct create "$CTID" "$TEMPLATE_FILE" \
  --hostname "$HN" \
  --cores "$CT_CORES" --memory "$CT_RAM" --swap 0 \
  --rootfs "${STORAGE}:${CT_DISK}" \
  --net0 "$NET0" \
  --unprivileged "$CTTYPE" \
  --onboot 1 \
  "${PCT_PW_ARGS[@]}" \
  --start 1; then
  die "pct create failed."
fi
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

if [ -z "$PW" ]; then
  # pct create leaves root locked when no --password is given; enable the
  # promised console login (username 'root', no password).
  for i in $(seq 1 5); do
    if pct exec "$CTID" -- passwd -d root >/dev/null 2>&1; then
      msg_ok "Root password removed (console: automatic login as root)."
      break
    fi
    sleep 2
  done
  # Getty-Autologin: die Konsole zeigt direkt eine Root-Shell, ganz ohne
  # Nutzer- oder Passworteingabe. Deckt alle Gettys ab, die eine LXC-Konsole
  # bedienen koennen (getty@tty1, console-getty, serial-getty@*).
  for svc in getty@tty1.service console-getty.service serial-getty@.service; do
    name=$(echo "$svc" | tr '@' '_')
    if [ "$svc" = "getty@tty1.service" ]; then
      exec_line='ExecStart=-/sbin/agetty --autologin root --noclear %I $TERM'
    elif [ "$svc" = "console-getty.service" ]; then
      exec_line='ExecStart=-/sbin/agetty --autologin root --noclear --keep-baud console 115200,38400,9600 $TERM'
    else
      exec_line='ExecStart=-/sbin/agetty --autologin root --keep-baud %I 115200,38400,9600 $TERM'
    fi
    pct exec "$CTID" -- mkdir -p "/etc/systemd/system/${svc}.d" || true
    cat > "$TMP/stage/autologin-$name.conf" <<AUTOLOGINEOF
# PaperLedger: automatic root login on the container console
[Service]
ExecStart=
$exec_line
Type=idle
AUTOLOGINEOF
    # pct push returns 0 even when the upload fails - check the staged file first
    [ -f "$TMP/stage/autologin-$name.conf" ] || die "Writing the autologin override ($svc) failed."
    pct push "$CTID" "$TMP/stage/autologin-$name.conf" "/etc/systemd/system/${svc}.d/autologin.conf" >/dev/null || die "Upload of the autologin override ($svc) failed."
  done
  pct exec "$CTID" -- sh -c 'systemctl daemon-reload && { systemctl try-restart getty@tty1 console-getty 2>/dev/null || true; }' || true
  msg_ok "Console autologin installed (the console opens a root shell directly)."
fi

# Login-Verzoegerung: pam_systemd wartet in (unprivilegierten) LXCs beim
# Login ~25s auf eine systemd-logind-Session. Der Container braucht keine
# systemd-Sessions - pam_systemd deaktivieren (Zeile wird auskommentiert,
# bewusst ohne Backslash-Escapes, damit das Muster robust bleibt).
if pct exec "$CTID" -- grep -Eq '^session[[:space:]][^#]*pam_systemd' /etc/pam.d/common-session 2>/dev/null; then
  pct exec "$CTID" -- sed -i '/pam_systemd/ s/^session/#session/' /etc/pam.d/common-session
  msg_ok "Console login delay fixed (pam_systemd disabled, see /etc/pam.d/common-session)."
fi

msg_info "Installing python3 in the container (waiting for network)..."
APT_OK=""
for i in $(seq 1 6); do
  if run_capture pct exec "$CTID" -- sh -c 'apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq python3 poppler-utils'; then APT_OK=1; break; fi
  msg_info "apt not ready yet, waiting..."; sleep 10
done
[ -n "$APT_OK" ] || die "python3 installation in the container failed."
msg_ok "python3 ready in the container."
# poppler-utils (pdftoppm): rendert Rechnungs-PDFs zu PNG, damit sie als
# Buchungsbeleg an ezBookkeeping angehaengt werden koennen (EBK nimmt nur
# Bilder). Fehlt es, bucht die Bruecke trotzdem - nur ohne Beleg.
if run_capture pct exec "$CTID" -- sh -c 'command -v pdftoppm >/dev/null'; then
  msg_ok "poppler-utils (pdftoppm) ready in the container."
else
  msg_info "WARNING: poppler-utils could not be installed - bookings will work, but no receipts can be attached to ezBookkeeping bookings."
fi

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
Rechnungsbetrag und Rechnungsdatum und legt die Buchung an - im
Buchungsziel ezBookkeeping (REST-API) oder SparkyBudget (Web-Login,
/addTransaction).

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
import configparser
import hashlib
import hmac
import html as _html_mod
import imaplib
import json
import logging
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from datetime import datetime, date, timedelta
from datetime import time as dtime
from email import message_from_bytes
from email import utils as email_utils
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib import parse as urlparse
from urllib import request as urlreq
from urllib.error import HTTPError, URLError
import http.cookiejar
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
        # Paperless ist optional: ohne PAPERLESS_ENABLED=false waere es
        # Pflicht; deaktiviert laeuft die Bruecke als reiner Mail-Import
        # und der Webhook bleibt inaktiv.
        self.paperless_enabled = os.environ.get(
            "PAPERLESS_ENABLED", "true").strip().lower() not in ("0", "false", "no", "off")
        if self.paperless_enabled:
            self.paperless_url = self._req("PAPERLESS_URL").rstrip("/")
            self.paperless_token = self._req("PAPERLESS_TOKEN")
        else:
            self.paperless_url = os.environ.get("PAPERLESS_URL", "").strip().rstrip("/")
            self.paperless_token = os.environ.get("PAPERLESS_TOKEN", "").strip()
        self.booking_target = (os.environ.get("BOOKING_TARGET")
                               or "ebk").strip().lower()
        if self.booking_target not in ("ebk", "sparky", "firefly", "both",
                                      "all", "ebk_firefly", "sparky_firefly"):
            raise ConfigError(
                "BOOKING_TARGET muss 'ebk', 'sparky', 'firefly', 'both', "
                "'all', 'ebk_firefly' oder 'sparky_firefly' sein.")
        # ezBookkeeping-Zugangsdaten sind nur Pflicht, wenn auch dorthin
        # gebucht wird - im Sparky-Modus bleiben vorhandene Werte erhalten
        # (Umschalten ohne Datenverlust).
        if self.booking_target in ("ebk", "both", "all", "ebk_firefly"):
            self.ebk_url = self._req("EBK_URL").rstrip("/")
            self.ebk_token = self._req("EBK_TOKEN")
            self.ebk_account_id = self._req("EBK_ACCOUNT_ID")
        else:
            self.ebk_url = os.environ.get("EBK_URL", "").strip().rstrip("/")
            self.ebk_token = os.environ.get("EBK_TOKEN", "").strip()
            self.ebk_account_id = os.environ.get("EBK_ACCOUNT_ID", "").strip()
        self.ebk_timezone = os.environ.get("EBK_TIMEZONE", "Europe/Berlin")
        self.sparky_url = os.environ.get("SPARKY_URL", "").strip().rstrip("/")
        self.sparky_user = os.environ.get("SPARKY_USER", "").strip()
        self.sparky_pass = os.environ.get("SPARKY_PASS", "").strip()
        self.sparky_account_id = os.environ.get(
            "SPARKY_ACCOUNT_ID", "").strip()
        self.sparky_account_name = os.environ.get(
            "SPARKY_ACCOUNT_NAME", "").strip()
        if self.booking_target in ("sparky", "both", "all", "sparky_firefly"):
            for name, value in (("SPARKY_URL", self.sparky_url),
                                ("SPARKY_USER", self.sparky_user),
                                ("SPARKY_PASS", self.sparky_pass),
                                ("SPARKY_ACCOUNT_ID", self.sparky_account_id)):
                if not value:
                    raise ConfigError(
                        "Erforderliche Umgebungsvariable %s ist nicht "
                        "gesetzt (Buchungsziel %s)."
                        % (name, self.booking_target))
        # Firefly III: REST-API v1 mit Personal Access Token (PAT).
        # Nur Pflicht, wenn Firefly ein aktives Buchungsziel ist.
        self.firefly_url = os.environ.get("FIREFLY_URL", "").strip().rstrip("/")
        self.firefly_token = os.environ.get("FIREFLY_TOKEN", "").strip()
        self.firefly_account_id = os.environ.get(
            "FIREFLY_ACCOUNT_ID", "").strip()
        self.firefly_account_name = os.environ.get(
            "FIREFLY_ACCOUNT_NAME", "").strip()
        if self.booking_target in ("firefly", "all", "ebk_firefly",
                                   "sparky_firefly"):
            for name, value in (("FIREFLY_URL", self.firefly_url),
                                ("FIREFLY_TOKEN", self.firefly_token),
                                ("FIREFLY_ACCOUNT_ID", self.firefly_account_id)):
                if not value:
                    raise ConfigError(
                        "Erforderliche Umgebungsvariable %s ist nicht "
                        "gesetzt (Buchungsziel %s)."
                        % (name, self.booking_target))
        self.default_category = os.environ.get("EBK_DEFAULT_CATEGORY", "").strip()
        # Basis-Tag aller Buchungen: 'paperledger'. Der fruehere Standard
        # 'Paperless' (altes Ein-Tag-Schema) wird als Altlast migriert -
        # jede Buchung erhaelt zusaetzlich noch den Quellen-Tag
        # ('paperless' oder 'mail').
        self.tag_name = (os.environ.get("EBK_TAG_NAME", "").strip()
                         or "paperledger")
        if self.tag_name.lower() == "paperless":
            self.tag_name = "paperledger"
        self.required_document_type = os.environ.get("REQUIRED_DOCUMENT_TYPE", "").strip()
        self.state_db = os.environ.get("STATE_DB", "state.db")
        self.dry_run = os.environ.get("DRY_RUN", "").strip().lower() in ("1", "true", "yes", "on")
        self.strict_amount = os.environ.get("AMOUNT_STRICT", "true").strip().lower() not in ("0", "false", "no", "off")
        # Kategorie-Heuristik (bekannte Absender + Inhalts-Keywords),
        # abschaltbar - explizite Absender-Regeln schlagen sie immer.
        self.category_hints = (
            os.environ.get("CATEGORY_HINTS", "true").strip().lower()
            not in ("0", "false", "no", "off"))
        self.category_map = self._parse_category_map(os.environ.get("CATEGORY_MAP", "").strip())
        # Standard-Unterkategorie fuer SparkyBudget: eigene Vorgabe, sonst
        # die gleiche wie bei ezBookkeeping (Namen muessen dort existieren).
        self.sparky_default_category = os.environ.get(
            "SPARKY_DEFAULT_CATEGORY", "").strip() or self.default_category
        # Standard-Kategorie fuer Firefly III: eigene Vorgabe, sonst die
        # gleiche wie bei ezBookkeeping (Namen muessen dort existieren).
        self.firefly_default_category = os.environ.get(
            "FIREFLY_DEFAULT_CATEGORY", "").strip() or self.default_category
        # Kategorie-Pflicht nur, wenn ezBookkeeping ein aktives Ziel ist:
        # Sparky und Firefly buchen notfalls ohne Kategorie (Firefly
        # laesst sie weg, Sparky protokolliert nur). Ohne EBK im Ziel
        # darf eine fehlende Kategorie den Start nicht mehr blockieren.
        if not self.default_category and not self.category_map \
                and self.booking_target in ("ebk", "both", "all", "ebk_firefly"):
            raise ConfigError(
                "Weder EBK_DEFAULT_CATEGORY noch CATEGORY_MAP konfiguriert "
                "(Buchungsziel %s)." % self.booking_target)
        # Betragsschranke: 0 = ausgeschaltet. Groessere Betraege werden
        # bewusst NICHT gebucht, sondern nur protokolliert.
        try:
            self.max_booking_eur = float(
                (os.environ.get("MAX_BOOKING_EUR") or "0").strip().replace(",", "."))
        except ValueError:
            self.max_booking_eur = 0.0
        # Buchungsbelege: das Rechnungs-PDF (bzw. eine Rendering der Mail)
        # wird als PNG an die ezBookkeeping-Buchung angehaengt. ezBookkeeping
        # nimmt nur Bilder - PDFs werden im Container per poppler-utils
        # (pdftoppm) konvertiert. Bedingung: die EBK-Instanz muss per
        # https erreichbar sein - unverschlusselt werden keine Belege
        # versendet (auch nicht im eigenen LAN).
        self.ebk_attachments = (
            os.environ.get("EBK_ATTACHMENTS", "false").strip().lower()
            in ("1", "true", "yes", "on")
            and self.ebk_url.lower().startswith("https://"))
        self.max_booking_cents = int(round(self.max_booking_eur * 100))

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
            account_id = str(entry.get("account_id", "") or "").strip()
            sparky_category = str(
                entry.get("sparky_category", "") or "").strip()
            firefly_category = str(
                entry.get("firefly_category", "") or "").strip()
            # Regel gilt, wenn ein Ziel versorgt wird: die EBK-Kategorie,
            # die Sparky-/Firefly-Kategorie oder eine Ziel-Vorgabe ('target').
            if matches and (category or sparky_category or firefly_category
                            or str(entry.get("target", "")).strip()):
                rules.append({
                    "category": category, "match": matches,
                    "account_id": account_id,
                    "sparky_category": sparky_category,
                    "sparky_account_id": str(
                        entry.get("sparky_account_id", "") or "").strip(),
                    "firefly_category": firefly_category,
                    "firefly_account_id": str(
                        entry.get("firefly_account_id", "") or "").strip(),
                    "target": str(entry.get("target", "") or "").strip().lower(),
                })
        return rules

    def match_rule(self, haystack: str) -> dict:
        """Liefert die erste passende Regel oder {} (leeres dict)."""
        haystack = (haystack or "").lower()
        for rule in self.category_map:
            if any(m in haystack for m in rule["match"]):
                return rule
        return {}

    def match_category(self, haystack: str) -> str:
        """Liefert den Kategorienamen fuer einen Absender-/Titeltext oder ''."""
        return self.match_rule(haystack).get("category", "")

    def match_account_id(self, haystack: str) -> str:
        """Konto je Absender aus der Regel oder '' (-> EBK_ACCOUNT_ID)."""
        return self.match_rule(haystack).get("account_id", "")


def booking_targets(cfg, rule: dict) -> list:
    """Aktive Buchungsziele: die Absender-Regel schlaegt das globale Ziel
    (BOOKING_TARGET). 'both' bucht parallel in EBK + Sparky, 'all' in
    alle drei Ziele."""
    t = str((rule or {}).get("target")
            or getattr(cfg, "booking_target", "ebk") or "ebk").strip().lower()
    if t == "both":
        return ["ebk", "sparky"]
    if t == "all":
        return ["ebk", "sparky", "firefly"]
    if t == "ebk_firefly":
        return ["ebk", "firefly"]
    if t == "sparky_firefly":
        return ["sparky", "firefly"]
    if t == "sparky":
        return ["sparky"]
    if t == "firefly":
        return ["firefly"]
    return ["ebk"]


def booking_fields(cfg, rule: dict, target: str):
    """(Kategorie, Konto) fuer ein Buchungsziel: Absender-Regel vor den
    Standardwerten des jeweiligen Ziels."""
    if target == "sparky":
        category = (rule.get("sparky_category")
                    or getattr(cfg, "sparky_default_category", "")
                    or cfg.default_category) or ""
        account = (rule.get("sparky_account_id")
                   or cfg.sparky_account_id) or ""
        return category, account
    if target == "firefly":
        category = (rule.get("firefly_category")
                    or getattr(cfg, "firefly_default_category", "")
                    or cfg.default_category) or ""
        account = (rule.get("firefly_account_id")
                   or getattr(cfg, "firefly_account_id", "")) or ""
        return category, account
    category = (rule.get("category") or cfg.default_category) or ""
    account = (rule.get("account_id") or cfg.ebk_account_id) or ""
    return category, account


# ---------------------------------------------------------------------------
# Kategorie-Erkennung (Heuristik, abschaltbar via CATEGORY_HINTS=false):
# bekannte Absender und Inhalts-Keywords sagen die Kategorie-Absicht
# ('food', 'drinks', ...) - aufgeloest gegen die Kategorienamen des
# jeweiligen Buchungsziels. Explizite Absender-Regeln schlagen das immer.
# ---------------------------------------------------------------------------

SENDER_HINTS = [
    ("lidl", "food"), ("rewe", "food"), ("netto", "food"), ("aldi", "food"),
    ("edeka", "food"), ("penny", "food"), ("kaufland", "food"),
    ("famila", "food"), ("tegut", "food"), ("globus", "food"),
    ("flaschenpost", "drinks"), ("dursty", "drinks"),
    ("rossmann", "drogerie"), ("müller", "drogerie"), ("budni", "drogerie"),
    ("shell", "fuel"), ("aral", "fuel"), ("esso", "fuel"), ("jet", "fuel"),
    ("o2", "telecom"), ("telekom", "telecom"), ("vodafone", "telecom"),
    ("mnet", "telecom"),
    ("zalando", "clothing"), ("h&m", "clothing"), ("c&a", "clothing"),
    ("kik", "clothing"), ("ernsting", "clothing"),
    ("apotheke", "pharmacy"), ("docmorris", "pharmacy"),
    ("shop-apotheke", "pharmacy"),
    ("mindfactory", "tech"), ("cyberport", "tech"),
    ("notebooksbilliger", "tech"),
    ("thalia", "books"), ("weltbild", "books"),
]

CONTENT_HINTS = [
    ("shirt", "clothing"), ("hoodie", "clothing"), ("pullover", "clothing"),
    ("jeans", "clothing"), ("jacke", "clothing"), ("schuhe", "clothing"),
    ("sneaker", "clothing"), ("socken", "clothing"),
    ("pizza", "food"), ("brot", "food"), ("milch", "food"), ("käse", "food"),
    ("joghurt", "food"), ("obst", "food"), ("gemüse", "food"),
    ("nudeln", "food"), ("banane", "food"), ("butter", "food"),
    ("bier", "drinks"), ("cola", "drinks"), ("saft", "drinks"),
    ("wein", "drinks"), ("sekt", "drinks"), ("limonade", "drinks"),
    ("mineralwasser", "drinks"),
    ("benzin", "fuel"), ("diesel", "fuel"), ("tanken", "fuel"),
    ("strom", "utilities"), ("erdgas", "utilities"),
    ("mobilfunk", "telecom"), ("datenvolumen", "telecom"),
    ("laptop", "tech"), ("smartphone", "tech"), ("usb", "tech"),
    ("taschenbuch", "books"), ("roman", "books"),
]

INTENT_WORDS = {
    "food": ["lebensmittel", "einkauf", "supermarkt", "groceries",
             "food", "nahrung", "vorrat"],
    "drinks": ["getränk", "getraenk", "drinks"],
    "clothing": ["kleidung", "mode", "clothing", "apparel", "textil"],
    "drogerie": ["drogerie", "kosmetik", "hygiene", "pflege"],
    "fuel": ["tanken", "kraftstoff", "fuel", "sprit", "tankstelle"],
    "telecom": ["mobilfunk", "telefon", "telecom", "handy", "internet",
                "netz"],
    "tech": ["technik", "elektronik", "electronics", "computer",
             "hardware"],
    "pharmacy": ["apotheke", "pharmacy", "gesundheit", "arznei",
                 "medikament"],
    "books": ["bücher", "buecher", "books", "lektüre", "lektuere"],
    "utilities": ["strom", "gas", "energie", "utilities", "versorger"],
}


def _intent_from_haystacks(haystacks, table):
    """Erster Treffer aus der Hint-Tabelle; kurze Muster muessen als
    eigenstaendiges Wort vorkommen (Token-Gleichheit), laengere duerfen
    Substring sein."""
    for hay in haystacks:
        if not hay:
            continue
        low = str(hay).lower()
        tokens = set(re.split(r"[^a-z0-9&]+", low))
        for pattern, intent in table:
            if pattern in tokens or (len(pattern) > 4 and pattern in low):
                return intent
    return ""


def infer_intent(sender, title, text):
    """(Intent, Quelle) - Absender-Muster gehen vor Inhalts-Keywords."""
    intent = _intent_from_haystacks([sender], SENDER_HINTS)
    if intent:
        return intent, "sender"
    intent = _intent_from_haystacks([title, text], CONTENT_HINTS)
    if intent:
        return intent, "content"
    return "", ""


def resolve_intent_category(intent, names):
    """Intent -> passender Kategoriename (kleingeschrieben) oder ''."""
    for name in names or []:
        name = str(name).lower()
        for word in INTENT_WORDS.get(intent, []):
            if word in name:
                return name
    return ""


def enrich_rule_with_hints(cfg, backends, rule, todo, sender, title, text):
    """Regel um heuristisch erkannte Kategorien ergaenzen - nur fuer
    Ziele ohne explizite Kategorie. Gibt die (ggf. kopierte) Regel
    zurueck; alles Bestehende bleibt unberuehrt."""
    if not getattr(cfg, "category_hints", True):
        return rule
    explicit = {
        "ebk": (rule or {}).get("category", ""),
        "sparky": (rule or {}).get("sparky_category", ""),
        "firefly": (rule or {}).get("firefly_category", ""),
    }
    missing = [t for t in (todo or []) if not explicit.get(t)]
    if not missing:
        return rule
    intent, source = infer_intent(sender, title, text)
    if not intent:
        return rule
    pools = {}
    if "ebk" in missing and backends.get("ebk"):
        pools["ebk"] = backends["ebk"].categories().keys()
    if "sparky" in missing and backends.get("sparky"):
        pools["sparky"] = backends["sparky"].subcategories()
    if "firefly" in missing and backends.get("firefly"):
        pools["firefly"] = backends["firefly"].categories()
    keys = {"ebk": "category", "sparky": "sparky_category",
            "firefly": "firefly_category"}
    for tgt, names in pools.items():
        name = resolve_intent_category(intent, names)
        if name:
            rule = dict(rule or {})
            rule[keys[tgt]] = name
            LOG.info("Kategorie heuristisch erkannt (%s, Intent '%s') "
                      "fuer Ziel %s: '%s'", source, intent, tgt, name)
    return rule


def pack_txids(txids) -> str:
    """Buchungs-IDs mehrerer Ziele als String ('ebk:1|sparky:ab')."""
    if isinstance(txids, dict):
        return "|".join("%s:%s" % (k, txids[k]) for k in sorted(txids))
    return str(txids or "")


def unpack_txids(raw) -> dict:
    """Rueckrichtung; aeltere Einzelbuchungen (nackte EBK-ID) zaehlen als
    {'ebk': id}; Paperless-Uploads gelten fuer beide Ziele als erledigt."""
    out = {}
    for part in str(raw or "").split("|"):
        if part == "paperless-upload":
            return {"ebk": "paperless-upload", "sparky": "paperless-upload"}
        if ":" in part:
            k, _, v = part.partition(":")
            if k in ("ebk", "sparky") and v:
                out[k] = v
    if not out and raw and ":" not in str(raw):
        out = {"ebk": str(raw)}
    return out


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
# Buchungsbelege: PDF -> PNG und Mail -> PDF (pure Standardbibliothek)
# ---------------------------------------------------------------------------

_PDFTOPPM_MISSING_LOGGED = False


def pdf_to_png_pages(pdf_bytes: bytes, max_pages: int = 3,
                     dpi: int = 110):
    """Konvertiert die ersten Seiten eines PDF in JPEG-Bytes [(name, bytes)].

    ezBookkeeping akzeptiert fuer Buchungsbelege nur Bilder - PDFs werden
    darum im Container per poppler-utils (pdftoppm) gerendert. JPEG statt
    PNG: gescannte Seiten werden damit 5-10x kleiner - grosse Request-
    Bodies lassen manche Reverse Proxys (nginx: client_max_body_size,
    Standard 1 MB) die Verbindung mitten im Upload abbrechen, was sich
    clientseitig als SSL-EOF-Fehler tarnt. Fehlt das Werkzeug oder
    schlaegt die Konvertierung fehl, wird [] geliefert: die Buchung
    laeuft dann ohne Beleg weiter (Best effort, nie blockierend)."""
    global _PDFTOPPM_MISSING_LOGGED
    if not pdf_bytes:
        return []
    if shutil.which("pdftoppm") is None:
        if not _PDFTOPPM_MISSING_LOGGED:
            _PDFTOPPM_MISSING_LOGGED = True
            LOG.warning("Buchungsbelege: 'pdftoppm' (poppler-utils) fehlt im "
                        "Container - an ezBookkeeping werden keine Belege "
                        "angehaengt. Installation: apt-get install "
                        "poppler-utils")
        return []
    out = []
    try:
        with tempfile.TemporaryDirectory() as tmp:
            in_path = os.path.join(tmp, "beleg.pdf")
            with open(in_path, "wb") as fh:
                fh.write(pdf_bytes)
            # -jpegopt gibt es erst in neueren poppler-Versionen: ohne
            # die Option noch einmal versuchen (dann Standardqualitaet).
            last_exc = None
            for extra in (["-jpegopt", "quality=85"], []):
                try:
                    subprocess.run(
                        ["pdftoppm", "-jpeg", "-r", str(dpi),
                         "-l", str(max_pages)] + extra +
                        [in_path, os.path.join(tmp, "seite")],
                        check=True, capture_output=True, timeout=120)
                    last_exc = None
                    break
                except Exception as exc:
                    last_exc = exc
            if last_exc is not None:
                raise last_exc
            for i in range(1, max_pages + 1):
                p = os.path.join(tmp, "seite-%d.jpg" % i)
                if not os.path.exists(p):
                    break
                with open(p, "rb") as fh:
                    out.append(("seite-%d.jpg" % i, fh.read()))
    except Exception as exc:
        LOG.warning("Buchungsbelege: PDF konnte nicht zu JPEG konvertiert "
                    "werden (%s) - die Buchung erhaelt keinen Beleg.", exc)
        return []
    return out


def pdf_text_extract(pdf_bytes: bytes) -> str:
    """Extrahiert den Text eines PDF (poppler-utils: pdftotext). Fuer
    textbasierte PDFs (keine Scans) - die Grundlage der Direktverarbeitung
    im Mail-Import, wenn Paperless-ngx deaktiviert ist. Fehlt das Werkzeug
    oder schlaegt es fehl (z.B. gescanntes PDF): ''."""
    if not pdf_bytes or shutil.which("pdftotext") is None:
        return ""
    try:
        with tempfile.TemporaryDirectory() as tmp:
            in_path = os.path.join(tmp, "beleg.pdf")
            with open(in_path, "wb") as fh:
                fh.write(pdf_bytes)
            r = subprocess.run(["pdftotext", "-layout", in_path, "-"],
                               check=True, capture_output=True, timeout=60)
            return r.stdout.decode("utf-8", "replace")
    except Exception:
        return ""


def _pdf_text_bytes(text: str) -> bytes:
    """Text als PDF-Literalstring: cp1252 (WinAnsiEncoding deckt Umlaute
    ab), Sonderzeichen als Oktal-Escape, Klammern/Backslash maskiert."""
    out = bytearray()
    for ch in text.encode("cp1252", "replace"):
        if ch in (0x28, 0x29, 0x5C):          # ( ) und Backslash
            out += b"\\" + bytes([ch])
        elif ch < 0x20 or ch > 0x7E:          # Steuer- und High-Bytes
            out += ("\\%03o" % ch).encode("ascii")
        else:
            out.append(ch)
    return bytes(out)


def mail_to_pdf_bytes(subject: str, from_addr: str, date_s: str,
                      body_text: str) -> bytes:
    """Rendert eine Mail als einfaches mehrseitiges PDF (A4, Helvetica,
    Kopf mit Betreff/Absender/Datum, darunter der Mailtext) - die
    'Screenshot'-Grundlage fuer den Mail-Buchungsbeleg. Nur Standard-
    bibliothek: das PDF ist unkomprimiert und wird anschliessend per
    pdftoppm zu PNG konvertiert."""
    import textwrap
    subj = (subject or "(ohne Betreff)")[:95]
    head_lines = [
        ("F2", 12, "Betreff:  " + subj),
        ("F1", 9, "Absender: " + (from_addr or "unbekannt")),
        ("F1", 9, "Datum:    " + (date_s or "")),
    ]
    # Zeilenumbruch fuer den Mailtext (Helvetica 10pt, ~95 Zeichen je Zeile)
    body_lines = []
    for raw in (body_text or "").splitlines():
        body_lines.extend(textwrap.wrap(raw, width=95,
                                        break_long_words=True) or [""])
    page_w, page_h, margin = 595.0, 842.0, 50.0
    leading, per_page = 14.0, 48
    pages = [body_lines[i:i + per_page]
             for i in range(0, len(body_lines), per_page)] or [[""]]
    objects = {}     # Objektnummer -> Bytes
    kids = []
    # 1: Catalog, 2: Pages, 3: Helvetica, 4: Helvetica-Bold
    page_no = 5
    content_ids = []
    for idx, lines in enumerate(pages):
        parts = ["q"]
        y = page_h - margin - 12
        for font, size, line in head_lines:
            parts.append("BT /%s %s Tf 1 0 0 1 %.1f %.1f Tm (%s) Tj ET"
                         % (font, size, margin, y, _pdf_text_bytes(line)
                            .decode("latin-1")))
            y -= size + 5
        y -= 4
        parts.append("%.1f %.1f %.1f 0.8 re S" % (margin, y, page_w - 2 * margin))
        y -= 22
        parts.append("BT /F1 10 Tf %.1f TL 1 0 0 1 %.1f %.1f Tm"
                     % (leading, margin, y))
        for line in lines:
            parts.append("(%s) Tj T*" % _pdf_text_bytes(line)
                         .decode("latin-1"))
        parts.append("ET Q")
        stream = "\n".join(parts).encode("latin-1")
        objects[page_no] = (b"<< /Type /Page /Parent 2 0 R /MediaBox "
                            b"[0 0 595 842] /Resources << /Font << /F1 3 0 R "
                            b"/F2 4 0 R >> >> /Contents %d 0 R >>"
                            % (page_no + 1))
        objects[page_no + 1] = (b"<< /Length %d >>\nstream\n" % len(stream)
                                + stream + b"\nendstream")
        kids.append("%d 0 R" % page_no)
        content_ids.append(page_no)
        page_no += 2
    objects[1] = b"<< /Type /Catalog /Pages 2 0 R >>"
    objects[2] = ("<< /Type /Pages /Kids [%s] /Count %d >>"
                  % (" ".join(kids), len(pages))).encode("ascii")
    objects[3] = (b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica "
                  b"/Encoding /WinAnsiEncoding >>")
    objects[4] = (b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold "
                  b"/Encoding /WinAnsiEncoding >>")
    out = bytearray(b"%PDF-1.4\n")
    offsets = {}
    for num in sorted(objects):
        offsets[num] = len(out)
        out += ("%d 0 obj\n" % num).encode("ascii") + objects[num] + b"\nendobj\n"
    xref_pos = len(out)
    max_obj = max(objects)
    out += ("xref\n0 %d\n" % (max_obj + 1)).encode("ascii")
    out += b"0000000000 65535 f \n"
    for num in range(1, max_obj + 1):
        if num in offsets:
            out += ("%010d 00000 n \n" % offsets[num]).encode("ascii")
        else:
            out += b"0000000000 65535 f \n"
    out += ("trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n"
            % (max_obj + 1, xref_pos)).encode("ascii")
    return bytes(out)


def ebk_attach_pictures(cfg: "Config", backends: dict, pages: list) -> list:
    """Laedt die Bild-Seiten als ezBookkeeping-Bilder hoch und liefert die
    pictureIds - Best effort: bei einem Fehler wird ohne (vollstaendigen)
    Beleg weitergebucht, die Buchung selbst bleibt unberuehrt."""
    if not (cfg.ebk_attachments and pages and "ebk" in backends):
        return []
    ids = []
    for name, img in pages:
        size_kb = max(1, len(img) // 1024)
        try:
            pid = backends["ebk"].upload_picture(img, name)
            if pid:
                ids.append(pid)
            else:
                LOG.warning("Buchungsbelege: ezBookkeeping lieferte zu "
                            "'%s' keine Bild-ID - Bild wird uebersprungen "
                            "(alte ezBookkeeping-Version?).", name)
        except HTTPError as exc:
            # 413: Request-Body zu gross (Reverse Proxy /
            # client_max_body_size); 404: Transaktionsbilder in der
            # ezbookkeeping.ini nicht aktiviert ([features]
            # enable_transaction_picture = true) oder zu alte Version.
            LOG.warning("Buchungsbelege: Bild '%s' (%d KB) wurde von "
                        "ezBookkeeping abgewiesen (HTTP %s) - die Buchung "
                        "erfolgt ohne (vollstaendigen) Beleg. %s",
                        name, size_kb, exc.code,
                        "Bei 413: Body-Limit des Reverse Proxys pruefen "
                        "(nginx: client_max_body_size)."
                        if exc.code == 413 else
                        "Bei 404: in der ezbookkeeping.ini [features] "
                        "'enable_transaction_picture = true' setzen (und "
                        "ezBookkeeping neu starten) - alte Versionen "
                        "unterstuetzen keine Transaktionsbilder.")
        except Exception as exc:
            LOG.warning("Buchungsbelege: Bild '%s' (%d KB) konnte nicht zu "
                        "ezBookkeeping hochgeladen werden (%s: %s) - die "
                        "Buchung erfolgt ohne (vollstaendigen) Beleg. "
                        "Abgebrochene Verbindungen mitten im Upload "
                        "deuten auf ein Body-Limit des Reverse Proxys "
                        "(nginx: client_max_body_size).",
                        name, size_kb, type(exc).__name__, exc)
    return ids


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
            data = self._get("transaction/tags/list.json")
            result = data.get("result") if isinstance(data, dict) else None
            flat = {}

            def walk(items):
                for item in items or []:
                    if not isinstance(item, dict):
                        continue
                    name = str(item.get("name", "")).strip()
                    if name and item.get("id") is not None:
                        # Erster Eintrag gewinnt - echte Tags vor
                        # gleichnamigen Gruppen-Objekten.
                        flat.setdefault(name.lower(), str(item.get("id")))
                    # Verschachtelung: Tag-Gruppen enthalten ihre Tags
                    for key in ("tags", "subTags", "children"):
                        walk(item.get(key))

            if isinstance(result, list):
                walk(result)
            elif isinstance(result, dict):
                walk([result])
                for value in result.values():
                    walk(value if isinstance(value, list) else [value])
            self._tags = flat
        return self._tags

    def ensure_tag(self, name: str) -> str:
        """Liefert die Tag-ID; legt das Tag an, falls es nicht existiert.
        Nach dem Anlegen wird die ID ueber die Tag-LISTE verifiziert:
        Die Anlege-Antwort mancher ezBookkeeping-Versionen liefert einen
        Wert, den das Backend bei transactions/add.json nicht auf ein
        Tag aufloesen kann - die Web-Oberflaeche zeigt dann '# <ID>'
        statt des Namens. Die Liste ist dieselbe Quelle, aus der die UI
        die Tags liest; ihr ID ist verbindlich."""
        tag_id = self.tags().get(name.lower())
        if tag_id:
            return tag_id
        result = self._post("transaction/tags/add.json", {"name": name})
        resp_id = None
        if isinstance(result, dict):
            inner = result.get("result")
            if isinstance(inner, dict):
                resp_id = inner.get("id")
        self._tags = None  # Cache neu laden
        list_id = self.tags().get(name.lower())
        if list_id:
            LOG.info("Tag '%s' in ezBookkeeping angelegt (ID %s).", name,
                     list_id)
            if resp_id is not None and str(resp_id) != str(list_id):
                LOG.warning("Tag '%s': ID der Anlege-Antwort (%s) weicht "
                            "von der Tag-Liste ab (%s) - es gilt der ID "
                            "aus der Liste.", name, resp_id, list_id)
            return str(list_id)
        if resp_id:
            LOG.info("Tag '%s' in ezBookkeeping angelegt (ID %s, nicht in "
                     "der Liste verifizierbar).", name, resp_id)
            LOG.warning("Tag '%s' nach dem Anlegen nicht in der Tag-Liste "
                        "gefunden - nutze den ID aus der Anlege-Antwort "
                        "(%s).", name, resp_id)
            return str(resp_id)
        raise RuntimeError("Tag '%s' konnte nicht erzeugt werden: %s" % (name, result))

    def add_expense(self, amount_cents: int, when: datetime, category_id: str,
                    account_id: str, tag_ids, comment: str,
                    picture_ids=None) -> str:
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
        if picture_ids:
            payload["pictureIds"] = [str(p) for p in picture_ids if p]
        result = self._post("transactions/add.json", payload)
        tx_id = None
        if isinstance(result, dict):
            inner = result.get("result")
            if isinstance(inner, dict):
                tx_id = inner.get("id")
        return str(tx_id) if tx_id else ""

    def upload_picture(self, image_bytes: bytes, filename: str) -> str:
        """Laedt ein Bild (JPEG) als Buchungsbeleg hoch und liefert die
        pictureId zurueck (multipart/form-data, Feld 'picture'). Pfad
        lt. ezBookkeeping-Quelle (cmd/webserver.go): SINGULAR 'transaction'
        - '/api/v1/transaction/pictures/upload.json'. Die Route existiert
        nur, wenn in der ezbookkeeping.ini [features]
        enable_transaction_picture = true gesetzt ist (Standard: aus)."""
        boundary = "----paperledger" + uuid.uuid4().hex
        head = ("--%s\r\nContent-Disposition: form-data; name=\"picture\"; "
                "filename=\"%s\"\r\nContent-Type: image/jpeg\r\n\r\n"
                % (boundary, filename)).encode("ascii")
        tail = ("\r\n--%s--\r\n" % boundary).encode("ascii")
        req = urlreq.Request(
            self.base + "/transaction/pictures/upload.json",
            data=head + image_bytes + tail, method="POST")
        req.add_header("Content-Type",
                       "multipart/form-data; boundary=%s" % boundary)
        for key, value in self._auth.items():
            req.add_header(key, value)
        with urlreq.urlopen(req, timeout=120) as resp:
            body = resp.read().decode("utf-8", "replace")
        parsed = json.loads(body or "{}")
        inner = parsed.get("result") if isinstance(parsed, dict) else None
        pid = None
        if isinstance(inner, dict):
            pid = (inner.get("pictureId") or inner.get("pictureID")
                   or inner.get("id"))
        return str(pid) if pid else ""


# ---------------------------------------------------------------------------
# SparkyBudget-Client (alternatives Buchungsziel)
# ---------------------------------------------------------------------------

class SparkyRelogin(Exception):
    """Signal: Session ist abgelaufen, einmal neu einloggen."""


def sparky_is_login_page(body: str) -> bool:
    """Erkennt die SparkyBudget-Login-Seite (Session abgelaufen oder
    Login fehlgeschlagen)."""
    return ('name="password"' in body) or ('name="username"' in body)


class SparkyBudget:
    """Minimaler Client fuer die SparkyBudget-Weboberflaeche.

    SparkyBudget hat keine API-Tokens: angemeldet wird mit dem Web-Login
    (Session-Cookie, 1 Tag gueltig). Bei abgelaufener Session wird einmal
    automatisch neu eingeloggt. Buchungen laufen ueber /addTransaction,
    das die Unterkategorie direkt an der Transaktion setzt."""

    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.base = cfg.sparky_url
        self._jar = http.cookiejar.CookieJar()
        self._opener = urlreq.build_opener(
            urlreq.HTTPCookieProcessor(self._jar))
        self._logged_in = False
        self._accounts = None
        self._subcategories = None

    @staticmethod
    def expense_amount(amount_cents: int) -> float:
        """SparkyBudget rechnet wie ein Bankkonto: Ausgaben negativ."""
        return round(-amount_cents / 100.0, 2)

    def _login(self):
        data = urlparse.urlencode({
            "username": self.cfg.sparky_user,
            "password": self.cfg.sparky_pass,
        }).encode("utf-8")
        resp = self._opener.open(self.base + "/login", data=data, timeout=30)
        body = resp.read().decode("utf-8", "replace")
        if sparky_is_login_page(body) or str(resp.geturl()).endswith("/login"):
            raise RuntimeError(
                "SparkyBudget-Login fehlgeschlagen - Benutzer oder Passwort "
                "falsch (SPARKY_USER/SPARKY_PASS).")
        self._logged_in = True

    def _fetch(self, path: str, data=None, json_body=None, retry: bool = True):
        self._ensure_login()
        headers = {}
        body_data = data
        if json_body is not None:
            body_data = json.dumps(json_body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        req = urlreq.Request(self.base + path, data=body_data,
                             headers=headers,
                             method="POST" if body_data is not None else "GET")
        try:
            resp = self._opener.open(req, timeout=40)
            body = resp.read().decode("utf-8", "replace")
        except HTTPError as exc:
            raise RuntimeError("SparkyBudget HTTP %s bei %s" % (exc.code, path))
        # Abgelaufene Session: flask_login leitet auf die Login-Seite um
        if sparky_is_login_page(body):
            if not retry:
                raise RuntimeError(
                    "SparkyBudget-Session auch nach Neu-Anmeldung ungueltig.")
            self._logged_in = False
            return self._fetch(path, data=data, json_body=json_body,
                              retry=False)
        try:
            return json.loads(body)
        except json.JSONDecodeError:
            if not retry:
                raise RuntimeError(
                    "SparkyBudget lieferte bei %s kein JSON (Antwort "
                    "beginnt mit: %s)." % (path, body[:80]))
            self._logged_in = False
            return self._fetch(path, data=data, json_body=json_body,
                              retry=False)

    def _ensure_login(self):
        if not self._logged_in:
            self._login()

    def accounts(self) -> dict:
        """AccountID -> Anzeigename (GET /getAccounts, select2-Format)."""
        if self._accounts is None:
            data = self._fetch("/getAccounts")
            if not isinstance(data, list):
                raise RuntimeError("SparkyBudget-Konten konnten nicht "
                                   "geladen werden (%s)." % data)
            self._accounts = {str(a.get("id")): str(a.get("text") or "")
                              for a in data}
        return self._accounts

    def subcategories(self) -> dict:
        """Kleinbuchstaben -> Unterkategorienname (D_Category)."""
        if self._subcategories is None:
            data = self._fetch("/getCategorySubCategory")
            rows = data.get("data") if isinstance(data, dict) else data
            self._subcategories = {
                str(r.get("SubCategory", "")).lower():
                    str(r.get("SubCategory", ""))
                for r in rows or [] if r.get("SubCategory")}
        return self._subcategories

    def add_expense(self, amount_cents: int, when: datetime, payee: str,
                    description: str, memo: str, subcategory: str,
                    account_id: str, account_name: str = "") -> str:
        """Legt eine Ausgabe an (POST /addTransaction) und liefert die
        von SparkyBudget generierte TransactionID (MD5-Hash) zurueck."""
        amount = self.expense_amount(amount_cents)
        date_s = when.strftime("%Y-%m-%d")
        if not account_name:
            account_name = self.accounts().get(account_id, "")
        payload = {
            "accountID": account_id,
            "accountName": account_name,
            "payee": payee or "",
            "description": description or "",
            "transactionDate": date_s,
            "amount": amount,
            "memo": memo or "",
            "subcategory": subcategory or "",
        }
        result = self._fetch("/addTransaction", json_body=payload)
        if not (isinstance(result, dict) and result.get("success")):
            raise RuntimeError("SparkyBudget-Buchung fehlgeschlagen: %s"
                               % (result.get("error") if isinstance(result, dict)
                                  else result))
        # Gleiche ID wie SparkyBudget: md5(accountID+payee+description+date+amount)
        raw = "%s%s%s%s%s" % (account_id, payload["payee"],
                              payload["description"], date_s, amount)
        return hashlib.md5(raw.encode("utf-8")).hexdigest()


# ---------------------------------------------------------------------------
# Paperless-ngx-Client
# ---------------------------------------------------------------------------

class FireflyIII:
    """Minimaler Firefly-III-Client: Ausgaben per REST-API v1 anlegen.

    Auth: Personal Access Token (PAT) als Bearer. Kategorien werden dem
    Namen nach referenziert ('category_name') - fehlt die Kategorie in
    Firefly III, wird die Buchung trotzdem angelegt (Firefly legt die
    Kategorie dann selbst an); der Brueckendienst warnt vorher im Log."""

    def __init__(self, cfg: "Config"):
        self.cfg = cfg
        self.base = cfg.firefly_url + "/api/v1"
        self._categories = None
        self._auth = {"Authorization": "Bearer %s" % cfg.firefly_token}

    def _get(self, path: str):
        return http_json("GET", self.base + "/" + path, headers=self._auth)

    def _post(self, path: str, payload: dict):
        return http_json("POST", self.base + "/" + path,
                         headers=self._auth, payload=payload)

    def categories(self) -> set:
        """Kategorienamen (kleingeschrieben), paginiert gelesen."""
        if self._categories is None:
            names = set()
            page = 1
            while page <= 10:
                try:
                    data = self._get(
                        "categories?page=%d" % page).get("data") or []
                except Exception:
                    break
                if not data:
                    break
                for entry in data:
                    name = str(((entry.get("attributes") or {})
                                .get("name") or "")).strip()
                    if name:
                        names.add(name.lower())
                page += 1
            self._categories = names
        return self._categories

    def add_expense(self, amount_cents: int, when: datetime,
                    category_name: str, account_id: str,
                    description: str, payee: str, comment: str,
                    tags=None) -> str:
        """Legt eine Ausgabe (withdrawal) an und liefert die Transaktions-
        ID. Der Absender wird als Gegenkonto (expense account) benannt -
        Firefly III legt fehlende Gegenkonten selbst an."""
        tx = {
            "type": "withdrawal",
            "date": when.strftime("%Y-%m-%dT%H:%M:%S"),
            "amount": "%.2f" % (amount_cents / 100.0),
            "description": description or "Paperledger",
            "source_id": str(account_id),
            "destination_name": payee or "Paperledger",
            "notes": comment,
            "tags": [t for t in (tags or ["paperledger"]) if t],
        }
        if category_name:
            tx["category_name"] = category_name
        result = self._post("transactions", {"transactions": [tx]})
        # Firefly III antwortet auf POST /transactions je nach Version
        # mit 'data' als Objekt (die angelegte Transaktion) ODER als
        # Liste - beide Formate akzeptieren.
        data = result.get("data")
        if isinstance(data, dict):
            first = data
        elif isinstance(data, list) and data and isinstance(data[0], dict):
            first = data[0]
        else:
            first = {}
        tx_id = first.get("id")
        return str(tx_id) if tx_id else ""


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

    def upload_document(self, filename: str, data: bytes) -> None:
        """Laedt ein Dokument hoch (Paperless-API, multipart). OCR und
        die konfigurierten Workflows uebernehmen danach das Weitere -
        der Webhook feuert und die Bruecke bucht wie gewohnt."""
        boundary = "paperledger-%s" % hashlib.sha1(data).hexdigest()[:20]
        # Dateinamen fuer den Part-Header haerten: Quotes brechen das
        # Content-Disposition-Feld auf, CR/LF injizieren weitere Header
        # (CWE-113) - Steuerzeichen und Quotes fallen ersatzlos weg.
        safe_name = re.sub(r'[\"\r\n\x00-\x1f\x7f]', "", str(filename or "beleg.pdf")) or "beleg.pdf"
        head = ("--%s\r\nContent-Disposition: form-data; name=\"document\"; "
                "filename=\"%s\"\r\nContent-Type: application/pdf\r\n\r\n"
                % (boundary, safe_name)).encode("utf-8")
        tail = ("\r\n--%s--\r\n" % boundary).encode("utf-8")
        req = urlreq.Request(
            self.base + "/api/documents/post_document/",
            data=head + data + tail,
            headers={"Content-Type": "multipart/form-data; boundary=%s" % boundary,
                     "Authorization": "Token %s" % self.cfg.paperless_token})
        with urlreq.urlopen(req, timeout=60) as resp:
            if resp.status not in (200, 201, 202):
                raise RuntimeError("Paperless-Upload: HTTP %s" % resp.status)

    def download_document(self, doc_id: int) -> bytes:
        """Laedt die Original-Datei eines Dokuments (PDF) herunter - die
        Grundlage fuer den Buchungsbeleg bei ezBookkeeping."""
        req = urlreq.Request(
            self.base + "/api/documents/%d/download/" % doc_id, method="GET")
        req.add_header("Authorization", "Token %s" % self.cfg.paperless_token)
        with urlreq.urlopen(req, timeout=120) as resp:
            return resp.read()


# ---------------------------------------------------------------------------
# Extraktion: Betrag und Datum aus OCR-Text
# ---------------------------------------------------------------------------

# Stichworte in Prioritaetsreihenfolge (erste Treffer gewinnen)
AMOUNT_KEYWORDS = [
    "zu zahlender betrag", "zahlungsbetrag", "amount due", "total due",
    "grand total", "order total", "total amount",
    "gesamtbestellwert", "bestellwert", "gesamtbetrag", "gesamtsumme",
    "endbetrag", "rechnungsbetrag", "rechnungssumme", "balance due",
    "fällig", "faellig", "gesamt", "summe",
    "betrag", "amount", "total",
]

# Zeilen mit diesen Markern enthalten KEINEN zu buchenden Gesamtbetrag
# (Rabatte/Gutscheine wuerden sonst z.B. ueber das Stichwort 'betrag'
# gezogen werden)
DISCOUNT_MARKERS = ("rabatt", "discount", "gutschein", "coupon",
                    "guthaben", "ersparnis", "sie sparen", "you save",
                    "saved", "gift card")

CURRENCY_RE = re.compile(r"(€|\$|£|EUR|USD|GBP|CHF|Euro)", re.IGNORECASE)
DATE_DE_RE = re.compile(r"\b(\d{1,2})\.(\d{1,2})\.(\d{4})\b")
# kein \b am Ende: ISO-Zeitstempel haengen ein 'T' an den Tag an
DATE_ISO_RE = re.compile(r"\b(\d{4})-(\d{1,2})-(\d{1,2})(?!\d)")

INVOICE_NO_RE = re.compile(
    r"(?:rechnungs?-?\s?(?:nummer|nr\.?)|invoice\s?(?:number|no\.?)|"
    r"beleg-?\s?(?:nummer|nr\.?))"
    r"[^0-9A-Za-z]{0,5}\s*([A-Za-z0-9][A-Za-z0-9./_-]{2,24})", re.IGNORECASE)


def extract_invoice_number(text: str) -> str:
    """Rechnungsnummer aus dem Text oder '' (nur fuer den Kommentar)."""
    m = INVOICE_NO_RE.search(text or "")
    return m.group(1) if m else ""
# Uhrzeit 14:32 / 14:32:05; '+' und ':' davor schliessen Zeitzone und
# Minuten-Reste aus ('+01:00' ist keine Uhrzeit)
TIME_RE = re.compile(r"(?<![0-9:+])([01]?\d|2[0-3]):([0-5]\d)(?::([0-5]\d))?(?!\d)")
# Uhrzeit direkt in einem ISO-Zeitstempel (...T20:45:12)
ISO_TIME_RE = re.compile(r"\d{4}-\d{1,2}-\d{1,2}T([01]?\d|2[0-3]):([0-5]\d)(?::([0-5]\d))?")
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
    Danach (Prioritaet 2): Label und Wert auf GETRENNNTEN Zeilen - der
    text/plain-Teil vieler HTML-Mails (o2 & Co.) stellt 'Rechnungsbetrag:'
    und '24,90 EUR' auf zwei aufeinanderfolgende Zeilen.
    Im Nicht-Strict-Modus faellt die Suche auf die groesste Summe in
    waehrungsmarkierten Zeilen zurueck.
    """
    lines = [ln.strip() for ln in (text or "").splitlines() if ln.strip()]
    for keyword in AMOUNT_KEYWORDS:
        for line in lines:
            low = line.lower()
            if keyword in low:
                # Rabatt-/Gutscheinzeilen sind kein Rechnungsbetrag
                if any(m in low for m in DISCOUNT_MARKERS):
                    continue
                amounts = _amounts_in_line(line)
                if amounts:
                    return amounts[-1]
    # Prioritaet 2: Label-Zeile OHNE Betrag, Wert in der naechsten
    # nicht-leeren Zeile ('Rechnungsbetrag:' / '24,90 EUR')
    for keyword in AMOUNT_KEYWORDS:
        for i, line in enumerate(lines):
            low = line.lower()
            if keyword not in low:
                continue
            if any(m in low for m in DISCOUNT_MARKERS):
                continue
            if _amounts_in_line(line):
                continue  # gleiche Zeile: schon in Prioritaet 1 geprueft
            if i + 1 >= len(lines):
                continue
            nxt_low = lines[i + 1].lower()
            if any(m in nxt_low for m in DISCOUNT_MARKERS):
                continue
            amounts = _amounts_in_line(lines[i + 1])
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
    return extract_invoice_datetime(text)[0]


def extract_invoice_datetime(text: str):
    """Rechnungsdatum und -uhrzeit aus dem OCR-Text. Die Uhrzeit wird
    bevorzugt aus der Zeile gelesen, in der das Datum steht; Rueckgabe
    (date|None, time|None)."""
    lines = [ln.strip() for ln in (text or "").splitlines() if ln.strip()]
    for keyword in ("rechnungsdatum", "datum", "date"):
        for line in lines:
            if keyword in line.lower():
                found = _first_date_in_text(line)
                if found:
                    return found, _first_time_in_text(line)
    found = _first_date_in_text(text or "")
    if found:
        return found, _first_time_in_text(text or "")
    return None, None


def _first_time_in_text(text: str):
    match = ISO_TIME_RE.search(text) or TIME_RE.search(text)
    if not match:
        return None
    hour, minute = int(match.group(1)), int(match.group(2))
    second = int(match.group(3) or 0)
    try:
        return dtime(hour, minute, second)
    except ValueError:
        return None


def _paperless_datetime(raw):
    """Voll-Zeitstempel aus der Paperless-API (ISO 8601, ggf. mit
    Millisekunden und Offset) als datetime oder None."""
    try:
        return datetime.fromisoformat(str(raw or "").strip())
    except ValueError:
        return None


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
            self.conn.execute(
                "CREATE TABLE IF NOT EXISTS mail_bookings ("
                " message_id TEXT PRIMARY KEY,"
                " ebk_transaction_id TEXT,"
                " subject TEXT,"
                " from_addr TEXT,"
                " amount_cents INTEGER,"
                " category TEXT,"
                " booked_at TEXT)"
            )
            self.conn.execute(
                "CREATE TABLE IF NOT EXISTS counters ("
                " name TEXT PRIMARY KEY,"
                " value INTEGER)"
            )
            # Interne Absender-Datenbank: JEDE beim Import gesehene Mail
            # traegt ihren Absender hier ein - auch ignorierte und
            # nicht gebuchte. 'Absender erkennen' auf der Einrichtungs-
            # Seite liest daraus, damit sich Zuordnungen auch ohne
            # Paperless-ngx und ohne bereits gebuchte Mails anlegen
            # lassen.
            self.conn.execute(
                "CREATE TABLE IF NOT EXISTS mail_senders ("
                " sender TEXT PRIMARY KEY,"
                " first_seen TEXT,"
                " last_seen TEXT)"
            )
            self.conn.commit()

    def already_booked(self, paperless_id: int) -> bool:
        with self.lock:
            row = self.conn.execute(
                "SELECT 1 FROM bookings WHERE paperless_id = ?", (paperless_id,)
            ).fetchone()
        return row is not None

    def record(self, paperless_id: int, ebk_id, title: str,
               amount_cents: int, category: str) -> None:
        with self.lock:
            self.conn.execute(
                "INSERT OR REPLACE INTO bookings VALUES (?, ?, ?, ?, ?, ?)",
                (paperless_id, pack_txids(ebk_id), title, amount_cents,
                 category, datetime.now().isoformat(timespec="seconds")),
            )
            self.conn.commit()

    def booked_targets(self, paperless_id: int) -> dict:
        """ Bereits gebuchte Ziele eines Dokuments: {'ebk': txid, ...}."""
        with self.lock:
            row = self.conn.execute(
                "SELECT ebk_transaction_id FROM bookings "
                "WHERE paperless_id = ?", (paperless_id,)).fetchone()
        return unpack_txids(row[0]) if row else {}

    def remember_sender(self, from_addr: str) -> None:
        """Traegt den Absender in die interne Absender-Datenbank ein
        (first_seen bleibt beim ersten Sehen, last_seen wird je Lauf
        aktualisiert). Idempotent und bewusst still: ein Fehler hier
        darf den Import-Lauf nie abbrechen."""
        addr = (from_addr or "").strip()
        if not addr:
            return
        now = datetime.now().isoformat(timespec="seconds")
        try:
            with self.lock:
                self.conn.execute(
                    "INSERT OR IGNORE INTO mail_senders "
                    "(sender, first_seen, last_seen) VALUES (?, ?, ?)",
                    (addr, now, now))
                self.conn.execute(
                    "UPDATE mail_senders SET last_seen = ? WHERE sender = ?",
                    (now, addr))
                self.conn.commit()
        except sqlite3.Error:
            pass

    def mail_already_booked(self, message_id: str) -> bool:
        with self.lock:
            row = self.conn.execute(
                "SELECT 1 FROM mail_bookings WHERE message_id = ?",
                (message_id,)
            ).fetchone()
        return row is not None

    def mail_record(self, message_id: str, ebk_id, subject: str,
                    from_addr: str, amount_cents: int, category: str) -> None:
        with self.lock:
            self.conn.execute(
                "INSERT OR REPLACE INTO mail_bookings VALUES (?, ?, ?, ?, ?, ?, ?)",
                (message_id, pack_txids(ebk_id), subject, from_addr,
                 amount_cents, category,
                 datetime.now().isoformat(timespec="seconds")),
            )
            self.conn.commit()

    def mail_booked_targets(self, message_id: str) -> dict:
        """ Bereits gebuchte Ziele einer Mail: {'ebk': txid, ...}."""
        with self.lock:
            row = self.conn.execute(
                "SELECT ebk_transaction_id FROM mail_bookings "
                "WHERE message_id = ?", (message_id,)).fetchone()
        return unpack_txids(row[0]) if row else {}

    def similar_amount_recent(self, amount_cents: int, days: int = 3) -> str:
        """Datum (ISO, YYYY-MM-DD) der letzten Buchung mit identischem
        Betrag innerhalb von `days` Tagen - als Hinweis auf eine
        moegliche Doppelbuchung. '' wenn nichts gefunden."""
        cutoff = (datetime.now() - timedelta(days=days)).isoformat(timespec="seconds")
        hits = []
        with self.lock:
            for table in ("bookings", "mail_bookings"):
                try:
                    rows = self.conn.execute(
                        "SELECT booked_at FROM %s WHERE amount_cents = ? "
                        "AND booked_at >= ?" % table,
                        (amount_cents, cutoff)).fetchall()
                except sqlite3.OperationalError:
                    continue
                hits.extend(r[0] for r in rows if r and r[0])
        if not hits:
            return ""
        return max(hits)[:10]

    def recent(self, limit: int = 50) -> list:
        """Letzte Buchungen beider Quellen (Dokument/Mail), neueste zuerst -
        Datenbasis der 'Verlauf'-Karte der Einrichtungsseite."""
        rows = []
        with self.lock:
            try:
                for r in self.conn.execute(
                    "SELECT booked_at, title, '', amount_cents, category, "
                    "ebk_transaction_id FROM bookings"):
                    rows.append(("document",) + tuple(r))
                for r in self.conn.execute(
                    "SELECT booked_at, subject, from_addr, amount_cents, "
                    "category, ebk_transaction_id FROM mail_bookings"):
                    rows.append(("mail",) + tuple(r))
            except sqlite3.OperationalError:
                return []
        rows.sort(key=lambda r: (r[1] or ""), reverse=True)
        out = []
        for source, booked_at, title, sender, cents, category, ebk_id in rows[:max(1, limit)]:
            out.append({"source": source, "time": (booked_at or "")[:16],
                        "title": title or "", "sender": sender or "",
                        "amount_cents": cents or 0,
                        "category": category or "", "ebk_id": ebk_id or ""})
        return out

    def stats(self) -> dict:
        """Aggregierte Kennzahlen fuer die Einrichtungsseite."""
        out = {"bookings": 0, "mail_bookings": 0, "total_cents": 0, "last": ""}
        total = mtotal = 0
        last = mlast = ""
        with self.lock:
            try:
                row = self.conn.execute(
                    "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0), "
                    "COALESCE(MAX(booked_at), '') FROM bookings").fetchone()
                out["bookings"], total, last = row[0], row[1], row[2]
                row = self.conn.execute(
                    "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0), "
                    "COALESCE(MAX(booked_at), '') FROM mail_bookings").fetchone()
                out["mail_bookings"], mtotal, mlast = row[0], row[1], row[2]
            except sqlite3.OperationalError:
                return out
        out["total_cents"] = (total or 0) + (mtotal or 0)
        out["last"] = max(last or "", mlast or "")[:16]
        return out

    def counter_inc(self, name: str, by: int = 1) -> None:
        with self.lock:
            self.conn.execute(
                "INSERT INTO counters VALUES (?, ?) "
                "ON CONFLICT(name) DO UPDATE SET value = value + ?",
                (name, by, by))
            self.conn.commit()

    def counter_get(self, name: str) -> int:
        with self.lock:
            row = self.conn.execute(
                "SELECT value FROM counters WHERE name = ?", (name,)).fetchone()
        return int(row[0]) if row and row[0] is not None else 0

    def counter_set(self, name: str, value: int) -> None:
        """Zaehler auf einen festen Wert setzen (z. B. Zeitstempel der
        zuletzt versendeten Info-Mail)."""
        with self.lock:
            self.conn.execute(
                "INSERT INTO counters VALUES (?, ?) "
                "ON CONFLICT(name) DO UPDATE SET value = ?",
                (name, value, value))
            self.conn.commit()


# ---------------------------------------------------------------------------
# Verarbeitungslogik
# ---------------------------------------------------------------------------

class ProcessingError(Exception):
    def __init__(self, message: str, http_status: int = 422):
        super().__init__(message)
        self.http_status = http_status


def process_document(cfg: Config, state: State, backends: dict,
                     paperless: Paperless, doc_id: int,
                     doc_url: str = "") -> dict:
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
            return {"status": "skipped", "document_id": doc_id,
                    "reason": "document_type"}

    correspondent = paperless.get_correspondent_name(doc.get("correspondent"))

    amount_cents = extract_amount_cents(content, strict=cfg.strict_amount)
    if amount_cents is None or amount_cents <= 0:
        raise ProcessingError(
            "Kein Rechnungsbetrag im OCR-Text von Dokument %d gefunden "
            "(AMOUNT_STRICT=%s). Nicht gebucht." % (doc_id, cfg.strict_amount))
    if cfg.max_booking_cents and amount_cents > cfg.max_booking_cents:
        LOG.warning("Dokument %d NICHT gebucht: Betrag %.2f ueberschreitet "
                    "die Betragsschranke von %.2f EUR (MAX_BOOKING_EUR).",
                    doc_id, amount_cents / 100.0, cfg.max_booking_eur)
        return {"status": "limit", "document_id": doc_id,
                "amount_cents": amount_cents,
                "limit_eur": cfg.max_booking_eur}
    invoice_no = extract_invoice_number(content)
    dup_hint = state.similar_amount_recent(amount_cents)
    if dup_hint:
        LOG.warning("Hinweis Dokument %d: identischer Betrag (%.2f) wurde "
                    "am %s bereits gebucht - moegliche Doppelbuchung.",
                    doc_id, amount_cents / 100.0, dup_hint)

    invoice_date, invoice_time = extract_invoice_datetime(content)
    fallback_date, fallback_time = None, None
    for field in ("created", "added"):
        raw = doc.get(field)
        if raw:
            ts = _paperless_datetime(raw)
            if ts:
                local = ts.astimezone(ZoneInfo(cfg.ebk_timezone))
                fallback_date = local.date()
                fallback_time = local.timetz().replace(tzinfo=None)
                break
            # aeltere Formate: nur ein Datum
            found = _first_date_in_text(str(raw))
            if found:
                fallback_date = found
                break
    use_date = invoice_date or fallback_date
    # Uhrzeit: Dokumenttext vor Paperless-Erfassungszeit, sonst 00:00
    use_time = invoice_time or fallback_time
    if use_date is None:
        raise ProcessingError("Weder Rechnungsdatum noch Paperless-Datum "
                               "fuer Dokument %d ermittelbar." % doc_id)
    when = datetime(use_date.year, use_date.month, use_date.day,
                    use_time.hour if use_time else 0,
                    use_time.minute if use_time else 0,
                    use_time.second if use_time else 0,
                    tzinfo=ZoneInfo(cfg.ebk_timezone))

    # Wohin wird gebucht? Die Absender-Regel schlaegt das globale Ziel.
    rule = cfg.match_rule("%s %s" % (correspondent, title))
    targets = booking_targets(cfg, rule)
    booked = state.booked_targets(doc_id)
    todo = [t for t in targets if t not in booked]
    rule = enrich_rule_with_hints(cfg, backends, rule, todo,
                                  correspondent, title, content)
    if not todo:
        return {"status": "duplicate", "document_id": doc_id}

    comment = "Paperless #%d: %s | %s" % (
        doc_id, title, correspondent or "unbekannter Absender")
    if invoice_no:
        comment += " | Nr: %s" % invoice_no
    if dup_hint:
        comment += " | identischer Betrag bereits am %s" % dup_hint
    if doc_url:
        comment += " | " + doc_url

    if cfg.dry_run:
        for tgt in todo:
            category_name, account_id = booking_fields(cfg, rule, tgt)
            LOG.info("[DRY-RUN] Wuerde in %s buchen: %.2f am %s, "
                     "Kategorie '%s', Konto '%s', Kommentar '%s'",
                     tgt, amount_cents / 100.0,
                     when.strftime("%Y-%m-%d %H:%M"), category_name,
                     account_id, comment)
        first_cat, first_acc = booking_fields(cfg, rule, todo[0])
        return {"status": "dry_run", "document_id": doc_id,
                "amount_cents": amount_cents,
                "date": when.date().isoformat(),
                "time": when.strftime("%H:%M:%S"),
                "category": first_cat, "account_id": first_acc,
                "targets": todo}

    txids = dict(booked)
    booked_now = []
    # Buchungsbelege (nur ezBookkeeping, nur mit https-EBK-URL): das
    # Original-PDF des Dokuments wird zu PNG konvertiert und als Bild
    # an die Buchung angehaengt - Best effort, nie blockierend.
    picture_ids = []
    if cfg.ebk_attachments and "ebk" in todo:
        try:
            pages = pdf_to_png_pages(paperless.download_document(doc_id))
            picture_ids = ebk_attach_pictures(cfg, backends, pages)
            if picture_ids:
                LOG.info("Buchungsbelege: %d Seite(n) von Dokument %d an "
                         "die ezBookkeeping-Buchung angehaengt.",
                         len(picture_ids), doc_id)
        except Exception as exc:
            LOG.warning("Buchungsbelege: Dokument %d konnte nicht geladen "
                        "werden (%s) - die Buchung erhaelt keinen Beleg.",
                        doc_id, exc)
    try:
        for tgt in todo:
            category_name, account_id = booking_fields(cfg, rule, tgt)
            if tgt == "ebk":
                categories = backends["ebk"].categories()
                category_id = categories.get((category_name or "").lower())
                if not category_id:
                    raise ProcessingError(
                        "Kategorie '%s' existiert nicht in ezBookkeeping "
                        "(vorhanden: %s)." % (
                            category_name,
                            ", ".join(sorted(categories)) or "-"))
                tag_id = backends["ebk"].ensure_tag(cfg.tag_name)
                src_tag_id = backends["ebk"].ensure_tag("paperless")
                txids["ebk"] = backends["ebk"].add_expense(
                    amount_cents=amount_cents, when=when,
                    category_id=category_id, account_id=account_id,
                    tag_ids=[tag_id, src_tag_id], comment=comment,
                    picture_ids=picture_ids)
            elif tgt == "sparky":
                if category_name and category_name.lower() not in \
                        backends["sparky"].subcategories():
                    LOG.warning("Kategorie '%s' existiert (noch) nicht in "
                                "SparkyBudget - die Buchung wird trotzdem "
                                "angelegt.", category_name)
                txids["sparky"] = backends["sparky"].add_expense(
                    amount_cents=amount_cents, when=when,
                    payee=correspondent or "unbekannter Absender",
                    description=title, memo=comment,
                    subcategory=category_name or "",
                    account_id=account_id,
                    account_name=cfg.sparky_account_name)
            elif tgt == "firefly":
                if category_name and category_name.lower() not in \
                        backends["firefly"].categories():
                    LOG.warning("Kategorie '%s' existiert (noch) nicht in "
                                "Firefly III - die Buchung wird trotzdem "
                                "angelegt.", category_name)
                txids["firefly"] = backends["firefly"].add_expense(
                    amount_cents=amount_cents, when=when,
                    category_name=category_name,
                    account_id=account_id,
                    description=title or "Paperless #%d" % doc_id,
                    payee=correspondent or "unbekannter Absender",
                    comment=comment,
                    tags=[cfg.tag_name, "paperless"])
            booked_now.append(tgt)
    except Exception:
        # Teilerfolg sichern: bereits gebuchte Ziele bleiben gebucht -
        # der naechste Versuch bucht nur die fehlenden Ziele nach
        # (keine Dubletten durch Wiederholung).
        if booked_now:
            cat0, _ = booking_fields(cfg, rule, booked_now[0])
            state.record(doc_id, txids, title, amount_cents, cat0)
        raise

    first_cat, first_acc = booking_fields(cfg, rule, todo[0])
    state.record(doc_id, txids, title, amount_cents, first_cat)
    LOG.info("Dokument %d gebucht (%s): %.2f in Kategorie '%s' auf "
             "Konto '%s' (IDs %s).",
             doc_id, "+".join(booked_now), amount_cents / 100.0,
             first_cat, first_acc, pack_txids(txids))
    return {"status": "booked", "document_id": doc_id,
            "transaction_id": pack_txids(txids),
            "targets": booked_now,
            "amount_cents": amount_cents,
            "date": when.date().isoformat(),
            "time": when.strftime("%H:%M:%S"),
            "category": first_cat, "account_id": first_acc}


# ---------------------------------------------------------------------------
# HTTP-Server
# ---------------------------------------------------------------------------

class BridgeHandler(BaseHTTPRequestHandler):
    server_version = "Paperledger/1.0"
    cfg = None       # wird von serve() gesetzt
    state = None
    backends = None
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

    def _metrics_body(self) -> str:
        """Prometheus-Textformat: Buchungszaehler, Fehler, Dry-Run."""
        s = self.state.stats()
        errors = self.state.counter_get("errors")
        lines = [
            "# HELP paperledger_bookings_total Booked invoices by source.",
            "# TYPE paperledger_bookings_total counter",
            'paperledger_bookings_total{source="document"} %d' % s["bookings"],
            'paperledger_bookings_total{source="mail"} %d' % s["mail_bookings"],
            "# HELP paperledger_errors_total Failed processing attempts.",
            "# TYPE paperledger_errors_total counter",
            "paperledger_errors_total %d" % errors,
            "# HELP paperledger_dry_run 1 if the bridge runs in dry-run mode.",
            "# TYPE paperledger_dry_run gauge",
            "paperledger_dry_run %d" % (1 if self.cfg.dry_run else 0),
            "# HELP paperledger_up 1 if the bridge is answering.",
            "# TYPE paperledger_up gauge",
            "paperledger_up 1",
            "",
        ]
        return "\n".join(lines)

    def do_GET(self):  # noqa: N802
        if self.path == "/healthz":
            self._send(200, {"status": "ok"})
        elif self.path == "/metrics":
            body = self._metrics_body().encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type",
                             "text/plain; charset=utf-8; version=0.0.4")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self):  # noqa: N802
        if self.path == "/internal/mailforce":
            # Test-Button der Einrichtungsseite (Nightly): verarbeitet alle
            # Mails im Postfach erneut - OHNE Dubletten-Sperre, mit echter
            # Buchung. Geschuetzt wie der Webhook (X-Webhook-Token), nur
            # aus dem Container selbst erreichbar gedacht.
            expected = self.cfg.webhook_token.encode("utf-8")
            received = (self.headers.get("X-Webhook-Token") or "").encode("utf-8")
            if not expected or not hmac.compare_digest(expected, received):
                LOG.warning("Mailforce-Aufruf mit ungueltigem Token abgewiesen (%s).",
                            self.client_address[0])
                self._send(401, {"error": "unauthorized"})
                return
            LOG.info("Mailforce: verarbeite ALLE Mails erneut (Test, ohne "
                     "Dubletten-Sperre).")
            try:
                result = mail_run_once(self.cfg, self.state, self.backends,
                                      mark_seen=True, dry=False,
                                      readonly=False, force=True)
                self._send(200, result)
            except Exception as exc:  # noqa: BLE001 - durchreichen genuegt
                LOG.exception("Mailforce-Lauf fehlgeschlagen: %s", exc)
                notify_error(self.state, "mailforce", str(exc))
                self._send(500, {"error": str(exc)})
            return
        if self.path == "/import/doc":
            # Direkt-Import (WIP): nimmt eine hochgeladene PDF/Foto-
            # Rechnung entgegen (roher Body, X-Webhook-Token wie beim
            # Webhook). Skelett: Datei wird angenommen, Hash gegen
            # Dubletten geprueft und protokolliert - die Verarbeitung
            # durch die Buchungs-Pipeline wird mit dem Entsperrnen des
            # Features ergaenzt.
            expected = self.cfg.webhook_token.encode("utf-8")
            received = (self.headers.get("X-Webhook-Token") or "").encode("utf-8")
            if not expected or not hmac.compare_digest(expected, received):
                LOG.warning("Direkt-Import mit ungueltigem Token abgewiesen (%s).",
                            self.client_address[0])
                self._send(401, {"error": "unauthorized"})
                return
            try:
                length = int(self.headers.get("Content-Length") or "0")
                if not (0 < length <= 10 * 1024 * 1024):
                    self._send(400, {"error": "invalid size (max 10 MB)"})
                    return
                body = self.rfile.read(length)
                digest = hashlib.sha256(body).hexdigest()
                filename = urlparse.unquote(
                    self.headers.get("X-Filename") or "upload.pdf")
                LOG.info("Direkt-Import (WIP): '%s' (%d Bytes, SHA256 %s...) "
                         "entgegengenommen - Verarbeitung folgt mit dem "
                         "Entsperren des Features.", filename, length,
                         digest[:12])
                self._send(200, {"status": "received_wip",
                                 "sha256": digest, "filename": filename})
            except Exception as exc:  # noqa: BLE001
                LOG.exception("Direkt-Import fehlgeschlagen: %s", exc)
                self._send(500, {"error": str(exc)})
            return
        if self.path != "/webhook/paperless":
            self._send(404, {"error": "not found"})
            return
        if not self.cfg.paperless_enabled:
            self._send(400, {"status": "error",
                             "error": "Paperless-ngx is disabled on this "
                                      "bridge (PAPERLESS_ENABLED=false) - "
                                      "the webhook stays inactive."})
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
            LOG.warning("Webhook mit ungueltigem JSON abgewiesen (%s): %s",
                        self.client_address[0], exc)
            self._send(400, {"error": "invalid payload: %s" % exc})
            return
        try:
            result = handle_webhook(self.cfg, self.state, self.backends,
                                    self.paperless, payload)
            self._send(200, result)
        except ProcessingError as exc:
            LOG.warning("Verarbeitung abgelehnt: %s", exc)
            notify_error(self.state, "webhook", str(exc))
            self._send(exc.http_status, {"status": "error", "error": str(exc)})
        except (HTTPError, URLError, RuntimeError, ValueError, KeyError) as exc:
            LOG.exception("Fehler bei der Verarbeitung: %s", exc)
            notify_error(self.state, "webhook", str(exc))
            self._send(502, {"status": "error", "error": str(exc)})


def handle_webhook(cfg: Config, state: State, backends: dict,
                   paperless: Paperless, payload: dict) -> dict:
    doc_id = payload.get("id", payload.get("document_id"))
    try:
        doc_id = int(str(doc_id).strip())
    except (TypeError, ValueError):
        raise ProcessingError("Webhook enthaelt keine brauchbare Dokument-ID: %r" % doc_id,
                              http_status=400)
    LOG.info("Webhook fuer Dokument %d empfangen (event=%s).",
             doc_id, payload.get("event", "?"))
    return process_document(cfg, state, backends, paperless, doc_id,
                            doc_url=str(payload.get("doc_url") or ""))


# ---------------------------------------------------------------------------
# Mail-Import (Phase 1: Mailtext-Direktbuchung)
# ---------------------------------------------------------------------------

DEFAULT_INI_FILE = "setup.ini"


def _ini_mail_section() -> dict:
    """[mail]-Abschnitt der setup.ini (Zugangsdaten des Postfachs;
    die Einrichtungsseite verwaltet sie dort, die Bruecke liest nur).
    interpolation=None: Passwoerter duerfen '%' enthalten - ohne das
    wuerde configparser bei z.B. 'P%ysz' einen InterpolationSyntaxError
    werfen und den Dienst starten lassen scheitern."""
    cp = configparser.ConfigParser(interpolation=None)
    path = os.environ.get("SETUP_INI", DEFAULT_INI_FILE)
    if os.path.exists(path):
        try:
            cp.read(path, encoding="utf-8")
        except configparser.Error:
            pass
    if not cp.has_section("mail"):
        return {}
    return {k: v for k, v in cp.items("mail")}


DEFAULT_SUBJECTS = ("rechnung", "invoice", "zahlung", "bestellung",
                    "auftrag", "beleg", "abrechnung", "statement")


class MailImportConfig:
    """Regeln und Zugangsdaten des Mail-Imports. Regeln stehen in der
    .env (MAILIMPORT_*), Zugangsdaten in der setup.ini ([mail])."""

    def __init__(self) -> None:
        env = os.environ.get
        self.enabled = env("MAILIMPORT_ENABLED", "").strip().lower() in ("1", "true", "yes", "on")
        try:
            self.interval = max(60, int(env("MAILIMPORT_INTERVAL", "300")))
        except ValueError:
            self.interval = 300
        # Blacklist statt Whitelist: viele Absender koennen Rechnungen
        # senden - ignoriert werden nur explizit genannte (Adresse oder
        # Domain). Leere Blacklist = alle Absender sind erlaubt.
        self.blocked = [s.strip().lower() for s in env("MAILIMPORT_BLOCKED", "").split(",") if s.strip()]
        # Betreff-Keywords werden IMMER angewendet; ohne eigene Eintraege
        # greifen die Standard-Begriffe rund um Rechnungen.
        subjects_raw = env("MAILIMPORT_SUBJECTS", "").strip()
        self.subjects = [k.strip().lower() for k in subjects_raw.split(",") if k.strip()]
        if not self.subjects:
            self.subjects = list(DEFAULT_SUBJECTS)
        self.unseen_only = env("MAILIMPORT_UNSEEN_ONLY", "true").strip().lower() not in ("0", "false", "no", "off")
        # Modus: auto = PDF-Anhang -> Paperless-Upload (OCR/Workflow
        #        buchtet), sonst Mailtext; text = nur Mailtext;
        #        pdf = nur PDF-Anhaenge (Mails ohne PDF werden ignoriert).
        self.mode = (env("MAILIMPORT_MODE", "auto").strip().lower() or "auto")
        if self.mode not in ("auto", "text", "pdf"):
            self.mode = "auto"
        try:
            self.since_days = max(1, int(env("MAILIMPORT_SINCE_DAYS", "7")))
        except ValueError:
            self.since_days = 7
        ini = _ini_mail_section()
        self.imap_host = (ini.get("imap_host") or "").strip()
        try:
            self.imap_port = int(ini.get("imap_port") or 993)
        except ValueError:
            self.imap_port = 993
        self.imap_tls = (ini.get("imap_tls") or "ssl").strip() or "ssl"
        self.imap_user = (ini.get("imap_user") or ini.get("mail_user") or "").strip()
        self.imap_pass = (ini.get("imap_pass") or ini.get("mail_pass") or "").strip()
        self.folder = (ini.get("imap_folder") or "").strip() or "INBOX"
        self.ready = bool(self.imap_host and self.imap_user and self.imap_pass)

    def matches(self, from_addr: str, subject: str) -> bool:
        """Blacklist (Adressen oder Domains; leer = alle erlaubt) UND
        Betreff-Keywords (immer angewendet, Standard-Begriffe als
        Voreinstellung)."""
        addr = (from_addr or "").strip().lower()
        domain = addr.rsplit("@", 1)[-1] if "@" in addr else ""
        for b in self.blocked:
            if "@" in b:
                if b == addr:
                    return False
            elif b == domain:
                return False
        subj = (subject or "").lower()
        return any(k in subj for k in self.subjects)


_HTML_SCRIPT_STYLE_RE = re.compile(
    r"<(script|style)\b[^>]*>.*?</\1\s*>", re.IGNORECASE | re.DOTALL)
# Block-/Zeilenenden werden zu Zeilenumbrueechen - die Zeilenstruktur
# ist fuer die Betragserkennung wesentlich (Stichwort + Betrag in einer
# Zeile). Tabellen-Zellen werden dagegen MIT Leerzeichen verbunden:
# Label und Wert stehen in HTML-Mails typischerweise in zwei Zellen
# derselben Zeile (z.B. 'Rechnungsbetrag' | '24,90 EUR') und muessen
# zusammen in EINER Textzeile landen.
_HTML_BLOCK_END_RE = re.compile(
    r"</(?:tr|table|thead|tbody|p|div|li|h[1-6]|blockquote)>"
    r"|<br\s*/?>", re.IGNORECASE)
_HTML_CELL_END_RE = re.compile(
    r"</(?:td|th)>|</?(?:b|strong|i|em|u|span|font|a|small|sup|sub)\b[^>]*>",
    re.IGNORECASE)


def _html_to_text(h: str) -> str:
    """HTML grob zu Text: Skripte/Styles raus, Block-Enden zu Zeilen,
    Zellen-/Inline-Tags zu Leerzeichen, Entities dekodiert
    (&nbsp; brechen die Betragssuche sonst). Kein volles HTML-Framework -
    bewusst stdlib-only und fehlertolerant.
    Eingabe begrenzt: der Script-/Style-Stripper arbeitet mit
    nicht-greedyem Suchmuster ueber den Text - eine craftete Riesenmail
    mit vielen oeffnenden <script-Tags ohne Ende trieb das ins
    Quadratische (ReDoS-artig, CWE-1333). 1 MB HTML reichen fuer jede
    Rechnung; dahinter steht kein Betrag mehr, der buchungsrelevant waere."""
    h = (h or "")[:1000000]
    h = _HTML_SCRIPT_STYLE_RE.sub(" ", h)
    h = _HTML_BLOCK_END_RE.sub("\n", h)
    h = _HTML_CELL_END_RE.sub(" ", h)
    h = re.sub(r"<[^>]+>", " ", h)
    h = _html_mod.unescape(h)
    h = re.sub(r"[ \t ]+", " ", h)
    return "\n".join(ln.strip() for ln in h.splitlines() if ln.strip())


def decode_mime_header(raw: str) -> str:
    """Dekodiert MIME encoded-words (=?UTF-8?B?...?= oder Q) in
    Kopfzeilen wie dem Betreff. Ohne Dekodierung schlagen die
    Betreff-Keywords fehl, sobald ein Mailer base64 nutzt (der
    Betreff ist dann fuer die Regelpruefung unlesbar), und Log/UI
    zeigen die rohen Kodierbloecke."""
    if "=?" not in (raw or ""):
        return raw or ""
    try:
        from email.header import decode_header, make_header
        return str(make_header(decode_header(raw)))
    except Exception:  # noqa: BLE001 - im Zweifel den Rohstring behalten
        return raw


def mail_body_text(msg) -> str:
    """Textkoerper einer Mail: text/plain-Teile; wenn es die nicht
    gibt, HTML-Teile zu Text konvertiert. Die Zeilenstruktur bleibt
    erhalten (Label-Zeile + Betrag in derselben Tabellenzeile), sonst
    wuerde die zeilenbasierte Betragssuche auf einer einzigen
    Riesenzeile operieren, die jeder Footer vergiftet."""
    plain, html = [], []
    for part in msg.walk() if msg.is_multipart() else (msg,):
        ctype = part.get_content_type()
        if ctype not in ("text/plain", "text/html") or part.get_filename():
            continue
        payload = part.get_payload(decode=True)
        if not payload:
            continue
        text_part = payload.decode(part.get_content_charset() or "utf-8", "replace")
        (plain if ctype == "text/plain" else html).append(text_part)
    if plain:
        return "\n".join(plain)
    if html:
        return "\n".join(_html_to_text(h) for h in html)
    return ""


def mail_message_id(msg) -> str:
    """Message-ID der Mail oder ein stabiler Ersatz aus den Kopfzeilen
    (fuer Mails ohne Message-ID)."""
    mid = (msg.get("Message-ID") or "").strip()
    if mid:
        return mid
    h = hashlib.sha1()
    for key in ("From", "Subject", "Date"):
        h.update(str(msg.get(key) or "").encode("utf-8", "replace"))
    return "<paperledger-%s>" % h.hexdigest()[:32]


NOTIFY_MIN_INTERVAL = 1800     # Sekunden zwischen zwei Fehler-Mails
_notify_lock = threading.Lock()
_notify_last = [0.0]


def _mail_send_ini(ini: dict, to_addr: str, subject: str, body: str) -> None:
    """Kurze Mail ueber das konfigurierte SMTP-Konto (setup.ini [mail]).
    Leichte Eigenimplementation, damit die Bruecke die Einrichtungsseite
    nicht importieren muss."""
    import smtplib
    from email import utils as eu
    host = (ini.get("smtp_host") or "").strip()
    if not host:
        raise RuntimeError("mail account not configured (smtp_host)")
    try:
        port = int(ini.get("smtp_port") or 587)
    except ValueError:
        port = 587
    mode = (ini.get("smtp_tls") or "starttls").strip()
    # Gleiche Fallback-Logik wie mail_config() der Einrichtungsseite:
    # leere smtp_*-Felder fallen auf das gemeinsame Postfach-Login
    # (mail_user/mail_pass) zurueck - ohne das wuerde der SMTP-Login
    # still ausbleiben und der Server mit '530 Authentication required'
    # ablehnen.
    smtp_user = (ini.get("smtp_user") or ini.get("mail_user") or "").strip()
    smtp_pass = (ini.get("smtp_pass") or ini.get("mail_pass") or "").strip()
    from_addr = (ini.get("mail_from") or smtp_user or "").strip()
    if not from_addr:
        raise RuntimeError("mail account not configured (sender address)")
    domain = from_addr.split("@")[-1] if "@" in from_addr else "paperledger.local"
    msg = ("From: %s\r\nTo: %s\r\nSubject: %s\r\nDate: %s\r\n"
           "Message-ID: %s\r\nMIME-Version: 1.0\r\n"
           "Content-Type: text/plain; charset=utf-8\r\n\r\n%s"
           % (from_addr, to_addr, subject,
              eu.formatdate(localtime=True),
              eu.make_msgid(domain=domain), body))
    if mode == "ssl":
        server = smtplib.SMTP_SSL(host, port, timeout=20)
    else:
        server = smtplib.SMTP(host, port, timeout=20)
    try:
        server.ehlo()
        if mode == "starttls":
            server.starttls()
            server.ehlo()
        if smtp_user:
            server.login(smtp_user, smtp_pass)
        server.sendmail(from_addr, [to_addr], msg.encode("utf-8"))
    finally:
        try:
            server.quit()
        except Exception:
            pass


def notify_error(state, context: str, exc_text: str) -> None:
    """Zaehlt den Fehler (Zaehler 'errors' fuer /metrics) und sendet -
    auf hoechstens eine Mail alle 30 Minuten gedrosselt - eine kurze
    Fehlermail an die konfigurierte Adresse (setup.ini [mail]
    notify_to). Ohne notify_to passiert nichts."""
    try:
        state.counter_inc("errors")
    except Exception:
        pass
    ini = _ini_mail_section()
    to = (ini.get("notify_to") or "").strip()
    if not to:
        return
    with _notify_lock:
        now = time.time()
        if now - _notify_last[0] < NOTIFY_MIN_INTERVAL:
            return
        _notify_last[0] = now
    try:
        _mail_send_ini(ini, to, "PaperLedger: Verarbeitung fehlgeschlagen",
                       "Eine Verarbeitung ist fehlgeschlagen.\n\n"
                       "Kontext: %s\nFehler: %s\n\n"
                       "Details stehen im Aktivitaetsprotokoll der "
                       "Einrichtungsseite." % (context, exc_text))
        LOG.info("Fehler-Mail an %s gesendet (Kontext: %s).", to, context)
    except Exception as exc:
        LOG.warning("Fehler-Mail konnte nicht gesendet werden: %s", exc)


# ---------------------------------------------------------------------------
# Info-Mail (Protokoll): gebuchte Rechnungen, Statistik, Updates, Log
# ---------------------------------------------------------------------------

def _digest_flag(name: str, default: str = "false") -> bool:
    return (os.environ.get(name) or default).strip().lower() \
        in ("1", "true", "yes", "on")


def _digest_since(state: State) -> datetime:
    """Zeitpunkt der letzten versendeten Info-Mail; ohne je gesendete
    Mail greift der letzte Tag (die erste Mail ist nie leer)."""
    ts = state.counter_get("digest_last_sent")
    if ts > 0:
        try:
            return datetime.fromtimestamp(ts)
        except (ValueError, OSError):
            pass
    return datetime.now() - timedelta(days=1)


def _digest_version() -> str:
    try:
        with open(os.path.join(
                os.path.dirname(os.path.abspath(__file__)), "VERSION"),
                "r", encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return "?"


def _digest_journal(since: datetime, units, pattern=None, limit=15):
    """Journal-Zeilen seit einem Zeitpunkt (leer, wenn journalctl fehlt
    oder fehlschlaegt - die Info-Mail bleibt trotzdem versendbar)."""
    try:
        cmd = ["journalctl", "--no-pager",
               "--since", since.strftime("%Y-%m-%d %H:%M:%S")]
        for u in units:
            cmd += ["-u", u]
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
        lines = [ln.rstrip() for ln in (out.stdout or "").splitlines()
                 if ln.strip()]
        if pattern:
            lines = [ln for ln in lines if re.search(pattern, ln)]
        return lines[-limit:]
    except Exception:
        return []


def build_digest(state: State, since: datetime, test: bool = False,
                 flags: dict = None):
    """Betreff und Text der Info-Mail aus den aktivierten Bausteinen.
    `flags` (Baustein -> bool) ueberschreibt die Umgebung - der Test-
    Button der Mail-Seite gibt den aktuellen Stand der Checkboxen
    mit, die der Setup-Server-Prozess sonst erst nach einem Neustart
    der Dienste in seiner Umgebung haette."""
    ov = flags or {}

    def flag(name: str) -> bool:
        v = ov.get(name)
        if isinstance(v, bool):
            return v
        return _digest_flag(name)

    since_s = since.strftime("%Y-%m-%d %H:%M")
    parts = []
    # --- Protokoll gebuchter Rechnungen (seit der letzten Mail) ---
    if flag("DIGEST_BOOKINGS"):
        lines = []
        try:
            cutoff = since.isoformat(timespec="seconds")
            rows = []
            with state.lock:
                for booked_at, title, sender, cents, category in \
                        state.conn.execute(
                            "SELECT booked_at, subject, from_addr, "
                            "amount_cents, category FROM mail_bookings "
                            "WHERE booked_at >= ? ORDER BY booked_at",
                            (cutoff,)).fetchall():
                    rows.append((booked_at, title, sender, cents, category))
                for booked_at, title, cents, category in \
                        state.conn.execute(
                            "SELECT booked_at, title, amount_cents, "
                            "category FROM bookings "
                            "WHERE booked_at >= ? ORDER BY booked_at",
                            (cutoff,)).fetchall():
                    rows.append((booked_at, title, "", cents, category))
            rows.sort(key=lambda r: r[0] or "")
            for booked_at, title, sender, cents, category in rows:
                amount = "%.2f" % ((cents or 0) / 100.0)
                info = title or "(ohne Betreff)"
                if sender:
                    info += " <%s>" % sender
                lines.append("  %s  %s EUR  %s  |  %s" % (
                    (booked_at or "")[:16], amount, category or "-", info))
        except Exception as exc:
            lines.append("  (Fehler beim Auslesen: %s)" % exc)
        parts.append("== Gebuchte Rechnungen seit %s ==" % since_s)
        parts.extend(lines if lines else ["  (keine)"])
        parts.append("")
    # --- Statistiken ---
    if flag("DIGEST_STATS"):
        try:
            st = state.stats()
            total = "%.2f" % ((st.get("total_cents") or 0) / 100.0)
            stats_lines = [
                "  Buchungen aus Paperless-ngx: %d" % st.get("bookings", 0),
                "  Buchungen aus dem Mail-Import: %d" % st.get("mail_bookings", 0),
                "  Summe insgesamt: %s EUR" % total,
                "  Letzte Buchung: %s" % (st.get("last") or "-"),
                "  Fehler (Zaehler): %d" % state.counter_get("errors"),
            ]
        except Exception as exc:
            stats_lines = ["  (Fehler beim Auslesen: %s)" % exc]
        parts.append("== Statistiken ==")
        parts.extend(stats_lines)
        parts.append("")
    # --- Updates: durchgefehrt / ausstehend ---
    if flag("DIGEST_UPDATES"):
        up_lines = ["  Installierte Version: %s (Kanal: %s)" % (
            _digest_version(),
            (os.environ.get("UPDATE_CHANNEL") or "main").strip())]
        try:
            with open(os.path.join(
                    os.path.dirname(os.path.abspath(__file__)),
                    "update-notice"), "r", encoding="utf-8") as fh:
                notice = dict(
                    ln.split("=", 1) for ln in fh.read().splitlines()
                    if "=" in ln)
            if notice.get("from") and notice.get("to"):
                up_lines.append("  Letztes Update: %s -> %s (%s)" % (
                    notice.get("from"), notice.get("to"),
                    notice.get("date", "?")))
        except Exception:
            pass
        jl = _digest_journal(
            since, ["paperledger-update", "paperledger-autoupdate"],
            pattern=r"Update complete|rolled? ?back|New version|"
                    r"health check failed|Kein Update|no update")
        if jl:
            up_lines.append("  Update-Journal seit %s:" % since_s)
            up_lines += ["  " + ln for ln in jl]
        parts.append("== Updates ==")
        parts.extend(up_lines)
        parts.append("")
    # --- Wichtige Log-Eintraege (Warnungen und Fehler) ---
    if flag("DIGEST_LOG"):
        jl = _digest_journal(since, ["paperledger"], pattern=None, limit=20)
        jl = [ln for ln in jl
              if re.search(r"WARNING|ERROR|Failed|Traceback", ln)]
        parts.append("== Wichtige Log-Eintraege seit %s ==" % since_s)
        parts.extend(["  " + ln for ln in jl] if jl else ["  (keine)"])
        parts.append("")
    if not parts:
        parts = ["(Kein Baustein aktiviert - in den Mail-Einstellungen "
                 "laesst sich waehlen, was die Info-Mail enthalten soll.)", ""]
    body = ("Paperledger Info-Mail\n"
            "Zeitraum: seit %s\n"
            "Version: %s\n\n%s" % (since_s, _digest_version(),
                                   "\n".join(parts)))
    subject = "Paperledger Info-Mail %s%s" % (
        datetime.now().strftime("%Y-%m-%d"), " (Test)" if test else "")
    return subject, body


def send_digest(state: State, test: bool = False, flags: dict = None) -> dict:
    """Info-Mail zusammenstellen und an notify_to senden. `test` versendet
    sofort, ohne den Zeitstempel (und damit den Zeitraum) zu veraendern.
    `flags` siehe build_digest (Baustein-Override, z.B. Test-Button)."""
    ini = _ini_mail_section()
    to = (ini.get("notify_to") or "").strip()
    if not to:
        return {"error": "kein Empfaenger: 'Fehler-Mail an' (notify_to) "
                         "in den Mail-Einstellungen ist leer"}
    subject, body = build_digest(state, _digest_since(state), test,
                                 flags=flags)
    _mail_send_ini(ini, to, subject, body)
    if not test:
        state.counter_set("digest_last_sent", int(time.time()))
    return {"ok": True, "to": to, "subject": subject}


def digest_due(state: State, freq: str) -> bool:
    """Faelligkeit: taeglich = neues Kalendertag, woechentlich = 7 Tage,
    monatlich = neuer Kalendermonat seit der letzten Mail."""
    last = state.counter_get("digest_last_sent")
    now = datetime.now()
    if last <= 0:
        return True
    last_dt = datetime.fromtimestamp(last)
    if freq == "daily":
        return last_dt.date() < now.date()
    if freq == "weekly":
        return (now - last_dt).days >= 7
    if freq == "monthly":
        return (last_dt.year, last_dt.month) != (now.year, now.month)
    return False


def digest_loop(cfg, state) -> None:
    """Hintergrund-Thread der Info-Mail: prueft alle 10 Minuten, ob laut
    DIGEST_FREQ eine neue faellig ist. Wie der Mail-Loop darf ein Fehler
    hier den Thread nie still_toeten."""
    while True:
        try:
            time.sleep(600)
            freq = (os.environ.get("DIGEST_FREQ") or "never").strip().lower()
            if freq not in ("daily", "weekly", "monthly"):
                continue
            if not digest_due(state, freq):
                continue
            r = send_digest(state)
            if r.get("ok"):
                LOG.info("Info-Mail versendet an %s (Haeufigkeit: %s).",
                         r.get("to"), freq)
            else:
                LOG.warning("Info-Mail nicht versendet: %s",
                            r.get("error"))
        except Exception as exc:
            LOG.warning("Info-Mail fehlgeschlagen: %s", exc)


def mail_pdf_attachment(msg):
    """Ersten PDF-Anhang als (Dateiname, Bytes) liefern oder None."""
    for part in (msg.walk() if msg.is_multipart() else (msg,)):
        fname = part.get_filename() or ""
        if fname.lower().endswith(".pdf"):
            payload = part.get_payload(decode=True)
            if payload:
                return fname, payload
    return None


def process_mail(cfg: Config, state: State, backends, msg,
                dry=None, mode="auto", force: bool = False) -> dict:
    """Analysiert EINE Mail und bucht sie gemaess den Regeln. `dry`
    erzwingt den Probelauf unabhaengig von DRY_RUN; Modus 'auto':
    PDF-Anhang -> Paperless-Upload (bei aktiviertem Paperless-ngx) bzw.
    Direktverarbeitung des PDF-Textes (bei deaktiviertem Paperless-ngx),
    sonst Mailtext-Direktbuchung. `force` ueberspringt die Dubletten-
    Sperre (Message-ID) - NUR fuer den manuellen Test-Button der
    Einrichtungsseite (Nightly): die gleiche Mail wird dann bewusst
    erneut gebucht."""
    if dry is None:
        dry = cfg.dry_run
    from_addr = email_utils.parseaddr(str(msg.get("From") or ""))[1]
    subject = re.sub(r"[\r\n]+", " ",
                     decode_mime_header(str(msg.get("Subject") or ""))).strip()
    message_id = mail_message_id(msg)
    # Wohin wird gebucht? Absender-Regel vor dem globalen Ziel.
    haystack = "%s %s" % (from_addr, subject)
    rule = cfg.match_rule(haystack)
    targets = booking_targets(cfg, rule)
    booked = {} if (dry or force) else state.mail_booked_targets(message_id)
    todo = [t for t in targets if t not in booked]
    if not dry and not todo:
        return {"status": "duplicate", "subject": subject, "from": from_addr}
    # Phase 2: PDF-Anhang. Pro Message-ID genau EIN Weg; Modus 'pdf'
    # verlangt einen Anhang und ueberspringt Mails ohne PDF.
    #   - Paperless-ngx AKTIV: PDF -> Paperless-Upload (OCR + Workflow
    #     uebernehmen die Buchung).
    #   - Paperless-ngx DEAKTIVIERT (PAPERLESS_ENABLED=false): Der Upload-
    #     Weg faellt weg - die Bruecke verarbeitet das PDF selbst
    #     (pdftotext) und bucht direkt; der Anhang wird als Beleg
    #     mitgeschickt. Ohne Text im PDF gilt der Mailtext (Modus 'pdf'
    #     ueberspringt die Mail dann).
    text = ""
    if mode in ("auto", "pdf"):
        pdf = mail_pdf_attachment(msg)
        if pdf and getattr(cfg, "paperless_enabled", True):
            filename, pdf_bytes = pdf
            if dry:
                LOG.info("[DRY-RUN] Wuerde PDF '%s' aus '%s' nach "
                         "Paperless-ngx hochladen.", filename, subject)
                return {"status": "would_upload", "subject": subject,
                        "from": from_addr, "filename": filename}
            paperless = Paperless(cfg)
            paperless.upload_document(filename, pdf_bytes)
            state.mail_record(message_id, "paperless-upload", subject,
                              from_addr, 0, "upload")
            LOG.info("Mail '%s' von %s: PDF '%s' nach Paperless-ngx "
                     "hochgeladen - der Workflow uebernimmt die Buchung.",
                     subject, from_addr, filename)
            return {"status": "uploaded", "subject": subject,
                    "from": from_addr, "filename": filename}
        if not pdf and mode == "pdf":
            return {"status": "skipped", "subject": subject,
                    "from": from_addr, "reason": "no_pdf"}
        if pdf and not getattr(cfg, "paperless_enabled", True):
            pdf_text = pdf_text_extract(pdf[1])
            if pdf_text.strip():
                text = pdf_text
                LOG.info("Mail '%s': Paperless-ngx ist deaktiviert - PDF "
                         "'%s' wird direkt verarbeitet (pdftotext).",
                         subject, pdf[0])
            elif mode == "pdf":
                return {"status": "skipped", "subject": subject,
                        "from": from_addr, "reason": "no_pdf_text"}
            # Modus 'auto' ohne PDF-Text: weiter mit dem Mailtext unten.
    if not text:
        text = mail_body_text(msg)
    rule = enrich_rule_with_hints(cfg, backends, rule, todo,
                                  from_addr, subject, text)
    amount_cents = extract_amount_cents(text, strict=cfg.strict_amount)
    invoice_date, invoice_time = extract_invoice_datetime(text)
    # Fallback Datum UND Uhrzeit aus dem Date-Kopf der Mail: steht im
    # Rechnungstext keine Uhrzeit, bucht die Bruecke sonst 00:00 Uhr -
    # stattdessen gilt die Empfangszeit der Mail.
    fallback_date, fallback_time = None, None
    try:
        dt = email_utils.parsedate_to_datetime(msg.get("Date"))
        if dt is not None:
            local = dt.astimezone(ZoneInfo(cfg.ebk_timezone))
            fallback_date = local.date()
            fallback_time = local.time()
    except (TypeError, ValueError):
        fallback_date = None
    use_date = invoice_date or fallback_date
    use_time = invoice_time or fallback_time
    if amount_cents is None or use_date is None:
        return {"status": "skipped", "subject": subject, "from": from_addr,
                "reason": "no_amount" if amount_cents is None else "no_date"}
    if cfg.max_booking_cents and amount_cents > cfg.max_booking_cents:
        LOG.warning("Mail '%s' NICHT gebucht: Betrag %.2f ueberschreitet "
                    "die Betragsschranke von %.2f EUR (MAX_BOOKING_EUR).",
                    subject, amount_cents / 100.0, cfg.max_booking_eur)
        return {"status": "limit", "subject": subject, "from": from_addr,
                "amount_cents": amount_cents, "limit_eur": cfg.max_booking_eur}
    invoice_no = extract_invoice_number(text)
    dup_hint = "" if dry else state.similar_amount_recent(amount_cents)
    if dup_hint:
        LOG.warning("Hinweis Mail '%s': identischer Betrag (%.2f) wurde am "
                    "%s bereits gebucht - moegliche Doppelbuchung.",
                    subject, amount_cents / 100.0, dup_hint)
    when = datetime(use_date.year, use_date.month, use_date.day,
                    use_time.hour if use_time else 0,
                    use_time.minute if use_time else 0,
                    use_time.second if use_time else 0,
                    tzinfo=ZoneInfo(cfg.ebk_timezone))
    comment = "Mail: %s | %s" % (subject or "(ohne Betreff)", from_addr)
    if invoice_no:
        comment += " | Nr: %s" % invoice_no
    if dup_hint:
        comment += " | identischer Betrag bereits am %s" % dup_hint
    if dry:
        # Trockenlauf/Analyse: absichtlich OHNE Buchhaltungszugriff -
        # die Analyse-Ansicht der Einrichtungsseite funktioniert auch
        # ohne laufende Dienste.
        for tgt in todo:
            category_name, account_id = booking_fields(cfg, rule, tgt)
            LOG.info("[DRY-RUN] Wuerde Mail in %s buchen: %.2f am %s, "
                     "Kategorie '%s', Konto '%s', '%s'",
                     tgt, amount_cents / 100.0,
                     when.strftime("%Y-%m-%d %H:%M"), category_name,
                     account_id, comment)
        first_cat, first_acc = booking_fields(cfg, rule, todo[0])
        return {"status": "dry_run", "subject": subject, "from": from_addr,
                "amount_cents": amount_cents,
                "date": when.date().isoformat(),
                "time": when.strftime("%H:%M:%S"),
                "category": first_cat, "account_id": first_acc,
                "targets": todo}
    txids = dict(booked)
    booked_now = []
    # Buchungsbelege (nur ezBookkeeping, nur mit https-EBK-URL): Mails mit
    # PDF-Anhang liefern die PDF-Seiten, reine Text-Mails ein Rendering
    # der Mail (Betreff/Absender/Datum/Text als PDF -> PNG). Best effort.
    picture_ids = []
    if cfg.ebk_attachments and "ebk" in todo:
        try:
            pdf = mail_pdf_attachment(msg)
            if pdf:
                pages = pdf_to_png_pages(pdf[1])
            else:
                pages = pdf_to_png_pages(
                    mail_to_pdf_bytes(subject, from_addr,
                                      when.strftime("%Y-%m-%d %H:%M"), text),
                    max_pages=2)
            picture_ids = ebk_attach_pictures(cfg, backends, pages)
            if picture_ids:
                LOG.info("Buchungsbelege: %d Seite(n) der Mail '%s' an die "
                         "ezBookkeeping-Buchung angehaengt.",
                         len(picture_ids), subject)
        except Exception as exc:
            LOG.warning("Buchungsbelege: Mail '%s' konnte nicht als Beleg "
                        "aufbereitet werden (%s) - die Buchung erhaelt "
                        "keinen Beleg.", subject, exc)
    try:
        for tgt in todo:
            category_name, account_id = booking_fields(cfg, rule, tgt)
            if tgt == "ebk":
                categories = backends["ebk"].categories()
                category_id = categories.get((category_name or "").lower())
                if not category_id:
                    raise ProcessingError(
                        "Kategorie '%s' existiert nicht in ezBookkeeping."
                        % category_name, http_status=500)
                tag_id = backends["ebk"].ensure_tag(cfg.tag_name)
                src_tag_id = backends["ebk"].ensure_tag("mail")
                txids["ebk"] = backends["ebk"].add_expense(
                    amount_cents=amount_cents, when=when,
                    category_id=category_id, account_id=account_id,
                    tag_ids=[tag_id, src_tag_id], comment=comment,
                    picture_ids=picture_ids)
            elif tgt == "sparky":
                if category_name and category_name.lower() not in \
                        backends["sparky"].subcategories():
                    LOG.warning("Kategorie '%s' existiert (noch) nicht in "
                                "SparkyBudget - die Mail wird trotzdem "
                                "gebucht.", category_name)
                txids["sparky"] = backends["sparky"].add_expense(
                    amount_cents=amount_cents, when=when,
                    payee=from_addr or subject or "unbekannter Absender",
                    description=subject or "(ohne Betreff)", memo=comment,
                    subcategory=category_name or "",
                    account_id=account_id,
                    account_name=cfg.sparky_account_name)
            elif tgt == "firefly":
                if category_name and category_name.lower() not in \
                        backends["firefly"].categories():
                    LOG.warning("Kategorie '%s' existiert (noch) nicht in "
                                "Firefly III - die Mail wird trotzdem "
                                "gebucht.", category_name)
                txids["firefly"] = backends["firefly"].add_expense(
                    amount_cents=amount_cents, when=when,
                    category_name=category_name,
                    account_id=account_id,
                    description=subject or "(ohne Betreff)",
                    payee=from_addr or subject or "unbekannter Absender",
                    comment=comment,
                    tags=[cfg.tag_name, "mail"])
            booked_now.append(tgt)
    except Exception:
        if booked_now:
            cat0, _ = booking_fields(cfg, rule, booked_now[0])
            state.mail_record(message_id, txids, subject, from_addr,
                              amount_cents, cat0)
        raise
    first_cat, first_acc = booking_fields(cfg, rule, todo[0])
    state.mail_record(message_id, txids, subject, from_addr,
                      amount_cents, first_cat)
    LOG.info("Mail gebucht (%s): %.2f '%s' von %s (IDs %s).",
             "+".join(booked_now), amount_cents / 100.0, subject, from_addr,
             pack_txids(txids))
    return {"status": "booked", "subject": subject, "from": from_addr,
            "amount_cents": amount_cents, "date": when.date().isoformat(),
            "time": when.strftime("%H:%M:%S"), "category": first_cat,
            "account_id": first_acc,
            "transaction_id": pack_txids(txids), "targets": booked_now}


def mail_connect(mc: MailImportConfig):
    if mc.imap_tls == "ssl":
        return imaplib.IMAP4_SSL(mc.imap_host, mc.imap_port, timeout=20)
    im = imaplib.IMAP4(mc.imap_host, mc.imap_port, timeout=20)
    if mc.imap_tls == "starttls":
        im.starttls()
    return im


def mail_run_once(cfg: Config, state: State, backends, mark_seen: bool = True,
                  dry: bool = False, readonly: bool = False, limit: int = 0,
                  force: bool = False) -> dict:
    """Ein Abruf: Mails im Postfach pruefen, passende buchen.
    Test-Modus: readonly, nichts buchen (dry), nichts markieren.
    `force`: auch bereits verarbeitete Mails (Seen-Flag und Message-ID-
    Sperre ignorieren) erneut verarbeiten - Test-Button der Einrichtungs-
    seite, erzeugt bewusst Doppelte Buchungen."""
    mc = MailImportConfig()
    if not mc.ready:
        return {"error": "mail account not configured (IMAP host/user/password)"}
    im = mail_connect(mc)
    results = []
    try:
        im.login(mc.imap_user, mc.imap_pass)
        typ, _ = im.select(mc.folder, readonly=readonly)
        if typ != "OK":
            return {"error": "folder '%s' not selectable" % mc.folder}
        criteria = []
        if mc.unseen_only and not readonly and not force:
            criteria.append("(UNSEEN)")
        since = date.today() - timedelta(days=mc.since_days)
        criteria.append('(SINCE "%s")' % since.strftime("%d-%b-%Y"))
        typ, data = im.search(None, *criteria)
        if typ != "OK":
            return {"error": "IMAP search failed"}
        nums = (data[0] or b"").split()
        if limit and len(nums) > limit:
            nums = nums[-limit:]
        for num in nums:
            # BODY.PEEK liest die Mail OHNE das Seen-Flag zu setzen -
            # ein normaler RFC822-Fetch markiert sie bei den meisten
            # IMAP-Servern implizit als gelesen. Nur wirklich gebuchte
            # Mails werden unten explizit markiert; ignorierte und
            # uebersprungene bleiben ungelesen.
            typ, msg_data = im.fetch(num, "(BODY.PEEK[])")
            if typ != "OK" or not msg_data or not msg_data[0]:
                continue
            msg = message_from_bytes(msg_data[0][1])
            from_addr = email_utils.parseaddr(str(msg.get("From") or ""))[1]
            subject = re.sub(r"[\r\n]+", " ",
                     decode_mime_header(str(msg.get("Subject") or ""))).strip()
            # Interne Absender-Datenbank: JEDE gesehene Mail traegt ihren
            # Absender ein - auch Mails, die gleich darauf ignoriert
            # werden. So lassen sich Zuordnungen anlegen, bevor ueberhaupt
            # etwas gebucht wurde (und ohne Paperless-ngx). Der Analyse-
            # Lauf ('Letzte Mails analysieren') passiert ohne State und
            # bleibt so wirklich read-only.
            if state is not None:
                state.remember_sender(from_addr)
            if not mc.matches(from_addr, subject):
                results.append({"status": "ignored", "subject": subject,
                                "from": from_addr})
                continue
            try:
                r = process_mail(cfg, state, backends, msg, dry=dry,
                                 mode=mc.mode, force=force)
            except Exception as exc:
                LOG.exception("Mail-Import: Fehler bei '%s': %s", subject, exc)
                notify_error(state, "mail '%s'" % subject, str(exc))
                r = {"status": "error", "subject": subject, "error": str(exc)}
            results.append(r)
            if mark_seen and r.get("status") in ("booked", "uploaded"):
                try:
                    im.store(num, "+FLAGS", "(\\Seen)")
                except Exception:
                    pass
        booked = sum(1 for r in results if r.get("status") == "booked")
        return {"ok": True, "checked": len(nums), "booked": booked,
                "results": results}
    finally:
        try:
            im.logout()
        except Exception:
            pass


def mail_loop(cfg: Config, state: State, backends) -> None:
    """Endlosschleife des Mail-Imports; Konfiguration wird je Runde
    neu gelesen (.env/setup.ini), der Dienst startet einmalig sofort.
    Die gesamte Runde - inklusive der Ruhephasen - liegt im
    try/except: ein einzelner Fehler (z.B. ein Absturz wie frueher bei
    time.sleep) darf den Thread nie still_toeten, ohne dass er im
    Protokoll landet und eine Fehler-Mail (notify_to) ausloest."""
    while True:
        try:
            time.sleep(10)
            mc = MailImportConfig()
            if mc.enabled and mc.ready:
                try:
                    r = mail_run_once(cfg, state, backends, mark_seen=True)
                    if r.get("error"):
                        LOG.warning("Mail-Import fehlgeschlagen: %s", r["error"])
                    else:
                        LOG.info("Mail-Import: %d Mail(s) geprueft, %d gebucht.",
                                 r.get("checked", 0), r.get("booked", 0))
                except Exception as exc:
                    LOG.warning("Mail-Import fehlgeschlagen: %s", exc)
                    notify_error(state, "mail poll", str(exc))
            time.sleep(mc.interval if mc.ready else 300)
        except Exception as exc:
            # Unerwarteter Fehler im Thread selbst (nicht in einer einzelnen
            # Mail-Verarbeitung): protokollieren, Fehler-Mail senden und
            # mit verlaengerter Pause weiterlaufen statt sterben.
            LOG.exception("Mail-Import-Thread: unerwarteter Fehler: %s", exc)
            try:
                notify_error(state, "mail thread", str(exc))
            except Exception:
                pass
            try:
                time.sleep(120)
            except Exception:
                return


def serve(cfg: Config) -> None:
    state = State(cfg.state_db)
    # Backends nach vorhandenen Zugangsdaten (nicht nur nach dem globalen
    # Ziel): eine Absender-Regel darf jedes Ziel waehlen, dessen Daten
    # hinterlegt sind - das Backend muss also da sein.
    backends = {
        "ebk": (EzBookkeeping(cfg)
                if (cfg.ebk_url and cfg.ebk_token and cfg.ebk_account_id)
                else None),
        "sparky": (SparkyBudget(cfg)
                   if (cfg.sparky_url and cfg.sparky_user and cfg.sparky_pass)
                   else None),
        "firefly": (FireflyIII(cfg)
                    if (cfg.firefly_url and cfg.firefly_token)
                    else None),
    }
    paperless = Paperless(cfg)
    BridgeHandler.cfg = cfg
    BridgeHandler.state = state
    BridgeHandler.backends = backends
    BridgeHandler.paperless = paperless
    httpd = ThreadingHTTPServer((cfg.host, cfg.port), BridgeHandler)
    LOG.info("Brueckendienst laeuft auf %s:%d (Dry-Run: %s).",
             cfg.host, cfg.port, cfg.dry_run)
    LOG.info("Paperless: %s | Buchungsziel: %s | Zeitzone: %s",
             cfg.paperless_url or "(deaktiviert)",
             "+".join(t for t, c in backends.items() if c) or "-",
             cfg.ebk_timezone)
    mc = MailImportConfig()
    if mc.enabled:
        if mc.ready:
            threading.Thread(target=mail_loop, args=(cfg, state, backends),
                             daemon=True).start()
            LOG.info("Mail-Import aktiv: alle %d s, Ordner '%s', Modus '%s'.",
                     mc.interval, mc.folder, mc.mode)
        else:
            LOG.warning("Mail-Import aktiviert, aber das Postfach ist nicht "
                        "konfiguriert (setup.ini, Abschnitt [mail]).")
    # Info-Mail (Protokoll): eigener Thread; ohne DIGEST_FREQ laeuft er
    # leer (prueft nur alle 10 Minuten die .env-Variablen).
    threading.Thread(target=digest_loop, args=(cfg, state),
                     daemon=True).start()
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
    _, tm = extract_invoice_datetime("Rechnungsdatum: 15.03.2026 14:32 Uhr")
    check("Uhrzeit aus der Datum-Zeile", tm.strftime("%H:%M") if tm else None, "14:32")
    _, tm2 = extract_invoice_datetime(SAMPLE_INVOICE)
    check("Keine Uhrzeit im Text -> None", str(tm2), "None")
    _, tm3 = extract_invoice_datetime("Date: 2026-05-01T09:05:07")
    check("Uhrzeit ISO", tm3.strftime("%H:%M:%S") if tm3 else None, "09:05:07")
    ts = _paperless_datetime("2026-12-19T20:45:12.345+01:00")
    check("Paperless-Zeitstempel (ISO 8601 mit Offset)",
          ts.strftime("%H:%M:%S") if ts else None, "20:45:12")
    check("Zeitzone wird nicht als Uhrzeit gelesen",
          str(_first_time_in_text("2026-12-19T20:45:12.345+01:00")), "20:45:12")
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
         {"category": "Internet", "match": ["Vodafone", "Telekom"],
          "account_id": "7"}])
    os.environ.pop("EBK_DEFAULT_CATEGORY", None)
    cfg = Config()
    check("Kategorie Stadtwerke", cfg.match_category("Stadtwerke Musterstadt GmbH"), "Strom")
    check("Kategorie unbekannt -> Standard", cfg.match_category("Unbekannt X"), "")
    check("Konto je Absender (Telekom)",
          cfg.match_account_id("Telekom Rechnung"), "7")
    check("Konto Fallback (Stadtwerke -> Standardkonto)",
          cfg.match_account_id("Stadtwerke GmbH"), "")
    check("Konto Fallback (unbekannt -> Standardkonto)",
          cfg.match_account_id("Unbekannt X"), "")

    # Mail-Import: Blacklist-Regeln, Textkoerper, Dedup
    os.environ["MAILIMPORT_BLOCKED"] = "newsletter.de, spam@example.com"
    os.environ["MAILIMPORT_SUBJECTS"] = "rechnung, bestellung"
    mc = MailImportConfig()
    check("Mail-Regel: Absender erlaubt + Keyword",
          mc.matches("kunde@stadtwerke.de", "Ihre Rechnung"), True)
    check("Mail-Regel: Domain auf der Blacklist",
          mc.matches("x@newsletter.de", "Ihre Rechnung"), False)
    check("Mail-Regel: volle Adresse auf der Blacklist",
          mc.matches("spam@example.com", "Ihre Rechnung"), False)
    check("Mail-Regel: Betreff ohne Keyword",
          mc.matches("kunde@stadtwerke.de", "Newsletter"), False)
    check("Mail-Regel: eigenes Keyword (Bestellung)",
          mc.matches("shop@example.com", "Ihre Bestellung #42"), True)
    os.environ["MAILIMPORT_SUBJECTS"] = ""
    mc2 = MailImportConfig()
    check("Mail-Regel: Standard-Keywords greifen (leere Liste)",
          mc2.matches("shop@example.com", "Rechnung"), True)
    check("Mail-Regel: Standard-Keywords greifen nicht (Newsletter)",
          mc2.matches("shop@example.com", "Newsletter"), False)
    os.environ.pop("MAILIMPORT_BLOCKED", None)
    os.environ.pop("MAILIMPORT_SUBJECTS", None)
    check("Mail-Modus: Standard auto", MailImportConfig().mode, "auto")
    os.environ["MAILIMPORT_MODE"] = "pdf"
    check("Mail-Modus: pdf", MailImportConfig().mode, "pdf")
    os.environ["MAILIMPORT_MODE"] = "unsinn"
    check("Mail-Modus: ungueltig -> auto", MailImportConfig().mode, "auto")
    os.environ.pop("MAILIMPORT_MODE", None)

    # setup.ini mit '%' im Passwort: configparser darf nicht
    # interpolieren (ein InterpolationSyntaxError haette hier frueher
    # den Dienst-Start und damit den Health-Check des Updates gekillt)
    import tempfile as _tf
    _ini = _tf.NamedTemporaryFile("w", suffix=".ini", delete=False,
                                  encoding="utf-8")
    _ini.write("[mail]\nmail_user = ich@example.com\n"
               "mail_pass = P%ysz;tp\nsmtp_host = smtp.example.com\n")
    _ini.close()
    os.environ["SETUP_INI"] = _ini.name
    _ini_sec = _ini_mail_section()
    check("setup.ini: Passwort mit % wird roh gelesen",
          _ini_sec.get("mail_pass"), "P%ysz;tp")
    check("setup.ini: Host mit % unveraendert",
          _ini_sec.get("smtp_host"), "smtp.example.com")
    os.environ.pop("SETUP_INI", None)
    os.unlink(_ini.name)

    sample_mail = (b"From: Rechnung <rechnung@stadtwerke-musterstadt.de>\r\n"
                   b"To: ich@example.com\r\n"
                   b"Subject: Ihre Rechnung 03/2026\r\n"
                   b"Message-ID: <test-1@mail.example>\r\n"
                   b"Date: Sat, 20 Dec 2026 10:00:00 +0100\r\n"
                   b"Content-Type: text/plain; charset=utf-8\r\n\r\n"
                   b"Rechnungsdatum: 15.03.2026\r\n"
                   b"Rechnungsbetrag: 143,87 EUR\r\n")
    msg = message_from_bytes(sample_mail)
    check("Mail: Message-ID", mail_message_id(msg), "<test-1@mail.example>")
    check("Mail: Absender geparst",
          email_utils.parseaddr(str(msg.get("From") or ""))[1],
          "rechnung@stadtwerke-musterstadt.de")
    check("Mail: Textkoerper enthaelt Betrag",
          "143,87" in mail_body_text(msg), True)
    check("Mail: Betrag aus dem Mailtext",
          extract_amount_cents(mail_body_text(msg), strict=True), 14387)
    check("Mail: Datum aus dem Mailtext",
          str(extract_invoice_datetime(mail_body_text(msg))[0]), "2026-03-15")

    # Bestaetigungs-Mails von Shops: Punkt-Dezimal + Euro-Symbol,
    # mehrere Preise je Artikel, Rabattzeile, Gesamtbestellwert
    order_mail = (b"From: orders@shop.example\r\n"
                  b"Subject: Deine Bestellung #8ae9511 ist abgeschlossen!\r\n"
                  b"Message-ID: <order-1@mail.example>\r\n"
                  b"Content-Type: text/plain; charset=utf-8\r\n\r\n"
                  b"Caesar IV\r\n9.99 \xe2\x82\xac 5.45 \xe2\x82\xac\r\n"
                  b"The Elder Scrolls V: Skyrim\r\n39.99 \xe2\x82\xac 7.99 \xe2\x82\xac\r\n"
                  b"RABATT \xe2\x80\x93 2026_WINTER_SALE_1 35.64 \xe2\x82\xac\r\n"
                  b"Gesamtbestellwert: 13.44 \xe2\x82\xac\r\n")
    omsg = message_from_bytes(order_mail)
    check("Bestellung: Gesamtbestellwert (Punkt-Dezimal, Euro-Symbol)",
          extract_amount_cents(mail_body_text(omsg), strict=True), 1344)
    check("Bestellung: Rabattzeile wird uebersprungen",
          extract_amount_cents("Rabatt gesamt: 35,64 \u20ac\n"
                               "Gesamtbestellwert: 13,44 \u20ac", strict=True), 1344)
    check("Bestellung: Stichwort 'gesamt'",
          extract_amount_cents("Gesamt: 49,90 EUR", strict=True), 4990)
    html_mail = (b"From: orders@shop.example\r\n"
                 b"Subject: Order confirmed\r\n"
                 b"Message-ID: <order-2@mail.example>\r\n"
                 b"Content-Type: text/html; charset=utf-8\r\n\r\n"
                 b"<html><body><p>Order total: <b>13.44 \xe2\x82\xac</b>"
                 b"</p></body></html>")
    hmsg = message_from_bytes(html_mail)
    check("HTML-Mail: enttagter Text liefert den Betrag",
          extract_amount_cents(mail_body_text(hmsg), strict=True), 1344)

    # O2-artige HTML-Mail: Betrag NUR in einer Karten-Tabelle (Label und
    # Wert in zwei Zellen derselben Zeile), Promo-Footer mit 'Rabatt'
    # (Discount-Marker duerfen die Betragssuche nicht vergiften - vorher
    # war die ganze Mail EINE Zeile) und Style-Block mit CSS-Zahlen.
    o2_mail = (b"From: O2 <rechnung@o2.example>\r\n"
               b"Subject: Ihre aktuelle Rechnung\r\n"
               b"Message-ID: <o2-1@mail.example>\r\n"
               b"Content-Type: text/html; charset=utf-8\r\n\r\n"
               b"<html><head><style>.amount{color:rgba(0,0,0,0.75);"
               b"font-size:12.00px}</style></head><body>"
               b"<p>Ihre aktuelle Rechnung liegt bereit.</p>"
               b"<p>Der zu zahlende Betrag wird am 24.12.2026 eingezogen.</p>"
               b"<table><tr><td>Kundennummer</td><td>123456</td></tr>"
               b"<tr><td>Rechnungsbetrag</td><td>24,90&nbsp;EUR</td></tr>"
               b"<tr><td>Abrechnungszeitraum</td>"
               b"<td>15.11.2026 &ndash; 14.12.2026</td></tr></table>"
               b"<p>Jetzt 10&nbsp;&euro; Rabatt sichern!</p>"
               b"</body></html>")
    o2msg = message_from_bytes(o2_mail)
    o2text = mail_body_text(o2msg)
    check("HTML-Mail: Zellen Label+Wert landen in einer Zeile",
          "Rechnungsbetrag 24,90 EUR" in o2text, True)
    check("HTML-Mail: Style-Block ist raus",
          "rgba" in o2text, False)
    check("HTML-Mail: O2-Karte liefert 24,90 EUR (strict)",
          extract_amount_cents(o2text, strict=True), 2490)

    # O2-Mail wie real empfangen: multipart mit text/plain (quoted-
    # printable, Windows-1252). Label und Wert stehen dort auf
    # GETRENNNTEN Zeilen ('Rechnungsbetrag:' / '24,90 EUR') - Prioritaet 2
    # (Label-Zeile, Wert in der Folgezeile) muss sie finden. Der
    # 'zu zahlender Betrag'-Absatz enthaelt nur Datum + IBAN (kein Betrag).
    o2_qp_mail = (
        b"From: o2 <no-reply@rechnung.o2online.de>\r\n"
        b"Subject: Ihre Online-Rechnung von o2\r\n"
        b"Message-ID: <o2-2@mail.example>\r\n"
        b"MIME-Version: 1.0\r\n"
        b"Content-Type: multipart/alternative; boundary=\"O2SEP\"\r\n\r\n"
        b"--O2SEP\r\n"
        b"Content-Type: text/plain;\r\n"
        b"\tcharset=\"Windows-1252\"\r\n"
        b"Content-Transfer-Encoding: quoted-printable\r\n\r\n"
        b"Ihre aktuelle Rechnung\r\n"
        b"Guten Tag,=0A=\r\n"
        b"Der zu zahlende Betrag wird am 24.12.2026 von dem Konto IBAN DEXX XXXX =\r\n"
        b"XXXX XXXX XX29 98 eingezogen. <br/>Bitte leiten Sie die Information an =\r\n"
        b"die kontoinhabende Person weiter.\r\n"
        b"Kundennummer:\r\n"
        b"000000000\r\n"
        b"Rechnungsbetrag:\r\n"
        b"24,90 EUR\r\n"
        b"Abrechnungszeitraum:\r\n"
        b"15.11.2026 - 14.12.2026\r\n"
        b"Freundliche Gr=C3=BC=C3=9Fe\r\n"
        b"--O2SEP--\r\n")
    o2qp = message_from_bytes(o2_qp_mail)
    o2qp_text = mail_body_text(o2qp)
    check("QP-Mail: Rechnungsbetrag-Zeile und Wert sind getrennt",
          ("Rechnungsbetrag:" in o2qp_text and
           "Rechnungsbetrag: 24,90" not in o2qp_text.replace("\n", " ")), True)
    check("QP-Mail: Label/Wert auf zwei Zeilen liefert 24,90 EUR (strict)",
          extract_amount_cents(o2qp_text, strict=True), 2490)
    check("Label-Zeile + Wert-Zeile direkt (plain)",
          extract_amount_cents("Rechnungsbetrag:\n24,90 EUR", strict=True), 2490)
    check("Rabatt-Label auf eigener Zeile wird ignoriert",
          extract_amount_cents("Rabatt:\n35,64 EUR\nRechnungsbetrag:\n13,44 EUR",
                                strict=True), 1344)

    # Mail-Import Phase 2: PDF-Anhang -> Paperless
    pdf_mail = (b"From: Rechnung <rechnung@stadtwerke-musterstadt.de>\r\n"
                b"To: ich@example.com\r\n"
                b"Subject: Ihre Rechnung 04/2026\r\n"
                b"Message-ID: <pdf-1@mail.example>\r\n"
                b"Content-Type: multipart/mixed; boundary=SEP\r\n\r\n"
                b"--SEP\r\nContent-Type: text/plain\r\n\r\nSiehe Anhang.\r\n"
                b"--SEP\r\nContent-Type: application/pdf; name=rg.pdf\r\n"
                b"Content-Disposition: attachment; filename=rg.pdf\r\n\r\n"
                b"%PDF-1.4 test\r\n--SEP--\r\n")
    pmsg = message_from_bytes(pdf_mail)
    att = mail_pdf_attachment(pmsg)
    check("Mail: PDF-Anhang erkannt",
          bool(att) and att[0] == "rg.pdf" and att[1].startswith(b"%PDF"), True)
    check("Mail: kein PDF-Anhang -> None", mail_pdf_attachment(msg) is None, True)
    check("Mail: PDF-Modus ohne Anhang -> skipped",
          process_mail(cfg, None, None, msg, dry=True,
                       mode="pdf").get("reason"), "no_pdf")
    check("Mail: PDF-Modus mit Anhang -> Upload-Ankuendigung",
          process_mail(cfg, None, None, pmsg, dry=True,
                       mode="pdf").get("status"), "would_upload")

    # Mailforce (Test-Button, Nightly): die Dubletten-Sperre wird mit
    # force=True bewusst umgangen - eine bereits gebuchte Message-ID
    # wird erneut verarbeitet statt als 'duplicate' abgelehnt.
    import tempfile as _tf
    with _tf.TemporaryDirectory() as _td:
        _st = State(os.path.join(_td, "state.db"))
        _mid = mail_message_id(msg)
        _st.mail_record(_mid, "99", "Ihre Rechnung",
                        "rechnung@stadtwerke-musterstadt.de", 14387, "Strom")
        check("Mailforce: verarbeitete Mail -> duplicate ohne force",
              process_mail(cfg, _st, None, msg, dry=False,
                           mode="text").get("status"), "duplicate")
        check("Mailforce: force verarbeitet erneut (trotz Sperre)",
              process_mail(cfg, _st, None, msg, dry=True, force=True,
                           mode="text").get("status"), "dry_run")
        _st.conn.close()

    # Paperless-ngx DEAKTIVIERT: Auto/PDF-Modus darf NICHT mehr nach
    # Paperless hochladen - die Bruecke verarbeitet das PDF selbst.
    os.environ["PAPERLESS_ENABLED"] = "false"
    cfg_pp = Config()
    check("Mail/PP aus: Konfig nimmt deaktiviertes Paperless an",
          cfg_pp.paperless_enabled, False)
    # Anhang des Test-PDF-Mails ist ein Dummy ohne extrahierbaren Text
    check("Mail/PP aus: PDF-Modus ohne PDF-Text -> skipped",
          process_mail(cfg_pp, None, None, pmsg, dry=True,
                       mode="pdf").get("reason"), "no_pdf_text")
    check("Mail/PP aus: Auto ohne Betrag (Anhang ohne Text, Mailtext "
          "ohne Betrag) -> skipped",
          process_mail(cfg_pp, None, None, pmsg, dry=True,
                       mode="auto").get("reason"), "no_amount")
    check("Mail/PP aus: Auto mit Betrag im Mailtext -> weiter buchbar",
          process_mail(cfg_pp, None, None, msg, dry=True,
                       mode="auto").get("status"), "dry_run")
    if shutil.which("pdftotext"):
        _pdf = mail_to_pdf_bytes("Testrechnung", "a@b.example",
                                 "2026-12-20 14:35", "Rechnungsbetrag: 24,90 EUR")
        _t = pdf_text_extract(_pdf)
        check("Mail/PP aus: pdftotext liest den PDF-Text",
              "24,90 EUR" in _t, True)
        check("Mail/PP aus: Betrag aus dem PDF-Text",
              extract_amount_cents(_t, strict=True), 2490)
    else:
        print("SKIP  Mail/PP aus: pdftotext nicht vorhanden (Container-Test)")
    os.environ.pop("PAPERLESS_ENABLED", None)

    # Rechnungsnummer + Betragsschranke + Doppelungs-/Statistik-Abfragen
    check("Rechnungsnummer (deutsch)",
          extract_invoice_number("Rechnungsnummer: RG-2026-0815"), "RG-2026-0815")
    check("Rechnungsnummer (englisch)",
          extract_invoice_number("Invoice No. INV/2026/42"), "INV/2026/42")
    check("Rechnungsnummer ohne Treff",
          extract_invoice_number("Ihre Bestellung ist unterwegs"), "")
    os.environ["MAX_BOOKING_EUR"] = "250"
    cfg2 = Config()
    check("Betragsschranke gelesen (EUR)", cfg2.max_booking_eur, 250.0)
    check("Betragsschranke gelesen (Cents)", cfg2.max_booking_cents, 25000)
    os.environ["MAX_BOOKING_EUR"] = "abc"
    check("Betragsschranke unguelitig -> aus",
          Config().max_booking_cents, 0)
    os.environ.pop("MAX_BOOKING_EUR", None)
    check("Betragsschranke Standard -> aus",
          Config().max_booking_cents, 0)

    import tempfile
    with tempfile.TemporaryDirectory() as td:
        st = State(os.path.join(td, "state.db"))
        check("Mail-Dedup: neu ist nicht gebucht",
              st.mail_already_booked("<test-1@mail.example>"), False)
        st.mail_record("<test-1@mail.example>", "99", "Ihre Rechnung",
                       "rechnung@stadtwerke-musterstadt.de", 14387, "Strom")
        check("Mail-Dedup: verarbeitet ist gebucht",
              st.mail_already_booked("<test-1@mail.example>"), True)
        check("Doppelungs-Suche: Treffer",
              st.similar_amount_recent(14387) != "", True)
        check("Doppelungs-Suche: kein Treffer",
              st.similar_amount_recent(99999), "")
        s = st.stats()
        check("Statistik: Buchungen gesamt",
              s["bookings"] + s["mail_bookings"], 1)
        check("Statistik: Summe", s["total_cents"], 14387)
        check("Counter: neu ist 0", st.counter_get("errors"), 0)
        st.counter_inc("errors")
        st.counter_inc("errors", 2)
        check("Counter: 3 nach Inkrementen", st.counter_get("errors"), 3)
        st.record(4711, "100", "Stromrechnung", 2500, "Strom")
        rec = st.recent()
        check("Verlauf: 2 Eintraege (Mail + Dokument)", len(rec), 2)
        check("Verlauf: beide Quellen",
              sorted(r["source"] for r in rec), ["document", "mail"])
        check("Verlauf: Dokument-Eintrag",
              (r for r in rec if r["source"] == "document").__next__()["amount_cents"], 2500)
        check("Verlauf: Absender bei Mail-Eintrag",
              (r for r in rec if r["source"] == "mail").__next__()["sender"],
              "rechnung@stadtwerke-musterstadt.de")
        check("Verlauf: Limit greift", len(st.recent(1)), 1)
        st.conn.close()

    import types
    _c1 = types.SimpleNamespace(booking_target="both")
    check("Ziele: both (Standard)", booking_targets(_c1, {}),
          ["ebk", "sparky"])
    check("Ziele: Absender-Regel ueberschreibt",
          booking_targets(_c1, {"target": "sparky"}), ["sparky"])
    check("Ziele: firefly",
          booking_targets(types.SimpleNamespace(booking_target="firefly"), {}),
          ["firefly"])
    check("Ziele: all",
          booking_targets(types.SimpleNamespace(booking_target="all"), {}),
          ["ebk", "sparky", "firefly"])
    check("Ziele: Absender-Regel firefly",
          booking_targets(_c1, {"target": "firefly"}), ["firefly"])
    _ff = types.SimpleNamespace(default_category="Allgemein",
                                firefly_default_category="FF-Kat",
                                firefly_account_id="7")
    check("Felder: firefly Standard",
          booking_fields(_ff, {}, "firefly"), ("FF-Kat", "7"))
    check("Felder: firefly Regel",
          booking_fields(_ff, {"firefly_category": "Reise",
                               "firefly_account_id": "9"}, "firefly"),
          ("Reise", "9"))
    check("Hints: Absender Lidl -> food",
          infer_intent("Netto Marken-Discount", "", "")[0], "food")
    check("Hints: Absender Flaschenpost -> drinks",
          infer_intent("flaschenpost GmbH", "", "")[0], "drinks")
    check("Hints: Inhalt Shirt -> clothing",
          infer_intent("", "Deine Bestellung", "1x Shirt, 1x Hose")[0],
          "clothing")
    check("Hints: Absender schlaegt Inhalt",
          infer_intent("REWE Markt GmbH", "Shirt", "Pizza")[1], "sender")
    check("Hints: Buchhaltung matcht nicht 'buch'",
          infer_intent("", "Buchhaltung", "Zahlungsbuch")[0], "")
    check("Hints: Aufloesung gegen Kategorienamen",
          resolve_intent_category("food",
                                  ["lebensmittel", "getränke", "kleidung"]),
          "lebensmittel")
    check("Hints: Aufloesung ohne Treffer leer",
          resolve_intent_category("food", ["kleidung", "technik"]), "")
    check("Hints: Regel mit Kategorie bleibt unberuehrt",
          enrich_rule_with_hints(
              types.SimpleNamespace(category_hints=True), {},
              {"category": "Eigene", "match": ["X"]}, ["ebk"],
              "Lidl", "", "").get("category"), "Eigene")
    check("Ziele: ebk-Standard",
          booking_targets(types.SimpleNamespace(booking_target="ebk"), {}),
          ["ebk"])
    check("Ziele: ungueltige Regel -> ebk",
          booking_targets(types.SimpleNamespace(booking_target=None), {}),
          ["ebk"])
    check("TxID: Roundtrip",
          unpack_txids(pack_txids({"ebk": "1", "sparky": "ab"})),
          {"ebk": "1", "sparky": "ab"})
    check("TxID: Legacy-EBK-ID", unpack_txids("12345"), {"ebk": "12345"})
    check("TxID: Upload zaehlt beide Ziele",
          unpack_txids("paperless-upload"),
          {"ebk": "paperless-upload", "sparky": "paperless-upload"})
    check("Sparky: Ausgaben negativ (Bankkonvention)",
          SparkyBudget.expense_amount(14387), -143.87)
    check("Sparky: kleiner Betrag", SparkyBudget.expense_amount(1), -0.01)
    check("Sparky: Login-Seite erkannt",
          sparky_is_login_page('<form><input name="password"></form>'),
          True)
    check("Sparky: Startseite nicht als Login fehlinterpretiert",
          sparky_is_login_page('<table id="balanceTable"></table>'),
          False)

    # Buchungsbelege: SSL-Bedingung, Mail-Rendering als PDF,
    # PDF-Escapes und (falls pdftoppm vorhanden) die PNG-Konvertierung
    for ebk_url, want in (("https://ebk.example", True),
                          ("http://ebk.example", False)):
        os.environ["EBK_URL"] = ebk_url
        os.environ["EBK_ATTACHMENTS"] = "true"
        check("Belege: SSL-Bedingung (%s)" % ebk_url.split(":")[0],
              Config().ebk_attachments, want)
    os.environ["EBK_URL"] = "https://ebk.example"
    os.environ["EBK_ATTACHMENTS"] = "false"
    check("Belege: Schalter aus bleibt aus", Config().ebk_attachments, False)
    os.environ.pop("EBK_ATTACHMENTS", None)
    os.environ["EBK_URL"] = "http://localhost"

    check("Belege: PDF-Text-Escape (Klammern/Backslash)",
          _pdf_text_bytes("a(b)\\c"), b"a\\(b\\)\\\\c")
    check("Belege: PDF-Text-Escape (Umlaut als Oktal)",
          _pdf_text_bytes("\u00e4"), b"\\344")
    mail_pdf = mail_to_pdf_bytes(
        "Ihre Rechnung \u00fcber 24,90 EUR", "rechnung@o2.example",
        "2026-12-20 14:35", "Guten Tag,\n\nRechnungsbetrag: 24,90 EUR\n")
    check("Belege: Mail-PDF hat Header", mail_pdf[:5], b"%PDF-")
    check("Belege: Mail-PDF hat Umlaut (WinAnsi)",
          b"Rechnungsbetrag: 24,90 EUR" in mail_pdf, True)
    check("Belege: Mail-PDF hat xref", b"startxref" in mail_pdf, True)
    long_pdf = mail_to_pdf_bytes("s", "x@y.z", "d", "Zeile\n" * 200)
    check("Belege: lange Mail wird mehrseitig",
          long_pdf.count(b"/Type /Page ") > 1, True)

    if shutil.which("pdftoppm"):
        pics = pdf_to_png_pages(mail_pdf, max_pages=2)
        check("Belege: pdftoppm liefert JPEG", len(pics) >= 1, True)
        if pics:
            check("Belege: JPEG-Signatur (SOI)", pics[0][1][:3], b"\xff\xd8\xff")
    else:
        print("SKIP  Belege: pdftoppm nicht vorhanden (Container-Test)")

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

The page requires a login (e-mail + password). On the first visit (no
credentials yet) the page offers to create the account; afterwards it is
stored only as a PBKDF2 hash in setup.auth. It can be replaced with
  python3 setup_server.py --set-login
or removed entirely (the page then shows the account creation again):
  python3 setup_server.py --reset-login
Server and mail account settings live in setup.ini next to this script
(hand-editable; the settings page manages the mail part). A successful
login creates a server-side session (HttpOnly cookie).
Failed attempts are rate limited (5 tries, then 15 minutes lockout).

Endpoints (JSON, session cookie unless noted):
  GET  /api/authmode       public: does an account exist?
  GET  /api/updatestatus   public by design: update progress (the setup
                           server restarts during an update, which drops
                           all sessions; the update journal has no secrets)
  POST /api/firstuser      first run only: create the account
  POST /api/login          e-mail + password -> session cookie
  POST /api/logout         invalidate the session
  GET  /api/state          configured? bridge running? token expiry?
  GET  /api/stats          booking counters/sums from state.db
  GET  /api/history        last bookings made by PaperLedger (state.db)
  POST /api/scan           optional /24 network scan for both services
  POST /api/check/paperless
  POST /api/correspondents  correspondents from Paperless (for the
                           per-correspondent category assignment)
  POST /api/check/ebk      returns accounts + expense sub-categories
  POST /api/save           write .env, enable+start bridge, health check
  POST /api/test           connection test incl. 0.01 EUR test booking
  POST /api/reveal         returns the WEBHOOK_TOKEN from the .env
  POST /api/log            the bridge's own service journal
                           (journalctl -u paperledger)
  POST /api/channel        set the update channel (main|nightly)
  GET  /api/mailconfig     mail account settings ([mail] in setup.ini;
                           passwords are never returned, only "set" flags)
  POST /api/mailconfig    save the [mail] section (empty password fields
                           keep the stored passwords)
  POST /api/mailtest       send a test mail to the login address and,
                           if configured, check the IMAP login/folder
  GET  /api/mailimport     mail import rules (needs the 'mailimport'
                           right) + mailbox readiness
  POST /api/mailimport     save the mail import rules (.env,
                           MAILIMPORT_*; restarts the bridge service)
  POST /api/mailimporttest analyse the last ~10 mails WITHOUT booking
                           (readonly, dry-run - no bookings, no flags)
  GET  /api/stats         booking statistics from state.db + free disk
                           space (needs the 'log' right)
  GET  /reset              public: password reset page (token via query)
  POST /api/pwreset-request  public: request a reset link by mail
                           (always answers ok - no account enumeration)
  POST /api/pwreset        public: set a new password with a valid token
                           (single-use, 30 min, invalidates all sessions)
  POST /api/totpstate      is 2FA enabled? + backup codes left (GET;
                           self-service)
  POST /api/totpstart      generate a secret (not yet active) + otpauth URI
  POST /api/totpverify     check the code and activate 2FA (or disable);
                           activation returns 10 one-time backup codes
                           (shown once, stored as hashes) - a backup code
                           works in place of the authenticator code at
                           login and for disabling 2FA (single-use)
  POST /api/accountself    change own e-mail and/or password (needs the
                           current password)
  GET  /api/accounts       list accounts (needs the 'accounts' right)
  POST /api/accounts       create an account with permissions
  POST /api/accountmod     change the permissions of an account
  POST /api/accountdel     delete an account (never your own, never
                           the last one)
  POST /api/updatecheck    installed vs. remote version (read-only)
  POST /api/switchmain     set channel to main + allow one downgrade
  POST /api/finish         completes the setup; the server keeps running
"""

import base64
import configparser
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import smtplib
import socket
import sqlite3
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import email.utils
import http.cookiejar
import urllib.parse
import urllib.request
import urllib.error
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

APP_DIR = os.environ.get("BRIDGE_APP_DIR", "/opt/paperledger")
LAST_SEEN_PATH = os.environ.get("BRIDGE_LAST_SEEN",
    os.path.join(APP_DIR, "last-seen-version"))
ENV_PATH = os.path.join(APP_DIR, ".env")
AUTH_PATH = os.path.join(APP_DIR, "setup.auth")
INI_PATH = os.path.join(APP_DIR, "setup.ini")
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
SESSIONS_PATH = os.path.join(APP_DIR, "sessions.json")


def sessions_load():
    """Laedt die Sessions von Platte (ein Update-Neustart des Setup-Servers
    soll niemanden ausloggen - der offene Tab laedt sich danach selbst neu
    und bleibt angemeldet). Abgelaufene Eintraege fallen weg."""
    try:
        with open(SESSIONS_PATH, "r", encoding="utf-8") as fh:
            raw = json.load(fh)
    except (OSError, ValueError):
        return
    now = time.time()
    with SESSIONS_LOCK:
        for tok, rec in (raw or {}).items():
            if (isinstance(rec, list) and len(rec) == 2 and
                    isinstance(rec[0], str) and isinstance(rec[1], (int, float)) and
                    rec[1] > now):
                SESSIONS[tok] = [norm_email(rec[0]), rec[1]]


def sessions_save_locked():
    """Schreibt die Sessions weg - nur mit gehaltenem SESSIONS_LOCK aufrufen."""
    try:
        tmp = SESSIONS_PATH + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(SESSIONS, fh)
        os.replace(tmp, SESSIONS_PATH)
        try:
            os.chmod(SESSIONS_PATH, 0o600)
        except OSError:
            pass
    except OSError as exc:
        LOG("Could not persist the sessions (%s)." % exc)
FAILED = {}
FAILED_LOCK = threading.Lock()
TLS_ON = False

# Password reset by mail: single-use tokens (30 min) plus a simple
# per-IP request throttle. The tokens live in memory only - a service
# restart invalidates them, which is acceptable for a reset link.
RESET_TOKENS = {}
RESET_TOKENS_LOCK = threading.Lock()
RESET_TTL = 1800
RESET_MAX = 5
RESET_WINDOW = 900
RESET_REQ = {}
RESET_REQ_LOCK = threading.Lock()
RESOLVED_PORT = None


def norm_email(email):
    return (email or "").strip().lower()


def hash_password(password, salt_hex, iterations=PBKDF2_ITERATIONS):
    return hashlib.pbkdf2_hmac("sha256", (password or "").encode("utf-8"),
                               bytes.fromhex(salt_hex), iterations).hex()


# ---- Accounts (multi-user, fine-grained permissions) ----
# setup.auth: {"accounts": [{email, salt, hash, iterations, totp_secret?,
#                            backup_codes? (SHA-256-Hashes der Einmal-Codes),
#                            perms: {services, mail, mailimport, updates,
#                                    accounts, log}}]}
# The legacy single-account format ({"email": ...}) is migrated on load
# with ALL permissions granted.

PERM_AREAS = ("services", "mail", "mailimport", "updates", "accounts", "log")


def all_perms():
    return {p: True for p in PERM_AREAS}


def load_accounts():
    try:
        with open(AUTH_PATH, "r", encoding="utf-8") as fh:
            d = json.load(fh)
    except (OSError, ValueError):
        return []
    if isinstance(d, dict) and isinstance(d.get("accounts"), list):
        out = [a for a in d["accounts"]
               if isinstance(a, dict) and a.get("email")
               and a.get("salt") and a.get("hash")]
        for a in out:
            p = a.get("perms")
            if isinstance(p, dict) and "mailimport" not in p:
                # Migration: das Recht 'mailimport' kam spaeter dazu.
                # Bestandsaccounts erhalten es mit dem Wert des Mail-Rechts
                # (Wer das Postfach verwalten darf, darf den Mail-Import
                # einrichten); explizit gesetzte Werte bleiben unberuehrt.
                p["mailimport"] = bool(p.get("mail"))
        return out
    if isinstance(d, dict) and d.get("email") and d.get("salt") and d.get("hash"):
        acct = {"email": d["email"], "salt": d["salt"], "hash": d["hash"],
                "perms": all_perms()}
        if d.get("iterations"):
            acct["iterations"] = d["iterations"]
        if d.get("totp_secret"):
            acct["totp_secret"] = d["totp_secret"]
        return [acct]
    return []


def find_account(email):
    e = norm_email(email)
    for a in load_accounts():
        if a.get("email") == e:
            return a
    return None


def save_accounts(accounts):
    with open(AUTH_PATH, "w", encoding="utf-8") as fh:
        json.dump({"accounts": accounts}, fh)
    os.chmod(AUTH_PATH, 0o600)


def account_save(a):
    """Inserts or replaces an account (matched by e-mail)."""
    accounts = load_accounts()
    out, found = [], False
    for x in accounts:
        if x.get("email") == a.get("email"):
            out.append(a)
            found = True
        else:
            out.append(x)
    if not found:
        out.append(a)
    save_accounts(out)


def write_auth(email, password):
    """Sets a fresh password (fresh salt) for an account. 2FA secret and
    permissions are kept; a NEW account (first run, console password
    change) gets all permissions."""
    a = find_account(email)
    if a is None:
        a = {"email": norm_email(email), "perms": all_perms()}
    a["salt"] = secrets.token_hex(16)
    a["hash"] = hash_password(password, a["salt"])
    a["iterations"] = PBKDF2_ITERATIONS
    account_save(a)


def check_login(email, password, totp=""):
    """Returns (account, backup_used) on success, (None, False) otherwise.
    Constant-time-ish; with a stored 2FA secret the one-time code is
    required as well - a backup code (single-use) works in its place."""
    a = find_account(email)
    if not a:
        time.sleep(0.5)
        return None, False
    calc = hash_password(password, a["salt"], int(a.get("iterations") or PBKDF2_ITERATIONS))
    ok = hmac.compare_digest(calc, a["hash"])
    backup_used = False
    if ok and a.get("totp_secret"):
        ok = totp_ok(a["totp_secret"], totp)
        if not ok:
            backup_used = backup_code_use(a, totp)
            ok = backup_used
    if not ok:
        time.sleep(0.2)
        return None, False
    return a, backup_used


# ---- 2FA (TOTP, RFC 6238) - stdlib only, no third-party code ----

TOTP_PENDING = {}           # session token -> [secret, expires]
TOTP_PENDING_LOCK = threading.Lock()
TOTP_PENDING_TTL = 600      # a started activation expires after 10 min


def totp_generate_secret():
    return base64.b32encode(secrets.token_bytes(20)).decode("ascii")


def totp_code(secret_b32, offset=0):
    """RFC 6238: HMAC-SHA1, 6 digits, 30-second step."""
    key = base64.b32decode(secret_b32, casefold=True)
    counter = int(time.time() // 30) + offset
    digest = hmac.new(key, counter.to_bytes(8, "big"), hashlib.sha1).digest()
    o = digest[-1] & 0x0F
    return "%06d" % ((struct.unpack(">I", digest[o:o + 4])[0] & 0x7FFFFFFF) % 1000000)


def totp_ok(secret_b32, code):
    """Checks the code for the current step and +/- 1 step of drift."""
    if not secret_b32 or not re.match(r"^[0-9]{6}$", code or ""):
        return False
    for off in (-1, 0, 1):
        if hmac.compare_digest(totp_code(secret_b32, off), code):
            return True
    return False


def totp_uri(secret_b32, email):
    return ("otpauth://totp/PaperLedger:%s?secret=%s&issuer=PaperLedger"
            "&algorithm=SHA1&digits=6&period=30"
            % (urllib.parse.quote(email), secret_b32))


# ---- 2FA-Backup-Codes (Einmal-Codes fuer den Verlust des Geraets) ----

BACKUP_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"   # ohne I, O, 0, 1


def backup_code_norm(code):
    """Eingabe normalisieren: Grossbuchstaben, Trenner/Leerzeichen raus."""
    return re.sub(r"[^A-Z2-9]", "", str(code or "").upper())


def backup_code_hash(code):
    return hashlib.sha256(code.encode("utf-8")).hexdigest()


def backup_codes_generate(count=10):
    """Einmal-Codes im Format XXXXX-XXXXX (nur sicher abtippbare Zeichen)."""
    out = []
    for _ in range(count):
        raw = "".join(secrets.choice(BACKUP_ALPHABET) for _ in range(10))
        out.append(raw[:5] + "-" + raw[5:])
    return out


def backup_code_check(a, code):
    """True, wenn die Eingabe einem gespeicherten Code entspricht
    (Vergleich gegen den Hash). Verbraucht ihn NICHT."""
    norm = backup_code_norm(code)
    if len(norm) < 8:
        return False
    for h in a.get("backup_codes") or []:
        if hmac.compare_digest(h, backup_code_hash(norm)):
            return True
    return False


def backup_code_use(a, code):
    """Prueft die Eingabe, entfernt den Treffer (einmalige Nutzung) und
    speichert den Account. Liefert True bei Treffer."""
    norm = backup_code_norm(code)
    if len(norm) < 8:
        return False
    codes = a.get("backup_codes") or []
    for i, h in enumerate(codes):
        if hmac.compare_digest(h, backup_code_hash(norm)):
            codes.pop(i)
            account_save(a)
            LOG("2FA backup code used (%s, %d left)"
                % (a["email"], len(codes)))
            return True
    return False


# ---------------------------------------------------------------------------
# QR code (byte mode, ECC M, versions 1-10) - pure stdlib encoder.
# Structure follows ISO/IEC 18004; verified module-by-module against
# the reference implementation (pip package "qrcode") - the reference
# is a local verification tool only, NOT part of the product.
# ---------------------------------------------------------------------------

QR_BLOCKS = {
    # version: [(anzahl_bloecke, datencodeworte, ecc_laenge), ...]
    1: [(1, 16, 10)],
    2: [(1, 28, 16)],
    3: [(1, 44, 26)],
    4: [(2, 32, 18)],
    5: [(2, 43, 24)],
    6: [(4, 27, 16)],
    7: [(4, 31, 18)],
    8: [(2, 38, 22), (2, 39, 22)],
    9: [(3, 36, 22), (2, 37, 22)],
    10: [(4, 43, 26), (1, 44, 26)],
}
QR_ALIGN = {
    1: [], 2: [6, 18], 3: [6, 22], 4: [6, 26], 5: [6, 30], 6: [6, 34],
    7: [6, 22, 38], 8: [6, 24, 42], 9: [6, 26, 46], 10: [6, 28, 50],
}

# ---- GF(256), Generatorpolynom 0x11d (QR-Standard) ----
GF_EXP = [0] * 512
GF_LOG = [0] * 256
_x = 1
for _i in range(255):
    GF_EXP[_i] = _x
    GF_LOG[_x] = _i
    _x <<= 1
    if _x & 0x100:
        _x ^= 0x11D
for _i in range(255, 512):
    GF_EXP[_i] = GF_EXP[_i - 255]


def gf_mul(a, b):
    if a == 0 or b == 0:
        return 0
    return GF_EXP[GF_LOG[a] + GF_LOG[b]]


def rs_generator(degree):
    """Generatorpolynom (fallende Koeffizienten, g[0] == 1)."""
    g = [1]
    for i in range(degree):
        a = GF_EXP[i]
        ng = [0] * (len(g) + 1)
        for j in range(len(g)):
            ng[j] ^= g[j]                 # x * g (hoehere Potenz)
            ng[j + 1] ^= gf_mul(g[j], a)  # a^i * g
        g = ng
    return g


def rs_ecc(data, degree):
    g = rs_generator(degree)
    res = list(data) + [0] * degree
    for i in range(len(data)):
        coef = res[i]
        if coef:
            for j in range(1, len(g)):
                res[i + j] ^= gf_mul(g[j], coef)
    return res[len(data):]


def _bitstream(data, version, dcount):
    """Modus 0100 (Byte), Laengenfeld, Daten, Terminator, Padbytes."""
    bits = []
    def add(val, n):
        for k in range(n - 1, -1, -1):
            bits.append((val >> k) & 1)
    add(4, 4)
    add(len(data), 8 if version <= 9 else 16)
    for b in data:
        add(b, 8)
    add(0, min(4, dcount * 8 - len(bits)))
    while len(bits) % 8:
        bits.append(0)
    out = bytearray()
    for i in range(0, len(bits), 8):
        v = 0
        for b in bits[i:i + 8]:
            v = (v << 1) | b
        out.append(v)
    pad = 0xEC
    while len(out) < dcount:
        out.append(pad)
        pad = 0x11 if pad == 0xEC else 0xEC
    return list(out)


def _codewords(data, version):
    blocks = []
    pos = 0
    for count, dlen, elen in QR_BLOCKS[version]:
        for _ in range(count):
            blocks.append((data[pos:pos + dlen], elen))
            pos += dlen
    assert pos == len(data), "Daten passen nicht in die Bloecke"
    maxlen = max(len(b[0]) for b in blocks)
    maxecc = max(b[1] for b in blocks)
    out = []
    for i in range(maxlen):
        for data_blk, _ in blocks:
            if i < len(data_blk):
                out.append(data_blk[i])
    eccs = [rs_ecc(d, e) for d, e in blocks]
    for i in range(maxecc):
        for e in eccs:
            if i < len(e):
                out.append(e[i])
    return out


def qr_build(text, mask=None):
    """Liefert (matrix, version, gewaehlte_maske). matrix: 0/1-Listen."""
    data = text.encode("utf-8")
    version = None
    for v in range(1, 11):
        dcount = sum(cnt * dlen for cnt, dlen, _ in QR_BLOCKS[v])
        need = 4 + (8 if v <= 9 else 16) + 8 * len(data)
        if need <= dcount * 8:
            version = v
            break
    if version is None:
        raise ValueError("text too long for QR versions 1-10 (max. ~210 bytes)")
    dcount = sum(cnt * dlen for cnt, dlen, _ in QR_BLOCKS[version])
    stream = _bitstream(data, version, dcount)
    codewords = _codewords(stream, version)
    size = 17 + 4 * version

    def fresh():
        m = [[None] * size for _ in range(size)]
        f = [[False] * size for _ in range(size)]
        return m, f

    def reserve_patterns(m, f):
        # Finder + Separatoren
        for (r0, c0) in ((0, 0), (0, size - 7), (size - 7, 0)):
            for dr in range(-1, 8):
                for dc in range(-1, 8):
                    r, c = r0 + dr, c0 + dc
                    if 0 <= r < size and 0 <= c < size:
                        dark = 0 <= dr <= 6 and 0 <= dc <= 6 and (
                            dr in (0, 6) or dc in (0, 6) or
                            (2 <= dr <= 4 and 2 <= dc <= 4))
                        m[r][c] = 1 if dark else 0
                        f[r][c] = True
        # Timing
        for i in range(size):
            if not f[6][i]:
                m[6][i] = 1 if i % 2 == 0 else 0
                f[6][i] = True
            if not f[i][6]:
                m[i][6] = 1 if i % 2 == 0 else 0
                f[i][6] = True
        # Alignment (ohne Ueberlappung mit Findern)
        for r in QR_ALIGN[version]:
            for c in QR_ALIGN[version]:
                if (r <= 8 and c <= 8) or (r <= 8 and c >= size - 9) or \
                   (r >= size - 9 and c <= 8):
                    continue
                for dr in range(-2, 3):
                    for dc in range(-2, 3):
                        m[r + dr][c + dc] = 1 if (abs(dr) == 2 or abs(dc) == 2
                                                  or (dr == 0 and dc == 0)) else 0
                        f[r + dr][c + dc] = True
        # Dunkelmodul
        m[size - 8][8] = 1
        f[size - 8][8] = True
        # Formatbereiche reservieren (inkl. (8,8) - dort sitzt Bit 7)
        for i in range(9):
            f[8][i] = True
            f[i][8] = True
        for i in range(8):
            f[8][size - 1 - i] = True
            f[size - 1 - i][8] = True

    def place_data(m, f):
        bits = []
        for cw in codewords:
            for k in range(7, -1, -1):
                bits.append((cw >> k) & 1)
        idx = 0
        col = size - 1
        up = True
        while col > 0:
            if col == 6:
                col -= 1
                continue
            rows = range(size - 1, -1, -1) if up else range(size)
            for r in rows:
                for dc in (0, -1):
                    c = col + dc
                    if not f[r][c]:
                        m[r][c] = bits[idx] if idx < len(bits) else 0
                        idx += 1
            col -= 2
            up = not up

    def format_bits(msk):
        d = (0 << 3) | msk            # ECC M = 00, dann Maske
        v = d << 10
        for i in range(4, -1, -1):
            if (v >> (i + 10)) & 1:
                v ^= 0x537 << i
        return ((d << 10) | v) ^ 0x5412

    def place_format(m, f, msk):
        fv = format_bits(msk)
        b = [(fv >> k) & 1 for k in range(14, -1, -1)]   # b[0]=MSB
        for i in range(6):
            m[8][i] = b[i]
            f[8][i] = True
        m[8][7] = b[6]
        m[8][8] = b[7]
        m[7][8] = b[8]
        for i in range(6):
            m[5 - i][8] = b[9 + i]
        for i in range(7):
            m[size - 1 - i][8] = b[i]
        for i in range(8):
            m[8][size - 8 + i] = b[7 + i]

    def place_version(m, f):
        if version < 7:
            return
        d = version << 12
        for i in range(5, -1, -1):
            if (d >> (i + 12)) & 1:
                d ^= 0x1F25 << i
        v = (version << 12) | (d & 0xFFF)
        vb = [(v >> k) & 1 for k in range(18)]   # LSB zuerst (wie die Platzierung)
        for i in range(18):
            r, c = i // 3, size - 11 + (i % 3)
            m[r][c] = vb[i]
            f[r][c] = True
            r2, c2 = size - 11 + (i % 3), i // 3
            m[r2][c2] = vb[i]
            f[r2][c2] = True

    MASKS = [
        lambda i, j: (i + j) % 2 == 0,
        lambda i, j: i % 2 == 0,
        lambda i, j: j % 3 == 0,
        lambda i, j: (i + j) % 3 == 0,
        lambda i, j: (i // 2 + j // 3) % 2 == 0,
        lambda i, j: (i * j) % 2 + (i * j) % 3 == 0,
        lambda i, j: ((i * j) % 2 + (i * j) % 3) % 2 == 0,
        lambda i, j: ((i * j) % 3 + (i + j) % 2) % 2 == 0,
    ]

    def penalty(m):
        score = 0
        cols = [[m[r][c] for r in range(size)] for c in range(size)]
        for grid in (m, cols):
            for row in grid:
                run = 1
                for i in range(1, len(row)):
                    if row[i] == row[i - 1]:
                        run += 1
                    else:
                        if run >= 5:
                            score += 3 + (run - 5)
                        run = 1
                if run >= 5:
                    score += 3 + (run - 5)
        for r in range(size - 1):
            for c in range(size - 1):
                v = m[r][c]
                if m[r][c + 1] == v and m[r + 1][c] == v and m[r + 1][c + 1] == v:
                    score += 3
        pat1 = [1, 0, 1, 1, 1, 0, 1, 0, 0, 0, 0]
        pat2 = [0, 0, 0, 0, 1, 0, 1, 1, 1, 0, 1]
        for grid in (m, cols):
            for row in grid:
                for i in range(len(row) - 10):
                    seg = row[i:i + 11]
                    if seg == pat1 or seg == pat2:
                        score += 40
        dark = sum(sum(r) for r in m)
        pct = dark * 100.0 / (size * size)
        prev = int(abs(pct - 50) / 5) * 10
        # ISO definiert k * 10 mit k = floor(|prozent-50| / 5), aber mit
        # Abrunden auf ganze 5%-Schritte - der Standard nutzt floor:
        score += prev
        return score

    best = None
    for msk in (range(8) if mask is None else [mask]):
        m, f = fresh()
        reserve_patterns(m, f)
        place_version(m, f)
        place_data(m, f)
        place_format(m, f, msk)
        fn = MASKS[msk]
        for r in range(size):
            for c in range(size):
                if not f[r][c] and fn(r, c):
                    m[r][c] = 1 - m[r][c]
        if mask is not None:
            return m, version, msk
        p = penalty(m)
        if best is None or p < best[0]:
            best = (p, m, msk)
    return best[1], version, best[2]


def qr_svg(text, border=4):
    """QR als SVG (weisser Rand, ein Pfad fuer die dunklen Module)."""
    m, version, msk = qr_build(text)
    size = len(m)
    total = size + 2 * border
    parts = []
    for r in range(size):
        for c in range(size):
            if m[r][c]:
                parts.append("M%d %dh1v1h-1z" % (c + border, r + border))
    return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" '
            'width="%d" height="%d" shape-rendering="crispEdges">'
            '<rect width="%d" height="%d" fill="#fff"/>'
            '<path d="%s"/></svg>'
            % (total, total, total * 4, total * 4, total, total, "".join(parts)))


def create_session(email):
    """Session token, gebunden an die Account-E-Mail."""
    tok = secrets.token_hex(32)
    now = time.time()
    with SESSIONS_LOCK:
        for k in [k for k, v in SESSIONS.items() if v[1] < now]:
            del SESSIONS[k]
        SESSIONS[tok] = [norm_email(email), now + SESSION_TTL]
        sessions_save_locked()
    return tok


def session_valid(tok):
    """Liefert die E-Mail der Session (oder None)."""
    with SESSIONS_LOCK:
        rec = SESSIONS.get(tok)
        if rec is not None and rec[1] > time.time():
            rec[1] = time.time() + SESSION_TTL
            return rec[0]
    return None


def drop_session(tok):
    with SESSIONS_LOCK:
        SESSIONS.pop(tok, None)
        sessions_save_locked()


def drop_sessions_of(email, keep=None):
    """Verwirft alle Sessions eines Accounts (bis auf ein Token)."""
    e = norm_email(email)
    with SESSIONS_LOCK:
        for k in [k for k, v in SESSIONS.items() if v[0] == e and k != keep]:
            del SESSIONS[k]
        sessions_save_locked()


def sessions_rename(old_email, new_email):
    """Zieht die Sessions auf eine neue E-Mail um (E-Mail-Aenderung)."""
    oe = norm_email(old_email)
    ne = norm_email(new_email)
    with SESSIONS_LOCK:
        for v in SESSIONS.values():
            if v[0] == oe:
                v[0] = ne
        sessions_save_locked()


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


# 2FA-Aktivierung/-Deaktivierung (/api/totpverify): gleiches Limit wie
# der Login (MAX_FAILS Versuche, dann LOCKOUT_SECONDS Sperre) - je
# Account, nicht je IP, denn der Endpunkt hinter einer Session liegt.
TOTP_FAIL = {}
TOTP_FAIL_LOCK = threading.Lock()


def totp_fail_left(email):
    with TOTP_FAIL_LOCK:
        rec = TOTP_FAIL.get(email)
        if rec and rec[1] > time.time():
            return int(rec[1] - time.time())
    return 0


def totp_fail_register(email):
    with TOTP_FAIL_LOCK:
        rec = TOTP_FAIL.get(email) or [0, 0.0]
        rec[0] += 1
        if rec[0] >= MAX_FAILS:
            rec = [0, time.time() + LOCKOUT_SECONDS]
        TOTP_FAIL[email] = rec


def totp_fail_reset(email):
    with TOTP_FAIL_LOCK:
        TOTP_FAIL.pop(email, None)


def reset_throttled(ip):
    """Max. RESET_MAX reset requests per IP and RESET_WINDOW seconds."""
    with RESET_REQ_LOCK:
        now = time.time()
        rec = RESET_REQ.get(ip)
        if not rec or rec[1] < now:
            RESET_REQ[ip] = [1, now + RESET_WINDOW]
            return False
        rec[0] += 1
        return rec[0] > RESET_MAX


def pwreset_token_create(email):
    tok = secrets.token_urlsafe(32)
    with RESET_TOKENS_LOCK:
        now = time.time()
        for k in [k for k, v in RESET_TOKENS.items() if v[1] < now]:
            del RESET_TOKENS[k]
        RESET_TOKENS[tok] = [email, now + RESET_TTL]
    return tok


def pwreset_token_pop(tok):
    """Consumes the token (single use); None if unknown or expired."""
    with RESET_TOKENS_LOCK:
        rec = RESET_TOKENS.pop(tok, None)
    if rec and rec[1] > time.time():
        return rec
    return None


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
    write_auth(email, password)
    print("Login credentials written to %s" % AUTH_PATH)
    return 0


def cmd_reset_login():
    """
    Console fallback for the password reset: removes ALL login accounts
    (passwords AND 2FA secrets live in setup.auth). The setup page shows
    the account creation on the next visit - the e-mail addresses of
    the removed accounts are printed here, because they have to be
    known. Who forgot the login e-mail as well is out of luck; without
    a mail channel there is no way to recover it.
    """
    accounts = load_accounts()
    if not accounts:
        print("No login account exists (%s missing) - nothing to do." % AUTH_PATH)
        return 1
    for a in accounts:
        print("Removing the login account '%s'." % a["email"])
    try:
        os.remove(AUTH_PATH)
    except OSError as exc:
        print("Could not remove %s: %s" % (AUTH_PATH, exc))
        return 1
    print("The setup page shows the account creation on the next visit.")
    print("Mail account settings and the saved configuration are kept.")
    return 0


def cmd_disable_2fa():
    """
    Console fallback for a lost authenticator: removes ONLY the 2FA
    secret of an account. The password stays untouched - the login
    works again without a one-time code afterwards. With multiple
    accounts, SETUP_EMAIL picks the account; with exactly one account
    with 2FA, that one is used.
    """
    accounts = [a for a in load_accounts() if a.get("totp_secret")]
    if not accounts:
        print("2FA is not enabled for any account - nothing to do.")
        return 1
    email = norm_email(os.environ.get("SETUP_EMAIL") or "")
    if email:
        target = find_account(email)
        if not target or not target.get("totp_secret"):
            print("No 2FA-enabled account '%s'." % email)
            return 1
    else:
        if len(accounts) != 1:
            print("Multiple accounts have 2FA enabled - set SETUP_EMAIL:")
            for a in accounts:
                print("  SETUP_EMAIL=%s python3 setup_server.py --disable-2fa"
                      % a["email"])
            return 1
        target = accounts[0]
    del target["totp_secret"]
    target.pop("backup_codes", None)
    account_save(target)
    print("2FA disabled for the login account '%s'." % target["email"])
    print("The login works with e-mail and password only again.")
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
    try:
        # Der Request-Aufbau liegt MIT im try: eine ungueltige URL
        # (z. B. leerer EBK_URL) wirft hier ValueError und darf den
        # Handler nicht abstuerzen lassen (Verbindung ohne Antwort,
        # im Browser 'NetworkError').
        r = urllib.request.Request(url, data=data, method=method, headers=h)
        ctx = None
        if urllib.parse.urlparse(url).scheme == "https":
            if relaxed:
                ctx = ssl._create_unverified_context()
            else:
                ctx = get_ctx()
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
    """
    Make 'name' resolve to 'ip' via /etc/hosts.
    Returns "ok" (already mapped to ip or entry added), "other:<ip>" (the
    name is already mapped to a DIFFERENT address - nothing changed) or
    "error" (hosts file not writable).
    """
    try:
        with open("/etc/hosts", "r", encoding="utf-8") as fh:
            lines = fh.read().splitlines()
        for line in lines:
            parts = line.split()
            if len(parts) >= 2 and name in parts[1:]:
                return "ok" if parts[0] == ip else "other:%s" % parts[0]
        with open("/etc/hosts", "a", encoding="utf-8") as fh:
            fh.write("%s %s\n" % (ip, name))
        return "ok"
    except OSError:
        return "error"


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
                status = add_hosts_entry(addr, chosen)
                if status == "ok":
                    new_netloc = chosen if p.port is None else "%s:%d" % (chosen, p.port)
                    url = urllib.parse.urlunparse((p.scheme, new_netloc, p.path,
                                                   p.params, p.query, p.fragment))
                    append_to_bundle(pem)
                    notes.append(
                        "Note: you entered an address whose certificate is only "
                        "valid for '%s'. The URL was therefore rewritten to "
                        "https://%s; inside this container that name resolves "
                        "to %s, so the connection still reaches the instance "
                        "you entered. If you run several instances with the "
                        "same certificate, use distinct hostnames instead."
                        % (chosen, chosen, addr))
                elif status.startswith("other:"):
                    other = status.split(":", 1)[1]
                    notes.append(
                        "Certificate is for '%s', but that name already resolves "
                        "to %s inside this container (probably another "
                        "instance). The URL was NOT rewritten; the address is "
                        "used exactly as entered. Fix: use a dedicated "
                        "hostname/DNS entry per instance or remove the old "
                        "entry from /etc/hosts." % (chosen, other))
                else:
                    notes.append("Could not add the /etc/hosts entry for %s." % chosen)
            else:
                notes.append("Certificate has no DNS SAN - TLS verification will fail.")
    except OSError as e:
        notes.append("Connection problem: %s" % e)
    return url, notes




def newest_update_backup_version():
    """Version aus dem neuesten Update-Backup (backup/YYYYMMDD-HHMMSS).
    Das update-Kommando legt vor jedem Update ein Backup der alten
    Version an - dort steht verlaesslich die Vorgaengerversion."""
    bdir = os.path.join(APP_DIR, "backup")
    try:
        entries = sorted(os.listdir(bdir), reverse=True)
    except OSError:
        return ""
    for e in entries:
        if not re.match(r"^\d{8}-\d{6}$", e):
            continue
        try:
            with open(os.path.join(bdir, e, "VERSION"),
                      "r", encoding="utf-8") as fh:
                v = fh.read().strip()
            if v:
                return v
        except OSError:
            continue
    return ""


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


def current_channel():
    """Aktiver Update-Kanal: .env, sonst die Reset-ueberlebende Datei
    'update-channel' (faellt nach dem Reset auf main zurueck)."""
    ch = env_read("UPDATE_CHANNEL")
    if ch not in ("main", "nightly"):
        try:
            with open(os.path.join(APP_DIR, "update-channel"), "r",
                      encoding="utf-8") as fh:
                ch = fh.read().strip()
        except OSError:
            ch = ""
    return ch if ch in ("main", "nightly") else "main"


def tag_name_read():
    """Basis-Tag fuer Buchungen: 'paperledger'. Der fruehere Standard
    'Paperless' (altes Ein-Tag-Schema) wird als Altlast migriert -
    jede Buchung erhaelt zusaetzlich den Quellen-Tag ('paperless'
    oder 'mail'); die Bruecke migriert identisch."""
    name = (env_read("EBK_TAG_NAME") or "").strip() or "paperledger"
    if name.lower() == "paperless":
        name = "paperledger"
    return name


def value_flat(value) -> bool:
    """True, wenn der Wert KEINE Zeilenumbrueche enthaelt. Die .env und
    die setup.ini sind KEY=VALUE-Zeilenformate: ein \\n im Wert wuerde
    eine zusaetzliche Zeile (in der .env sogar einen weiteren
    Schluessel) injizieren, den die Bruecke als Umgebungsvariable
    liest. Alle Schreibzugriffe der Einrichtungsseite pruefen das."""
    return "\n" not in str(value) and "\r" not in str(value)


def env_update(key, value):
    """Setzt einen einzelnen Schluessel in der .env (anhaengen oder
    ersetzen). Zeilenumbrueche im Wert werden abgewiesen (siehe
    value_flat) - der Aufrufer meldet 'could not write ...'."""
    if not value_flat(value):
        return False
    try:
        lines = []
        if os.path.exists(ENV_PATH):
            with open(ENV_PATH, "r", encoding="utf-8") as fh:
                lines = fh.read().splitlines()
        out, found = [], False
        for line in lines:
            if line.startswith(key + "="):
                out.append("%s=%s" % (key, value))
                found = True
            else:
                out.append(line)
        if not found:
            out.append("%s=%s" % (key, value))
        with open(ENV_PATH, "w", encoding="utf-8") as fh:
            fh.write("\n".join(out) + "\n")
        return True
    except OSError:
        return False


def ini_read(section, key, default=""):
    """Single value from setup.ini; missing file/section/key or an empty
    value falls back to the default (hand-editable settings file).
    interpolation=None: values (mail passwords!) may contain '%'."""
    try:
        cp = configparser.ConfigParser(interpolation=None)
        cp.read(INI_PATH, encoding="utf-8")
        if cp.has_section(section) and cp.has_option(section, key):
            v = (cp.get(section, key) or "").strip()
            if v:
                return v
    except (OSError, configparser.Error):
        pass
    return default


def mail_config():
    """
    Mail account settings from setup.ini, section [mail]. SMTP is used
    for sending (password reset mails). IMAP is configured now as well,
    but reserved for the later option to fetch invoices directly from
    the mailbox - nothing reads it yet. Per-protocol user/pass override
    the shared mailbox login; empty fields fall back to the shared ones.
    """
    shared_user = ini_read("mail", "mail_user")
    shared_pass = ini_read("mail", "mail_pass")
    return {
        "smtp_host": ini_read("mail", "smtp_host"),
        "smtp_port": ini_read("mail", "smtp_port", "587"),
        "smtp_tls": ini_read("mail", "smtp_tls", "starttls").lower(),
        "smtp_user": ini_read("mail", "smtp_user", shared_user),
        "smtp_pass": ini_read("mail", "smtp_pass", shared_pass),
        "imap_host": ini_read("mail", "imap_host"),
        "imap_port": ini_read("mail", "imap_port", "993"),
        "imap_tls": ini_read("mail", "imap_tls", "ssl").lower(),
        "imap_folder": ini_read("mail", "imap_folder", "INBOX"),
        "imap_user": ini_read("mail", "imap_user", shared_user),
        "imap_pass": ini_read("mail", "imap_pass", shared_pass),
        "mail_from": ini_read("mail", "mail_from", shared_user),
    }


TEST_MAIL_SUBJECT = "PaperLedger test mail"


def smtp_send(cfg, to_addr, subject, body):
    """Send a plain-text mail via the configured SMTP account (stdlib
    smtplib; ssl/starttls/none). Raises RuntimeError with a clear
    message when the account is not configured."""
    host = cfg["smtp_host"]
    if not host:
        raise RuntimeError("mail account not configured (smtp_host)")
    try:
        port = int(cfg["smtp_port"] or 587)
    except ValueError:
        port = 587
    mode = cfg["smtp_tls"] or "starttls"
    from_addr = cfg["mail_from"] or cfg["smtp_user"]
    if not from_addr:
        raise RuntimeError("mail account not configured (sender address)")
    # Date und Message-ID sind Pflicht (RFC 5322) - ohne sie sortieren
    # viele Provider die Mail still in den Spamordner oder verwerfen sie.
    domain = from_addr.split("@")[-1] if "@" in from_addr else "paperledger.local"
    msg = ("From: %s\r\nTo: %s\r\nSubject: %s\r\n"
           "Date: %s\r\nMessage-ID: %s\r\n"
           "MIME-Version: 1.0\r\n"
           "Content-Type: text/plain; charset=utf-8\r\n\r\n%s"
           % (from_addr, to_addr, subject,
              email.utils.formatdate(localtime=True),
              email.utils.make_msgid(domain=domain), body))
    if mode == "ssl":
        server = smtplib.SMTP_SSL(host, port, timeout=20)
    else:
        server = smtplib.SMTP(host, port, timeout=20)
    try:
        server.ehlo()
        if mode == "starttls":
            server.starttls()
            server.ehlo()
        if cfg["smtp_user"]:
            server.login(cfg["smtp_user"], cfg["smtp_pass"])
        server.sendmail(from_addr, [to_addr], msg.encode("utf-8"))
    finally:
        try:
            server.quit()
        except Exception:
            pass


MAIL_KEYS = ("smtp_host", "smtp_port", "smtp_tls", "smtp_user", "smtp_pass",
             "imap_host", "imap_port", "imap_tls", "imap_folder",
             "imap_user", "imap_pass", "mail_user", "mail_pass", "mail_from",
             "notify_to")


def mail_write(updates):
    """Writes keys into the [mail] section of setup.ini - line by line,
    surgically, so comments and the [server] section stay untouched
    (the file is hand-editable; the page manages only [mail]).
    Line breaks in a value are rejected (see value_flat): the ini is a
    KEY=VALUE line format, a \\n would inject an additional key."""
    for k, v in (updates or {}).items():
        if not value_flat(v):
            LOG("Rejected a line break in setup.ini key %s" % k)
            return False
    lines = []
    try:
        if os.path.exists(INI_PATH):
            with open(INI_PATH, "r", encoding="utf-8") as fh:
                lines = fh.read().splitlines()
    except OSError:
        lines = []
    start = end = None
    for i, line in enumerate(lines):
        s = line.strip()
        if s.startswith("["):
            if s.lower() == "[mail]":
                if start is None:
                    start = i
            elif start is not None and end is None:
                end = i
    if start is None:
        if lines and lines[-1].strip():
            lines.append("")
        lines.append("[mail]")
        start = len(lines) - 1
        end = len(lines)
    elif end is None:
        end = len(lines)
    body = lines[start + 1:end]
    for key, value in updates.items():
        pat = re.compile(r"^\s*%s\s*=" % re.escape(key))
        for j, line in enumerate(body):
            if pat.match(line):
                body[j] = "%s = %s" % (key, value)
                break
        else:
            body.append("%s = %s" % (key, value))
    lines = lines[:start + 1] + body + lines[end:]
    try:
        with open(INI_PATH, "w", encoding="utf-8") as fh:
            fh.write("\n".join(lines) + "\n")
        os.chmod(INI_PATH, 0o600)
        return True
    except OSError:
        return False


def do_mailconfig_get():
    """All [mail] values for the settings form - raw ini values, not the
    effective ones (empty user/pass visibly fall back to the shared
    mailbox login). Passwords are never returned, only "set" flags."""
    return {
        "smtp_host": ini_read("mail", "smtp_host"),
        "smtp_port": ini_read("mail", "smtp_port", "587"),
        "smtp_tls": ini_read("mail", "smtp_tls", "starttls"),
        "smtp_user": ini_read("mail", "smtp_user"),
        "imap_host": ini_read("mail", "imap_host"),
        "imap_port": ini_read("mail", "imap_port", "993"),
        "imap_tls": ini_read("mail", "imap_tls", "ssl"),
        "imap_folder": ini_read("mail", "imap_folder", "INBOX"),
        "imap_user": ini_read("mail", "imap_user"),
        "mail_user": ini_read("mail", "mail_user"),
        "mail_from": ini_read("mail", "mail_from"),
        "notify_to": ini_read("mail", "notify_to"),
        "mail_pass_set": bool(ini_read("mail", "mail_pass")),
        "smtp_pass_set": bool(ini_read("mail", "smtp_pass")),
        "imap_pass_set": bool(ini_read("mail", "imap_pass")),
        # Info-Mail (Protokoll): liegt in der .env, nicht in der setup.ini
        "dig_freq": env_read("DIGEST_FREQ") or "never",
        "dig_bookings": (env_read("DIGEST_BOOKINGS") or "false").lower()
                        in ("1", "true", "yes", "on"),
        "dig_stats": (env_read("DIGEST_STATS") or "false").lower()
                     in ("1", "true", "yes", "on"),
        "dig_updates": (env_read("DIGEST_UPDATES") or "false").lower()
                       in ("1", "true", "yes", "on"),
        "dig_log": (env_read("DIGEST_LOG") or "false").lower()
                   in ("1", "true", "yes", "on"),
    }


def do_mailconfig_post(payload):
    """Saves the [mail] section. Empty password fields keep the stored
    passwords; every other field is written exactly as submitted (empty
    removes the value - the ini default takes over again)."""
    updates = {}
    for key in MAIL_KEYS:
        if key not in payload:
            continue
        value = str(payload.get(key) or "").strip()
        if key in ("mail_pass", "smtp_pass", "imap_pass") and not value:
            continue
        if key.endswith("_port") and value and not (
                value.isdigit() and 1 <= int(value) <= 65535):
            return {"error": "invalid port for %s (1-65535)" % key}
        if key == "smtp_tls" and value not in ("", "starttls", "ssl", "none"):
            return {"error": "smtp_tls must be starttls, ssl or none"}
        if key == "imap_tls" and value not in ("", "ssl", "starttls", "none"):
            return {"error": "imap_tls must be ssl, starttls or none"}
        updates[key] = value
    # Info-Mail (Protokoll): DIGEST_* liegt in der .env (surgikal via
    # env_update), nicht in der setup.ini. Die Bruecke liest die .env
    # nur beim Start - bei einer Aenderung wird sie einmal neu gestartet.
    dig_changed = False
    dig_freq = str(payload.get("dig_freq") or "").strip().lower()
    if dig_freq:
        if dig_freq not in ("never", "daily", "weekly", "monthly"):
            return {"error": "dig_freq must be never, daily, weekly or monthly"}
        if dig_freq != (env_read("DIGEST_FREQ") or "never"):
            if not env_update("DIGEST_FREQ", dig_freq):
                return {"error": "could not write DIGEST_FREQ to the .env"}
            dig_changed = True
    for key, envkey in (("dig_bookings", "DIGEST_BOOKINGS"),
                        ("dig_stats", "DIGEST_STATS"),
                        ("dig_updates", "DIGEST_UPDATES"),
                        ("dig_log", "DIGEST_LOG")):
        if key in payload:
            new = "true" if payload.get(key) else "false"
            cur = "true" if ((env_read(envkey) or "false").lower()
                             in ("1", "true", "yes", "on")) else "false"
            if new != cur:
                if not env_update(envkey, new):
                    return {"error": "could not write %s to the .env" % envkey}
                dig_changed = True
    if dig_changed:
        LOG("Digest settings saved (freq=%s)" % (dig_freq or "(unchanged)"))
        systemctl("restart", BRIDGE_SERVICE)
    if not mail_write(updates):
        return {"error": "could not write setup.ini"}
    if updates:
        LOG("Mail account settings saved (%s)" % ", ".join(
            sorted(k for k in updates if not k.endswith("_pass"))))
    return do_mailconfig_get()


def do_digesttest(payload: dict = None):
    """Sendet die Info-Mail (Protokoll) sofort an notify_to - Test-Modus:
    der Zeitstempel der letzten Mail bleibt unberuehrt, der Zeitraum
    entspricht also genau dem, die naechste echte Mail enthielte.
    Die Baustein-Checkboxen der Mail-Seite kommen aus dem Request -
    der Setup-Server-Prozess sieht die gespeicherten DIGEST_*-
    Werte erst nach einem Dienst-Neustart, ungefiltert wuerde der
    Test also immer 'Kein Baustein aktiviert' mailen."""
    payload = payload or {}

    def flag(payload_key: str, env_key: str) -> bool:
        # Aktuelle Checkbox vom Bildschirm gewinnt; fehlt der Schluessel
        # (alte, noch offene/gecachte Seite nach einem Update), greift
        # die GESPEICHERTE Konfiguration (.env) statt 'aus'.
        if payload_key in payload:
            return bool(payload.get(payload_key))
        return (env_read(env_key) or "false").lower() \
            in ("1", "true", "yes", "on")

    flags = {
        "DIGEST_BOOKINGS": flag("bookings", "DIGEST_BOOKINGS"),
        "DIGEST_STATS": flag("stats", "DIGEST_STATS"),
        "DIGEST_UPDATES": flag("updates", "DIGEST_UPDATES"),
        "DIGEST_LOG": flag("log", "DIGEST_LOG"),
    }
    try:
        import paperledger as pl
        state = pl.State(os.path.join(APP_DIR,
                                     os.environ.get("STATE_DB") or "state.db"))
        r = pl.send_digest(state, test=True, flags=flags)
        if r.get("ok"):
            LOG("Digest test mail sent to %s" % r.get("to"))
        return r
    except Exception as exc:
        LOG("Digest test failed: %s" % exc)
        return {"error": str(exc)}


def do_mailtest(recipient):
    """Sends a test mail to the login address via SMTP and, if an IMAP
    host is configured, checks login and folder. IMAP is reserved for
    the later option to fetch invoices directly from the mailbox -
    checking it now catches typos while the user is looking at it."""
    cfg = mail_config()
    if not cfg["smtp_host"]:
        return {"error": "mail account not configured (smtp_host)"}
    if not recipient:
        return {"error": "no login account - unknown recipient"}
    res = {"smtp": "", "imap": ""}
    # SPF/DKIM-Hinweis: Absender-Domain ungleich SMTP-Konto-Domain ist
    # die haeufigste Ursache dafuer, dass die Mail zuverlaessig im Spam
    # landet (der Provider des Empfaengers sieht eine nicht passende
    # Absender-Domain ohne eigene Signatur).
    from_dom = (cfg["mail_from"] or "").split("@")[-1].lower()
    acct_dom = (cfg["smtp_user"] or "").split("@")[-1].lower()
    dom_warn = ""
    if cfg["mail_from"] and acct_dom and from_dom != acct_dom:
        dom_warn = (" WARNING: the sender address domain (%s) differs "
                    "from the SMTP account domain (%s) - providers "
                    "spam-filter or rewrite such mails (SPF/DKIM do "
                    "not match). Use an address of the SMTP account "
                    "itself as sender, or clear the sender field."
                    % (from_dom or "?", acct_dom or "?"))
    try:
        smtp_send(cfg, recipient, TEST_MAIL_SUBJECT,
                  "This is a test mail from your PaperLedger setup page.\n"
                  "If you can read this, the mail account works.")
        res["smtp"] = ("ok: test mail sent to %s "
                       "(SMTP puts no copy in the Sent folder - check the "
                       "recipient's inbox, if in doubt its spam folder)%s"
                       % (recipient, dom_warn))
        LOG("Mail test: test mail sent to %s%s" % (recipient, dom_warn))
    except Exception as exc:
        res["smtp"] = "failed: %s" % exc
        LOG("Mail test failed (SMTP): %s" % exc)
    if cfg["imap_host"]:
        try:
            import imaplib
            port = int(cfg["imap_port"] or 993)
            mode = cfg["imap_tls"] or "ssl"
            if mode == "ssl":
                im = imaplib.IMAP4_SSL(cfg["imap_host"], port, timeout=20)
            else:
                im = imaplib.IMAP4(cfg["imap_host"], port, timeout=20)
                if mode == "starttls":
                    im.starttls()
            try:
                im.login(cfg["imap_user"], cfg["imap_pass"])
                folder = cfg["imap_folder"] or "INBOX"
                typ, data = im.select(folder, readonly=True)
                if typ != "OK":
                    res["imap"] = "failed: folder '%s' not selectable" % folder
                else:
                    res["imap"] = "ok: login works, folder '%s' exists (%s mails)" % (
                        folder, (data[0] or b"0").decode("ascii", "replace"))
                    # Echter Zustelltest: die soeben versandte Testmail im
                    # Postfach suchen (nur treffend, wenn das konfigurierte
                    # Postfach auch der Empfaenger ist). Spamordner mit
                    # durchsuchen - dorthin sortiert der Provider sie gern.
                    for fold in (folder, "Junk", "Spam"):
                        try:
                            typ2, _ = im.select(fold, readonly=True)
                            if typ2 != "OK":
                                continue
                            found = False
                            for _ in range(2):        # Zustellung dauert oft ein paar Sekunden
                                typ3, data3 = im.search(None, "SUBJECT",
                                                        '"%s"' % TEST_MAIL_SUBJECT)
                                if typ3 == "OK" and (data3[0] or b"").split():
                                    found = True
                                    break
                                time.sleep(3)
                            if found:
                                res["imap"] += (" - test mail found in '%s' "
                                                "(delivery works)" % fold)
                                break
                            if fold != folder:
                                res["imap"] += (" - test mail NOT found "
                                                "(yet) - if the configured "
                                                "mailbox is the recipient, "
                                                "check its spam folder")
                        except imaplib.IMAP4.error:
                            continue
            finally:
                try:
                    im.logout()
                except Exception:
                    pass
        except Exception as exc:
            res["imap"] = "failed: %s" % exc
    else:
        res["imap"] = "skipped: no imap_host configured"
    res["ok"] = res["smtp"].startswith("ok")
    return res


# ---- Mail-Import (Phase 1: Mailtext-Direktbuchung) ----

def paperledger_defaults():
    """Standard-Betreff-Keywords des Mail-Imports (aus paperledger.py,
    damit beide Dateien dieselbe Liste nutzen)."""
    try:
        import paperledger as pl
        return pl.DEFAULT_SUBJECTS
    except ImportError:
        return ("rechnung", "invoice", "zahlung", "bestellung",
                "auftrag", "beleg", "abrechnung", "statement")


def mailimport_rules():
    """Aktuelle Mail-Import-Regeln aus der .env + Postfach-Status."""
    mc = mail_config()
    try:
        interval = int(env_read("MAILIMPORT_INTERVAL") or 300)
    except ValueError:
        interval = 300
    try:
        since_days = int(env_read("MAILIMPORT_SINCE_DAYS") or 7)
    except ValueError:
        since_days = 7
    subjects = [k.strip().lower() for k in (env_read("MAILIMPORT_SUBJECTS") or "").split(",")
                if k.strip()]
    if not subjects:
        subjects = list(paperledger_defaults())
    return {
        "enabled": (env_read("MAILIMPORT_ENABLED") or "").lower() in ("1", "true", "yes", "on"),
        "interval": interval,
        "blocked": env_read("MAILIMPORT_BLOCKED") or "",
        "subjects": ", ".join(subjects),
        "unseen_only": (env_read("MAILIMPORT_UNSEEN_ONLY") or "true").lower()
                       not in ("0", "false", "no", "off"),
        "mode": (env_read("MAILIMPORT_MODE") or "auto").strip().lower()
                if (env_read("MAILIMPORT_MODE") or "auto").strip().lower() in ("auto", "text", "pdf")
                else "auto",
        "since_days": since_days,
        "imap_ready": bool(mc.get("imap_host") and
                           (mc.get("imap_user") or mc.get("mail_user")) and
                           (mc.get("imap_pass") or mc.get("mail_pass"))),
        "folder": mc.get("imap_folder") or "INBOX",
    }


def do_mailimport_save(cfg):
    """Schreibt die Mail-Import-Regeln in die .env (surgikal via
    env_update) und startet den Brueckendienst neu. Fehlende Keys
    (z. B. nur der Aktiv-Schalter aus der Dienst-Auswahl) lassen
    die gespeicherten Regeln unveraendert."""
    if cfg.get("enabled") is None:
        cfg["enabled"] = (env_read("MAILIMPORT_ENABLED") or "false").lower() \
            in ("1", "true", "yes", "on")
    if cfg.get("interval") is None:
        cfg["interval"] = env_read("MAILIMPORT_INTERVAL") or 300
    if cfg.get("since_days") is None:
        cfg["since_days"] = env_read("MAILIMPORT_SINCE_DAYS") or 7
    if cfg.get("blocked") is None:
        cfg["blocked"] = env_read("MAILIMPORT_BLOCKED") or ""
    if cfg.get("subjects") is None:
        cfg["subjects"] = env_read("MAILIMPORT_SUBJECTS") or ""
    if cfg.get("unseen_only") is None:
        cfg["unseen_only"] = (env_read("MAILIMPORT_UNSEEN_ONLY")
                              or "true").lower() in ("1", "true", "yes", "on")
    if cfg.get("mode") is None:
        cfg["mode"] = env_read("MAILIMPORT_MODE") or "auto"
    try:
        interval = max(60, int(cfg.get("interval") or 300))
    except (TypeError, ValueError):
        return {"ok": False, "error": "interval must be a number (min 60 seconds)"}
    try:
        since_days = max(1, int(cfg.get("since_days") or 7))
    except (TypeError, ValueError):
        return {"ok": False, "error": "since_days must be a number (min 1)"}
    blocked = ", ".join(s.strip() for s in str(cfg.get("blocked") or "").split(",")
                        if s.strip())
    subjects = ", ".join(k.strip() for k in str(cfg.get("subjects") or "").split(",")
                        if k.strip())
    mode = str(cfg.get("mode") or "auto").strip().lower()
    if mode not in ("auto", "text", "pdf"):
        return {"ok": False, "error": "mode must be 'auto', 'text' or 'pdf'"}
    updates = (
        ("MAILIMPORT_ENABLED", "true" if cfg.get("enabled") else "false"),
        ("MAILIMPORT_INTERVAL", str(interval)),
        ("MAILIMPORT_BLOCKED", blocked),
        ("MAILIMPORT_SUBJECTS", subjects),
        ("MAILIMPORT_UNSEEN_ONLY",
         "true" if cfg.get("unseen_only", True) else "false"),
        ("MAILIMPORT_MODE", mode),
        ("MAILIMPORT_SINCE_DAYS", str(since_days)),
    )
    for key, value in updates:
        if not env_update(key, value):
            return {"ok": False, "error": "could not write %s to the .env" % key}
    systemctl("restart", BRIDGE_SERVICE)
    LOG("Mail import rules saved from the setup page")
    return {"ok": True}


def _mailimport_cfg():
    """Config-Objekt der Bruecke OHNE os.environ-Zauber: die Mail-Regeln
    und Buchungs-Attribute kommen aus der .env. Wird vom Analyse-Test
    verwendet; muss alle Attribute tragen, die process_mail anfasst
    (frueher fehlte max_booking_cents -> AttributeError im Test)."""
    import paperledger as pl
    cfg = pl.Config.__new__(pl.Config)      # ohne Pflicht-ENV aufbauen
    cfg.strict_amount = (env_read("AMOUNT_STRICT") or "true").lower() != "false"
    cfg.ebk_timezone = env_read("EBK_TIMEZONE") or "Europe/Berlin"
    cfg.ebk_account_id = env_read("EBK_ACCOUNT_ID") or ""
    cfg.booking_target = (env_read("BOOKING_TARGET") or "ebk").strip().lower()
    cfg.sparky_account_id = env_read("SPARKY_ACCOUNT_ID") or ""
    cfg.sparky_account_name = env_read("SPARKY_ACCOUNT_NAME") or ""
    cfg.default_category = (env_read("EBK_DEFAULT_CATEGORY") or "").strip()
    cfg.sparky_default_category = (env_read("SPARKY_DEFAULT_CATEGORY")
                                   or cfg.default_category or "").strip()
    cfg.tag_name = tag_name_read()
    cfg.category_map = pl.Config._parse_category_map(env_read("CATEGORY_MAP") or "[]")
    cfg.dry_run = True
    try:
        cfg.max_booking_eur = float(
            (env_read("MAX_BOOKING_EUR") or "0").strip().replace(",", "."))
    except ValueError:
        cfg.max_booking_eur = 0.0
    cfg.max_booking_cents = int(round(cfg.max_booking_eur * 100))
    # Buchungsbelege (Bilder an ezBookkeeping-Buchungen). Wirkt nur mit
    # https-EBK-URL - das prueft die Bruecke zur Laufzeit selbst.
    cfg.ebk_attachments = (
        (env_read("EBK_ATTACHMENTS") or "false").lower()
        in ("1", "true", "yes", "on"))
    # Paperless-ngx an/aus: steuert den Auto-Modus des Mail-Imports
    # (aktiv: PDF -> Paperless-Upload; inaktiv: PDF direkt verarbeiten).
    cfg.paperless_enabled = (env_read("PAPERLESS_ENABLED")
                             or "true").lower() not in ("0", "false", "no", "off")
    return cfg


def do_mailimport_test(limit=10):
    """Analysiert die letzten Mails OHNE zu buchen, ohne Seen-Flags
    zu setzen (readonly). Nutzt die Bruecken-Logik aus paperledger.py;
    der Trockenlauf greift bewusst nicht auf ezBookkeeping zu."""
    try:
        import paperledger as pl
    except ImportError:
        return {"error": "paperledger.py not found next to setup_server.py"}
    cfg = _mailimport_cfg()
    try:
        return pl.mail_run_once(cfg, None, None, mark_seen=False, dry=True,
                                readonly=True, limit=limit)
    except Exception as exc:
        return {"error": str(exc)}


def do_mailimport_force():
    """Test-Button (Nightly): verarbeitet ALLE Mails im Postfach erneut -
    ohne Dubletten-Sperre, mit echter Buchung (bewusst Doppelte). Der Lauf
    passiert im Brueckendienst, der die echte Konfiguration inklusive
    Buchungs-Zugriff haelt; hier wird nur der interne Aufruf gereicht."""
    token = env_read("WEBHOOK_TOKEN") or ""
    if not token:
        return {"error": "no webhook token configured"}
    st, body = call_api(
        "POST", "http://127.0.0.1:%d/internal/mailforce" % BRIDGE_PORT,
        headers={"X-Webhook-Token": token}, payload={}, timeout=600)
    if st == 0:
        return {"error": "bridge service not reachable (is it running?): %s"
                % body.get("error", body)}
    if st != 200:
        return {"error": body.get("error") or ("HTTP %s" % st)}
    return body


def do_stats():
    """Kennzahlen fuer die Protokoll-Karte: Buchungszahlen/-summen aus
    der state.db plus freier Speicherplatz im App-Verzeichnis."""
    stats = {"bookings": 0, "mail_bookings": 0, "total_cents": 0, "last": ""}
    try:
        import paperledger as pl
        st = pl.State(os.path.join(APP_DIR, env_read("STATE_DB") or "state.db"))
        stats = st.stats()
        st.conn.close()
    except Exception as exc:
        LOG("Stats: state.db not readable (%s)" % exc)
    disk_free_gb = None
    try:
        du = shutil.disk_usage(APP_DIR)
        disk_free_gb = round(du.free / (1024 ** 3), 1)
    except OSError:
        pass
    return {"stats": stats, "disk_free_gb": disk_free_gb,
            "max_booking_eur": (env_read("MAX_BOOKING_EUR") or "0").strip() or "0"}


BACKUP_DIR = os.path.join(APP_DIR, "backups")
# Dateien, die ein Backup enthaelt (alles, was keine Anwendungsdaten
# sind - Code/VERSION sichert der update-Befehl selbst)
BACKUP_FILES = (".env", "setup.ini", "setup.auth", "state.db", "sessions.json")


def _backup_safe_name(name):
    """Nur einfache Dateinamen ohne Pfadbestandteile zulassen."""
    name = str(name or "").strip()
    if not name or name in (".", "..") or not re.match(r"^[A-Za-z0-9._-]+$", name):
        return ""
    return name


def _backup_create():
    """Legt ein tar.gz-Backup der Anwendungsdaten an; Rueckgabe: Dateiname."""
    import tarfile
    os.makedirs(BACKUP_DIR, exist_ok=True)
    try:
        os.chmod(BACKUP_DIR, 0o700)
    except OSError:
        pass
    stamp = time.strftime("%Y%m%d-%H%M%S")
    fname = "backup-%s.tar.gz" % stamp
    n = 0
    while os.path.exists(os.path.join(BACKUP_DIR, fname)):
        n += 1
        fname = "backup-%s-%d.tar.gz" % (stamp, n)
    path = os.path.join(BACKUP_DIR, fname)
    with tarfile.open(path, "w:gz") as tar:
        for fn in BACKUP_FILES:
            p = os.path.join(APP_DIR, fn)
            if os.path.exists(p):
                tar.add(p, arcname=fn)
    os.chmod(path, 0o600)
    LOG("Backup angelegt: %s" % fname)
    return fname


def _backup_list(limit=10):
    """Die letzten Backups, neueste zuerst (Sortierung nach Aenderungszeit,
    damit umbenannte Backups ihre Position behalten). 'created' wird in der
    konfigurierten Zeitzone formatiert (EBK_TIMEZONE, wie beim Auto-Update-
    Timer): Debian-LXC laufen standardmaessig auf UTC, der Nutzer sieht
    sonst eine um Stunden verschobene Zeit."""
    zone = None
    try:
        from zoneinfo import ZoneInfo
        zone = ZoneInfo(env_read("EBK_TIMEZONE") or "Europe/Berlin")
    except Exception:
        zone = None
    out = []
    try:
        names = [n for n in os.listdir(BACKUP_DIR) if n.endswith(".tar.gz")]
    except OSError:
        return out
    entries = []
    for n in names:
        try:
            st = os.stat(os.path.join(BACKUP_DIR, n))
            entries.append((st.st_mtime, n, st.st_size))
        except OSError:
            continue
    entries.sort(reverse=True)
    for mt, n, sz in entries[:max(1, limit)]:
        if zone is not None:
            from datetime import datetime
            created = datetime.fromtimestamp(mt, zone).strftime("%Y-%m-%d %H:%M")
        else:
            created = time.strftime("%Y-%m-%d %H:%M", time.localtime(mt))
        out.append({"name": n,
                    "created": created,
                    "size": sz})
    return out


def ini_drop_section(section):
    """Entfernt einen Abschnitt aus setup.ini (chirurgisch, Zeile fuer
    Zeile - Kommentare und alle anderen Abschnitte bleiben unberuehrt;
    [server] muss z.B. erhalten bleiben, sonst startet der Server nicht
    mehr auf seinem Port). Liefert True, wenn etwas entfernt wurde."""
    try:
        with open(INI_PATH, "r", encoding="utf-8") as fh:
            lines = fh.read().splitlines()
    except OSError:
        return False
    out, in_sec, removed = [], False, False
    for ln in lines:
        s = ln.strip()
        if s.startswith("["):
            in_sec = (s.lower() == "[" + section.lower() + "]")
            if in_sec:
                removed = True
                continue
        if in_sec:
            continue
        out.append(ln)
    if not removed:
        return False
    try:
        with open(INI_PATH, "w", encoding="utf-8") as fh:
            fh.write("\n".join(out) + "\n")
        os.chmod(INI_PATH, 0o600)
    except OSError as exc:
        LOG("Could not remove the [%s] section: %s" % (section, exc))
        return False
    return True


def do_reset(payload=None):
    """Setzt die Dienst-Konfiguration zurueck (Reset-Knopf auf der
    Einstellungsseite): die .env wird geloescht und die Bruecke
    gestoppt - die Seite zeigt danach wieder die Ersteinrichtung.
    Standardmaessig bleiben: Accounts (setup.auth), Mail-Konto
    (setup.ini), Backups, Buchungsverlauf (state.db, damit keine
    Doppelbuchungen entstehen) und der Auto-Update-Timer. Jedes davon
    ist per Opt-In zusaetzlich loeschbar (payload: mail, history,
    backups, autoupdate)."""
    payload = payload or {}
    details = []
    state_db = os.path.join(APP_DIR, env_read("STATE_DB") or "state.db")
    if payload.get("autoupdate"):
        systemctl("stop", "paperledger-autoupdate.timer")
        if systemctl("disable", "paperledger-autoupdate.timer"):
            details.append("auto-update timer")
    try:
        systemctl("stop", BRIDGE_SERVICE)
        systemctl("disable", BRIDGE_SERVICE)
    except Exception:
        pass
    try:
        if os.path.exists(ENV_PATH):
            os.remove(ENV_PATH)
    except OSError as exc:
        return {"error": "could not remove the configuration (.env): %s" % exc}
    if payload.get("mail") and ini_drop_section("mail"):
        details.append("mail account")
    if payload.get("history"):
        try:
            if os.path.exists(state_db):
                os.remove(state_db)
            details.append("booking history")
        except OSError as exc:
            return {"error": "could not remove the booking history: %s" % exc}
    if payload.get("backups"):
        try:
            if os.path.isdir(BACKUP_DIR):
                shutil.rmtree(BACKUP_DIR)
            details.append("backups")
        except OSError as exc:
            return {"error": "could not remove the backups: %s" % exc}
    LOG("Configuration reset: bridge stopped, .env removed%s - "
        "the setup page shows the first-run wizard again."
        % (("; additionally removed: " + ", ".join(details)) if details else ""))
    return {"ok": True, "removed": details}


def do_backup(payload):
    """
    Backup-Verwaltung der Anwendungsdaten (.env, setup.ini, setup.auth,
    state.db) als tar.gz im Container. Aktionen: create, restore,
    rename, delete. Vor jeder Wiederherstellung wird automatisch ein
    Sicherheits-Backup des aktuellen Zustands angelegt; die Dateien
    enthaelten Geheimnisse (Token, Passwort-Hashes, Mail-Zugang) und
    bleiben daher mit 0600 im Container.
    """
    action = str(payload.get("action") or "").strip().lower()
    if action == "create":
        fname = _backup_create()
        return {"ok": True, "created": fname, "backups": _backup_list()}
    if action == "restore":
        fname = _backup_safe_name(payload.get("name"))
        if not fname:
            return {"ok": False, "error": "invalid backup name"}
        path = os.path.join(BACKUP_DIR, fname)
        if not os.path.isfile(path):
            return {"ok": False, "error": "backup not found"}
        import tarfile
        # Sicherheits-Backup des IST-Zustands, damit die Wiederherstellung
        # selbst rueckgaengig gemacht werden kann
        safety = _backup_create()
        # state.db ist von der laufenden Bruecke geoeffnet - erst stoppen,
        # dann entpacken, dann wieder starten
        systemctl("stop", BRIDGE_SERVICE)
        restored = []
        try:
            with tarfile.open(path, "r:gz") as tar:
                for member in tar.getmembers():
                    if member.name not in BACKUP_FILES:
                        continue
                    src = tar.extractfile(member)
                    if src is None:
                        continue
                    with open(os.path.join(APP_DIR, member.name), "wb") as fh:
                        shutil.copyfileobj(src, fh)
                    restored.append(member.name)
            for fn in (".env", "setup.ini", "setup.auth"):
                p = os.path.join(APP_DIR, fn)
                if os.path.exists(p):
                    try:
                        os.chmod(p, 0o600)
                    except OSError:
                        pass
        finally:
            systemctl("start", BRIDGE_SERVICE)
        LOG("Backup wiederhergestellt: %s (Sicherheits-Backup: %s)"
            % (fname, safety))
        return {"ok": True, "restored": fname, "safety": safety,
                "files": restored, "backups": _backup_list()}
    if action == "rename":
        fname = _backup_safe_name(payload.get("name"))
        new_name = _backup_safe_name(payload.get("new_name"))
        if not fname or not new_name:
            return {"ok": False, "error": "invalid backup name"}
        if not new_name.endswith(".tar.gz"):
            new_name += ".tar.gz"
        src = os.path.join(BACKUP_DIR, fname)
        dst = os.path.join(BACKUP_DIR, new_name)
        if not os.path.isfile(src):
            return {"ok": False, "error": "backup not found"}
        if os.path.exists(dst):
            return {"ok": False, "error": "a backup with that name already exists"}
        os.rename(src, dst)
        LOG("Backup umbenannt: %s -> %s" % (fname, new_name))
        return {"ok": True, "renamed": new_name, "backups": _backup_list()}
    if action == "delete":
        fname = _backup_safe_name(payload.get("name"))
        if not fname:
            return {"ok": False, "error": "invalid backup name"}
        path = os.path.join(BACKUP_DIR, fname)
        if not os.path.isfile(path):
            return {"ok": False, "error": "backup not found"}
        os.remove(path)
        LOG("Backup geloescht: %s" % fname)
        return {"ok": True, "deleted": fname, "backups": _backup_list()}
    return {"ok": False, "error": "unknown action"}


def do_history(limit=50):
    """Verlauf: die letzten eigenen Buchungen (Dokumente + Mails) aus der
    state.db - ausschliesslich PaperLedger-Vorgaenge, keine Daten aus
    den angebundenen Diensten."""
    items = []
    try:
        import paperledger as pl
        st = pl.State(os.path.join(APP_DIR, env_read("STATE_DB") or "state.db"))
        items = st.recent(max(1, min(int(limit), 200)))
        st.conn.close()
    except Exception as exc:
        LOG("History: state.db not readable (%s)" % exc)
    return {"items": items}


def app_version():
    """Version from the VERSION file next to this script (written by the
    installer and refreshed by the update command); '0.0.0' if missing."""
    try:
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                              "VERSION"), "r", encoding="utf-8") as fh:
            v = fh.read().strip()
        if re.match(r"^\d+\.\d+\.\d+[a-z]*$", v):
            return v
    except OSError:
        pass
    return "0.0.0"


def version_key(v):
    """Sortierbarer Schluessel fuer Versionen mit Buchstaben-Suffix im
    Spreadsheet-Schema: 0.0.9 < 0.0.9a < ... < 0.0.9z < 0.0.9aa <
    0.0.9ab < ... (mehrbuchstabige Suffixe zaehlen wie Spalten:
    'z' = 26, 'aa' = 27, 'ab' = 28)."""
    m = re.match(r"^(\d+)\.(\d+)\.(\d+)([a-z]*)$", v or "")
    if not m:
        return None
    n = 0
    for ch in m.group(4):
        n = n * 26 + (ord(ch) - 96)
    return (int(m.group(1)), int(m.group(2)), int(m.group(3)), n)


def do_updatecheck(lang="en"):
    """
    Update check (read-only): installed version vs. the VERSION file of
    the configured update channel on GitHub. On nightly, main is checked
    as well and the newer one wins - exactly like the update command.
    Nothing is installed here. The changelog excerpt comes in the page
    language: CHANGELOG_DE.md for German, CHANGELOG.md (the canonical
    file) otherwise.
    """
    out = {"ok": False, "installed": app_version(),
           "channel": current_channel(),
           "remote": "", "remote_channel": "", "update_available": None,
           "note": ""}
    tok = ""
    try:
        with open("/root/.paperledger_github_token", "r", encoding="utf-8") as fh:
            tok = fh.read().strip()
    except OSError:
        pass

    def fetch(branch, fname="VERSION"):
        # Via GitHub-Contents-API: der raw-Host wird von manchen
        # DNS-Filtern gedrosselt oder geblockt.
        url = ("https://api.github.com/repos/Athanasie/paperledger/"
               "contents/%s?ref=%s" % (fname, branch))
        req = urllib.request.Request(url)
        req.add_header("Accept", "application/vnd.github.raw")
        if tok:
            req.add_header("Authorization", "Bearer " + tok)
        with urllib.request.urlopen(req, timeout=15) as resp:
            return resp.read().decode("utf-8", "replace").strip()

    orig_getaddrinfo = socket.getaddrinfo

    def _ipv4_first(*a, **k):
        res = orig_getaddrinfo(*a, **k)
        res.sort(key=lambda x: 0 if x[0] == socket.AF_INET else 1)
        return res

    socket.getaddrinfo = _ipv4_first
    try:
        try:
            remote = fetch(out["channel"])
        except urllib.error.HTTPError as e:
            if e.code in (403, 404):
                out["error"] = ("GitHub returned HTTP %s - if the repository is"
                                " private, store a read-only token in"
                                " /root/.paperledger_github_token") % e.code
            else:
                out["error"] = "GitHub returned HTTP %s" % e.code
            return out
        except Exception as e:
            out["error"] = "could not reach GitHub: %s" % e
            return out
        out["remote"] = remote
        out["remote_channel"] = out["channel"]
        if out["channel"] == "nightly":
            try:
                main_v = fetch("main")
            except Exception:
                main_v = ""
            km, kr = version_key(main_v), version_key(remote)
            if main_v and (kr is None or (km is not None and km > kr)):
                out["remote"] = main_v
                out["remote_channel"] = "main"
                out["note"] = ("nightly is behind main - the update command"
                               " would use main as well.")
    finally:
        socket.getaddrinfo = orig_getaddrinfo
    ki, kr = version_key(out["installed"]), version_key(out["remote"])
    if ki is not None and kr is not None:
        out["update_available"] = kr > ki
    else:
        out["update_available"] = out["remote"] not in ("", out["installed"])
    # Changelog in der Seitensprache: "changelog" enthaelt alle Abschnitte
    # NEUER als die installierte Version (das, was das Update mitbringt -
    # nur bei verfuegbarem Update gefuellt), "latest" ist der neueste
    # Abschnitt MIT Inhalt (die letzten Aenderungen, immer).
    fname = "CHANGELOG_DE.md" if lang == "de" else "CHANGELOG.md"
    out["changelog"] = ""
    out["latest"] = ""
    try:
        cl = fetch(out["remote_channel"], fname).splitlines()
        base = out["installed"].rstrip("abcdefghijklmnopqrstuvwxyz")
        heads = [i for i, ln in enumerate(cl) if ln.startswith("## [")]
        start = heads[0] if heads else 0
        cut = None
        for i in heads:
            ln = cl[i]
            if "]" in ln and ln[4:ln.index("]")].strip() == base:
                cut = i
                break
        # Auszug OHNE Datei-Kopf/Vortext: erst ab der ersten
        # Abschnitts-Überschrift. Leere Abschnitte (z. B. [Unreleased]
        # direkt nach einem Release) werden uebersprungen.
        if out["update_available"]:
            if cut is not None:
                bounds = [h for h in heads if start <= h < cut] + [cut]
                sections = []
                for a, b in zip(bounds, bounds[1:]):
                    body = "\n".join(cl[a + 1:b]).strip()
                    if body:
                        sections.append(cl[a] + "\n" + body)
                out["changelog"] = "\n\n".join(sections)
            else:
                out["changelog"] = "\n".join(cl[start:start + 150]).strip()
        # Letzte Aenderungen: der neueste Abschnitt MIT Inhalt. Direkt
        # nach einem Release ist [Unreleased] noch leer - dann den
        # neuesten Release-Abschnitt zeigen statt einer leeren Überschrift.
        first_end = heads[1] if len(heads) > 1 else min(len(cl), start + 80)
        latest_start, latest_end = start, first_end
        if "\n".join(cl[start + 1:first_end]).strip() == "" and len(heads) > 2:
            latest_start, latest_end = heads[1], heads[2]
        out["latest"] = "\n".join(cl[latest_start:latest_end]).strip()
    except Exception:
        pass
    out["ok"] = True
    return out


UPDATE_UNIT = "paperledger-update"
AUTOUPDATE_UNIT = "paperledger-autoupdate"
UPDATE_CMD = "/usr/local/bin/update"


def do_updatestart(nightly_confirmed):
    """
    Starts the update command as a TRANSIENT systemd unit (paperledger-update)
    via systemd-run. It must NOT run as a child process of the setup server:
    the update restarts the setup service, and systemd kills every remaining
    process in the stopped unit's cgroup - a child would die halfway through
    the run. The transient unit is independent; its journal output is polled
    by /api/updatestatus. On the nightly channel an explicit confirmation
    (checkbox on the page) is required.
    """
    if not os.path.exists(UPDATE_CMD):
        return {"ok": False,
                "error": "update command not found (%s)" % UPDATE_CMD}
    try:
        act = subprocess.run(["systemctl", "is-active", UPDATE_UNIT],
                             capture_output=True, text=True, timeout=10)
        if (act.stdout or "").strip() == "active":
            return {"ok": False, "error": "an update is already running"}
    except Exception as e:
        return {"ok": False, "error": "systemctl not usable: %s" % e}
    channel = current_channel()
    if channel == "nightly" and not nightly_confirmed:
        return {"ok": False,
                "error": "nightly channel selected - confirmation required"}
    # Reste einer frueheren transienten Unit aufraeumen (sollte nach --collect
    # nicht noetig sein, schadet aber auch nicht)
    subprocess.run(["systemctl", "stop", UPDATE_UNIT], capture_output=True)
    try:
        r = subprocess.run(
            ["systemd-run", "--collect", "--unit=%s" % UPDATE_UNIT,
             "--description=paperledger update", UPDATE_CMD],
            capture_output=True, text=True, timeout=30)
    except FileNotFoundError:
        return {"ok": False,
                "error": "systemd-run not found - start the update in the"
                         " container console instead"}
    if r.returncode != 0:
        return {"ok": False,
                 "error": "could not start the update: %s" % (r.stderr or "").strip()}
    LOG("Update started from the setup page (channel: %s)" % channel)
    return {"ok": True}


def do_updatestatus():
    """
    Read-only status of a running or finished update run: is the transient
    unit active, the last journal lines and the currently installed
    version. Public endpoint (see do_GET).
    """
    running = False
    try:
        act = subprocess.run(["systemctl", "is-active", UPDATE_UNIT],
                             capture_output=True, text=True, timeout=10)
        running = (act.stdout or "").strip() == "active"
    except Exception:
        pass
    lines = []
    try:
        j = subprocess.run(
            ["journalctl", "-u", UPDATE_UNIT, "-n", "120", "--no-pager", "-o", "cat"],
            capture_output=True, text=True, timeout=10)
        lines = [ln for ln in (j.stdout or "").replace("\r", "").splitlines()]
    except Exception:
        pass
    return {"ok": True, "running": running, "lines": lines,
            "version": app_version()}


def env_write(cfg):
    # Backstop: Die Vorab-Pruefung in do_save sollte das bereits
    # abfangen; falls ein anderer Aufrufer einen Wert mit Umbruch
    # reicht, wird hier abgebrochen statt ihn zu injizieren.
    for k, v in (cfg or {}).items():
        if isinstance(v, str) and not value_flat(v):
            raise ValueError("line breaks are not allowed in %s" % k)
    lines = [
        "# generated by the setup web UI - contains secrets, do not share",
        "BRIDGE_HOST=0.0.0.0",
        "BRIDGE_PORT=%d" % BRIDGE_PORT,
        "WEBHOOK_TOKEN=%s" % cfg["webhook_token"],
        "STATE_DB=state.db",
        "",
        "# --- Paperless-ngx (optional) ---",
        "PAPERLESS_ENABLED=%s" % ("true" if cfg.get("use_paperless", True) else "false"),
        "PAPERLESS_URL=%s" % cfg["paperless_url"],
        "PAPERLESS_TOKEN=%s" % cfg["paperless_token"],
        "",
        "# --- ezBookkeeping ---",
        "EBK_URL=%s" % cfg["ebk_url"],
        "EBK_TOKEN=%s" % cfg["ebk_token"],
        "EBK_TOKEN_EXPIRY=%s" % (cfg.get("ebk_token_expiry") or ""),
        "EBK_ACCOUNT_ID=%s" % cfg["account_id"],
        "EBK_TIMEZONE=%s" % cfg["timezone"],
        "",
        "# --- booking target ---",
        "BOOKING_TARGET=%s" % (cfg.get("booking_target") or "ebk"),
        "ACTIVE_TARGETS=%s" % (cfg.get("active_targets") or ""),
        "",
        "# --- SparkyBudget (alternative booking target) ---",
        "SPARKY_URL=%s" % (cfg.get("sparky_url") or ""),
        "SPARKY_USER=%s" % (cfg.get("sparky_user") or ""),
        "SPARKY_PASS=%s" % (cfg.get("sparky_pass") or ""),
        "SPARKY_ACCOUNT_ID=%s" % (cfg.get("sparky_account_id") or ""),
        "SPARKY_ACCOUNT_NAME=%s" % (cfg.get("account_name") or ""),
        "SPARKY_DEFAULT_CATEGORY=%s" % (cfg.get("sparky_default_category") or ""),
        "",
        "# --- Firefly III (booking target, REST-API v1 + PAT) ---",
        "FIREFLY_URL=%s" % (cfg.get("firefly_url") or ""),
        "FIREFLY_TOKEN=%s" % (cfg.get("firefly_token") or ""),
        "FIREFLY_ACCOUNT_ID=%s" % (cfg.get("firefly_account_id") or ""),
        "FIREFLY_DEFAULT_CATEGORY=%s" % (cfg.get("firefly_default_category") or ""),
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
        "MAX_BOOKING_EUR=%s" % (str(cfg.get("max_booking_eur") or "0").strip() or "0"),
        "EBK_ATTACHMENTS=%s" % ("true" if cfg.get("ebk_attachments") else "false"),
        "",
        "# --- Mail-Import (Regeln bleiben beim Speichern erhalten) ---",
        "MAILIMPORT_ENABLED=%s" % ("true" if cfg["mailimport_enabled"] else "false"),
        "MAILIMPORT_INTERVAL=%s" % cfg["mailimport_interval"],
        "MAILIMPORT_BLOCKED=%s" % cfg["mailimport_blocked"],
        "MAILIMPORT_SUBJECTS=%s" % cfg["mailimport_subjects"],
        "MAILIMPORT_UNSEEN_ONLY=%s" % ("true" if cfg["mailimport_unseen_only"] else "false"),
        "MAILIMPORT_MODE=%s" % cfg["mailimport_mode"],
        "MAILIMPORT_SINCE_DAYS=%s" % cfg["mailimport_since_days"],
        "",
        "# --- Info-Mail (Protokoll) ---",
        "DIGEST_FREQ=%s" % (cfg.get("digest_freq") or "never"),
        "DIGEST_BOOKINGS=%s" % ("true" if cfg.get("digest_bookings") else "false"),
        "DIGEST_STATS=%s" % ("true" if cfg.get("digest_stats") else "false"),
        "DIGEST_UPDATES=%s" % ("true" if cfg.get("digest_updates") else "false"),
        "DIGEST_LOG=%s" % ("true" if cfg.get("digest_log") else "false"),
        "",
        "# --- updates ---",
        "UPDATE_CHANNEL=%s" % (cfg.get("update_channel") or "main"),
        "AUTO_UPDATE=%s" % ("true" if cfg.get("auto_update") else "false"),
        "AUTO_UPDATE_FREQ=%s" % (cfg.get("auto_update_freq") or "daily"),
        "AUTO_UPDATE_TIME=%s" % (cfg.get("auto_update_time") or "04:30"),
        "AUTO_UPDATE_NIGHTLY=%s" % ("true" if cfg.get("auto_update_nightly") else "false"),
    ]
    with open(ENV_PATH, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")
    os.chmod(ENV_PATH, 0o600)


def autoupdate_oncalendar(freq, hhmm, tz=""):
    """OnCalendar-Ausdruck des Auto-Update-Timers fuer die eingestellte
    Frequenz/Uhrzeit (daily / weekly = montags / monthly = jeweils am 1.).
    `tz` haengt die konfigurierte Zeitzone an den Ausdruck (systemd
    versteht einen Zeitzonen-Suffix): die Uhrzeit gilt dann z.B. in
    Europe/Berlin - unabhaengig davon, auf welche Zeitzone der Container
    selbst steht (Debian-LXC laufen standardmaessig auf UTC)."""
    if freq == "weekly":
        cal = "Mon *-*-* %s:00" % hhmm
    elif freq == "monthly":
        cal = "*-*-01 %s:00" % hhmm
    else:
        cal = "*-*-* %s:00" % hhmm
    if tz:
        try:
            from zoneinfo import ZoneInfo
            ZoneInfo(tz)
        except Exception:
            return cal
        cal += " " + tz
    return cal


def autoupdate_next_run(freq, hhmm, tz=""):
    """
    Naechster geplanter Lauf des Auto-Update-Timers, selbst berechnet
    und in der ZIEL-Zeitzone formatiert. systemctl formatiert
    NextElapse naemlich in der Container-Zone (oft UTC) - der Nutzer
    muesste sonst selbst umrechnen, obwohl der Kalenderausdruck mit
    Zeitzonen-Suffix bereits korrekt in seiner lokalen Zeit feuert.
    Rueckgabe 'YYYY-MM-DD HH:MM [Zone]' oder None."""
    try:
        from zoneinfo import ZoneInfo
        from datetime import datetime, timedelta
        zone = ZoneInfo(tz) if tz else None
        now = datetime.now(zone) if zone else datetime.now()
        hh, mm = int(hhmm[:2]), int(hhmm[3:])
        for day in range(0, 400):
            d = (now + timedelta(days=day)).date()
            if freq == "monthly" and d.day != 1:
                continue
            if freq == "weekly" and d.weekday() != 0:   # Montag
                continue
            cand = datetime(d.year, d.month, d.day, hh, mm,
                            tzinfo=zone) if zone else \
                   datetime(d.year, d.month, d.day, hh, mm)
            if cand > now:
                return cand.strftime("%Y-%m-%d %H:%M") + ((" " + tz) if tz else "")
    except Exception:
        return None
    return None


def ensure_autoupdate_timer(freq, hhmm):
    """Schreibt den systemd-Timer des Auto-Updates mit der gewuenschten
    Frequenz/Uhrzeit neu und laedt ihn (daemon-reload + restart). Der
    Guard im update-Befehl entscheidet anhand der .env, ob der Lauf
    wirklich aktualisiert."""
    # Zeitzone der Buchungseinstellung als Kalender-Suffix: die Uhrzeit
    # gilt dann in der Zeitzone des Nutzers, nicht in der des Containers
    cal = autoupdate_oncalendar(freq, hhmm, (env_read("EBK_TIMEZONE") or "").strip())
    timer_path = "/etc/systemd/system/paperledger-autoupdate.timer"
    unit = ("[Unit]\n"
            "Description=Paperledger - automatic update check\n\n"
            "[Timer]\n"
            "OnCalendar=%s\n"
            "Persistent=true\n\n"
            "[Install]\n"
            "WantedBy=timers.target\n") % cal
    try:
        with open(timer_path, "w", encoding="utf-8") as fh:
            fh.write(unit)
    except OSError as exc:
        LOG("Auto-update timer could not be written: %s" % exc)
        return False
    systemctl("daemon-reload")
    if not systemctl("is-enabled", "paperledger-autoupdate.timer"):
        systemctl("enable", "--now", "paperledger-autoupdate.timer")
    else:
        systemctl("restart", "paperledger-autoupdate.timer")
    return True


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


def token_expiry_info():
    """Days until the EBK API token expires (date entered by the user)."""
    raw = env_read("EBK_TOKEN_EXPIRY")
    if not raw:
        return None
    try:
        import datetime
        d = datetime.date.fromisoformat(raw.strip())
        return {"date": raw.strip(),
                "days_left": (d - datetime.date.today()).days}
    except ValueError:
        return None


# ---------------------------------------------------------------------------
# actions
# ---------------------------------------------------------------------------

def probe_url(url, timeout=2, relaxed=False):
    """Lightweight probe returning (status, headers, body-text)."""
    try:
        ctx = None
        if url.startswith("https"):
            ctx = ssl._create_unverified_context() if relaxed else get_ctx()
        r = urllib.request.Request(url, method="GET")
        with urllib.request.urlopen(r, timeout=timeout, context=ctx) as resp:
            return resp.status, dict(resp.headers), resp.read().decode("utf-8", "replace")[:500]
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), ""
    except Exception:
        return 0, {}, ""


def looks_like_paperless(url):
    """
    Paperless-ngx detection via the API root or schema, both of which
    contain 'Paperless-ngx' in the body:
    - >= 3.x: /api/schema/ (OpenAPI) or /api/ (browsable API) answer 200.
    - older:  /api/ serves 200 with 'documents'.
    A 401 on /api/documents/ is NOT used as a signal: routers and other
    basic-auth services answer 401 on every path and cause false positives.
    """
    for path in ("/api/schema/", "/api/"):
        st, hdr, body = probe_url(url + path, timeout=1.5,
                                  relaxed=url.startswith("https"))
        if st == 200 and "paperless-ngx" in body.lower():
            return True
        if st == 200 and path == "/api/" and "documents" in body:
            return True
    return False


SCAN_PORTS = (80, 443, 8000, 8080, 8081, 8082, 8443)


def port_open(ip, port, timeout=0.5):
    """Cheap TCP connect check; avoids slow HTTP timeouts on closed ports."""
    try:
        with socket.create_connection((ip, port), timeout=timeout):
            return True
    except OSError:
        return False


def do_scan(subnet):
    if not re.match(r"^\d+\.\d+\.\d+\.0/24$", subnet or ""):
        return {"error": "Subnet must look like 192.168.1.0/24"}
    base = subnet[:-4]
    found = {"paperless": [], "ebk": []}
    lock = threading.Lock()

    def probe(ip):
        open_ports = [p for p in SCAN_PORTS if port_open(ip, p)]
        for port in open_ports:
            schemes = ("https", "http") if port in (443, 8443) else ("http", "https")
            for scheme in schemes:
                u = "%s://%s:%d" % (scheme, ip, port)
                with lock:
                    already = u in found["paperless"] or u in found["ebk"]
                if already:
                    continue
                if looks_like_paperless(u):
                    with lock:
                        found["paperless"].append(u)
                    break
                st, body = call_api("GET", u + "/server_settings.js",
                                    timeout=1.5, relaxed=(scheme == "https"))
                if st == 200 and "EZBOOKKEEPING" in json.dumps(body):
                    with lock:
                        found["ebk"].append(u)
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
    # Leere URL/Token (Seiten-Reload): gespeicherte Werte aus der .env
    # verwenden - das Token-Feld zeigt nach dem Speichern nur einen
    # Platzhalter, der Verbindungstest muss trotzdem funktionieren.
    if not url:
        url = env_read("PAPERLESS_URL")
    if not token:
        token = env_read("PAPERLESS_TOKEN")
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


def do_correspondents(url="", token=""):
    """
    Correspondents from Paperless-ngx. The setup page uses them for
    the per-correspondent category assignment: categories are
    auto-suggested by name and adjustable via dropdown - the
    CATEGORY_MAP is generated from the selection, so nobody has to
    write JSON anymore.
    URL/token come from the request (form values); if omitted (e.g.
    page reload), the stored .env values are used. This way the button
    also works before the configuration has been saved and the bridge
    service has been started.
    """
    if not url:
        url = env_read("PAPERLESS_URL")
    if not token:
        token = env_read("PAPERLESS_TOKEN")
    pp_enabled = (env_read("PAPERLESS_ENABLED") or "true").strip().lower()         not in ("0", "false", "no", "off")
    if not url or not token or not pp_enabled:
        # Ohne Paperless-ngx gibt es trotzdem Absender: die bereits
        # verarbeiteten Mail-Absender aus der state.db der Bruecke -
        # und alle Absender mit gespeicherter Zuordnung (CATEGORY_MAP),
        # damit einmal konfigurierte Absender nicht aus der Tabelle
        # verschwinden, nur weil ihre Quelle gerade abgeschaltet ist.
        items = _mail_senders()
        seen = {i["name"].lower() for i in items}
        for name in _mapped_senders():
            if name.lower() not in seen:
                items.append({"id": "", "name": name, "source": "map"})
                seen.add(name.lower())
        items.sort(key=lambda x: x["name"].lower())
        return {"ok": True, "notes": [], "mail_only": True,
                "items": items}
    url, notes = resolve_tls(url.rstrip("/"))
    items = []
    page = 1
    while page <= 10:
        st, body = call_api(
            "GET", "%s/api/correspondents/?page=%d&page_size=200" % (url, page),
            {"Authorization": "Token " + token})
        if st != 200:
            if st in (401, 403):
                return {"ok": False, "notes": notes,
                        "error": "Token rejected (HTTP %d)" % st}
            if st == 0:
                return {"ok": False, "notes": notes,
                        "error": "Unreachable: %s" % body.get("error", "")}
            return {"ok": False, "notes": notes,
                    "error": "Unexpected HTTP %d" % st}
        for it in body.get("results") or []:
            name = str(it.get("name", "")).strip()
            if name:
                items.append({"id": str(it.get("id", "")), "name": name})
        if not body.get("next"):
            break
        page += 1
    known = {str(i["name"]).lower() for i in items}
    for sender in _mail_senders():
        if sender["name"].lower() not in known:
            items.append({"id": "", "name": sender["name"],
                          "source": "mail"})
            known.add(sender["name"].lower())
    # Absender mit gespeicherter Zuordnung bleiben ebenfalls sichtbar -
    # auch wenn der Paperless-Korrespondent (zwischenzeitlich) geloescht
    # wurde.
    for name in _mapped_senders():
        if name.lower() not in known:
            items.append({"id": "", "name": name, "source": "map"})
            known.add(name.lower())
    items.sort(key=lambda x: x["name"].lower())
    return {"ok": True, "notes": notes, "items": items}


def _mail_senders():
    """Bereits gesehene Mail-Absender aus der state.db der Bruecke - die
    Absender-Liste ergaenzt sich so aus dem Mail-Import. Zwei Quellen:
    die interne Absender-Datenbank (mail_senders, JEDE gesehene Mail -
    auch ignorierte) und die Absender bereits gebuchter Mails
    (mail_bookings) fuer Bestaende aelterer Installationen."""
    out = []
    seen = set()
    try:
        sdb = os.path.join(APP_DIR, env_read("STATE_DB") or "state.db")
        if os.path.exists(sdb):
            conn = sqlite3.connect(sdb)
            try:
                for tbl, col in (("mail_senders", "sender"),
                                 ("mail_bookings", "from_addr")):
                    try:
                        rows = conn.execute(
                            "SELECT DISTINCT %s FROM %s "
                            "WHERE %s != ''" % (col, tbl, col)).fetchall()
                    except sqlite3.OperationalError:
                        # Tabelle existiert (noch) nicht - aeltere
                        # state.db oder Bruecke noch nicht gestartet.
                        continue
                    for (sender,) in rows:
                        sender = str(sender).strip()
                        if sender and sender.lower() not in seen:
                            seen.add(sender.lower())
                            out.append({"id": "", "name": sender,
                                        "source": "mail"})
            finally:
                conn.close()
    except Exception:
        pass
    return out


def _mapped_senders():
    """Absender mit gespeicherter Zuordnung (CATEGORY_MAP) - sie bleiben
    in der Zuordnungs-Tabelle sichtbar, auch wenn ihre Quelle wegfaellt
    (Paperless deaktiviert oder Korrespondent geloescht). Unterstuetzt
    beide Speicherformate: Liste von Regeln (aktuell) und das alte
    Dict-Format (Kategorie -> Treffer)."""
    names = []
    try:
        data = json.loads(env_read("CATEGORY_MAP") or "[]")
    except (ValueError, TypeError, json.JSONDecodeError):
        return names
    if isinstance(data, dict):
        data = [{"category": cat, "match": matches}
                for cat, matches in data.items()]
    if not isinstance(data, list):
        return names
    for entry in data:
        if not isinstance(entry, dict):
            continue
        matches = entry.get("match") or []
        if isinstance(matches, str):
            matches = [matches]
        for m in matches:
            m = str(m).strip()
            if m:
                names.append(m)
    return names


def do_check_ebk(url, token):
    # Leere URL/Token (Seiten-Reload): gespeicherte Werte aus der .env
    # verwenden, damit die Dropdowns ohne erneute Eingabe gefuellt werden.
    if not url:
        url = env_read("EBK_URL")
    if not token:
        token = env_read("EBK_TOKEN")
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
    default_account_id = ""
    prof = body.get("result") or {}
    if isinstance(prof, dict) and prof.get("defaultAccountId"):
        default_account_id = str(prof.get("defaultAccountId"))
    st2, body = call_api("GET", url + "/api/v1/accounts/list.json", auth)
    if st2 == 200:
        for a in body.get("result") or []:
            accounts.append({"id": str(a.get("id")), "name": a.get("name")})
    # categories come grouped by transaction type (1 = income, 2 = expense,
    # 3 = transfer). ezBookkeeping only accepts SUB-categories for bookings,
    # so only offer those. 'name' is the full path (to keep duplicates apart
    # in the dropdown), 'bare' is the plain category name - the form the
    # bridge matches against and that must end up in the .env.
    categories = []
    st3, body = call_api("GET", url + "/api/v1/transaction/categories/list.json", auth)
    if st3 == 200:
        res = body.get("result")
        if isinstance(res, dict):
            def walk(items, prefix):
                for it in items or []:
                    if isinstance(it, dict):
                        bare = str(it.get("name", "")).strip()
                        full = prefix + bare
                        subs = it.get("subCategories") or []
                        if subs:
                            walk(subs, full + " > ")
                        else:
                            categories.append({"id": str(it.get("id")), "name": full,
                                               "bare": bare})
            walk(res.get("2") or [], "")
    return {"ok": True, "url": url, "notes": notes,
            "accounts": accounts, "categories": categories,
            "default_account_id": default_account_id}


def sparky_login(url, user, password):
    """Session-Login bei SparkyBudget (Form-Login, Session-Cookie).
    Liefert (opener, url, notes); wirft RuntimeError mit Klartext."""
    if not url.startswith("http"):
        url = "https://" + url
    url = url.rstrip("/")
    url, notes = resolve_tls(url)
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(
        urllib.request.HTTPCookieProcessor(jar))
    data = urllib.parse.urlencode(
        {"username": user or "", "password": password or ""}).encode("utf-8")
    try:
        resp = opener.open(url + "/login", data=data, timeout=25)
        body = resp.read().decode("utf-8", "replace")
    except Exception as exc:
        raise RuntimeError("Unreachable: %s" % exc)
    if ('name="password"' in body) or str(resp.geturl()).endswith("/login"):
        raise RuntimeError(
            "Login failed (HTTP 200): wrong username/password "
            "(SparkyBudget .env: SPARKY_USER/SPARKY_PASS).")
    return opener, url, notes


def sparky_fetch(opener, base, path):
    """GET hinter der SparkyBudget-Session; liefert JSON."""
    resp = opener.open(base + path, timeout=25)
    body = resp.read().decode("utf-8", "replace")
    if 'name="password"' in body:
        raise RuntimeError("session expired - check the connection again")
    try:
        return json.loads(body)
    except json.JSONDecodeError:
        raise RuntimeError("unexpected response (not JSON) from %s" % path)


def do_check_sparky(url, user, password):
    # Leere Felder (Seiten-Reload): gespeicherte Werte aus der .env
    # verwenden, damit die Dropdowns ohne erneute Eingabe gefuellt werden.
    if not url:
        url = env_read("SPARKY_URL")
    if not user:
        user = env_read("SPARKY_USER")
    if not password:
        password = env_read("SPARKY_PASS")
    if not url:
        return {"ok": False, "error": "URL is required"}
    if not user or not password:
        return {"ok": False, "url": url,
                "error": "Username and password are required "
                         "(SparkyBudget web login)"}
    try:
        opener, surl, notes = sparky_login(url, user, password)
    except RuntimeError as exc:
        return {"ok": False, "url": url, "error": str(exc)}
    accounts = []
    categories = []
    try:
        for a in sparky_fetch(opener, surl, "/getAccounts"):
            accounts.append({"id": str(a.get("id")),
                             "name": a.get("text") or str(a.get("id"))})
    except (RuntimeError, Exception) as exc:
        return {"ok": False, "url": surl, "notes": notes,
                "error": "Accounts could not be loaded: %s" % exc}
    try:
        data = sparky_fetch(opener, surl, "/getCategorySubCategory")
        rows = data.get("data") if isinstance(data, dict) else data
        for r in rows or []:
            bare = str(r.get("SubCategory", "")).strip()
            cat = str(r.get("Category", "")).strip()
            if bare:
                full = "%s (%s)" % (bare, cat) if cat and cat != bare else bare
                categories.append({"id": bare, "name": full, "bare": bare})
    except (RuntimeError, Exception) as exc:
        return {"ok": False, "url": surl, "notes": notes,
                "error": "Categories could not be loaded: %s" % exc}
    return {"ok": True, "url": surl, "notes": notes,
            "accounts": accounts, "categories": categories,
            "default_account_id": ""}


def do_check_firefly(url, token):
    """Firefly III: REST-API v1 mit Personal Access Token. Liefert die
    Asset-Konten und Kategorien fuer die Auswahllisten der Einrichtungs-
    seite. Leere Felder (Seiten-Reload): gespeicherte Werte aus der .env."""
    if not url:
        url = env_read("FIREFLY_URL")
    if not token:
        token = env_read("FIREFLY_TOKEN")
    if not url or not token:
        return {"ok": False,
                "error": "URL and Personal Access Token are required"}
    url = url.rstrip("/")
    headers = {"Authorization": "Bearer %s" % token,
               "Accept": "application/json"}
    st, body = call_api("GET", "%s/api/v1/about" % url, headers)
    if st != 200:
        if st in (401, 403):
            return {"ok": False, "url": url,
                    "error": "Personal Access Token rejected (HTTP %d)" % st}
        if st == 0:
            return {"ok": False, "url": url,
                    "error": "Unreachable: %s" % body.get("error", "")}
        return {"ok": False, "url": url, "error": "Unexpected HTTP %d" % st}
    accounts = []
    categories = []
    try:
        st, body = call_api(
            "GET", "%s/api/v1/accounts?type=asset&page=1" % url, headers)
        for it in (body or {}).get("data") or []:
            a = it.get("attributes") or {}
            accounts.append({"id": str(it.get("id")),
                             "name": a.get("name") or str(it.get("id"))})
    except (RuntimeError, Exception) as exc:
        return {"ok": False, "url": url,
                "error": "Accounts could not be loaded: %s" % exc}
    try:
        page = 1
        while page <= 5:
            st, body = call_api(
                "GET", "%s/api/v1/categories?page=%d" % (url, page), headers)
            data = (body or {}).get("data") or []
            if not data:
                break
            for it in data:
                c = it.get("attributes") or {}
                nm = str(c.get("name") or "").strip()
                if nm:
                    categories.append({"id": str(it.get("id")),
                                       "name": nm, "bare": nm})
            page += 1
    except (RuntimeError, Exception) as exc:
        return {"ok": False, "url": url,
                "error": "Categories could not be loaded: %s" % exc}
    return {"ok": True, "url": url,
            "accounts": accounts, "categories": categories}


def do_test_sparky(result, keep):
    """SparkyBudget-Verbindungstest: Login, Konto/Kategorie pruefen,
    0.01 EUR-Testbuchung. Ein Loeschen ist nicht moeglich (SparkyBudget
    hat keinen Loesch-Endpunkt) - die Testbuchung bleibt sichtbar."""
    url = env_read("SPARKY_URL")
    user = env_read("SPARKY_USER")
    pw = env_read("SPARKY_PASS")
    acc = env_read("SPARKY_ACCOUNT_ID")
    acc_name = env_read("SPARKY_ACCOUNT_NAME")
    def_cat = (env_read("SPARKY_DEFAULT_CATEGORY")
               or env_read("EBK_DEFAULT_CATEGORY"))
    if not url:
        result["error"] = "SparkyBudget is not configured (SPARKY_URL)"
        return result
    try:
        opener, surl, _ = sparky_login(url, user, pw)
    except RuntimeError as exc:
        result["error"] = "SparkyBudget login failed: %s" % exc
        return result
    result["sparky_login"] = True
    accounts = {}
    try:
        for a in sparky_fetch(opener, surl, "/getAccounts"):
            accounts[str(a.get("id"))] = a.get("text") or ""
    except RuntimeError as exc:
        result["error"] = str(exc)
        return result
    result["sparky_accounts"] = len(accounts)
    if acc and acc not in accounts:
        result["error"] = ("Account '%s' not found in SparkyBudget "
                           "(available: %s)" % (acc, ", ".join(sorted(accounts)) or "-"))
        return result
    if not acc:
        result["error"] = "No booking account configured (SPARKY_ACCOUNT_ID)"
        return result
    if not acc_name:
        acc_name = accounts.get(acc, "")
    subcats = []
    try:
        data = sparky_fetch(opener, surl, "/getCategorySubCategory")
        rows = data.get("data") if isinstance(data, dict) else data
        subcats = [str(r.get("SubCategory", "")).strip() for r in rows or []
                   if r.get("SubCategory")]
    except RuntimeError as exc:
        result["error"] = str(exc)
        return result
    if def_cat and def_cat not in subcats:
        result["category_fallback"] = True
        result["category_used"] = subcats[0] if subcats else ""
    payload = {
        "accountID": acc,
        "accountName": acc_name,
        "payee": "PaperLedger",
        "description": "paperledger connection test",
        "transactionDate": time.strftime("%Y-%m-%d"),
        "amount": -0.01,
        "memo": "PaperLedger connection test (cannot be deleted "
                "automatically - remove it in SparkyBudget)",
        "subcategory": (def_cat if def_cat in subcats
                        else (subcats[0] if subcats else "")),
    }
    try:
        resp = opener.open(urllib.request.Request(
            surl + "/addTransaction",
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json"}, method="POST"),
            timeout=25)
        body = json.loads(resp.read().decode("utf-8", "replace"))
    except Exception as exc:
        result["error"] = "Test booking failed: %s" % exc
        return result
    if not body.get("success"):
        result["error"] = "Test booking failed: %s" % body.get("error", body)
        return result
    result["sparky_booked_id"] = hashlib.md5(
        ("%s%s%s%s%s" % (acc, payload["payee"], payload["description"],
                         payload["transactionDate"], payload["amount"]))
        .encode("utf-8")).hexdigest()
    result["sparky_deleted"] = False
    result["no_delete"] = True
    return result


def do_save(cfg):
    # Zeilenumbrueche in Konfigurationswerten abweisen: .env und
    # setup.ini sind KEY=VALUE-Zeilenformate - ein \n im Wert wuerde
    # eine zusaetzliche Zeile (in der .env einen weiteren Schluessel)
    # injizieren (Env-/INI-Injection).
    for k, v in (cfg or {}).items():
        if isinstance(v, str) and not value_flat(v):
            return {"ok": False,
                    "error": "line breaks are not allowed in %s" % k}
    # Leere Token-Felder: gespeicherte Werte aus der .env uebernehmen
    # (Seiten-Reload - Geheimnisse kommen nie zurueck ins Formular).
    # Datenverlust-Schutz: Die Einstellungs-Reiter zeigen immer nur die
    # Felder des eigenen Diensts. Leere Felder bedeuten deshalb NIE
    # "loeschen", sondern "gespeicherten Wert behalten" - fuer ALLE
    # Dienst-Felder (nicht nur Geheimnisse). Nur wenn wirklich ein neuer
    # Wert getippt wird, wird er uebernommen.
    if os.path.exists(ENV_PATH):
        for key, envkey in (
                ("paperless_url", "PAPERLESS_URL"),
                ("paperless_token", "PAPERLESS_TOKEN"),
                ("ebk_url", "EBK_URL"),
                ("ebk_token", "EBK_TOKEN"),
                ("sparky_url", "SPARKY_URL"),
                ("sparky_user", "SPARKY_USER"),
                ("sparky_pass", "SPARKY_PASS"),
                ("account_name", "SPARKY_ACCOUNT_NAME"),
                ("webhook_token", "WEBHOOK_TOKEN"),
                ("account_id", "EBK_ACCOUNT_ID"),
                ("sparky_account_id", "SPARKY_ACCOUNT_ID"),
                ("sparky_default_category", "SPARKY_DEFAULT_CATEGORY"),
                ("firefly_url", "FIREFLY_URL"),
                ("firefly_token", "FIREFLY_TOKEN"),
                ("firefly_account_id", "FIREFLY_ACCOUNT_ID"),
                ("firefly_default_category", "FIREFLY_DEFAULT_CATEGORY")):
            if not cfg.get(key):
                cfg[key] = env_read(envkey) or ""
    # Datenverlust-Schutz Teil 2: Fehlende Keys (Feld existiert auf der
    # aufgerufenen Einstellungs-Seite gar nicht) uebernehmen den
    # GESPEICHERTEN Wert - die Seite schickt sie einfach nicht. Ohne
    # gespeicherten Wert bleibt der Key weg und die Defaults weiter
    # unten greifen wie bisher.
    if os.path.exists(ENV_PATH):
        for key, envkey in (
                ("tag_name", "EBK_TAG_NAME"),
                ("default_category", "EBK_DEFAULT_CATEGORY"),
                ("category_map", "CATEGORY_MAP"),
                ("required_document_type", "REQUIRED_DOCUMENT_TYPE"),
                ("timezone", "EBK_TIMEZONE"),
                ("max_booking_eur", "MAX_BOOKING_EUR"),
                ("ebk_token_expiry", "EBK_TOKEN_EXPIRY")):
            if key not in cfg:
                v = env_read(envkey)
                if v:
                    cfg[key] = v
        if "dry_run" not in cfg and env_read("DRY_RUN"):
            cfg["dry_run"] = env_read("DRY_RUN").lower() in ("1", "true", "yes", "on")
        if "amount_strict" not in cfg and env_read("AMOUNT_STRICT"):
            cfg["amount_strict"] = env_read("AMOUNT_STRICT").lower() \
                in ("1", "true", "yes", "on")
        if "ebk_attachments" not in cfg and env_read("EBK_ATTACHMENTS"):
            cfg["ebk_attachments"] = env_read("EBK_ATTACHMENTS").lower() \
                in ("1", "true", "yes", "on")
        if "use_paperless" not in cfg and env_read("PAPERLESS_ENABLED"):
            cfg["use_paperless"] = env_read("PAPERLESS_ENABLED").lower() \
                not in ("0", "false", "no", "off")
    if "update_channel" not in cfg:
        cfg["update_channel"] = current_channel()
    # Paperless ist optional: ohne Paperless laeuft die Bruecke als
    # reiner Mail-Import (der Webhook bleibt dann inaktiv).
    use_pp = bool(cfg.get("use_paperless", True))
    cfg["use_paperless"] = use_pp
    if not use_pp:
        if os.path.exists(ENV_PATH):
            cfg["paperless_url"] = env_read("PAPERLESS_URL") or ""
            cfg["paperless_token"] = env_read("PAPERLESS_TOKEN") or ""
        else:
            cfg.setdefault("paperless_url", "")
            cfg.setdefault("paperless_token", "")
        # Ohne Paperless ist kein Webhook-Token noetig - bei der
        # Ersteinrichtung wird eines generiert, damit die .env komplett ist.
        if not cfg.get("webhook_token") and not os.path.exists(ENV_PATH):
            import secrets
            cfg["webhook_token"] = secrets.token_hex(32)
    # Buchungsziel: ezBookkeeping oder SparkyBudget. Die Zugangsdaten des
    # jeweils ANDEREN Ziels bleiben unangetastet (Umschalten ohne
    # Datenverlust) - sie werden aus der .env uebernommen bzw. leer
    # geschrieben.
    # Buchungsmodell: 'active_targets' = angehakte Ziele (Komma-Liste),
    # 'booking_target' = HAUPTZIEL - das Standard-Ziel fuer Absender ohne
    # eigene Zuordnung. Alte Clients schicken nur booking_target:
    # Kombinations-Werte werden dann in die Ziel-Menge zerlegt, das
    # Hauptziel ist das erste davon (ebk vor sparky vor firefly).
    target = str(cfg.get("booking_target")
                 or env_read("BOOKING_TARGET") or "ebk").strip().lower()
    combo_sets = {"ebk": ["ebk"], "sparky": ["sparky"],
                  "firefly": ["firefly"],
                  "both": ["ebk", "sparky"],
                  "all": ["ebk", "sparky", "firefly"],
                  "ebk_firefly": ["ebk", "firefly"],
                  "sparky_firefly": ["sparky", "firefly"]}
    if target not in combo_sets:
        return {"ok": False,
                "error": "booking_target must be 'ebk', 'sparky', 'firefly',"
                         " 'both', 'all', 'ebk_firefly' or 'sparky_firefly'"}
    active = [s.strip().lower() for s in
              str(cfg.get("active_targets") or "").split(",") if s.strip()]
    active = [s for s in active if s in ("ebk", "sparky", "firefly")]
    if not active:
        active = list(combo_sets[target])
    # Hauptziel: einzelner Ziel-Wert innerhalb der aktiven Menge
    primary = target if target in active else ""
    if not primary:
        for cand in ("ebk", "sparky", "firefly"):
            if cand in active:
                primary = cand
                break
    if len(active) == 1:
        primary = active[0]
    if not primary:
        return {"ok": False,
                "error": "booking_target must be one of the active targets"}
    cfg["booking_target"] = primary
    cfg["active_targets"] = ",".join(active)
    # Konten je Ziel: 'account_id' = ezBookkeeping, 'sparky_account_id' =
    # SparkyBudget. Der Fallback oben hat beide aus der .env uebernommen,
    # wenn die Seite sie nicht schickt - Umschalten ohne Datenverlust.
    cfg["ebk_account_id"] = cfg.get("account_id", "") or ""
    required = ["webhook_token"]
    # Zugangsdaten: JEDES aktive Ziel muss konfiguriert sein (es ist
    # in der Zuordnung auswaehlbar) - nicht nur das Hauptziel.
    if "ebk" in active:
        required = ["ebk_url", "ebk_token", "ebk_account_id"] + required
    if "sparky" in active:
        required = (["sparky_url", "sparky_user", "sparky_pass",
                     "sparky_account_id"] + required)
    if "firefly" in active:
        required = ["firefly_url", "firefly_token",
                    "firefly_account_id"] + required
    if use_pp:
        required = ["paperless_url", "paperless_token"] + required
    for key in required:
        if not cfg.get(key):
            return {"ok": False, "error": "Missing value: %s" % key}
    try:
        json.loads(cfg.get("category_map") or "[]")
    except json.JSONDecodeError as e:
        return {"ok": False, "error": "CATEGORY_MAP is not valid JSON: %s" % e}
    # ezBookkeeping benoetigt je Buchung eine Kategorie: entweder eine
    # Absender-Regel (CATEGORY_MAP) oder einen Standard. Die Bruecke
    # verweigert sonst den Start (Restart-Schleife) - genau wie hier.
    # Sparky/Firefly kommen ohne Kategorie aus, dort gilt die Pruefung
    # nicht.
    if "ebk" in active:
        try:
            has_rules = bool(json.loads(cfg.get("category_map") or "[]"))
        except json.JSONDecodeError:
            has_rules = False
        if not str(cfg.get("default_category") or "").strip() and not has_rules:
            return {"ok": False,
                    "error": "ezBookkeeping needs a default category or at"
                             " least one sender rule - pick a category on"
                             " the booking page (Settings -> Services ->"
                             " ezBookkeeping)"}
    try:
        float(str(cfg.get("max_booking_eur") or "0").strip().replace(",", "."))
    except ValueError:
        return {"ok": False, "error": "max_booking_eur must be a number (0 = off)"}
    if use_pp and cfg["paperless_url"] and not cfg["paperless_url"].startswith("http"):
        cfg["paperless_url"] = "http://" + cfg["paperless_url"]
    if "ebk" in active and cfg["ebk_url"] and \
            not cfg["ebk_url"].startswith("http"):
        cfg["ebk_url"] = "https://" + cfg["ebk_url"]
    if use_pp:
        cfg["paperless_url"] = cfg["paperless_url"].rstrip("/")
    if "ebk" in active:
        cfg["ebk_url"] = cfg["ebk_url"].rstrip("/")
    if "sparky" in active and cfg["sparky_url"]:
        if not cfg["sparky_url"].startswith("http"):
            cfg["sparky_url"] = "http://" + cfg["sparky_url"]
        cfg["sparky_url"] = cfg["sparky_url"].rstrip("/")
    if "firefly" in active and cfg["firefly_url"]:
        if not cfg["firefly_url"].startswith("http"):
            cfg["firefly_url"] = "http://" + cfg["firefly_url"]
        cfg["firefly_url"] = cfg["firefly_url"].rstrip("/")
    # TLS wie beim Verbindungstest: Adressen, die das Zertifikat nicht
    # abdeckt (z.B. IP statt Hostname), auf den Zertifikatsnamen umschreiben
    # (inkl. /etc/hosts-Eintrag und CA-Bundle), damit der Dienst nie eine
    # URL bekommt, deren TLS-Pruefung fehlschlaegt.
    notes = []
    if use_pp:
        fixed_url, more = resolve_tls(cfg["paperless_url"])
        if more:
            notes.extend(more)
        cfg["paperless_url"] = fixed_url
    if "ebk" in active:
        fixed_url, more = resolve_tls(cfg["ebk_url"])
        if more:
            notes.extend(more)
        cfg["ebk_url"] = fixed_url
    if "sparky" in active and cfg["sparky_url"]:
        fixed_url, more = resolve_tls(cfg["sparky_url"])
        if more:
            notes.extend(more)
        cfg["sparky_url"] = fixed_url
    if "firefly" in active and cfg["firefly_url"]:
        fixed_url, more = resolve_tls(cfg["firefly_url"])
        if more:
            notes.extend(more)
        cfg["firefly_url"] = fixed_url
    cfg.setdefault("tag_name", tag_name_read())
    cfg.setdefault("default_category", "")
    cfg.setdefault("sparky_default_category",
                   env_read("SPARKY_DEFAULT_CATEGORY") or "")
    cfg.setdefault("category_map", "[]")
    cfg.setdefault("required_document_type", "")
    cfg.setdefault("timezone", "Europe/Berlin")
    cfg.setdefault("ebk_token_expiry", "")
    cfg.setdefault("dry_run", True)
    cfg.setdefault("amount_strict", True)
    cfg.setdefault("update_channel", "main")
    # Mail-Import: env_write schreibt die .env komplett neu - die
    # Regeln muessen daher mitgeschrieben werden, sonst gingen sie bei
    # jedem Speichern der Dienste-Konfiguration verloren. Der Schalter
    # kommt aus dem Assistenten (use_mailimport) oder bleibt unverändert.
    if cfg.get("mailimport_enabled") is None:
        cfg["mailimport_enabled"] = (env_read("MAILIMPORT_ENABLED") or "false").lower() \
            in ("1", "true", "yes", "on")
    else:
        cfg["mailimport_enabled"] = bool(cfg["mailimport_enabled"])
    cfg.setdefault("mailimport_interval", env_read("MAILIMPORT_INTERVAL") or "300")
    cfg.setdefault("mailimport_blocked", env_read("MAILIMPORT_BLOCKED") or "")
    cfg.setdefault("mailimport_subjects", env_read("MAILIMPORT_SUBJECTS") or "")
    cfg.setdefault("mailimport_unseen_only",
                   (env_read("MAILIMPORT_UNSEEN_ONLY") or "true").lower() in ("1", "true", "yes", "on"))
    cfg.setdefault("mailimport_mode", env_read("MAILIMPORT_MODE") or "auto")
    cfg.setdefault("mailimport_since_days", env_read("MAILIMPORT_SINCE_DAYS") or "7")
    # Info-Mail (Protokoll): wird auf der Mail-Seite gepflegt und muss
    # das Speichern der Dienste-Konfiguration unveraendert ueberstehen.
    cfg.setdefault("digest_freq", env_read("DIGEST_FREQ") or "never")
    cfg.setdefault("digest_bookings",
                   (env_read("DIGEST_BOOKINGS") or "false").lower()
                   in ("1", "true", "yes", "on"))
    cfg.setdefault("digest_stats",
                   (env_read("DIGEST_STATS") or "false").lower()
                   in ("1", "true", "yes", "on"))
    cfg.setdefault("digest_updates",
                   (env_read("DIGEST_UPDATES") or "false").lower()
                   in ("1", "true", "yes", "on"))
    cfg.setdefault("digest_log",
                   (env_read("DIGEST_LOG") or "false").lower()
                   in ("1", "true", "yes", "on"))
    # Buchungsbelege (Bilder an ezBookkeeping-Buchungen): kommt mit dem
    # Booking-Reiter/Assistent mit oder bleibt unveraendert. Wirkt nur
    # mit https-EBK-URL - das prueft der Brueckendienst zur Laufzeit
    # selbst (unverschlusselt werden keine Belege versendet).
    cfg.setdefault("ebk_attachments",
                   (env_read("EBK_ATTACHMENTS") or "false").lower()
                   in ("1", "true", "yes", "on"))
    cfg["ebk_attachments"] = str(cfg.get("ebk_attachments")).lower() in (
        "1", "true", "yes", "on")
    # Auto-Update-Einstellungen bleiben beim Speichern der Dienste-
    # Konfiguration unveraendert (aktuellen .env-Stand uebernehmen;
    # geaendert werden sie ueber /api/autoupdate).
    cfg.setdefault("auto_update", (env_read("AUTO_UPDATE") or "false").lower() == "true")
    cfg.setdefault("auto_update_freq", env_read("AUTO_UPDATE_FREQ") or "daily")
    cfg.setdefault("auto_update_time", env_read("AUTO_UPDATE_TIME") or "04:30")
    cfg.setdefault("auto_update_nightly",
                   (env_read("AUTO_UPDATE_NIGHTLY") or "false").lower() == "true")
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
    # Auto-Update-Timer mit den gespeicherten Werten angleichen (Zeitzone
    # aus EBK_TIMEZONE als Kalender-Suffix - der Container selbst steht
    # oft auf UTC, die eingestellte Uhrzeit soll aber lokale Zeit sein)
    ensure_autoupdate_timer(cfg.get("auto_update_freq") or "daily",
                            cfg.get("auto_update_time") or "04:30")
    return {"ok": True, "service_started": started, "healthz": healthz,
            "webhook_url": "http://%s:%d/webhook/paperless" % (container_ip(), BRIDGE_PORT),
            "dry_run": cfg["dry_run"], "notes": notes,
            "use_paperless": use_pp,
            "paperless_url": cfg["paperless_url"], "ebk_url": cfg["ebk_url"]}


def do_test(keep):
    pp_url = env_read("PAPERLESS_URL")
    pp_tok = env_read("PAPERLESS_TOKEN")
    result = {}
    pp_enabled = (env_read("PAPERLESS_ENABLED") or "true").strip().lower() \
        not in ("0", "false", "no", "off")
    if pp_enabled:
        st, body = call_api("GET", pp_url + "/api/documents/?page_size=1",
                            {"Authorization": "Token " + (pp_tok or "")})
        result["paperless_read"] = (st == 200)
        if st != 200:
            result["error"] = "Paperless read failed (HTTP %s)" % st
            return result
    else:
        result["paperless_read"] = None
    target = (env_read("BOOKING_TARGET") or "ebk").strip().lower()
    if target == "sparky":
        return do_test_sparky(result, keep)
    if target == "firefly":
        return do_test_firefly(result, keep)
    if target == "both":
        result = do_test_ebk(result, keep)
        if not result.get("error"):
            result = do_test_sparky(result, keep)
        return result
    if target == "ebk_firefly":
        result = do_test_ebk(result, keep)
        if not result.get("error"):
            result = do_test_firefly(result, keep)
        return result
    if target == "sparky_firefly":
        result = do_test_sparky(result, keep)
        if not result.get("error"):
            result = do_test_firefly(result, keep)
        return result
    if target == "all":
        # Parallele Ziele: alle drei testen; beim ersten Fehler stoppen
        # (die Meldung nennt das betroffene Ziel).
        for fn in (do_test_ebk, do_test_sparky, do_test_firefly):
            result = fn(result, keep)
            if result.get("error"):
                return result
        return result
    return do_test_ebk(result, keep)


def do_test_firefly(result, keep):
    """Firefly-III-Verbindungstest: 0.01 EUR-Testbuchung (Withdrawal)
    auf FIREFLY_ACCOUNT_ID. Ohne 'keep' wird sie sofort wieder
    geloescht (Firefly III bietet DELETE /transactions/{id}).
    Fehlende Kategorie legt Firefly III selbst an."""
    url = env_read("FIREFLY_URL")
    token = env_read("FIREFLY_TOKEN")
    acc = env_read("FIREFLY_ACCOUNT_ID")
    if not url or not token:
        result["error"] = ("Firefly III is not configured "
                           "(FIREFLY_URL/FIREFLY_TOKEN)")
        return result
    if not acc:
        result["error"] = "No expense account configured (FIREFLY_ACCOUNT_ID)"
        return result
    auth = {"Authorization": "Bearer " + token}
    cat = (env_read("FIREFLY_DEFAULT_CATEGORY")
           or env_read("EBK_DEFAULT_CATEGORY"))
    tx = {"type": "withdrawal",
          "date": time.strftime("%Y-%m-%dT%H:%M:%S"),
          "amount": "0.01",
          "description": "paperledger connection test",
          "source_id": acc,
          "destination_name": "Paperledger",
          "tags": ["paperledger"]}
    if cat:
        tx["category_name"] = cat
    st, body = call_api("POST", url + "/api/v1/transactions", auth,
                        {"transactions": [tx]})
    # Firefly III antwortet je nach Version mit 'data' als Objekt
    # (die angelegte Transaktion) ODER als Liste - beide akzeptieren.
    data = body.get("data") if isinstance(body, dict) else None
    if isinstance(data, dict):
        first = data
    elif isinstance(data, list) and data and isinstance(data[0], dict):
        first = data[0]
    else:
        first = {}
    txid = first.get("id")
    if st != 200 or not txid:
        detail = ""
        if isinstance(body, dict):
            detail = str(body.get("message") or "")[:200]
        result["error"] = ("Test booking failed (HTTP %s)%s"
                           % (st, ": " + detail if detail else ""))
        return result
    result["firefly_booked_id"] = str(txid)
    if not keep:
        st, _ = call_api("DELETE",
                         url + "/api/v1/transactions/" + str(txid), auth)
        result["deleted"] = bool(st in (200, 204))
    return result


def do_test_ebk(result, keep):
    ebk_url = env_read("EBK_URL")
    ebk_tok = env_read("EBK_TOKEN")
    acc = env_read("EBK_ACCOUNT_ID")
    def_cat = env_read("EBK_DEFAULT_CATEGORY")
    tz = env_read("EBK_TIMEZONE") or "Europe/Berlin"
    if not ebk_url:
        # Klarer Fehler statt Absturz: ohne EBK_URL wuerde der
        # Kategorien-Abruf eine ungueltige URL bauen.
        result["error"] = "ezBookkeeping is not configured (EBK_URL)"
        return result
    auth = {"Authorization": "Bearer " + ebk_tok, "X-Timezone-Name": tz}
    cat_id = None
    st, body = call_api("GET", ebk_url + "/api/v1/transaction/categories/list.json", auth)
    subs = []          # (id, full path) - only expense SUB-categories
    by_plain = {}       # plain name -> [ids]
    if st == 200:
        res = body.get("result")
        if isinstance(res, dict):
            def walk(items, prefix):
                for it in items or []:
                    if isinstance(it, dict):
                        full = prefix + str(it.get("name", ""))
                        kids = it.get("subCategories") or []
                        if kids:
                            walk(kids, full + " > ")
                        else:
                            subs.append((str(it.get("id")), full))
                            by_plain.setdefault(str(it.get("name", "")).lower(), []).append(str(it.get("id")))
            walk(res.get("2") or [], "")
    if def_cat:
        want = def_cat.lower()
        for sid, full in subs:
            if full.lower() == want:
                cat_id = sid
                break
        if not cat_id and len(by_plain.get(want) or []) == 1:
            cat_id = by_plain[want][0]
    if not cat_id:
        if not subs:
            result["error"] = ("No expense sub-category found in ezBookkeeping. "
                               "Bookings require a sub-category (e.g. 'Ausgaben > "
                               "Verschiedenes' below a primary category) - create "
                               "one in ezBookkeeping first.")
            return result
        cat_id, used = subs[0]
        result["category_used"] = used
        result["category_fallback"] = True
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
        detail = body.get("errorMessage") or ""
        result["error"] = "Test booking failed (HTTP %s)%s" % (st, ": " + detail if detail else "")
        return result
    txid = body["result"]["id"]
    result["booked_id"] = txid
    if not keep:
        st, body = call_api("POST", ebk_url + "/api/v1/transactions/delete.json", auth,
                            {"id": txid})
        result["deleted"] = bool(st == 200 and body.get("success"))
    return result


def do_finish():
    # The setup server intentionally keeps running so the configuration
    # can be adjusted later. Nothing to stop here.
    return {"ok": True, "message": "still-running"}


def do_log():
    """
    Activity log: the bridge's own service journal (journalctl -u
    paperledger) MERGED with the journal of the transient update unit
    (paperledger-update) - so update runs (downloads, health check,
    "Update complete") show up in the activity log as well. Only what
    paperledger itself logged - nothing is read from the connected
    services.
    """
    out = {"ok": False, "items": [], "dry_run": None}
    out["dry_run"] = (env_read("DRY_RUN") or "true").lower() != "false"
    # Aktivitaets-Log: ist IRGENDEIN Buchungsziel konfiguriert, reicht
    # das (firefly-only-Anlagen haetten sonst kein Log - der alte Check
    # verlangte pauschal EBK_URL).
    if not (env_read("EBK_URL") or env_read("SPARKY_URL")
            or env_read("FIREFLY_URL")):
        out["error"] = "not configured yet"
        return out
    try:
        r = subprocess.run(
            ["journalctl", "-u", BRIDGE_SERVICE, "-u", UPDATE_UNIT,
             "-u", AUTOUPDATE_UNIT,
             "--no-pager", "-n", "300",
             "-o", "json", "--output-fields",
             "__REALTIME_TIMESTAMP,PRIORITY,MESSAGE"],
            capture_output=True, text=True, timeout=15)
    except FileNotFoundError:
        out["error"] = "journalctl is not available in this container"
        return out
    except Exception as exc:
        out["error"] = "could not read the service journal: %s" % exc
        return out
    if r.returncode != 0:
        out["error"] = "journalctl failed (rc %s)" % r.returncode
        return out
    for line in r.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            ent = json.loads(line)
        except ValueError:
            continue
        if not isinstance(ent, dict):
            continue
        msg = ent.get("MESSAGE")
        if not isinstance(msg, str) or not msg.strip():
            continue
        # journald-Meta-Rauschen wegfiltern: das Abfragen der transienten
        # Update-Unit (paperledger-update existiert nur WAEHREND eines
        # Web-Updates als /run/systemd/transient/...-Datei) loggt journald
        # selbst als 'Failed to open ...' - das ist kein Dienst-Fehler.
        if "/run/systemd/transient/" in msg and "Failed to open" in msg:
            continue
        ts = None
        try:
            raw = float(ent.get("__REALTIME_TIMESTAMP") or 0)
            ts = raw / 1000000.0 if raw > 0 else None
        except (TypeError, ValueError):
            pass
        prio = str(ent.get("PRIORITY") or "")
        level = "err" if prio in ("2", "3") else ("warn" if prio == "4" else "info")
        out["items"].append({"time": ts, "level": level, "msg": msg})
    out["items"].reverse()  # journalctl liefert aelteste zuerst - neueste zuerst
    out["ok"] = True
    return out


# Endungen/Units, die KEINE Hostnamen sind: Dateipfade (paperledger.py,
# server-certs.pem, state.db), systemd-Units (paperledger.service) und
# aehnliche Token bleiben im exportierten Log lesbar.
LOG_KEEP_LABELS = {
    "service", "timer", "socket", "target", "mount", "path", "slice",
    "scope", "device", "swap", "py", "sh", "pem", "crt", "key", "conf",
    "ini", "db", "log", "txt", "json", "js", "css", "html", "md", "tar",
    "zst", "gz", "xz", "bak", "lock", "env", "cfg",
}


def anonymize_log(text):
    """
    Maskiert IP-Adressen, Host-/Domainnamen und E-Mail-Adressen fuer den
    Log-Export. Jeder DISTINCT Wert bekommt eine stabile Nummer
    ([IP-1], [Host-1], [E-Mail-1], ...), damit Zusammenhaenge im Log
    lesbar bleiben (gleiche Adresse = gleiche Nummer). Zeitstempel,
    Versionen, Dateipfade, systemd-Units und die oeffentliche GitHub-
    Update-Quelle bleiben unveraendert.
    """
    maps = {"ip": {}, "host": {}, "mail": {}}

    def sub_mail(m):
        v = m.group(0).lower()
        if v not in maps["mail"]:
            maps["mail"][v] = "[E-Mail-%d]" % (len(maps["mail"]) + 1)
        return maps["mail"][v]

    def sub_ip(m):
        v = m.group(0)
        if v not in maps["ip"]:
            maps["ip"][v] = "[IP-%d]" % (len(maps["ip"]) + 1)
        return maps["ip"][v]

    def sub_v6(m):
        v = m.group(0)
        # reine Zeitstempel wie 13:40:52 enthalten keine Hex-Buchstaben
        # und kein '::' - sie bleiben unberuehrt
        if not (re.search(r"[A-Fa-f]", v) or "::" in v):
            return v
        if v not in maps["ip"]:
            maps["ip"][v] = "[IP-%d]" % (len(maps["ip"]) + 1)
        return maps["ip"][v]

    def sub_dom(m):
        v = m.group(0)
        low = v.lower()
        last = low.rsplit(".", 1)[-1]
        if last in LOG_KEEP_LABELS:
            return v
        # GitHub als Update-Quelle ist oeffentlich bekannt und fuer die
        # Fehleranalyse relevant - nicht maskieren
        if low == "github.com" or low.endswith(".github.com") or \
                low.endswith(".githubusercontent.com"):
            return v
        if low not in maps["host"]:
            maps["host"][low] = "[Host-%d]" % (len(maps["host"]) + 1)
        return maps["host"][low]

    # 1) E-Mail-Adressen zuerst (sonst wuerde ihr Domain-Teil einzeln
    #    als Hostname maskiert)
    text = re.sub(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}",
                  sub_mail, text)
    # 2) IPv4
    text = re.sub(r"(?<!\d)(?:\d{1,3}\.){3}\d{1,3}(?!\d)", sub_ip, text)
    # 3) IPv6: alles mit '::' (komprimierte Schreibweise) sowie die
    #    Vollform mit 8 Gruppen. Reine Zeitstempel wie 13:40:52 enthalten
    #    kein '::' und bleiben unberuehrt.
    text = re.sub(r"(?<![:\w])[0-9A-Fa-f:]*::[0-9A-Fa-f:]*(?![:\w])",
                  sub_v6, text)
    text = re.sub(r"(?<![:\w])(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}(?![:\w])",
                  sub_v6, text)
    # 4) Host-/Domainnamen: gepunkteter Name mit Buchstaben-Endung
    text = re.sub(r"(?<![\w.-])(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+"
                  r"[A-Za-z]{2,}(?![\w-])", sub_dom, text)
    return text


def do_logexport():
    """
    Protokoll als exportierbarer Text: dieselben Zeilen wie die
    Protokoll-Karte (inklusive Update-Unit), vor dem Export anonymisiert
    (IP-Adressen, Host-/Domainnamen, E-Mail-Adressen). Gedacht fuer
    Bugreports - die Datei enthält keine Adressen der eigenen Infrastruktur.
    """
    r = do_log()
    if not r.get("ok"):
        return {"ok": False, "error": r.get("error") or "log not readable"}
    import datetime
    try:
        now = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    except Exception:
        now = ""
    head = [
        "# paperledger log export",
        "# version: %s" % app_version(),
        "# channel: %s" % (current_channel()),
        "# dry_run: %s" % r.get("dry_run"),
        "# created: %s" % now,
        "# IP addresses, hostnames/domains and e-mail addresses are",
        "# anonymized ([IP-n] / [Host-n] / [E-Mail-n]); each distinct value",
        "# keeps its number, so the log stays readable.",
        "",
    ]
    lines = []
    for it in r.get("items") or []:
        ts = ""
        if it.get("time"):
            try:
                ts = datetime.datetime.fromtimestamp(
                    it["time"]).strftime("%Y-%m-%d %H:%M:%S")
            except Exception:
                ts = ""
        lvl = (it.get("level") or "info").upper()
        lines.append("%s %-5s %s" % (ts, lvl, it.get("msg") or ""))
    return {"ok": True, "text": anonymize_log("\n".join(head + lines)) + "\n"}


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
--acc:#4f8cff;--ok:#3fb96e;--err:#e05555;--warn:#e0a34f;--inp:#101318;
--hintbg:#101724;--hintln:#23364f;--tag:#232a37;--mono:#0c0e12}
html.light{--bg:#eef1f6;--card:#ffffff;--line:#d5dae4;--tx:#1a2230;--dim:#5b6676;
--inp:#f4f6fa;--hintbg:#e8effc;--hintln:#c4d4f0;--tag:#e2e7f0;--mono:#f0f2f7}
*{box-sizing:border-box}
body{margin:0;font:15px/1.5 system-ui,Segoe UI,Roboto,sans-serif;background:var(--bg);color:var(--tx)}
.wrap{max-width:880px;margin:0 auto;padding:24px 16px 80px}
h1{font-size:22px;margin:0 0 4px}
h1 small{color:var(--dim);font-weight:400;font-size:14px}
.toprow{display:flex;align-items:center;justify-content:space-between;gap:12px}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;
padding:20px;margin:16px 0}
.card h2{font-size:16px;margin:0 0 12px;color:var(--acc)}
.card h3{font-size:14px;margin:16px 0 8px}
label{display:block;margin:10px 0 4px;color:var(--dim);font-size:13px}
input[type=text],input[type=password],input[type=date],select,textarea{width:100%;
padding:9px 11px;border:1px solid var(--line);border-radius:8px;background:var(--inp);color:var(--tx);
font:inherit}
textarea{min-height:70px;resize:vertical}
button{padding:9px 16px;border:0;border-radius:8px;background:var(--acc);
color:#fff;font:inherit;cursor:pointer;margin-top:10px}
button.sec{background:var(--tag);color:var(--tx)}
button.sec.on{border:1px solid var(--acc);color:var(--tx)}
button.dng{background:var(--err);color:#fff}
/* Ziel-Mehrfachauswahl in der Absender-Tabelle */
.msWrap{position:relative}
button.msBtn{width:100%;text-align:left;background:var(--card);color:var(--tx);
  border:1px solid var(--line);padding:0 10px;font-size:13px;
  height:34px;box-sizing:border-box}
.fltRow td{border:0;padding:0 6px 10px 0}
.fltRow input[type=text]{height:34px;box-sizing:border-box;padding:0 10px}
.msPanel{position:absolute;left:0;top:calc(100% + 4px);z-index:40;min-width:190px;
  background:var(--card);border:1px solid var(--line);border-radius:8px;
  padding:6px;box-shadow:0 8px 22px rgba(0,0,0,.45)}
.msOpt{display:flex;gap:8px;align-items:center;padding:5px 8px;border-radius:6px;
  cursor:pointer;white-space:nowrap;font-size:13px}
.msOpt:hover{background:var(--bg)}
.msOff{color:var(--dim);text-align:center}
/* Felder je Ziel untereinander (statt je Ziel 2 Spalten) */
.tgtFields{min-width:0}
.tgtLine{display:flex;gap:6px;align-items:center;margin:3px 0}
.tgtLine select{flex:1;min-width:90px}
.tgtName{flex:0 0 auto;min-width:86px;font-size:12px;color:var(--dim)}
.setnav{margin-bottom:4px;display:flex;gap:8px;flex-wrap:wrap}
.setnav>div{flex:0 1 auto;min-width:0}
.setnav button{padding:7px 12px;margin-top:0}
.permrow{display:flex;flex-wrap:wrap;gap:2px 18px;margin-top:6px}
.permrow .check{margin-top:0}
button:disabled{opacity:.5;cursor:default}
.hint{background:var(--hintbg);border:1px solid var(--hintln);border-left:3px solid var(--acc);
border-radius:8px;padding:10px 14px;color:var(--dim);font-size:13px;margin-top:8px}
.hint b{color:var(--tx)}
.hint code{background:var(--mono);padding:1px 5px;border-radius:4px}
.status{margin-top:8px;font-size:14px;min-height:20px}
.ok{color:var(--ok)}.err{color:var(--err)}.warn{color:var(--warn)}
.row{display:flex;gap:12px;flex-wrap:wrap}
.row>div{flex:1;min-width:220px}
.updrow{display:flex;gap:12px;flex-wrap:wrap;margin-top:12px;align-items:stretch}
.updbtns{display:flex;flex-direction:column;gap:6px;flex:0 1 250px;min-width:220px}
.updbtns .sec{width:100%}
.updchg{flex:1 1 320px;min-width:260px}
.updchg .chg{max-height:17em}
#totpQr svg{background:#fff;border-radius:6px;padding:6px;display:block;max-width:200px;height:auto}
.tag{display:inline-block;background:var(--tag);border-radius:6px;padding:2px 8px;
margin:2px 4px 2px 0;font-size:13px;cursor:pointer}
.tag:hover{background:var(--acc);color:#fff}
.check{display:flex;align-items:center;gap:8px;margin-top:12px;color:var(--tx);font-size:14px}
.check input{width:auto}
.mono{font-family:ui-monospace,Consolas,monospace;background:var(--mono);
padding:8px 10px;border-radius:6px;overflow:auto;font-size:13px}
.steps{display:flex;gap:8px;margin:18px 0 0;flex-wrap:wrap}
.steps span{flex:1;text-align:center;padding:6px;border-bottom:2px solid var(--line);
color:var(--dim);font-size:13px;min-width:100px}
.steps span.on{border-color:var(--acc);color:var(--tx)}
.hidden{display:none}
.alpha{background:#3a1414;border:1px solid #7a2020;border-left:4px solid #e05555;
border-radius:8px;padding:12px 16px;margin:14px 0;color:#ffb3b3;font-size:14px}
html.light .alpha{background:#fdeaea;border-color:#f3b8b8;color:#8f2020}
hr{border:0;border-top:1px solid var(--line);margin:18px 0}
table.log{width:100%;border-collapse:collapse;font-size:13px;margin-top:10px}
table.log th,table.log td{border-bottom:1px solid var(--line);padding:6px 8px;text-align:left;vertical-align:top}
table.log th{color:var(--dim);font-weight:400}
table.log td.lvl-err{color:var(--err)}
table.log td.lvl-warn{color:var(--warn)}
.modal{position:fixed;inset:0;background:rgba(0,0,0,.55);display:flex;align-items:center;justify-content:center;z-index:50}
.modal.hidden{display:none}
.modal .mcard{background:var(--card);border:1px solid var(--line);border-radius:10px;max-width:520px;padding:20px;margin:16px}
.chgtitle{margin-top:12px;font-weight:600;color:var(--tx);font-size:14px}
.chg{max-height:12em;overflow:auto;white-space:pre-wrap;background:var(--hintbg);border:1px solid var(--hintln);border-radius:6px;padding:8px 10px;margin:6px 0 10px 0;font:12px/1.5 var(--mono);color:var(--tx)}
.badge{display:inline-block;background:var(--tag);border-radius:6px;padding:1px 6px;font-size:11px}
ol.wf{margin:8px 0 0;padding-left:22px}
ol.wf li{margin-bottom:8px}
ul.wfkv{margin:6px 0;padding:0;list-style:none}
ul.wfkv li{font-family:ui-monospace,Consolas,monospace;font-size:13px;margin:2px 0}
</style>
</head>
<body><div class="wrap">
<div class="alpha" id="alphaBox"></div>
<div class="toprow">
<h1>Paperledger <small id="subtitle"></small></h1>
<div style="display:flex;gap:8px;flex-wrap:wrap">
<button class="sec" id="settingsBtn" style="margin-top:0"></button>
<button class="sec hidden" id="logoutBtn" style="margin-top:0"></button>
</div>
</div>
<div class="card hidden" id="settingsCard">
  <div class="row" style="align-items:center;justify-content:space-between">
    <h2 id="setTitle" style="margin:0"></h2>
    <button class="sec" id="setBack"></button>
  </div>
  <div class="setnav" style="margin:12px 0">
    <div><button class="sec" id="navGeneral"></button></div>
    <div><button class="sec" id="navAccounts"></button></div>
    <div><button class="sec" id="navMail"></button></div>
    <div><button class="sec" id="navServices"></button></div>
    <div><button class="sec" id="navBackup"></button></div>
    <div><button class="sec" id="navUpdates"></button></div>
  </div>
  <div class="setnav hidden" id="svcNav" style="margin:0 0 12px 0">
    <div><button class="sec" id="svcSel"></button></div>
    <div><button class="sec" id="svcMap"></button></div>
    <div><button class="sec" id="svcMailImport"></button></div>
    <div><button class="sec" id="svcPaperless"></button></div>
    <div><button class="sec" id="svcEbk"></button></div>
    <div><button class="sec" id="svcSparky"></button></div>
    <div><button class="sec" id="svcFirefly"></button></div>
  </div>
  <div id="pageGeneral">
  <div class="row">
    <div><label id="lblLang"></label>
      <select id="selLang"><option value="de">Deutsch</option><option value="en">English</option></select></div>
    <div><label id="lblTheme"></label>
      <select id="selTheme"><option value="system"></option><option value="light"></option><option value="dark"></option></select></div>
    <div><label id="lblWarn"></label>
      <input type="text" id="warnDays" style="max-width:110px"></div>
  </div>
  <hr>
  <h4 id="genBookLbl"></h4>
  <div class="row">
    <div><label id="tzLbl"></label><input type="text" id="genTz" style="max-width:180px"></div>
  </div>
  <div class="hint" id="tzHintEl"></div>
  <div class="row">
    <div><label id="maxLbl"></label><input type="text" id="genMax" style="max-width:110px"></div>
  </div>
  <div class="hint" id="maxHintEl"></div>
  <div class="check"><input type="checkbox" id="genDry"><label style="margin:0" for="genDry" id="dryLbl"></label></div>
  <div class="check"><input type="checkbox" id="genStrict"><label style="margin:0" for="genStrict" id="strictLbl"></label></div>
  <div class="check"><input type="checkbox" id="genAtt"><label style="margin:0" for="genAtt" id="attLbl"></label></div>
  <div class="hint" id="attHintEl"></div>
  <button class="sec" id="genSave"></button>
  <div class="status" id="genSaveStatus"></div>
  </div>
  <div class="hidden" id="pageUpdates">
  <div class="row">
    <div><label id="lblChan"></label>
      <select id="selChan"><option value="main"></option><option value="nightly"></option></select></div>
  </div>
  <div class="hint" id="chanHint"></div>
  <div class="check"><input type="checkbox" id="autoUpd"><label style="margin:0" for="autoUpd" id="autoUpdLbl"></label></div>
  <div class="hint" id="autoUpdHint"></div>
  <div class="row">
    <div><label id="auFreqLbl"></label>
      <select id="auFreq"><option value="daily" id="auFreqDaily"></option><option value="weekly" id="auFreqWeekly"></option><option value="monthly" id="auFreqMonthly"></option></select></div>
    <div><label id="auTimeLbl"></label><input type="text" id="auTime" style="max-width:110px" placeholder="04:30"></div>
  </div>
  <div class="check"><input type="checkbox" id="auNightly"><label style="margin:0" for="auNightly" id="auNightlyLbl"></label></div>
  <div class="hint" id="auNightlyHint"></div>
  <div class="status" id="auStatus"></div>
  <div class="updrow">
    <div class="updbtns">
      <button class="sec" id="verBtn"></button>
      <button class="sec hidden" id="mainBtn"></button>
      <button class="sec hidden" id="updRunBtn"></button>
    </div>
    <div class="updchg">
      <div class="chgtitle hidden" id="verChgTitle"></div>
      <pre class="chg hidden" id="verChg"></pre>
    </div>
  </div>
  <div class="row" style="margin-top:12px">
    <div><label id="lblVer"></label>
      <span id="verOut" class="mono"></span></div>
  </div>
  <div class="hint" id="verRes"></div>
  </div>
  <div class="hidden" id="pageMail">
  <div class="hint" id="mailHint" style="margin-top:0"></div>
    <div class="row">
      <div><label id="lblMailUser"></label><input type="text" id="mMailUser" autocomplete="off"></div>
      <div><label id="lblMailFrom"></label><input type="text" id="mMailFrom" autocomplete="off"></div>
      <div><label id="lblNotifyTo"></label><input type="text" id="mNotifyTo" autocomplete="off"></div>
    </div>
    <div class="row">
      <div><label id="lblMailPass"></label><input type="password" id="mMailPass" autocomplete="new-password"></div>
    </div>
    <h3 id="lblSmtpHdr"></h3>
    <div class="row">
      <div><label id="lblSmtpHost"></label><input type="text" id="mSmtpHost" autocomplete="off"></div>
      <div><label id="lblSmtpPort"></label><input type="text" id="mSmtpPort" style="max-width:110px"></div>
      <div><label id="lblSmtpTls"></label><select id="mSmtpTls"><option value="starttls">STARTTLS</option><option value="ssl">SSL/TLS</option><option value="none">OFF</option></select></div>
    </div>
    <div class="row">
      <div><label id="lblSmtpUser"></label><input type="text" id="mSmtpUser" autocomplete="off"></div>
      <div><label id="lblSmtpPass"></label><input type="password" id="mSmtpPass" autocomplete="new-password"></div>
    </div>
    <h3 id="lblImapHdr"></h3>
    <div class="row">
      <div><label id="lblImapHost"></label><input type="text" id="mImapHost" autocomplete="off"></div>
      <div><label id="lblImapPort"></label><input type="text" id="mImapPort" style="max-width:110px"></div>
      <div><label id="lblImapTls"></label><select id="mImapTls"><option value="ssl">SSL/TLS</option><option value="starttls">STARTTLS</option><option value="none">OFF</option></select></div>
    </div>
    <div class="row">
      <div><label id="lblImapFolder"></label><input type="text" id="mImapFolder" autocomplete="off"></div>
      <div><label id="lblImapUser"></label><input type="text" id="mImapUser" autocomplete="off"></div>
      <div><label id="lblImapPass"></label><input type="password" id="mImapPass" autocomplete="new-password"></div>
    </div>
    <h3 id="digLbl"></h3>
    <div class="hint" id="digHint"></div>
    <div class="row">
      <div><label id="digFreqLbl"></label>
        <select id="digFreq"><option value="never" id="digFreqNever"></option><option value="daily" id="digFreqDaily"></option><option value="weekly" id="digFreqWeekly"></option><option value="monthly" id="digFreqMonthly"></option></select></div>
    </div>
    <div class="check"><input type="checkbox" id="digBookings"><label style="margin:0" for="digBookings" id="digBookingsLbl"></label></div>
    <div class="check"><input type="checkbox" id="digStats"><label style="margin:0" for="digStats" id="digStatsLbl"></label></div>
    <div class="check"><input type="checkbox" id="digUpdates"><label style="margin:0" for="digUpdates" id="digUpdatesLbl"></label></div>
    <div class="check"><input type="checkbox" id="digLog"><label style="margin:0" for="digLog" id="digLogLbl"></label></div>
    <div id="digTestBox" class="hidden"><button class="sec" id="digTest"></button></div>
    <div class="status" id="digStatus"></div>
    <div class="row" style="margin-top:10px">
      <div><button class="sec" id="mailSave"></button></div>
      <div><button class="sec" id="mailTest"></button></div>
    </div>
    <div class="hint" id="mailTo"></div>
    <div class="status" id="mailStatus"></div>
  </div>
  <div class="hidden" id="pageMailImport">
    <div class="hint" id="miHint" style="margin-top:0"></div>
    <div class="row">
      <div><label id="miIntervalLbl"></label><input type="text" id="miInterval" style="max-width:110px"></div>
      <div><label id="miSinceLbl"></label><input type="text" id="miSince" style="max-width:110px"></div>
    </div>
    <label id="miModeLbl"></label>
    <select id="miMode"><option value="auto" id="miModeAuto" title=""></option><option value="text" id="miModeText" title=""></option><option value="pdf" id="miModePdf" title=""></option></select>
    <div class="hint hidden" id="miDblWarn"></div>
    <label id="miSendersLbl"></label>
    <textarea id="miSenders" rows="2"></textarea>
    <label id="miSubjectsLbl"></label>
    <textarea id="miSubjects" rows="2"></textarea>
    <div class="check"><input type="checkbox" id="miUnseen"><label style="margin:0" for="miUnseen" id="miUnseenLbl"></label></div>
    <div class="row" style="margin-top:10px">
      <div><button class="sec" id="miSave"></button></div>
      <div><button class="sec" id="miTest"></button></div>
      <div id="miForceBox" class="hidden"><button class="sec" id="miForce"></button></div>
    </div>
    <div class="status" id="miStatus"></div>
    <div id="miResults" class="status"></div>
  </div>
  <div class="hidden" id="pageSvcSel"><div id="selPageBody"></div></div>
  <div class="hidden" id="pagePaperless"><div id="ppPageBody"></div></div>
  <div class="hidden" id="pageSvcEbk"><div id="ebkSvcBody"></div></div>
  <div class="hidden" id="pageSvcSparky"><div id="spSvcBody"></div></div>
  <div class="hidden" id="pageSvcFirefly"><div id="ffSvcBody"></div></div>
  <div class="hidden" id="pageSvcMap"><div id="mapSvcBody"></div></div>
  <div class="hidden" id="pageBackup">
    <div class="hint" id="buHint" style="margin-top:0"></div>
    <div class="row" style="margin-top:10px">
      <div><button class="sec" id="buCreate"></button></div>
      <div><button class="sec" id="buRestoreLast"></button></div>
    </div>
    <div class="status" id="buStatus"></div>
    <div id="buList" class="status"></div>
    <hr>
    <button class="dng hidden" id="rstOpen"></button>
    <div class="hint" id="rstHint"></div>
  </div>
  <div class="hidden" id="pageAccounts">
    <h3 id="lblAcctSelf"></h3>
    <div class="row">
      <div><label id="lblAcctEmail"></label><input type="text" id="selfEmail" autocomplete="username"></div>
    </div>
    <div class="row">
      <div><label id="lblAcctOldPw"></label><input type="password" id="selfOld" autocomplete="current-password"></div>
      <div><label id="lblAcctNewPw"></label><input type="password" id="selfNew" autocomplete="new-password"></div>
    </div>
    <div class="hint" id="selfHint"></div>
    <button class="sec" id="selfSave"></button>
    <div class="status" id="selfStatus"></div>
    <hr>
    <h3 id="lbl2fa"></h3>
    <div class="hint" id="totpState"></div>
    <div style="margin-top:10px;display:flex;gap:8px;justify-content:flex-start;flex-wrap:wrap">
      <button class="sec" id="totpOn"></button>
      <button class="sec hidden" id="totpOff"></button>
    </div>
    <div class="hidden" id="totpBox">
      <div class="hint" id="totpHint"></div>
      <div id="totpQr" style="margin:10px 0"></div>
      <div class="mono" id="totpSecret" style="word-break:break-all"></div>
      <div class="row" style="margin-top:10px">
        <div><label id="lblTotpCode"></label><input type="text" id="totpCode" inputmode="numeric" maxlength="6" style="max-width:140px"></div>
      </div>
      <button class="sec" id="totpGo"></button>
      <div class="status" id="totpStatus"></div>
    </div>
    <div class="hidden" id="totpCodesBox">
      <div class="hint" id="totpBackupHint"></div>
      <pre class="mono" id="totpCodes" style="white-space:pre-wrap;word-break:break-all;margin-top:8px"></pre>
    </div>
    <div id="acctAdmin">
      <hr>
      <h3 id="lblAcctList"></h3>
      <div id="acctList" class="status"></div>
      <hr>
      <h3 id="lblAcctNew"></h3>
      <div class="row">
        <div><label id="lblAcctNewEmail"></label><input type="text" id="newEmail" autocomplete="off"></div>
        <div><label id="lblAcctNewPw2"></label><input type="password" id="newPass" autocomplete="new-password"></div>
      </div>
      <div class="hint" id="permHint"></div>
      <div class="permrow" id="permBoxes"></div>
      <button class="sec" id="acctCreate"></button>
      <div class="status" id="acctStatus"></div>
    </div>
  </div>
  <div class="modal hidden" id="dgModal">
    <div class="mcard">
      <h2 id="dgTitle"></h2>
      <div class="hint" id="dgText"></div>
      <div class="check"><input type="checkbox" id="dgChk"><label style="margin:0" for="dgChk" id="dgChkLbl"></label></div>
      <button class="sec" id="dgCancel"></button>
      <button class="sec" id="dgGo" disabled></button>
    </div>
  </div>
  <div class="modal hidden" id="updModal">
    <div class="mcard">
      <h2 id="updTitle"></h2>
      <div class="hint" id="updText"></div>
      <div class="chgtitle" id="updChgTitle"></div>
      <pre class="chg" id="updChg"></pre>
      <div class="check hidden" id="updNightWrap"><input type="checkbox" id="updChk"><label style="margin:0" for="updChk" id="updChkLbl"></label></div>
      <pre class="chg hidden" id="updOut"></pre>
      <button class="sec" id="updClose"></button>
      <button class="sec" id="updGo" disabled></button>
    </div>
  </div>
  <div class="modal hidden" id="aboutModal">
    <div class="mcard">
      <h2 id="aboutTitle"></h2>
      <div id="aboutBody" style="max-height:60vh;overflow:auto;font-size:0.95em"></div>
      <button class="sec" id="aboutClose"></button>
    </div>
  </div>
  <div class="modal hidden" id="rstModal">
    <div class="mcard">
      <h2 id="rstTitle"></h2>
      <div class="hint" id="rstText"></div>
      <div class="chgtitle" id="rstMore"></div>
      <div class="check"><input type="checkbox" id="rstMail"><label style="margin:0" for="rstMail" id="rstMailLbl"></label></div>
      <div class="check"><input type="checkbox" id="rstHist"><label style="margin:0" for="rstHist" id="rstHistLbl"></label></div>
      <div class="hint" id="rstHistWarn"></div>
      <div class="check"><input type="checkbox" id="rstBu"><label style="margin:0" for="rstBu" id="rstBuLbl"></label></div>
      <div class="hint" id="rstBuWarn"></div>
      <div class="check"><input type="checkbox" id="rstAu"><label style="margin:0" for="rstAu" id="rstAuLbl"></label></div>
      <div class="check"><input type="checkbox" id="rstChk"><label style="margin:0" for="rstChk" id="rstChkLbl"></label></div>
      <button class="sec" id="rstClose"></button>
      <button class="dng" id="rstGo" disabled></button>
    </div>
  </div>
  <div class="modal hidden" id="noteModal">
    <div class="mcard">
      <h2 id="noteTitle"></h2>
      <div class="hint" id="noteText"></div>
      <div class="chgtitle" id="noteChgTitle"></div>
      <pre class="chg" id="noteChg"></pre>
      <button class="sec" id="noteClose"></button>
    </div>
  </div>
</div>
<div id="app"></div>
</div>
<script>
"use strict";
const app = document.getElementById("app");
let data = {accounts: [], categories: [], pp: {}, ebk: {}, state: {}, logged: false};
// Version der AUSGELIEFERTEN Seite (ersetzt der Server beim Abruf).
// Weicht sie von der installierten Version aus /api/state ab, haelt der
// Browser eine veraltete Seite vor - init() laedt dann genau einmal neu.
const PAGE_VERSION = "__PL_VERSION__";
// Update-Kanal dieser Instanz (ersetzt der Server beim Abruf wie die
// Version): Nightly-Instanzen zeigen oben ein NIGHTLY-Banner statt des
// Beta-Banners, damit sofort sichtbar ist, dass eine Test-Version laeuft.
const PAGE_CHANNEL = "__PL_CHANNEL__";

const I18N = {
de: {
  alpha: "BETA-SOFTWARE (v__PL_VERSION__) - IN TESTPHASE.",
  alpha_text: "Dieses Projekt befindet sich in der Beta-Phase: die Kernfunktionen stehen, Fehler sind dennoch m\u00f6glich. Die Br\u00fccke kann falsche, fehlende oder doppelte Buchungen erzeugen - pr\u00fcfe die Buchungen mit dem Tag 'paperledger', bevor du den Monat abschlie\u00dft.",
  nightly_alpha: "NIGHTLY-BUILD (v__PL_VERSION__) - WENIGER GETESTET.",
  nightly_alpha_text: "Dies ist ein automatischer Test-Build aus dem Nightly-Kanal: weniger getestet als die Main-Version. Die Br\u00fccke kann falsche, fehlende oder doppelte Buchungen erzeugen - pr\u00fcfe die Buchungen mit dem Tag 'paperledger', bevor du den Monat abschlie\u00dft.",
  subtitle: "Einrichtung (Paperless-ngx &#8594; ezBookkeeping)",
  rst_btn: "Zurücksetzen",
  rst_title: "Einrichtung zurücksetzen",
  rst_hint: "Löscht die komplette Dienst-Konfiguration und startet die Ersteinrichtung neu.",
  rst_text: "Löscht die komplette Dienst-Konfiguration (.env): Paperless-ngx, ezBookkeeping, SparkyBudget, Mail-Import, Buchungsziel, Absender-Regeln und Webhook-Token. Die Brücke wird gestoppt, danach erscheint die Ersteinrichtung.",
  rst_chk: "Ich verstehe: Alle Dienst-Einstellungen werden gelöscht. Accounts, Mail-Konto, Backups und Buchungsverlauf bleiben erhalten.",
  rst_more: "Zusätzlich löschen (freiwillig - Standard: alles bleibt):",
  rst_mail_lbl: "Mail-Konto (SMTP/IMAP-Zugang) löschen",
  rst_hist_lbl: "Buchungsverlauf (state.db) löschen",
  rst_hist_warn: "Achtung: Danach kann die Brücke bereits gebuchte Dokumente und Mails erneut buchen (Doppelbuchungen).",
  rst_bu_lbl: "Alle Backups löschen",
  rst_bu_warn: "Achtung: Danach gibt es keinen Weg zurück zu einem früheren Zustand.",
  rst_au_lbl: "Auto-Update-Timer deaktivieren",
  rst_go: "Zurücksetzen und neu einrichten",
  settings: "Einstellungen",
  language: "Sprache",
  appearance: "Darstellung",
  th_system: "System", th_light: "Hell", th_dark: "Dunkel",
  warn_days: "Token-Ablauf-Warnung ab (Tage)",
  update_channel: "Update-Kanal",
  chan_main: "Main (stabile Versionen)",
  chan_nightly: "Nightly (Test-Versionen)",
  chan_hint: "Bestimmt, aus welchem Branch der Befehl 'update' im Container die neue Version l\u00e4dt.",
  au_lbl: "Auto-Update aktivieren",
  au_hint: "Installiert automatisch neue Versionen im Container (systemd-Timer, mit Backup + Rollback wie ein normales Update). H\u00e4ufigkeit und Uhrzeit stellst du unten ein; der Timer pr\u00fcft Kanal und Schalter selbst.",
  au_freq: "H\u00e4ufigkeit",
  au_daily: "T\u00e4glich",
  au_weekly: "W\u00f6chentlich (montags)",
  au_monthly: "Monatlich (jeweils am 1.)",
  au_time: "Uhrzeit (HH:MM)",
  au_nightly_lbl: "Auto-Updates auch im Nightly-Kanal",
  au_nightly_hint: "Achtung: Nightly-Builds sind weniger getestet. Mit diesem Schalter installiert der Timer automatisch neue Nightly-Versionen - pr\u00fcfe danach deine Buchungen (Tag 'paperledger'). Ohne den Schalter passiert auf dem Nightly-Kanal nichts.",
  au_saved: "Gespeichert - der systemd-Timer wurde angepasst.",
  au_timer_fail: "Hinweis: der Timer konnte im Container nicht neu geschrieben werden - beim n\u00e4chsten 'update'-Lauf wird er nachinstalliert.",
  au_next: "Geplanter n\u00e4chster Lauf: {t}.",
  ver_label: "Version",
  ver_check: "Nach Updates suchen",
  ver_latest: "Letzte \u00c4nderungen",
  ver_checking: "Pr\u00fcfe GitHub ...",
  ver_current: "Kein Update verf\u00fcgbar: {i} ist aktuell (Kanal {c}).",
  ver_available: "Neue Version verf\u00fcgbar: {i} -> {r}. Mit 'Update durchf\u00fchren' direkt hier installieren (oder 'update' in der Container-Konsole).",
  main_btn: "Zur letzten Main-Version wechseln",
  dg_title: "Zur letzten stabilen Version wechseln?",
  dg_text: "Der Update-Kanal wird auf Main gestellt und der n\u00e4chste 'update'-Lauf im Container installiert die letzte stabile Version - auch wenn sie \u00e4lter ist als die installierte Nightly (Downgrade). Funktionen j\u00fcngerer Nightly-Versionen k\u00f6nnen danach fehlen oder sich anders verhalten. Es wird automatisch ein Backup angelegt und bei einem Fehler zur\u00fcckgerollt; Buchungen in den Buchungszielen werden nicht ver\u00e4ndert. Der Wechsel wird nicht automatisch ausgef\u00fchrt: Starte danach das Update \u00fcber 'Update durchf\u00fchren' auf dieser Seite (oder 'update' in der Container-Konsole).",
  dg_chk: "Ich m\u00f6chte bewusst zur stabilen Version zur\u00fcckkehren (Downgrade durchf\u00fchren)",
  dg_cancel: "Abbrechen",
  dg_go: "Wechsel durchf\u00fchren",
  dg_done: "Kanal auf Main gestellt, Downgrade einmalig freigegeben - das Update wird jetzt direkt ausgef\u00fchrt (siehe Dialog).",
  upd_run: "Update durchf\u00fchren",
  upd_title: "Update durchf\u00fchren",
  upd_text: "Aktualisiert auf Version {r} (Kanal: {c}). Ablauf: Dateien laden, Syntax pr\u00fcfen, Backup anlegen, Dienste neu starten, Health-Check - bei einem Fehler wird automatisch zur\u00fcckgerollt. W\u00e4hrend des Neustarts verliert diese Seite kurz die Verbindung, das Update l\u00e4uft im Container weiter.",
  upd_chg: "Changelog (neue Abschnitte):",
  upd_nochg: "(Changelog nicht erreichbar)",
  upd_night: "Ich verstehe: Nightly-Builds sind weniger getestet. Ich pr\u00fcfe danach meine Buchungen (Tag 'paperledger').",
  upd_start: "Update starten",
  upd_close: "Schlie\u00dfen",
  upd_started: "Update gestartet - Protokoll:",
  upd_reconn: "(Setup-Server startet neu - warte auf Verbindung ...)",
  upd_done: "Update abgeschlossen: Version {v}. Die Seite l\u00e4dt neu - ggf. danach erneut anmelden.",
  upd_uptodate: "Keine \u00c4nderung n\u00f6tig: bereits aktuell ({v}).",
  upd_fail: "Update nicht erfolgreich (siehe Protokoll). Installierte Version: {v}.",
  upd_timeout: "Das Update dauert ungew\u00f6hnlich lange - bitte sp\u00e4ter erneut pr\u00fcfen oder die Container-Konsole kontrollieren.",
  login_title: "Anmelden",
  email: "E-Mail-Adresse",
  password: "Passwort",
  login_btn: "Anmelden",
  login_wrong: "E-Mail oder Passwort ist falsch.",
  login_hint: "Melde dich mit deiner E-Mail-Adresse und deinem Passwort an. Nach 5 fehlgeschlagenen Versuchen sperrt die Anmeldung f\u00fcr 15 Minuten.",
  create_title: "Konto erstellen (Erstaufruf)",
  create_hint: "Dies ist der erste Aufruf der Einrichtungsseite. Lege hier das Login-Konto an (E-Mail-Adresse + Passwort). Das Passwort wird nur als Hash im Container gespeichert; ein zweiter Faktor ist f\u00fcr eine sp\u00e4tere Version geplant.",
  pw_repeat: "Passwort wiederholen",
  create_btn: "Konto anlegen",
  logout: "Abmelden",
  steps: ["Dienste", "Buchung", "Speichern", "Test & Arbeitsablauf"],
  use_title: "Welche Dienste soll PaperLedger nutzen?",
  use_pp_lbl: "Paperless-ngx einrichten (Dokumente &#8594; Buchungen \u00fcber den Webhook)",
  use_pp_toggle: "Paperless-ngx nutzen",
  use_mi_lbl: "Mail-Import einrichten (Rechnungen aus dem Postfach buchen)",
  sel_save_hint: "Die Buchungsziele erhalten die erkannten Buchungen aus den ausgew\u00e4hlten Quellen. Beim Umschalten bleiben die Zugangsdaten aller Dienste erhalten.",
  sel_tgt_none: "Mindestens ein Buchungsziel muss ausgew\u00e4hlt sein.",
  src_lbl: "Quellen",
  dst_lbl: "Ziele (Buchhaltung)",
  tgt_lbl: "Buchungsziel",
  tgt_ebk: "ezBookkeeping (API-Token)",
  tgt_sparky: "SparkyBudget (Web-Login)",
  ff_soon: "Kommt bald (Work in Progress) - Felder sind gesperrt.",
  ff_note: "In Arbeit (Coming soon): Actual Budget, Nextcloud (Import-Quelle), direkter PDF-/Foto-Import. Diese Funktionen werden nach und nach freigeschaltet.",
  ff_tok_lbl: "Personal Access Token (PAT)",
  ff_hint: "Token in Firefly III erstellen: oben rechts auf den Benutzer -> \"Remote access and tokens\" -> im Abschnitt \"Personal Access Tokens\" auf \"Create new token\" (Name frei wählbar, Token nur einmal sichtbar). Firefly III bucht als Withdrawal auf das gewählte Konto, der Absender wird als Gegenkonto angelegt.",
  ff_acc_lbl: "Konto f\u00fcr Ausgaben (FIREFLY_ACCOUNT_ID)",
  ff_defcat_lbl: "Standard-Kategorie (Firefly III)",
  ff_ok: "Firefly III verbunden: {a} Konten, {c} Kategorien.",
  tgt_std: "Standard",
  tgt_col: "Ziel",
  cat_acc_lbl: "Kategorie & Konto je Ziel",
  filter_senders_lbl: "Absender filtern",
  filter_tgt_lbl: "Ziel-Filter",
  filter_all: "alle Ziele",
  prim_lbl: "Hauptziel (Standard-Ziel für Absender ohne eigene Zuordnung)",
  err_prim_active: "Das Hauptziel muss eines der aktiven Ziele sein.",
  err_no_subcat: "Keine Ausgabe-Unterkategorie in ezBookkeeping gefunden. Buchungen benötigen eine Unterkategorie (z. B. 'Ausgaben > Verschiedenes' unter einer Hauptkategorie) - lege zuerst eine in ezBookkeeping an.",
  err_sparky_nocfg: "SparkyBudget ist nicht konfiguriert (SPARKY_URL)",
  err_sparky_login: "SparkyBudget-Login fehlgeschlagen: {d}",
  err_sparky_acc: "Konto '{a}' wurde in SparkyBudget nicht gefunden (vorhanden: {d})",
  err_sparky_noacc: "Kein Buchungskonto konfiguriert (SPARKY_ACCOUNT_ID)",
  err_testbook_d: "Testbuchung fehlgeschlagen: {d}",
  err_testbook_http: "Testbuchung fehlgeschlagen (HTTP {s})",
  err_testbook_http_d: "Testbuchung fehlgeschlagen (HTTP {s}): {d}",
  err_paperless_http: "Paperless konnte nicht gelesen werden (HTTP {s})",
  err_firefly_nocfg: "Firefly III ist nicht konfiguriert (FIREFLY_URL/FIREFLY_TOKEN)",
  err_firefly_noacc: "Kein Ausgaben-Konto konfiguriert (FIREFLY_ACCOUNT_ID)",
  err_ebk_nocfg: "ezBookkeeping ist nicht konfiguriert (EBK_URL)",
  sp_acc_lbl: "Konto f\u00fcr Ausgaben (SPARKY_ACCOUNT_ID)",
  sp_defcat_lbl: "Standard-Unterkategorie (SparkyBudget)",
  sparky: "SparkyBudget",
  sp_user: "Benutzername",
  sp_pass: "Passwort (SparkyBudget)",
  sp_cred_hint: "Web-Login von SparkyBudget (in dessen .env gesetzt: SPARKY_USER / SPARKY_PASS). SparkyBudget hat keine API-Tokens - die Br\u00fccke meldet sich mit diesem Login an.",
  sp_ok: "OK - Login funktioniert, {a} Konten, {c} Unterkategorien geladen.",
  acc_lbl_sparky: "Konto f\u00fcr Ausgaben (SparkyBudget)",
  cat_hint_sparky: "SparkyBudget arbeitet mit <b>Unterkategorien</b> - die Buchung setzt die Unterkategorie direkt, der Payee ist der Absender.",
  ct_sparky_nodel: "Testbuchung bleibt in SparkyBudget sichtbar (kein L\u00f6sch-Endpunkt) - bei Bedarf dort entfernen.",
  use_mi_note: "Mail-Konto und Import-Regeln richtest du nach dem Speichern ein: Einstellungen &#8594; Mail (Postfach) und Einstellungen &#8594; Dienste &#8594; Mail-Import (Regeln). Der Haken aktiviert den Import bereits; Absender/Keywords bleiben dabei als Ein-/Aus-Schalter ohne Datenverlust umstellbar.",
  nav_pp: "Paperless-ngx",
  nav_ebk: "ezBookkeeping",
  op_test: "Testfunktionen",
  stats_title: "Statistik",
  hist_title: "Verlauf",
  hist_btn: "Verlauf anzeigen",
  hist_refresh: "Aktualisieren",
  hist_none: "Noch keine Buchungen \u00fcber PaperLedger.",
  hist_cols: ["Zeit", "Quelle", "Betreff / Absender", "Betrag", "Kategorie"],
  hist_doc: "Dokument",
  hist_mail: "Mail",
  pp_off: "Deaktiviert - der Webhook bleibt inaktiv. Zugangsdaten und Einstellungen bleiben gespeichert; jederzeit wieder einschaltbar.",
  sv_save: "Speichern & Dienst neu starten",
  ctest_btn_mail: "Verbindungstest ausf\u00fchren (0,01-EUR-Testbuchung ins Buchungsziel)",
  bu_nav: "Backups",
  bu_hint: "Ein Backup enth\u00e4lt .env (Dienste + Token), setup.ini (Mail-Konto), setup.auth (Accounts) und state.db (Verlauf) als komprimierte Datei im Container - inklusive Geheimnisse, also nicht aus dem Container kopieren oder weitergeben. Vor jeder Wiederherstellung wird automatisch ein Sicherheits-Backup des aktuellen Zustands angelegt; die Br\u00fccke wird daf\u00fcr kurz neu gestartet.",
  bu_create: "Backup anlegen",
  bu_restore_last: "Letztes Backup wiederherstellen",
  bu_restore_arm: "Nochmal klicken, um das letzte Backup wirklich wiederherzustellen - der aktuelle Zustand wird \u00fcberschrieben.",
  bu_restore_arm1: "Nochmal klicken, um '{n}' wirklich wiederherzustellen - der aktuelle Zustand wird \u00fcberschrieben.",
  bu_created: "Backup angelegt: {n}",
  bu_restored: "Wiederhergestellt: {n}. Der Br\u00fcckendienst wurde neu gestartet; die Seite \u00fcbernimmt die Konfiguration beim n\u00e4chsten Laden.",
  bu_renamed: "Umbenannt zu '{n}'.",
  bu_deleted: "Backup '{n}' gel\u00f6scht.",
  bu_none: "Noch keine Backups vorhanden - lege eines an, bevor du an der Konfiguration experimentierst.",
  bu_cols: ["Name", "Erstellt", "Gr\u00f6\u00dfe", ""],
  bu_rename_prompt: "Neuer Name f\u00fcr das Backup (ohne Endung):",
  bu_del_arm: "Nochmal klicken, um '{n}' zu l\u00f6schen.",
  bu_restore_title: "Wiederherstellen",
  bu_rename_title: "Umbenennen",
  bu_delete_title: "L\u00f6schen",
  note_title: "Update durchgef\u00fchrt",
  note_text: "Version {f} wurde am {d} auf {t} aktualisiert (Kanal {c}). \u00dcberpr\u00fcfe im Zweifel deine Buchungen (Tag 'paperledger').",
  note_chg: "Changelog (seit der letzten Version):",
  scan_btn: "Netzwerk durchsuchen (optional)",
  scanning: "Durchsuche das lokale /24-Netzwerk ...",
  scan_pick: "Ergebnis anklicken zum \u00dcbernehmen:",
  scan_none: "Keine Dienste gefunden.",
  pp: "Paperless-ngx",
  ebk: "ezBookkeeping",
  url: "URL",
  api_token: "API-Token",
  test_conn: "Verbindung testen",
  testing: "Teste ...",
  pp_ok: "OK - Verbindung funktioniert ({n} Dokumente).",
  pp_tok_hint: "<b>Token finden (ab v3.x):</b> oben rechts auf den Benutzernamen klicken &#8594; <code>Mein Profil</code> &#8594; <code>API-Authentifizierungstoken</code>. Das Token bleibt dort dauerhaft sichtbar und kann jederzeit kopiert werden. Separat anlegbare Tokens gibt es nicht mehr; &#8222;Neu generieren&#8220; zieht das alte Token ung\u00fcltig.",
  ebk_tok_hint: "<b>Token finden:</b> Einstellungen &#8594; Sicherheit &#8594; Abschnitt <code>Ger\u00e4tesitzungen</code> &#8594; <code>Token generieren</code>. G\u00fcltigkeit 1-365 Tage, es gibt kein dauerhaftes Token - trage die Anzahl Tage hier ein (gleicher Wert wie in EBK), dann erinnert diese Seite dich rechtzeitig.",
  tok_until: "Token-G\u00fcltigkeit in Tagen (aus EBK: Ger\u00e4tesitzungen)",
  tok_none: "Noch kein Ablaufdatum hinterlegt. Tage-Zahl aus EBK eingeben - das Datum wird beim Speichern berechnet.",
  tok_in: "Gespeichertes Token l\u00e4uft ab am {d} (in {n} Tagen).",
  tok_preview: "Wird beim Speichern \u00fcbernommen: l\u00e4uft ab am {d} (in {n} Tagen).",
  tok_kept: "gespeichert - leer lassen zum Beibehalten",
  tok_expired: "Token ist am {d} abgelaufen - in ezBookkeeping neu generieren und hier neu speichern!",
  ebk_ok: "OK - Token funktioniert, {a} Konten, {c} Kategorien geladen.",
  cat_hint: "ezBookkeeping akzeptiert f\u00fcr Buchungen nur <b>Unterkategorien</b> - die Liste zeigt deshalb nur Ausgabe-Unterkategorien mit vollem Pfad.",
  choose_acc: "(Konto w\u00e4hlen)",
  no_cat: "-",
  acc_lbl: "Konto f\u00fcr Ausgaben (EBK_ACCOUNT_ID)",
  defcat_lbl: "Standardkategorie f\u00fcr nicht zugeordnete Absender",
  cat_lbl: "Kategorie je Absender (statt CATEGORY_MAP-JSON)",
  cat_load: "Absender erkennen",
  cat_hint2: "Die Absender werden aus allen Quellen erkannt - Korrespondenten aus Paperless-ngx und Absender bereits gesehener Mails (auch ignorierte und nicht gebuchte). Die Kategorie wird anhand des Namens automatisch vorgeschlagen und kann je Absender umgestellt werden. Zusätzlich kann hier je Absender ein abweichendes ezBookkeeping-Konto gewählt werden - Absender ohne Konto-Auswahl werden auf das oben gewhlte Standardkonto gebucht. Je Absender l\u00e4sst sich auch ein abweichendes SparkyBudget-Konto w\u00e4hlen (Spalte 'Konto (SparkyBudget)'). (Bestehende manuelle Regeln aus der gespeicherten Kategorie-Zuordnung werden beim Laden automatisch angewendet.)",
  cat_std: "(Standard)",
  cat_col_corr: "Absender",
  acc_std: "(Standard)",
  sum_acct: "Konten je Absender",
  cat_none: "Keine Absender gefunden (weder Paperless-ngx noch bereits verarbeitete Mails).",
  cat_need: "Zuerst die Verbindungen der aktiven Ziele testen (Schritt 1), dann die Absender laden.",
  cat_sugg: "Vorschläge",
  cat_all: "Alle Kategorien",
  tag_lbl: "Tag f\u00fcr automatische Buchungen",
  tag_hint: "Basis-Tag aller Buchungen. Jede Buchung erh\u00e4lt zus\u00e4tzlich automatisch den Quellen-Tag: paperless oder mail.",
  reqtype_lbl: "Erforderlicher Dokumenttyp (optional)",
  tz_lbl: "Zeitzone",
  wtok_lbl: "Webhook-Token",
  wgen: "Webhook-Token erzeugen",
  dry_lbl: "Demo-Modus (DRY_RUN=true): nur loggen, keine echten Buchungen",
  strict_lbl: "AMOUNT_STRICT (nur an Schl\u00fcsselw\u00f6rter gebundene Betr\u00e4ge)",
  max_lbl: "Maximalbetrag pro Buchung (EUR, 0 = aus)",
  max_hint: "Buchungen über diesem Betrag werden NICHT gebucht, sondern nur protokolliert - als Rückhalter gegen falsch erkannte Beträge.",
  att_lbl: "Belege an ezBookkeeping-Buchungen anhängen",
  att_hint: "Lädt das Rechnungs-PDF (Dokumente und Mail-Anhänge, bis zu 3 Seiten als JPG) bzw. ein Rendering der Mail (Betreff, Absender, Datum, Text) als Bild zur Buchung hoch. Benötigt poppler-utils im Container (Installer/update installieren es mit) und funktioniert NUR mit https-Adresse von ezBookkeeping - unverschlüsselt werden keine Belege versendet. Bei Fehlern wird ohne Beleg gebucht.",
  stat_line: "Buchungen gesamt: {n} (davon aus Mails: {m}) | Summe: {sum} EUR | Letzte: {last}",
  stat_disk: "Wenig Speicher: nur noch {g} GB frei.",
  save_btn: "Speichern und Br\u00fcckendienst starten",
  saving: "Speichere und starte ...",
  saved_ok: "Dienst gestartet. Gesundheitspr\u00fcfung bestanden.",
  saved_start_fail: "Dienst-Start meldet: {s}. ",
  saved_health_fail: "Gesundheitspr\u00fcfung FEHLGESCHLAGEN - Log pr\u00fcfen.",
  wtok_missing: "Erst ein Webhook-Token erzeugen.",
  del_test_lbl: "0,01-EUR-Testbuchung danach wieder l\u00f6schen",
  ctest_btn: "Verbindungstest ausf\u00fchren (Paperless-Lesezugriff + 0,01-EUR-Testbuchung)",
  ctest_run: "Verbindungstest l\u00e4uft ...",
  ctest_timeout: "Verbindungstest abgebrochen: keine Antwort vom Einrichtungsserver (Timeout nach 120 s). Bitte pr\u00fcfen, ob die Ziele erreichbar sind, und das Log kontrollieren.",
  ctest_err: "Verbindungstest fehlgeschlagen:",
  ct_pp: "Paperless-Lesezugriff", ct_ok: "OK", ct_fail: "FEHLGESCHLAGEN",
  ct_book: "Testbuchung", ct_created: "erstellt (ID {i})", ct_del: "wieder gel\u00f6scht", ct_nodel: "NICHT gel\u00f6scht (bitte manuell entfernen)",
  cat_used: "Testbuchung nutzt Kategorie '{c}' (Standardkategorie nicht gesetzt oder keine Unterkategorie - erste verf\u00fcgbare Unterkategorie verwendet).",
  wf_title: "Arbeitsablauf in Paperless-ngx",
  wf_intro: "In Paperless-ngx (deutsche Oberfl\u00e4che) so anlegen:",
  wf_1: "In der Seitenleiste links <code>Arbeitsabl\u00e4ufe</code> \u00f6ffnen &#8594; <code>Arbeitsablauf hinzuf\u00fcgen</code>.",
  wf_2: "Name festlegen (z. B. <code>Paperledger</code>), Sortierreihenfolge (z. B. <code>1</code>), <code>Aktiviert</code> einschalten.",
  wf_3: "Ausl\u00f6ser: <code>Ausl\u00f6ser hinzuf\u00fcgen</code> &#8594; Typ <code>Dokument hinzugef\u00fcgt</code>. Optional Filter: <code>Erweiterte Filter</code> &#8594; <code>Hat beliebige dieser Tags</code> &#8594; z. B. Tag <code>Rechnung</code>.",
  wf_4: "Aktion: <code>Aktion hinzuf\u00fcgen</code> &#8594; Typ <code>Webhook</code> und dann:",
  wf_url_note: "Webhook-URL: <b>http</b> (nicht https) und Port <b>8080</b> (Br\u00fcckendienst) - nicht 8081 (diese Einrichtungsseite)!",
  wf_toggles: "Die Schalter <code>Parameter f\u00fcr Webhook-Inhalt verwenden</code> und <code>Webhook-Payload als JSON senden</code> einschalten.",
  wf_params: "Webhook-Parameter einzeln als Schl\u00fcssel/Wert-Paare anlegen (es gibt kein JSON-Eingabefeld). Die Platzhalter m\u00fcssen exakt so hei\u00dfen wie angegeben (<code>{{ doc_id }}</code>, nicht <code>{{ id }}</code>):",
  wf_header: "Webhook-Kopfzeile: <code>X-Webhook-Token</code> &#8594; Wert von <code>WEBHOOK_TOKEN</code> - das Token zeigt der Button unten.",
  wf_5: "Speichern. <code>Dokument hinzugef\u00fcgt</code> feuert nur f\u00fcr <b>neue</b> Dokumente; vorhandene Dokumente mit dem manuellen Test unten verarbeiten.",
  wf_manual: "Manueller Test f\u00fcr vorhandene Dokumente:",
  reveal_btn: "Webhook-Token anzeigen",
  tok_notconf: "(noch nicht konfiguriert)",
  finish_btn: "Einrichtung abschlie\u00dfen",
  finish_msg: "Einrichtung abgeschlossen. Diese Seite bleibt verf\u00fcgbar - die Konfiguration kann jederzeit hier angepasst werden.",
  log_title: "Protokoll des Br\u00fcckendienstes",
  log_btn: "Protokoll anzeigen",
  log_refresh: "Aktualisieren",
  log_export: "Exportieren (anonymisiert)",
  log_export_hint: "L\u00e4dt das Protokoll als Textdatei herunter - IP-Adressen, Domains und E-Mail-Adressen werden automatisch anonymisiert ([IP-n], [Host-n], [E-Mail-n]).",
  log_none: "Noch keine Eintr\u00e4ge - der Dienst hat bisher keine Vorg\u00e4nge protokolliert.",
  log_dry: "Achtung: Der Dienst l\u00e4uft im Demo-Modus (DRY_RUN) - es werden keine Buchungen erzeugt.",
  log_cols: ["Zeit", "Vorgang"],
  mail_section: "Mail",
  set_back: "Schlie\u00dfen",
  nav_general: "Allgemein",
  nav_updates: "Updates",
  nav_services: "Dienste",
  svc_soon: "Kommt bald",
  svc_sel: "Auswahl",
  svc_map: "Zuordnung",
  svc_actual: "Actual Budget",
  sel_mi_note: "Der Schalter wird mit 'Speichern & Dienst neu starten' angewendet.",
  sel_no_svc_note: "Der Schalter wird sofort gespeichert.",
  gen_book_lbl: "Buchungs-Verhalten",
  tz_hint: "Zeitzone für Buchungsdaten (z. B. Europe/Berlin).",
  ab_hint: "Kommt bald (Work in Progress) - Felder sind gesperrt. Actual Budget als weiteres Buchungsziel (REST-Wrapper-Container, analog zu Firefly III).",
  sel_hint: "Aktiviere hier, welche Dienste Paperledger nutzen soll, und wähle das Buchungsziel. Deaktivierte Dienste bleiben mit ihren Zugangsdaten gespeichert und erscheinen wieder, sobald sie aktiviert werden.",
  totp_hdr: "Zwei-Faktor-Authentifizierung (2FA)",
  totp_label: "2FA-Code (6 Stellen)",
  totp_on: "Aktivieren",
  totp_off: "Deaktivieren",
  totp_state_on: "2FA ist aktiv: die Anmeldung verlangt zus\u00e4tzlich einen 6-stelligen Einmalcode aus deiner Authenticator-App.",
  totp_state_off: "2FA ist nicht aktiv: die Anmeldung l\u00e4uft nur mit E-Mail und Passwort.",
  totp_hint_on: "Diesen Geheimschl\u00fcssel in eine Authenticator-App aufnehmen (z. B. Google Authenticator, Aegis, 2FAS), dann den aktuellen 6-stelligen Code eingeben und best\u00e4tigen.",
  totp_hint_off: "Zum Deaktivieren den aktuellen 6-stelligen Code aus der Authenticator-App eingeben - oder einen Backup-Code (wird dabei verbraucht).",
  totp_code: "6-stelliger Code",
  totp_go_on: "Pr\u00fcfen und aktivieren",
  totp_go_off: "Mit Code deaktivieren",
  totp_bad: "Code falsch oder abgelaufen.",
  totp_done: "2FA ist jetzt aktiv.",
  totp_offdone: "2FA ist jetzt deaktiviert.",
  totp_login_label: "2FA-Code oder Backup-Code",
  totp_login_hint: "6-stelliger Code aus der Authenticator-App - oder, falls das Gerät verloren ist, ein einmaliger Backup-Code.",
  totp_backup_hint: "Backup-Codes: Jeder Code ist nur EINMAL gültig und ersetzt beim Login den 6-stelligen Code - auch zum Deaktivieren von 2FA (z. B. bei verlorenem Gerät). Jetzt ausdrucken oder sicher speichern: Diese Codes werden nie wieder angezeigt.",
  totp_backup_left: "{n} Backup-Code(s) übrig.",
  backup_warn: "Anmeldung mit einem Backup-Code ({n} übrig). Falls das 2FA-Gerät verloren ist: 2FA hier in den Einstellungen deaktivieren und auf dem neuen Gerät neu aktivieren - dabei entstehen neue Backup-Codes.",
  mail_hint: "SMTP versendet Mails (u. a. den sp\u00e4teren Passwort-Reset). IMAP ist f\u00fcr die sp\u00e4tere Option reserviert, Rechnungen direkt aus dem Postfach zu laden - jetzt konfigurierbar, gelesen wird es noch nicht. Alternativ l\u00e4sst sich die [mail]-Sektion der setup.ini von Hand bearbeiten.",
  mail_user: "Postfach-Login (gemeinsam)",
  mail_pass: "Postfach-Passwort",
  mail_from: "Absender-Adresse (Standard: Postfach-Login)",
  notify_lbl: "Benachrichtigungen an (E-Mail, leer = aus) - z. B. Login-Adresse; die Brücke meldet fehlgeschlagene Buchungen (max. eine Mail alle 30 Minuten)",
  smtp_hdr: "SMTP (Senden)",
  smtp_host: "Server",
  smtp_port: "Port",
  smtp_tls: "Verschl\u00fcsselung",
  smtp_user: "Benutzer (optional, Standard: gemeinsam)",
  smtp_pass: "Passwort (optional, Standard: gemeinsam)",
  imap_hdr: "IMAP (Lesen - reserviert)",
  imap_host: "Server",
  imap_port: "Port",
  imap_tls: "Verschl\u00fcsselung",
  imap_folder: "Ordner",
  imap_user: "Benutzer (optional, Standard: gemeinsam)",
  imap_pass: "Passwort (optional, Standard: gemeinsam)",
  mail_save: "Mail-Konto speichern",
  mail_test: "Testmail senden + IMAP pr\u00fcfen",
  mail_saved: "Gespeichert.",
  dig_lbl: "Info-Mail (Protokoll)",
  dig_hint: "Paperledger schickt dir automatisch eine Info-Mail an die Adresse aus 'Fehler-Mail an' (Feld oben). Sie fasst zusammen, was seit der letzten Mail passiert ist.",
  dig_freq_lbl: "Häufigkeit",
  dig_freq_never: "niemals",
  dig_freq_daily: "täglich",
  dig_freq_weekly: "wöchentlich",
  dig_freq_monthly: "monatlich",
  dig_bookings: "Protokoll gebuchter Rechnungen",
  dig_stats: "Statistiken",
  dig_updates: "durchgeführte und ausstehende Updates",
  dig_log: "wichtige Log-Einträge (Warnungen/Fehler)",
  dig_test: "Info-Mail jetzt senden (Test)",
  dig_sent: "Info-Mail versendet an {a}.",
  mail_err: "Fehler beim Speichern des Mail-Kontos",
  mail_to: "Die Testmail geht an die Login-Adresse des PaperLedger-Kontos. SMTP legt bewusst keine Kopie im Ordner \u201eGesendet\u201c ab - pr\u00fcfe den Posteingang der Login-Adresse (und dort im Zweifel den Spam-Ordner). Ist ein Postfach (IMAP) konfiguriert, sucht der Test die Mail dort selbst.",
  pw_forgot: "Passwort vergessen?",
  pw_reset_title: "Passwort zur\u00fccksetzen",
  pw_reset_btn: "Reset-Link senden",
  pw_sending: "Wird gesendet...",
  pw_reset_sent: "Wenn die Adresse bekannt ist und ein Mail-Konto eingerichtet wurde, hast du gerade einen Reset-Link erhalten (30 Minuten g\u00fcltig).",
  pw_reset_hint: "Hinweis ohne Mail-Konto: in der Container-Konsole 'pct exec <CTID> -- python3 /opt/paperledger/setup_server.py --reset-login' ausf\u00fchren - die Einrichtungsseite bietet danach wieder die Kontoerstellung an.",
  pw_back: "Zur\u00fcck zur Anmeldung",
  nav_accounts: "Account",
  acct_self: "Eigener Account",
  acct_email: "E-Mail-Adresse (Login)",
  acct_oldpw: "Aktuelles Passwort",
  acct_newpw: "Neues Passwort (leer lassen = unver\u00e4ndert)",
  acct_self_hint: "E-Mail und/oder Passwort \u00e4ndern - das aktuelle Passwort wird immer verlangt. Nach einer \u00c4nderung der E-Mail-Adresse gelten vorhandene Sitzungen mit der alten Adresse nicht mehr.",
  acct_save: "Speichern",
  acct_saved: "Gespeichert.",
  acct_list: "Accounts",
  acct_new: "Neuen Account anlegen",
  acct_new_email: "E-Mail-Adresse",
  acct_new_pw: "Passwort (min. 8 Zeichen)",
  acct_create: "Account anlegen",
  acct_created: "Account angelegt.",
  acct_del: "L\u00f6schen",
  acct_del_confirm: "Erneut klicken, um den Account wirklich zu l\u00f6schen.",
  acct_deleted: "Account gel\u00f6scht.",
  acct_2fa: "2FA",
  acct_you: "(du)",
  perm_hint: "Rechte des Accounts:",
  perm_services: "Dienste",
  perm_mail: "Mail",
  perm_updates: "Updates",
  perm_accounts: "Accounts",
  perm_log: "Protokoll",
  perm_mailimport: "Mail-Import",
  mi_nav: "Mail-Import",
  mi_hint: "Der Brückendienst prüft das Postfach im Intervall auf neue Rechnungsmails und bucht Betrag und Datum aus dem <b>Mailtext</b> direkt ins Buchungsziel (Kategorie und Konto je Absender, der Demo-Modus gilt auch hier). PDF-Anhänge werden je nach Modus nach Paperless-ngx hochgeladen. <b>Blacklist</b> und <b>Betreff-Keywords</b> schraenken ein, was verarbeitet wird - Keywords greifen immer, mit Standard-Begriffen als Voreinstellung.",
  mi_enabled: "Mail-Import aktivieren",
  mi_interval: "Prüf-Intervall in Sekunden (min. 60)",
  mi_mode: "Verarbeitung von PDF-Anhängen",
  mi_mode_auto: "Auto",
  mi_mode_auto_tip: "PDF-Anhang wird nach Paperless-ngx hochgeladen (OCR + Workflow buchen); Mails ohne PDF werden aus dem Mailtext gebucht. Bei deaktiviertem Paperless-ngx wird der Betrag direkt aus dem PDF gelesen (sofern es Text enthält), sonst aus dem Mailtext.",
  mi_mode_text: "Nur Mailtext",
  mi_mode_text_tip: "Immer aus dem Mailtext buchen - PDF-Anhänge werden ignoriert",
  mi_mode_pdf: "Nur PDF-Anhang",
  mi_mode_pdf_tip: "Nur Mails mit PDF-Anhang: werden nach Paperless-ngx hochgeladen (bei aktiviertem Paperless-ngx) bzw. direkt aus dem PDF-Text gebucht (bei deaktiviertem). Mails ohne Anhang oder ohne Text im PDF werden übersprungen.",
  mi_dbl_warn: "Achtung, mögliche Doppelbuchungen: Läuft Paperless-ngx parallel, kann dieselbe Rechnung als Dokument UND aus dem Postfach verarbeitet werden. Der Doppelungs-Hinweis (identischer Betrag innerhalb von 3 Tagen) erscheint dann in Protokoll und Buchungskommentar.",
  mi_r_uploaded: "PDF '{f}' nach Paperless-ngx hochgeladen - der Workflow übernimmt die Buchung",
  mi_r_wouldupload: "würde PDF '{f}' nach Paperless-ngx hochladen",
  mi_since: "Abruf: Mails der letzten X Tage",
  mi_senders: "Blacklist - ignorierte Absender (Komma-getrennt: ganze Adressen oder Domains, z. B. newsletter.de, no-reply@shop.de; leer = alle Absender erlaubt)",
  mi_subjects: "Betreff-Keywords (werden IMMER angewendet; Komma-getrennt, leer = Standard-Begriffe: Rechnung, Invoice, Zahlung, Bestellung ...)",
  mi_unseen: "Nur ungelesene Mails berücksichtigen",
  mi_save: "Speichern",
  mi_saved: "Gespeichert - der Brückendienst wurde neu gestartet.",
  mi_test: "Letzte Mails analysieren (ohne Buchung)",
  mi_force: "ALLE Mails verarbeiten (Test – ohne Dubletten-Schutz)",
  mi_force_q: "Verarbeitet ALLE Mails im Postfach erneut – ohne Prüfung, ob sie schon gebucht wurden. Blacklist und Betreff-Keywords gelten weiterhin, aber es werden bewusst DOPPELTE Buchungen erzeugt. Wirklich fortfahren?",
  di_title: "Direkt-Import (PDF/Foto)",
  di_hint: "Kommt bald (Work in Progress) - Felder sind gesperrt. Rechnung als PDF oder Foto direkt hier hochladen, ganz ohne Paperless-ngx und Postfach.",
  di_btn: "Hochladen",
  nc_title: "Nextcloud-Import",
  nc_hint: "Kommt bald (Work in Progress) - Felder sind gesperrt. Überwachter Nextcloud-Ordner als weitere Bezugsquelle für Rechnungs-PDFs (WebDAV).",
  nc_url_lbl: "Nextcloud-URL",
  nc_folder_lbl: "Ordner",
  about_btn: "Info",
  about_close: "Schließen",
  about_title: "Über Paperledger",
  about_body: "<b>Version:</b> {version} (Kanal: {channel})<br><b>Code &amp; Dokumentation:</b> <a href='https://github.com/Athanasie/paperledger' target='_blank'>github.com/Athanasie/paperledger</a><br><b>Community &amp; Support:</b> <a href='https://discord.gg/xyuwy6znat' target='_blank'>discord.gg/xyuwy6znat</a><hr><b>Datenschutz:</b> Alle Daten bleiben im Container. Es gibt keine Verbindung zu Entwicklern oder Dritten - die einzige Kommunikation läuft zwischen deinen eigenen Diensten (Paperless-ngx, Buchhaltung, Mailserver). Kein Tracking, keine Fehlerberichte nach außen.<br><br><b>Status:</b> Beta-Software. Die Kernfunktionen stehen, aber es können falsche, fehlende oder doppelte Buchungen entstehen - prüfe die Buchungen mit dem Tag 'paperledger', bevor du den Monat abschließt. Keine Garantie; Details in der LICENSE-Datei.<br><br><b>Lizenzen und Danksagung:</b><ul><li>Paperledger (paperledger.py, Installer, Tests, Dokumentation): MIT-Lizenz, Copyright (c) 2026 Athanasie - vollständiger Text in der LICENSE-Datei im Repository</li><li>Python-Standardbibliothek: PSF-Lizenz, Python Software Foundation</li><li>poppler-utils (PDF-Verarbeitung im Container): GPL-2.0, The Poppler Developers</li><li>ezBookkeeping, SparkyBudget, Paperless-ngx, Firefly III, Nextcloud sind eigenständige Projekte ihrer jeweiligen Inhaber; Paperledger ist nicht mit ihnen verbunden</li><li>Der gesamte Code und die gesamte Dokumentation dieses Projekts wurden vollständig von einem KI-Assistenten erstellt (Mistral AI, Agent 'Mistral Vibe'); Details in der NOTICE-Datei im Repository</li></ul>",
  mi_forced: "{n} Mail(s) geprüft, {m} gebucht.",
  mi_tested: "{n} Mail(s) analysiert - nichts wurde gebucht, keine Flags gesetzt.",
  mi_notready: "Achtung: Das Postfach (IMAP) ist nicht eingerichtet - zuerst auf der Unterseite 'Mail' konfigurieren.",
  mi_ready: "Postfach bereit (Ordner '{f}').",
  mi_col_subj: "Betreff",
  mi_col_from: "Absender",
  mi_col_state: "Ergebnis",
  mi_r_booked: "gebucht: {n} EUR, Kategorie '{c}'",
  mi_r_dry: "würde buchen: {n} EUR am {d}, Kategorie '{c}'",
  mi_r_noamount: "übersprungen: kein Betrag im Mailtext erkannt",
  mi_r_nodate: "übersprungen: kein Datum ermittelbar",
  mi_r_ignored: "ignoriert: passt nicht zu den Regeln",
  mi_r_dupe: "bereits verarbeitet",
  no_perm_svc: "Kein Recht f\u00fcr die Dienst-Konfiguration",
  no_perm_svc_hint: "Dieser Account darf die Dienste-Konfiguration nicht \u00e4ndern. Ein Account mit dem Recht 'Dienste' kann die Einrichtung sehen und speichern.",
  log_hint: "Zeigt ausschlie\u00dflich die Meldungen des eigenen Dienstes inklusive Update-L\u00e4ufen (journalctl) - keine Daten aus den angebundenen Diensten.",
  err_title: "Fehler beim Aufbau der Seite",
  err_hint: "Die Anmeldung war erfolgreich, aber beim Darstellen der Seite ist ein Fehler aufgetreten. Details stehen oben und in der Browser-Konsole (F12) - bitte melde den Fehler, damit er behoben werden kann."
},
en: {
  alpha: "BETA SOFTWARE (v__PL_VERSION__) - IN ACTIVE TESTING.",
  alpha_text: "This project is in beta: the core features work, but bugs are still possible. The bridge may create wrong, missing or duplicate bookings - review the bookings with the tag 'paperledger' before closing the month.",
  nightly_alpha: "NIGHTLY BUILD (v__PL_VERSION__) - LESS TESTED.",
  nightly_alpha_text: "This is an automatic test build from the nightly channel - less tested than the Main release. The bridge may create wrong, missing or duplicate bookings - review the bookings with the tag 'paperledger' before closing the month.",
  subtitle: "setup (Paperless-ngx &#8594; ezBookkeeping)",
  rst_btn: "Reset",
  rst_title: "Reset the setup",
  rst_hint: "Deletes the complete service configuration and returns to the first-run setup.",
  rst_text: "Deletes the complete service configuration (.env): Paperless-ngx, ezBookkeeping, SparkyBudget, mail import, booking target, sender rules and webhook token. The bridge service stops, then the first-run setup appears.",
  rst_chk: "I understand: all service settings are deleted. Accounts, the mail account, backups and the booking history stay.",
  rst_more: "Additionally delete (optional - default: all of them stay):",
  rst_mail_lbl: "Mail account (SMTP/IMAP access)",
  rst_hist_lbl: "Booking history (state.db)",
  rst_hist_warn: "Warning: afterwards the bridge may book already processed documents and mails again (duplicate bookings).",
  rst_bu_lbl: "All backups",
  rst_bu_warn: "Warning: afterwards there is no way back to an earlier state.",
  rst_au_lbl: "Disable the auto-update timer",
  rst_go: "Reset and set up again",
  settings: "Settings",
  language: "Language",
  appearance: "Appearance",
  th_system: "System", th_light: "Light", th_dark: "Dark",
  warn_days: "Token expiry warning from (days)",
  update_channel: "Update channel",
  chan_main: "Main (stable releases)",
  chan_nightly: "Nightly (test builds)",
  chan_hint: "Chooses the branch the in-container 'update' command pulls new versions from.",
  au_lbl: "Enable auto-update",
  au_hint: "Automatically installs new versions in the container (systemd timer, with backup + rollback like a normal update). Frequency and time are configured below; the timer checks channel and switches itself.",
  au_freq: "Frequency",
  au_daily: "Daily",
  au_weekly: "Weekly (Mondays)",
  au_monthly: "Monthly (on the 1st)",
  au_time: "Time (HH:MM)",
  au_nightly_lbl: "Auto-updates on the nightly channel too",
  au_nightly_hint: "Warning: nightly builds are less tested. With this switch the timer installs new nightly versions automatically - review your bookings afterwards (tag 'paperledger'). Without the switch nothing happens on the nightly channel.",
  au_saved: "Saved - the systemd timer was adjusted.",
  au_timer_fail: "Note: the timer could not be rewritten in the container - the next 'update' run installs it.",
  au_next: "Scheduled next run: {t}.",
  ver_label: "Version",
  ver_check: "Check for updates",
  ver_latest: "Latest changes",
  ver_checking: "Checking GitHub ...",
  ver_current: "No update available: {i} is up to date (channel {c}).",
  ver_available: "New version available: {i} -> {r}. Install it directly here with 'Perform update' (or run 'update' in the container console).",
  main_btn: "Switch to the latest Main release",
  dg_title: "Switch to the latest stable release?",
  dg_text: "The update channel is set to Main and the next 'update' run in the container installs the latest stable release - even if it is older than the installed nightly build (downgrade). Features of newer nightly builds may be missing or behave differently afterwards. A backup is created automatically and rolled back on failure; bookings in the booking targets are not changed. The switch is not performed automatically: run the update via 'Perform update' on this page afterwards (or 'update' in the container console).",
  dg_chk: "I knowingly want to return to the stable release (perform the downgrade)",
  dg_cancel: "Cancel",
  dg_go: "Switch now",
  dg_done: "Channel set to Main, downgrade allowed once - the update is running now (see the dialog).",
  upd_run: "Perform update",
  upd_title: "Perform update",
  upd_text: "Updates to version {r} (channel: {c}). Procedure: download the files, syntax check, create a backup, restart the services, health check - on failure it rolls back automatically. This page briefly loses the connection during the restart; the update keeps running in the container.",
  upd_chg: "Changelog (new sections):",
  upd_nochg: "(Changelog unavailable)",
  upd_night: "I understand: nightly builds are less tested. I will review my bookings afterwards (tag 'paperledger').",
  upd_start: "Start update",
  upd_close: "Close",
  upd_started: "Update started - log:",
  upd_reconn: "(Setup server is restarting - waiting for connection ...)",
  upd_done: "Update complete: version {v}. The page reloads - you may have to log in again afterwards.",
  upd_uptodate: "Nothing to do: already up to date ({v}).",
  upd_fail: "Update did not succeed (see log). Installed version: {v}.",
  upd_timeout: "The update is taking unusually long - check again later or look at the container console.",
  login_title: "Log in",
  email: "E-mail address",
  password: "Password",
  login_btn: "Log in",
  login_wrong: "E-mail or password is wrong.",
  login_hint: "Log in with your e-mail address and password. After 5 failed attempts the login locks for 15 minutes.",
  create_title: "Create account (first run)",
  create_hint: "This is the first visit of the setup page. Create the login account here (e-mail address + password). The password is stored only as a hash inside the container; two-factor authentication is planned for a later version.",
  pw_repeat: "Repeat password",
  create_btn: "Create account",
  logout: "Log out",
  steps: ["Services", "Booking", "Save", "Test & workflow"],
  use_title: "Which services should PaperLedger use?",
  use_pp_lbl: "Set up Paperless-ngx (documents &#8594; bookings via the webhook)",
  use_pp_toggle: "Use Paperless-ngx",
  use_mi_lbl: "Set up mail import (book invoices from the mailbox)",
  sel_save_hint: "The booking targets receive the detected bookings from the selected sources. Switching keeps the credentials of all services.",
  sel_tgt_none: "At least one booking target must be selected.",
  src_lbl: "Sources",
  dst_lbl: "Targets (accounting)",
  tgt_lbl: "Booking target",
  tgt_ebk: "ezBookkeeping (API token)",
  tgt_sparky: "SparkyBudget (web login)",
  ff_soon: "Coming soon (work in progress) - fields are locked.",
  ff_note: "In the works (coming soon): Actual Budget, Nextcloud (import source), direct PDF/photo import. These features will be unlocked step by step.",
  ff_tok_lbl: "Personal Access Token (PAT)",
  ff_hint: "Create the token in Firefly III: click your user icon (top right) -> \"Remote access and tokens\" -> in the \"Personal Access Tokens\" section, click \"Create new token\" (any name, the token is shown only once). Firefly III books as a withdrawal on the selected account; the payee is created as the opposing account.",
  ff_acc_lbl: "Account for expenses (FIREFLY_ACCOUNT_ID)",
  ff_defcat_lbl: "Default category (Firefly III)",
  ff_ok: "Firefly III connected: {a} accounts, {c} categories.",
  tgt_std: "Standard",
  tgt_col: "Target",
  cat_acc_lbl: "Category & account per target",
  filter_senders_lbl: "Filter senders",
  filter_tgt_lbl: "Target filter",
  filter_all: "all targets",
  prim_lbl: "Primary target (default for senders without their own assignment)",
  err_prim_active: "The primary target must be one of the active targets.",
  err_no_subcat: "No expense sub-category found in ezBookkeeping. Bookings require a sub-category (e.g. 'Ausgaben > Verschiedenes' below a primary category) - create one in ezBookkeeping first.",
  err_sparky_nocfg: "SparkyBudget is not configured (SPARKY_URL)",
  err_sparky_login: "SparkyBudget login failed: {d}",
  err_sparky_acc: "Account '{a}' not found in SparkyBudget (available: {d})",
  err_sparky_noacc: "No booking account configured (SPARKY_ACCOUNT_ID)",
  err_testbook_d: "Test booking failed: {d}",
  err_testbook_http: "Test booking failed (HTTP {s})",
  err_testbook_http_d: "Test booking failed (HTTP {s}): {d}",
  err_paperless_http: "Paperless read failed (HTTP {s})",
  err_firefly_nocfg: "Firefly III is not configured (FIREFLY_URL/FIREFLY_TOKEN)",
  err_firefly_noacc: "No expense account configured (FIREFLY_ACCOUNT_ID)",
  err_ebk_nocfg: "ezBookkeeping is not configured (EBK_URL)",
  sp_acc_lbl: "Account for expenses (SPARKY_ACCOUNT_ID)",
  sp_defcat_lbl: "Default sub-category (SparkyBudget)",
  sparky: "SparkyBudget",
  sp_user: "Username",
  sp_pass: "Password (SparkyBudget)",
  sp_cred_hint: "SparkyBudget web login (set in its .env: SPARKY_USER / SPARKY_PASS). SparkyBudget has no API tokens - the bridge logs in with these credentials.",
  sp_ok: "OK - login works, {a} accounts, {c} sub-categories loaded.",
  acc_lbl_sparky: "Account for expenses (SparkyBudget)",
  cat_hint_sparky: "SparkyBudget works with <b>sub-categories</b> - the booking sets the sub-category directly, the payee is the correspondent.",
  ct_sparky_nodel: "Test booking stays visible in SparkyBudget (no delete endpoint) - remove it there if needed.",
  use_mi_note: "Mail account and import rules are configured after saving: Settings &#8594; Mail (mailbox) and Settings &#8594; Services &#8594; Mail-Import (rules). The checkbox enables the import right away; senders/keywords stay switchable on/off without data loss.",
  nav_pp: "Paperless-ngx",
  nav_ebk: "ezBookkeeping",
  op_test: "Test functions",
  stats_title: "Statistics",
  hist_title: "History",
  hist_btn: "Show history",
  hist_refresh: "Refresh",
  hist_none: "No bookings via PaperLedger yet.",
  hist_cols: ["Time", "Source", "Subject / sender", "Amount", "Category"],
  hist_doc: "Document",
  hist_mail: "Mail",
  pp_off: "Disabled - the webhook stays inactive. Credentials and settings stay stored and it can be switched back on at any time.",
  sv_save: "Save & restart the service",
  ctest_btn_mail: "Run connection test (0.01 EUR test booking into the booking target)",
  bu_nav: "Backups",
  bu_hint: "A backup contains .env (services + tokens), setup.ini (mail account), setup.auth (accounts) and state.db (history) as a compressed file inside the container - including secrets, so do not copy it out or share it. Before every restore a safety backup of the current state is created automatically; the bridge service restarts briefly for that.",
  bu_create: "Create backup",
  bu_restore_last: "Restore last backup",
  bu_restore_arm: "Click again to really restore the last backup - the current state will be overwritten.",
  bu_restore_arm1: "Click again to really restore '{n}' - the current state will be overwritten.",
  bu_created: "Backup created: {n}",
  bu_restored: "Restored: {n}. The bridge service was restarted; the page picks up the configuration on the next load.",
  bu_renamed: "Renamed to '{n}'.",
  bu_deleted: "Backup '{n}' deleted.",
  bu_none: "No backups yet - create one before experimenting with the configuration.",
  bu_cols: ["Name", "Created", "Size", ""],
  bu_rename_prompt: "New name for the backup (without extension):",
  bu_del_arm: "Click again to delete '{n}'.",
  bu_restore_title: "Restore",
  bu_rename_title: "Rename",
  bu_delete_title: "Delete",
  note_title: "Update completed",
  note_text: "Version {f} was updated to {t} on {d} (channel {c}). If in doubt, review your bookings (tag 'paperledger').",
  note_chg: "Changelog (since the last version):",
  scan_btn: "Scan network (optional)",
  scanning: "Scanning the local /24 network ...",
  scan_pick: "Click a result to use it:",
  scan_none: "No services found.",
  pp: "Paperless-ngx",
  ebk: "ezBookkeeping",
  url: "URL",
  api_token: "API token",
  test_conn: "Test connection",
  testing: "Testing ...",
  pp_ok: "OK - connection works ({n} documents).",
  pp_tok_hint: "<b>Where to find the token (v3.x):</b> click your username (top right) &#8594; <code>My profile</code> &#8594; <code>API authentication token</code>. The token stays visible there permanently and can be copied at any time. There are no separate tokens anymore; regenerating invalidates the old token.",
  ebk_tok_hint: "<b>Where to find the token:</b> Settings &#8594; Security &#8594; section <code>Device sessions</code> &#8594; <code>Generate token</code>. Valid for 1-365 days, no permanent token - enter the number of days here (same value as in EBK) so this page can remind you in time.",
  tok_until: "Token validity in days (from EBK: device sessions)",
  tok_none: "No expiry date stored yet. Enter the number of days from EBK - the date is calculated on save.",
  tok_in: "Stored token expires on {d} (in {n} days).",
  tok_preview: "Will be applied on save: expires on {d} (in {n} days).",
  tok_kept: "stored - leave empty to keep",
  tok_expired: "Token expired on {d} - regenerate it in ezBookkeeping and save it here again!",
  ebk_ok: "OK - token works, {a} accounts, {c} categories loaded.",
  cat_hint: "ezBookkeeping only accepts <b>sub-categories</b> for bookings - the list therefore only shows expense sub-categories with their full path.",
  choose_acc: "(choose account)",
  no_cat: "-",
  acc_lbl: "Account for expenses (EBK_ACCOUNT_ID)",
  defcat_lbl: "Default category for unmatched senders",
  cat_lbl: "Category per correspondent (instead of the CATEGORY_MAP JSON)",
  cat_load: "Detect senders",
  cat_hint2: "The senders are detected from all sources - correspondents from Paperless-ngx and the senders of already seen mails (including ignored ones). The category is suggested automatically by name and can be changed per correspondent. Additionally a different ezBookkeeping account can be selected per correspondent - correspondents without an account selection are booked to the default account chosen above. A different SparkyBudget account can be selected per correspondent as well (column 'Account (SparkyBudget)'). (Existing manual rules from the stored category map are applied automatically when loading.)",
  cat_std: "(Standard)",
  cat_col_corr: "Correspondent",
  acc_std: "(Standard)",
  sum_acct: "Accounts per correspondent",
  cat_none: "No senders found (neither Paperless-ngx nor processed mails).",
  cat_need: "Test the connections of your active targets first (step 1), then load the correspondents.",
  cat_sugg: "Suggestions",
  cat_all: "All categories",
  tag_lbl: "Tag for automatic bookings",
  tag_hint: "Base tag for every booking. Each booking additionally gets the automatic source tag: paperless or mail.",
  reqtype_lbl: "Required document type (optional)",
  tz_lbl: "Timezone",
  wtok_lbl: "Webhook token",
  wgen: "Generate webhook token",
  dry_lbl: "Demo mode (DRY_RUN=true): log only, no real bookings",
  strict_lbl: "AMOUNT_STRICT (only keyword-bound amounts)",
  max_lbl: "Maximum per booking (EUR, 0 = off)",
  max_hint: "Bookings above this amount are NOT booked, only logged - a safety net against wrongly detected amounts.",
  att_lbl: "Attach receipts to ezBookkeeping bookings",
  att_hint: "Uploads the invoice PDF (documents and mail attachments, up to 3 pages as JPG) or a rendering of the mail (subject, sender, date, text) as a picture with the booking. Requires poppler-utils in the container (installer/update install it) and works ONLY with an https ezBookkeeping address - receipts are never sent unencrypted. On errors the booking goes through without a receipt.",
  stat_line: "Bookings total: {n} (from mails: {m}) | Sum: {sum} EUR | Last: {last}",
  stat_disk: "Low disk space: only {g} GB free.",
  save_btn: "Save and start the bridge service",
  saving: "Saving and starting ...",
  saved_ok: "Service started. Health check passed.",
  saved_start_fail: "Service start reported: {s}. ",
  saved_health_fail: "Health check FAILED - check the logs.",
  wtok_missing: "Generate a webhook token first.",
  del_test_lbl: "Delete the 0.01 EUR test booking afterwards",
  ctest_btn: "Run connection test (Paperless read access + 0.01 EUR test booking)",
  ctest_run: "Running connection test ...",
  ctest_timeout: "Connection test aborted: no response from the setup server (timeout after 120 s). Check that the targets are reachable and inspect the log.",
  ctest_err: "Connection test failed:",
  ct_pp: "Paperless read", ct_ok: "OK", ct_fail: "FAILED",
  ct_book: "Test booking", ct_created: "created (ID {i})", ct_del: "deleted again", ct_nodel: "NOT deleted (please remove manually)",
  cat_used: "Test booking uses category '{c}' (default category not set or not a sub-category - first available sub-category was used).",
  wf_title: "Workflow in Paperless-ngx",
  wf_intro: "Create it in Paperless-ngx (English UI) like this:",
  wf_1: "In the left sidebar open <code>Workflows</code> &#8594; <code>Add workflow</code>.",
  wf_2: "Set a name (e.g. <code>Paperledger</code>), sort order (e.g. <code>1</code>) and switch <code>Enabled</code> on.",
  wf_3: "Trigger: <code>Add trigger</code> &#8594; type <code>Document added</code>. Optional filter: <code>Advanced filters</code> &#8594; <code>Has any of these tags</code> &#8594; e.g. tag <code>Rechnung</code>.",
  wf_4: "Action: <code>Add action</code> &#8594; type <code>Webhook</code> and then:",
  wf_url_note: "Webhook URL: <b>http</b> (not https) and port <b>8080</b> (the bridge service) - not 8081 (this setup page)!",
  wf_toggles: "Enable <code>Use parameters for webhook content</code> and <code>Send webhook payload as JSON</code>.",
  wf_params: "Add the webhook parameters as individual key/value pairs (there is no JSON input field). The placeholders must be named exactly as shown (<code>{{ doc_id }}</code>, not <code>{{ id }}</code>):",
  wf_header: "Webhook header: <code>X-Webhook-Token</code> &#8594; value of <code>WEBHOOK_TOKEN</code> - the button below shows the token.",
  wf_5: "Save. <code>Document added</code> only fires for <b>new</b> documents; process existing ones with the manual test below.",
  wf_manual: "Manual test for existing documents:",
  reveal_btn: "Show webhook token",
  tok_notconf: "(not configured yet)",
  finish_btn: "Complete setup",
  finish_msg: "Setup complete. This page stays available - you can adjust the configuration here at any time.",
  log_title: "Bridge service log",
  log_btn: "Show log",
  log_refresh: "Refresh",
  log_export: "Export (anonymized)",
  log_export_hint: "Downloads the activity log as a text file - IP addresses, domains and e-mail addresses are anonymized automatically ([IP-n], [Host-n], [E-Mail-n]).",
  log_none: "No entries yet - the service has not logged any activity so far.",
  log_dry: "Note: the service runs in demo mode (DRY_RUN) - no bookings are created.",
  log_cols: ["Time", "Event"],
  mail_section: "Mail",
  set_back: "Close",
  nav_general: "General",
  nav_updates: "Updates",
  nav_services: "Services",
  svc_soon: "Coming soon",
  svc_sel: "Selection",
  svc_map: "Assignment",
  svc_actual: "Actual Budget",
  sel_mi_note: "The switch is applied with 'Save & restart the service'.",
  sel_no_svc_note: "The switch is saved immediately.",
  gen_book_lbl: "Booking behaviour",
  tz_hint: "Timezone for booking dates (e.g. Europe/Berlin).",
  ab_hint: "Coming soon (work in progress) - fields are locked. Actual Budget as another booking target (REST wrapper container, similar to Firefly III).",
  sel_hint: "Activate which services Paperledger should use and pick the booking target. Disabled services keep their credentials and reappear as soon as they are activated again.",
  totp_hdr: "Two-factor authentication (2FA)",
  totp_label: "2FA code (6 digits)",
  totp_on: "Enable",
  totp_off: "Disable",
  totp_state_on: "2FA is active: the login additionally requires a 6-digit one-time code from your authenticator app.",
  totp_state_off: "2FA is not active: the login uses e-mail and password only.",
  totp_hint_on: "Add this secret to an authenticator app (e.g. Google Authenticator, Aegis, 2FAS), then enter the current 6-digit code and confirm.",
  totp_hint_off: "To disable 2FA enter the current 6-digit code from your authenticator app - or a backup code (which is consumed).",
  totp_code: "6-digit code",
  totp_go_on: "Verify and enable",
  totp_go_off: "Disable with code",
  totp_bad: "Code wrong or expired.",
  totp_done: "2FA is now active.",
  totp_offdone: "2FA is now disabled.",
  totp_login_label: "2FA code or backup code",
  totp_login_hint: "6-digit code from your authenticator app - or, if the device is lost, a one-time backup code.",
  totp_backup_hint: "Backup codes: Each code works ONCE and replaces the 6-digit code at login - also for disabling 2FA (e.g. with a lost device). Print or save them now: these codes are never shown again.",
  totp_backup_left: "{n} backup code(s) left.",
  backup_warn: "Login performed with a backup code ({n} left). If the 2FA device is lost: disable 2FA here in the settings and enable it again on the new device - that generates fresh backup codes.",
  mail_hint: "SMTP sends mails (including the later password reset). IMAP is reserved for the later option to fetch invoices directly from the mailbox - configurable now, nothing reads it yet. Alternatively edit the [mail] section of setup.ini by hand.",
  mail_user: "Mailbox login (shared)",
  mail_pass: "Mailbox password",
  mail_from: "Sender address (default: mailbox login)",
  notify_lbl: "Notifications to (e-mail, empty = off) - e.g. your login address; the bridge reports failed bookings (at most one mail every 30 minutes)",
  smtp_hdr: "SMTP (sending)",
  smtp_host: "Server",
  smtp_port: "Port",
  smtp_tls: "Encryption",
  smtp_user: "User (optional, default: shared)",
  smtp_pass: "Password (optional, default: shared)",
  imap_hdr: "IMAP (reading - reserved)",
  imap_host: "Server",
  imap_port: "Port",
  imap_tls: "Encryption",
  imap_folder: "Folder",
  imap_user: "User (optional, default: shared)",
  imap_pass: "Password (optional, default: shared)",
  mail_save: "Save mail account",
  mail_test: "Send test mail + check IMAP",
  mail_saved: "Saved.",
  dig_lbl: "Info mail (report)",
  dig_hint: "Paperledger automatically sends an info mail to the address from 'error mail to' (field above). It summarizes what happened since the last mail.",
  dig_freq_lbl: "Frequency",
  dig_freq_never: "never",
  dig_freq_daily: "daily",
  dig_freq_weekly: "weekly",
  dig_freq_monthly: "monthly",
  dig_bookings: "log of booked invoices",
  dig_stats: "statistics",
  dig_updates: "performed and pending updates",
  dig_log: "important log entries (warnings/errors)",
  dig_test: "Send the info mail now (test)",
  dig_sent: "Info mail sent to {a}.",
  mail_err: "Could not save the mail account",
  mail_to: "The test mail goes to the login address of the PaperLedger account. SMTP deliberately puts no copy in the Sent folder - check the inbox of the login address (and, if in doubt, its spam folder). If a mailbox (IMAP) is configured, the test searches for the mail there itself.",
  pw_forgot: "Forgot password?",
  pw_reset_title: "Reset password",
  pw_reset_btn: "Send reset link",
  pw_sending: "Sending...",
  pw_reset_sent: "If the address is known and a mail account is configured, you have just received a reset link (valid for 30 minutes).",
  pw_reset_hint: "Note without a mail account: run 'pct exec <CTID> -- python3 /opt/paperledger/setup_server.py --reset-login' in the container console - the setup page will offer the account creation again afterwards.",
  pw_back: "Back to login",
  nav_accounts: "Account",
  acct_self: "Own account",
  acct_email: "E-mail address (login)",
  acct_oldpw: "Current password",
  acct_newpw: "New password (leave empty = unchanged)",
  acct_self_hint: "Change the e-mail address and/or the password - the current password is always required. After an e-mail change, existing sessions with the old address are discarded.",
  acct_save: "Save",
  acct_saved: "Saved.",
  acct_list: "Accounts",
  acct_new: "Create a new account",
  acct_new_email: "E-mail address",
  acct_new_pw: "Password (min. 8 characters)",
  acct_create: "Create account",
  acct_created: "Account created.",
  acct_del: "Delete",
  acct_del_confirm: "Click again to really delete the account.",
  acct_deleted: "Account deleted.",
  acct_2fa: "2FA",
  acct_you: "(you)",
  perm_hint: "Permissions of the account:",
  perm_services: "Services",
  perm_mail: "Mail",
  perm_updates: "Updates",
  perm_accounts: "Accounts",
  perm_log: "Log",
  perm_mailimport: "Mail import",
  mi_nav: "Mail import",
  mi_hint: "The bridge service checks the mailbox at the interval for new invoice mails and books amount and date from the <b>mail text</b> directly into the booking target (category and account per correspondent; demo mode applies here too). Depending on the mode, PDF attachments are uploaded to Paperless-ngx. <b>Blacklist</b> and <b>subject keywords</b> restrict what gets processed - keywords always apply, with default terms preselected.",
  mi_enabled: "Enable the mail import",
  mi_interval: "Check interval in seconds (min. 60)",
  mi_mode: "How to handle PDF attachments",
  mi_mode_auto: "Auto",
  mi_mode_auto_tip: "PDF attachments are uploaded to Paperless-ngx (OCR + workflow do the booking); mails without PDF are booked from the mail text. With Paperless-ngx disabled, the amount is read from the PDF directly (if it contains text), otherwise from the mail text.",
  mi_mode_text: "Mail text only",
  mi_mode_text_tip: "Always book from the mail text - PDF attachments are ignored",
  mi_mode_pdf: "PDF attachments only",
  mi_mode_pdf_tip: "Only mails with a PDF attachment: uploaded to Paperless-ngx (when enabled) or booked directly from the PDF text (when disabled). Mails without an attachment or without text in the PDF are skipped.",
  mi_dbl_warn: "Watch out for possible duplicate bookings: with Paperless-ngx running in parallel, the same invoice can be processed as a document AND from the mailbox. The duplicate hint (identical amount within 3 days) then appears in the log and the booking comment.",
  mi_r_uploaded: "PDF '{f}' uploaded to Paperless-ngx - the workflow takes over the booking",
  mi_r_wouldupload: "would upload PDF '{f}' to Paperless-ngx",
  mi_since: "Fetch: mails of the last X days",
  mi_senders: "Sender whitelist (comma-separated: full addresses or domains, e.g. utilities.com, shop@example.com)",
  mi_subjects: "Subject keywords (optional, comma-separated; empty = all whitelisted mails)",
  mi_unseen: "Only consider unread mails",
  mi_save: "Save",
  mi_saved: "Saved - the bridge service was restarted.",
  mi_test: "Analyse the last mails (no booking)",
  mi_force: "Process ALL mails (test – no duplicate protection)",
  mi_force_q: "Processes ALL mails in the mailbox again – without checking whether they were already booked. Blacklist and subject keywords still apply, but DUPLICATE bookings are created on purpose. Really continue?",
  di_title: "Direct import (PDF/photo)",
  di_hint: "Coming soon (work in progress) - fields are locked. Upload an invoice as PDF or photo right here, without Paperless-ngx and without a mailbox.",
  di_btn: "Upload",
  nc_title: "Nextcloud import",
  nc_hint: "Coming soon (work in progress) - fields are locked. A watched Nextcloud folder as another source for invoice PDFs (WebDAV).",
  nc_url_lbl: "Nextcloud URL",
  nc_folder_lbl: "Folder",
  about_btn: "Info",
  about_close: "Close",
  about_title: "About Paperledger",
  about_body: "<b>Version:</b> {version} (channel: {channel})<br><b>Code &amp; documentation:</b> <a href='https://github.com/Athanasie/paperledger' target='_blank'>github.com/Athanasie/paperledger</a><br><b>Community &amp; support:</b> <a href='https://discord.gg/xyuwy6znat' target='_blank'>discord.gg/xyuwy6znat</a><hr><b>Privacy:</b> All data stays in the container. There is no connection to developers or third parties - the only communication runs between your own services (Paperless-ngx, bookkeeping, mail server). No tracking, no outbound error reports.<br><br><b>Status:</b> Beta software. The core features work, but wrong, missing or duplicate bookings can occur - review the bookings with the tag 'paperledger' before closing the month. No warranty; see the LICENSE file.<br><br><b>Licenses and credits:</b><ul><li>Paperledger (paperledger.py, installer, tests, documentation): MIT license, Copyright (c) 2026 Athanasie - full text in the LICENSE file in the repository</li><li>Python standard library: PSF license, Python Software Foundation</li><li>poppler-utils (PDF processing in the container): GPL-2.0, The Poppler Developers</li><li>ezBookkeeping, SparkyBudget, Paperless-ngx, Firefly III, Nextcloud are independent projects of their respective owners; Paperledger is not affiliated with them</li><li>All code and documentation in this project were written entirely by an AI assistant (Mistral AI, agent 'Mistral Vibe'); details in the NOTICE file in the repository</li></ul>",
  mi_forced: "{n} mail(s) checked, {m} booked.",
  mi_tested: "{n} mail(s) analysed - nothing was booked, no flags set.",
  mi_notready: "Note: the mailbox (IMAP) is not configured - set it up on the 'Mail' sub-page first.",
  mi_ready: "Mailbox ready (folder '{f}').",
  mi_col_subj: "Subject",
  mi_col_from: "Sender",
  mi_col_state: "Result",
  mi_r_booked: "booked: {n} EUR, category '{c}'",
  mi_r_dry: "would book: {n} EUR on {d}, category '{c}'",
  mi_r_noamount: "skipped: no amount found in the mail text",
  mi_r_nodate: "skipped: no date determinable",
  mi_r_ignored: "ignored: does not match the rules",
  mi_r_dupe: "already processed",
  no_perm_svc: "No permission for the service configuration",
  no_perm_svc_hint: "This account may not change the service configuration. An account with the 'Services' permission can see and save the setup.",
  log_hint: "Shows only the messages of the paperledger service itself, including update runs (journalctl) - no data from the connected services.",
  err_title: "Error while building the page",
  err_hint: "The login succeeded, but rendering the page failed. Details are shown above and in the browser console (F12) - please report it."
}};

let LANG = localStorage.getItem("pl_lang");
if (!LANG) LANG = (navigator.language || "en").toLowerCase().indexOf("de") === 0 ? "de" : "en";
function t(k){ return (I18N[LANG] && I18N[LANG][k]) !== undefined ? I18N[LANG][k] : (I18N.en[k] !== undefined ? I18N.en[k] : k); }
function tf(k, repl){ let s = t(k); for (const key in repl) s = s.split("{" + key + "}").join(repl[key]); return s; }

// Server-Fehlermeldungen kommen aus dem Backend in Englisch; bekannte
// Meldungen werden hier in die UI-Sprache uebersetzt, unbekannte
// unveraendert durchgereicht. Angewandt zentral in api(), damit alle
// Anzeigestellen (Test-Buttons, Analyse, Wizard) die uebersetzte
// Variante sehen.
function locErr(s){
  if (typeof s !== "string" || !s) return s;
  const exact = {
    "No expense sub-category found in ezBookkeeping. Bookings require a sub-category (e.g. 'Ausgaben > Verschiedenes' below a primary category) - create one in ezBookkeeping first.": t("err_no_subcat"),
    "SparkyBudget is not configured (SPARKY_URL)": t("err_sparky_nocfg"),
    "No booking account configured (SPARKY_ACCOUNT_ID)": t("err_sparky_noacc"),
    "Firefly III is not configured (FIREFLY_URL/FIREFLY_TOKEN)": t("err_firefly_nocfg"),
    "No expense account configured (FIREFLY_ACCOUNT_ID)": t("err_firefly_noacc"),
    "ezBookkeeping is not configured (EBK_URL)": t("err_ebk_nocfg"),
    "booking_target must be one of the active targets": t("err_prim_active")
  };
  if (exact[s]) return exact[s];
  let r = s;
  r = r.replace(/^Test booking failed \(HTTP (\d+)\): (.*)$/,
    (m, st, d) => tf("err_testbook_http_d", {s: st, d: d}));
  r = r.replace(/^Test booking failed \(HTTP (\d+)\)$/,
    (m, st) => tf("err_testbook_http", {s: st}));
  r = r.replace(/^Test booking failed: (.*)$/,
    (m, d) => tf("err_testbook_d", {d: d}));
  r = r.replace(/^SparkyBudget login failed: (.*)$/,
    (m, d) => tf("err_sparky_login", {d: d}));
  r = r.replace(/^Account '(.*)' not found in SparkyBudget \(available: (.*)\)$/,
    (m, a, d) => tf("err_sparky_acc", {a: a, d: d}));
  r = r.replace(/^Paperless read failed \(HTTP (\d+)\)$/,
    (m, st) => tf("err_paperless_http", {s: st}));
  return r;
}

function applyTheme(){
  const pref = localStorage.getItem("pl_theme") || "system";
  const dark = pref === "dark" || (pref === "system" && window.matchMedia("(prefers-color-scheme: dark)").matches);
  document.documentElement.classList.toggle("light", !dark);
}
applyTheme();
window.matchMedia("(prefers-color-scheme: dark)").addEventListener("change", applyTheme);
function warnDays(){ const v = parseInt(localStorage.getItem("pl_warn_days") || "14", 10); return isNaN(v) ? 14 : v; }

function esc(s){const d=document.createElement("div");d.textContent=s==null?"":s;return d.innerHTML.replace(/"/g,"&quot;").replace(/'/g,"&#39;");}

async function api(path, body) {
  const res = await fetch(path, {
    method: body ? "POST" : "GET",
    headers: {"Content-Type": "application/json"},
    body: body ? JSON.stringify(body) : undefined
  });
  if (res.status === 401) { data.logged = false; showLogin(""); throw new Error("not logged in"); }
  const j = await res.json();
  if (j && typeof j.error === "string") j.error = locErr(j.error);
  return j;
}

// Beta-/Nightly-Banner: Auf Nightly-Instanzen (Kanal vom Server in die
// Seite injiziert oder aus dem geladenen Zustand) zeigt die Seite oben
// ein NIGHTLY-Banner statt des Beta-Banners, damit sofort sichtbar
// ist, dass eine weniger getestete Version laeuft.
function applyBanner(){
  const ch = ((((data.state || {}).config) || {}).update_channel) || PAGE_CHANNEL || "main";
  const key = (ch === "nightly") ? "nightly_alpha" : "alpha";
  document.getElementById("alphaBox").innerHTML = "<b>" + t(key) + "</b> " + t(key + "_text");
  // Nightly-only-Elemente (z.B. der Mailforce-Test-Button): nur im
  // Nightly-Kanal anzeigen - Main-Instanzen sehen sie nie.
  const fb = document.getElementById("miForceBox");
  if (fb) fb.classList.toggle("hidden", ch !== "nightly");
  const dt = document.getElementById("digTestBox");
  if (dt) dt.classList.toggle("hidden", ch !== "nightly");
}

function applyI18n(){
  applyBanner();
  document.getElementById("subtitle").innerHTML = "";
  document.getElementById("settingsBtn").textContent = t("settings");
  document.getElementById("logoutBtn").textContent = t("logout");
  document.getElementById("lblLang").textContent = t("language");
  document.getElementById("lblTheme").textContent = t("appearance");
  const th = document.getElementById("selTheme");
  th.options[0].textContent = t("th_system");
  th.options[1].textContent = t("th_light");
  th.options[2].textContent = t("th_dark");
  document.getElementById("lblWarn").textContent = t("warn_days");
  document.getElementById("lblChan").textContent = t("update_channel");
  const ch = document.getElementById("selChan");
  ch.options[0].textContent = t("chan_main");
  ch.options[1].textContent = t("chan_nightly");
  document.getElementById("chanHint").textContent = t("chan_hint");
  document.getElementById("autoUpdLbl").textContent = t("au_lbl");
  document.getElementById("autoUpdHint").textContent = t("au_hint");
  document.getElementById("auFreqLbl").textContent = t("au_freq");
  document.getElementById("auFreqDaily").textContent = t("au_daily");
  document.getElementById("auFreqWeekly").textContent = t("au_weekly");
  document.getElementById("auFreqMonthly").textContent = t("au_monthly");
  document.getElementById("auTimeLbl").textContent = t("au_time");
  document.getElementById("auNightlyLbl").textContent = t("au_nightly_lbl");
  document.getElementById("auNightlyHint").textContent = t("au_nightly_hint");
  document.getElementById("lblVer").textContent = t("ver_label");
  document.getElementById("verBtn").textContent = t("ver_check");
  document.getElementById("mainBtn").textContent = t("main_btn");
  document.getElementById("dgTitle").textContent = t("dg_title");
  document.getElementById("dgText").textContent = t("dg_text");
  document.getElementById("dgChkLbl").textContent = t("dg_chk");
  document.getElementById("dgCancel").textContent = t("dg_cancel");
  document.getElementById("dgGo").textContent = t("dg_go");
  document.getElementById("updRunBtn").textContent = t("upd_run");
  document.getElementById("updTitle").textContent = t("upd_title");
  document.getElementById("updChgTitle").textContent = t("upd_chg");
  document.getElementById("updChkLbl").textContent = t("upd_night");
  document.getElementById("updClose").textContent = t("upd_close");
  document.getElementById("updGo").textContent = t("upd_start");
  document.getElementById("verChgTitle").textContent = t("ver_latest");
  document.getElementById("setTitle").textContent = t("settings");
  document.getElementById("setBack").textContent = t("set_back");
  document.getElementById("rstOpen").textContent = t("rst_btn");
  document.getElementById("rstHint").textContent = t("rst_hint");
  document.getElementById("rstTitle").textContent = t("rst_title");
  document.getElementById("rstText").textContent = t("rst_text");
  document.getElementById("rstMore").textContent = t("rst_more");
  document.getElementById("rstMailLbl").textContent = t("rst_mail_lbl");
  document.getElementById("rstHistLbl").textContent = t("rst_hist_lbl");
  document.getElementById("rstHistWarn").textContent = t("rst_hist_warn");
  document.getElementById("rstBuLbl").textContent = t("rst_bu_lbl");
  document.getElementById("rstBuWarn").textContent = t("rst_bu_warn");
  document.getElementById("rstAuLbl").textContent = t("rst_au_lbl");
  document.getElementById("rstChkLbl").textContent = t("rst_chk");
  document.getElementById("rstClose").textContent = t("dg_cancel");
  document.getElementById("rstGo").textContent = t("rst_go");
  document.getElementById("navGeneral").textContent = t("nav_general");
  document.getElementById("navUpdates").textContent = t("nav_updates");
  document.getElementById("navMail").textContent = t("mail_section");
  document.getElementById("lbl2fa").textContent = t("totp_hdr");
  document.getElementById("totpOn").textContent = t("totp_on");
  document.getElementById("totpOff").textContent = t("totp_off");
  document.getElementById("lblTotpCode").textContent = t("totp_code");
  document.getElementById("navAccounts").textContent = t("nav_accounts");
  document.getElementById("lblAcctSelf").textContent = t("acct_self");
  document.getElementById("lblAcctEmail").textContent = t("acct_email");
  document.getElementById("lblAcctOldPw").textContent = t("acct_oldpw");
  document.getElementById("lblAcctNewPw").textContent = t("acct_newpw");
  document.getElementById("selfHint").textContent = t("acct_self_hint");
  document.getElementById("selfSave").textContent = t("acct_save");
  document.getElementById("lblAcctList").textContent = t("acct_list");
  document.getElementById("lblAcctNew").textContent = t("acct_new");
  document.getElementById("lblAcctNewEmail").textContent = t("acct_new_email");
  document.getElementById("lblAcctNewPw2").textContent = t("acct_new_pw");
  document.getElementById("permHint").textContent = t("perm_hint");
  document.getElementById("acctCreate").textContent = t("acct_create");
  document.getElementById("mailHint").textContent = t("mail_hint");
  document.getElementById("lblMailUser").textContent = t("mail_user");
  document.getElementById("lblMailFrom").textContent = t("mail_from");
  document.getElementById("lblNotifyTo").textContent = t("notify_lbl");
  document.getElementById("lblMailPass").textContent = t("mail_pass");
  document.getElementById("lblSmtpHdr").textContent = t("smtp_hdr");
  document.getElementById("lblSmtpHost").textContent = t("smtp_host");
  document.getElementById("lblSmtpPort").textContent = t("smtp_port");
  document.getElementById("lblSmtpTls").textContent = t("smtp_tls");
  document.getElementById("lblSmtpUser").textContent = t("smtp_user");
  document.getElementById("lblSmtpPass").textContent = t("smtp_pass");
  document.getElementById("lblImapHdr").textContent = t("imap_hdr");
  document.getElementById("lblImapHost").textContent = t("imap_host");
  document.getElementById("lblImapPort").textContent = t("imap_port");
  document.getElementById("lblImapTls").textContent = t("imap_tls");
  document.getElementById("lblImapFolder").textContent = t("imap_folder");
  document.getElementById("lblImapUser").textContent = t("imap_user");
  document.getElementById("lblImapPass").textContent = t("imap_pass");
  document.getElementById("digLbl").textContent = t("dig_lbl");
  document.getElementById("digHint").textContent = t("dig_hint");
  document.getElementById("digFreqLbl").textContent = t("dig_freq_lbl");
  document.getElementById("digFreqNever").textContent = t("dig_freq_never");
  document.getElementById("digFreqDaily").textContent = t("dig_freq_daily");
  document.getElementById("digFreqWeekly").textContent = t("dig_freq_weekly");
  document.getElementById("digFreqMonthly").textContent = t("dig_freq_monthly");
  document.getElementById("digBookingsLbl").textContent = t("dig_bookings");
  document.getElementById("digStatsLbl").textContent = t("dig_stats");
  document.getElementById("digUpdatesLbl").textContent = t("dig_updates");
  document.getElementById("digLogLbl").textContent = t("dig_log");
  document.getElementById("digTest").textContent = t("dig_test");
  document.getElementById("mailSave").textContent = t("mail_save");
  document.getElementById("mailTest").textContent = t("mail_test");
  document.getElementById("navServices").textContent = t("nav_services");
  document.getElementById("svcSel").textContent = t("svc_sel");
  document.getElementById("svcMailImport").textContent = t("mi_nav");
  document.getElementById("svcPaperless").textContent = t("nav_pp");
  document.getElementById("svcEbk").textContent = "ezBookkeeping";
  document.getElementById("svcSparky").textContent = t("sparky");
  document.getElementById("svcFirefly").textContent = "Firefly III";
  document.getElementById("svcMap").textContent = t("svc_map");
  document.getElementById("navBackup").textContent = t("bu_nav");
  document.getElementById("genBookLbl").textContent = t("gen_book_lbl");
  document.getElementById("tzLbl").textContent = t("tz_lbl");
  document.getElementById("tzHintEl").textContent = t("tz_hint");
  document.getElementById("maxLbl").textContent = t("max_lbl");
  document.getElementById("maxHintEl").textContent = t("max_hint");
  document.getElementById("dryLbl").textContent = t("dry_lbl");
  document.getElementById("strictLbl").textContent = t("strict_lbl");
  document.getElementById("attLbl").textContent = t("att_lbl");
  document.getElementById("attHintEl").textContent = t("att_hint");
  document.getElementById("genSave").textContent = t("sv_save");
  document.getElementById("buHint").textContent = t("bu_hint");
  document.getElementById("buCreate").textContent = t("bu_create");
  document.getElementById("noteTitle").textContent = t("note_title");
  document.getElementById("noteChgTitle").textContent = t("note_chg");
  document.getElementById("noteClose").textContent = "OK";
  document.getElementById("buRestoreLast").textContent = t("bu_restore_last");
  document.getElementById("miHint").innerHTML = t("mi_hint");
  document.getElementById("aboutTitle").textContent = t("about_title");
  document.getElementById("aboutClose").textContent = t("about_close");
  document.getElementById("miIntervalLbl").textContent = t("mi_interval");
  document.getElementById("miSinceLbl").textContent = t("mi_since");
  document.getElementById("miModeLbl").textContent = t("mi_mode");
  document.getElementById("miModeAuto").textContent = t("mi_mode_auto");
  document.getElementById("miModeAuto").title = t("mi_mode_auto_tip");
  document.getElementById("miModeText").textContent = t("mi_mode_text");
  document.getElementById("miModeText").title = t("mi_mode_text_tip");
  document.getElementById("miModePdf").textContent = t("mi_mode_pdf");
  document.getElementById("miModePdf").title = t("mi_mode_pdf_tip");
  document.getElementById("miDblWarn").textContent = t("mi_dbl_warn");
  document.getElementById("miSendersLbl").textContent = t("mi_senders");
  document.getElementById("miSubjectsLbl").textContent = t("mi_subjects");
  document.getElementById("miUnseenLbl").textContent = t("mi_unseen");
  document.getElementById("miSave").textContent = t("mi_save");
  document.getElementById("miTest").textContent = t("mi_test");
  document.getElementById("miForce").textContent = t("mi_force");
  document.getElementById("mailTo").textContent = t("mail_to");
}

let mailLoaded = false;
function fillMail(r){
  const set = (id, v) => { document.getElementById(id).value = v == null ? "" : v; };
  set("mMailUser", r.mail_user); set("mMailFrom", r.mail_from);
  set("mNotifyTo", r.notify_to);
  set("mSmtpHost", r.smtp_host); set("mSmtpPort", r.smtp_port);
  set("mSmtpUser", r.smtp_user);
  set("mImapHost", r.imap_host); set("mImapPort", r.imap_port);
  set("mImapFolder", r.imap_folder); set("mImapUser", r.imap_user);
  document.getElementById("mSmtpTls").value = r.smtp_tls || "starttls";
  document.getElementById("mImapTls").value = r.imap_tls || "ssl";
  set("mMailPass", ""); set("mSmtpPass", ""); set("mImapPass", "");
  document.getElementById("mMailPass").placeholder = r.mail_pass_set ? t("tok_kept") : "";
  document.getElementById("mSmtpPass").placeholder = r.smtp_pass_set ? t("tok_kept") : "";
  document.getElementById("mImapPass").placeholder = r.imap_pass_set ? t("tok_kept") : "";
  // Info-Mail (Protokoll)
  document.getElementById("digFreq").value =
    ["never", "daily", "weekly", "monthly"].indexOf(r.dig_freq) >= 0 ? r.dig_freq : "never";
  document.getElementById("digBookings").checked = !!r.dig_bookings;
  document.getElementById("digStats").checked = !!r.dig_stats;
  document.getElementById("digUpdates").checked = !!r.dig_updates;
  document.getElementById("digLog").checked = !!r.dig_log;
}
async function loadMail(force){
  if (mailLoaded && !force) return;
  try {
    const r = await api("/api/mailconfig");
    if (!r.error){ fillMail(r); mailLoaded = true; }
  } catch (e) { /* Login-Fehler zeigt api() */ }
}
function mailFields(){
  return {
    mail_user: document.getElementById("mMailUser").value.trim(),
    mail_from: document.getElementById("mMailFrom").value.trim(),
    notify_to: document.getElementById("mNotifyTo").value.trim(),
    mail_pass: document.getElementById("mMailPass").value,
    smtp_host: document.getElementById("mSmtpHost").value.trim(),
    smtp_port: document.getElementById("mSmtpPort").value.trim(),
    smtp_tls: document.getElementById("mSmtpTls").value,
    smtp_user: document.getElementById("mSmtpUser").value.trim(),
    smtp_pass: document.getElementById("mSmtpPass").value,
    imap_host: document.getElementById("mImapHost").value.trim(),
    imap_port: document.getElementById("mImapPort").value.trim(),
    imap_tls: document.getElementById("mImapTls").value,
    imap_folder: document.getElementById("mImapFolder").value.trim(),
    imap_user: document.getElementById("mImapUser").value.trim(),
    imap_pass: document.getElementById("mImapPass").value,
    dig_freq: document.getElementById("digFreq").value,
    dig_bookings: document.getElementById("digBookings").checked,
    dig_stats: document.getElementById("digStats").checked,
    dig_updates: document.getElementById("digUpdates").checked,
    dig_log: document.getElementById("digLog").checked
  };
}
async function saveMail(){
  const st = document.getElementById("mailStatus");
  const b = document.getElementById("mailSave");
  if (b.disabled) return;
  b.disabled = true;
  st.className = "status"; st.textContent = t("testing");
  try {
    const r = await api("/api/mailconfig", mailFields());
    if (r.error){ st.className = "status err"; st.textContent = t("mail_err") + ": " + r.error; return; }
    fillMail(r);
    st.className = "status ok"; st.textContent = t("mail_saved");
  } finally { b.disabled = false; }
}
async function testMail(){
  const st = document.getElementById("mailStatus");
  const b = document.getElementById("mailTest");
  if (b.disabled) return;
  b.disabled = true;
  st.className = "status"; st.textContent = t("testing");
  try {
    const r = await api("/api/mailtest", {});
    if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
    st.className = "status " + (r.ok ? "ok" : "err");
    st.textContent = "SMTP: " + r.smtp + (r.imap ? " | IMAP: " + r.imap : "");
  } finally { b.disabled = false; }
}

function updDblWarn(mode){
  // Warnung zu moeglichen Doppelbuchungen: nur bei Auto/PDF UND
  // konfiguriertem Paperless-ngx anzeigen
  const w = document.getElementById("miDblWarn");
  if (!w) return;
  const pp = ((data.state || {}).config || {}).paperless_url;
  const show = (mode === "auto" || mode === "pdf") && !!pp;
  w.classList.toggle("hidden", !show);
}
async function loadMailImport(){
  const st = document.getElementById("miStatus");
  st.className = "status"; st.textContent = "";
  let r;
  try { r = await api("/api/mailimport"); } catch (e) { return; }
  if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
  document.getElementById("miSelEnabled") && (document.getElementById("miSelEnabled").checked = !!r.enabled);
  document.getElementById("miInterval").value = r.interval || 300;
  document.getElementById("miSince").value = r.since_days || 7;
  document.getElementById("miSenders").value = r.blocked || "";
  updDblWarn(r.mode);
  document.getElementById("miSubjects").value = r.subjects || "";
  document.getElementById("miUnseen").checked = r.unseen_only !== false;
  const miSel = document.getElementById("miMode");
  miSel.value = ["auto", "text", "pdf"].indexOf(r.mode) >= 0 ? r.mode : "auto";
  miSel.onchange = function(){ updDblWarn(this.value); };
  if (!r.imap_ready){
    st.className = "status warn";
    st.textContent = t("mi_notready");
  } else {
    st.textContent = tf("mi_ready", {f: r.folder || "INBOX"});
  }
}

async function saveMailImport(){
  const st = document.getElementById("miStatus");
  const b = document.getElementById("miSave");
  if (b.disabled) return;
  b.disabled = true;
  try {
    const mseEl = document.getElementById("miSelEnabled");
    const r = await api("/api/mailimport", {
      enabled: mseEl ? mseEl.checked : undefined,
      interval: parseInt(document.getElementById("miInterval").value, 10) || 300,
      since_days: parseInt(document.getElementById("miSince").value, 10) || 7,
      blocked: document.getElementById("miSenders").value.trim(),
      subjects: document.getElementById("miSubjects").value.trim(),
      unseen_only: document.getElementById("miUnseen").checked,
      mode: document.getElementById("miMode").value});
    if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
    st.className = "status ok"; st.textContent = t("mi_saved");
  } finally { b.disabled = false; }
}

function mailImportStatusText(r){
  if (r.status === "booked") return tf("mi_r_booked", {n: (r.amount_cents / 100).toFixed(2), c: r.category || ""});
  if (r.status === "dry_run") return tf("mi_r_dry", {n: (r.amount_cents / 100).toFixed(2), c: r.category || "", d: r.date || "?"});
  if (r.status === "skipped") return t(r.reason === "no_amount" ? "mi_r_noamount" : "mi_r_nodate");
  if (r.status === "ignored") return t("mi_r_ignored");
  if (r.status === "uploaded") return tf("mi_r_uploaded", {f: r.filename || "?"});
  if (r.status === "would_upload") return tf("mi_r_wouldupload", {f: r.filename || "?"});
  if (r.status === "duplicate") return t("mi_r_dupe");
  return (r.error || r.status || "?");
}

async function forceMailImport(){
  const st = document.getElementById("miStatus");
  const out = document.getElementById("miResults");
  const b = document.getElementById("miForce");
  if (b.disabled) return;
  if (!window.confirm(t("mi_force_q"))) return;
  b.disabled = true;
  st.className = "status"; st.textContent = t("testing");
  out.textContent = "";
  try {
    const r = await api("/api/mailimporttest", {force: true});
    if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
    st.className = "status ok";
    st.textContent = tf("mi_forced", {n: r.checked || 0, m: r.booked || 0});
    let html = '<table class="log"><tr><th>' + esc(t("mi_col_subj")) + '</th><th>' +
      esc(t("mi_col_from")) + '</th><th>' + esc(t("mi_col_state")) + '</th></tr>';
    (r.results || []).forEach(x => {
      html += "<tr><td>" + esc(x.subject || "") + "</td><td>" + esc(x.from || "") +
        "</td><td>" + esc(mailImportStatusText(x)) + "</td></tr>";
    });
    html += "</table>";
    out.innerHTML = html;
  } finally { b.disabled = false; }
}

async function testMailImport(){
  const st = document.getElementById("miStatus");
  const out = document.getElementById("miResults");
  const b = document.getElementById("miTest");
  if (b.disabled) return;
  b.disabled = true;
  st.className = "status"; st.textContent = t("testing");
  out.textContent = "";
  try {
    const r = await api("/api/mailimporttest", {});
    if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
    st.className = "status ok";
    st.textContent = tf("mi_tested", {n: r.checked || 0});
    let html = '<table class="log"><tr><th>' + esc(t("mi_col_subj")) + '</th><th>' +
      esc(t("mi_col_from")) + '</th><th>' + esc(t("mi_col_state")) + '</th></tr>';
    (r.results || []).forEach(x => {
      html += "<tr><td>" + esc(x.subject || "") + "</td><td>" + esc(x.from || "") +
        "</td><td>" + esc(mailImportStatusText(x)) + "</td></tr>";
    });
    html += "</table>";
    out.innerHTML = html;
  } finally { b.disabled = false; }
}

let totpMode = "";   // "" | "enable" | "disable"
let backupWarn = "";  // gesetzt, wenn der Login per Backup-Code lief
async function totpLoad(){
  let r;
  try { r = await api("/api/totpstate"); } catch (e) { return; }
  if (r.error) return;
  const st = document.getElementById("totpState");
  const on = !!r.enabled;
  st.textContent = on
    ? t("totp_state_on") + " " + tf("totp_backup_left", {n: r.backup_left})
    : t("totp_state_off");
  document.getElementById("totpOn").classList.toggle("hidden", on);
  document.getElementById("totpOff").classList.toggle("hidden", !on);
  const cb = document.getElementById("totpCodesBox");
  if (cb) cb.classList.add("hidden");
}
async function totpStart(){
  const st = document.getElementById("totpStatus");
  const r = await api("/api/totpstart", {});
  if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
  totpMode = "enable";
  document.getElementById("totpQr").innerHTML = r.qr || "";
  document.getElementById("totpSecret").textContent = r.secret;
  document.getElementById("totpHint").textContent = t("totp_hint_on");
  document.getElementById("lblTotpCode").textContent = t("totp_code");
  document.getElementById("totpGo").textContent = t("totp_go_on");
  document.getElementById("totpCode").value = "";
  st.className = "status"; st.textContent = "";
  document.getElementById("totpBox").classList.remove("hidden");
}
function totpAskOff(){
  totpMode = "disable";
  document.getElementById("totpQr").innerHTML = "";
  document.getElementById("totpSecret").textContent = "";
  document.getElementById("totpHint").textContent = t("totp_hint_off");
  document.getElementById("lblTotpCode").textContent = t("totp_code");
  document.getElementById("totpGo").textContent = t("totp_go_off");
  document.getElementById("totpCode").value = "";
  const st = document.getElementById("totpStatus");
  st.className = "status"; st.textContent = "";
  document.getElementById("totpBox").classList.remove("hidden");
}
async function totpGoFn(){
  const st = document.getElementById("totpStatus");
  const b = document.getElementById("totpGo");
  if (b.disabled) return;
  b.disabled = true;
  try {
    const r = await api("/api/totpverify",
      {code: document.getElementById("totpCode").value.trim(),
       mode: totpMode === "disable" ? "disable" : "enable"});
    if (r.error){ st.className = "status err"; st.textContent = t("totp_bad"); return; }
    st.className = "status ok";
    st.textContent = r.enabled ? t("totp_done") : t("totp_offdone");
    document.getElementById("totpBox").classList.add("hidden");
    await totpLoad();
    if (r.enabled && (r.backup_codes || []).length){
      document.getElementById("totpCodes").textContent =
        (r.backup_codes || []).join("\n");
      document.getElementById("totpBackupHint").textContent = t("totp_backup_hint");
      document.getElementById("totpCodesBox").classList.remove("hidden");
    }
  } finally { b.disabled = false; }
}

const PERM_AREAS = ["services", "mail", "mailimport", "updates", "accounts", "log"];
function permBoxesHtml(prefix, perms){
  return PERM_AREAS.map(p =>
    '<div class="check"><input type="checkbox" id="' + prefix + p + '"' +
    (perms && perms[p] ? " checked" : "") + '><label style="margin:0" for="' + prefix + p + '">' +
    t("perm_" + p) + "</label></div>").join("");
}
function readPerms(prefix){
  const out = {};
  PERM_AREAS.forEach(p => {
    const el = document.getElementById(prefix + p);
    out[p] = el ? el.checked : false;
  });
  return out;
}
function acctPre(email){ return "pa_" + String(email).replace(/[^a-z0-9]/gi, "") + "_"; }
let delArm = null;
let ACCT_CACHE = [];
async function loadAccountList(){
  const admin = document.getElementById("acctAdmin");
  const out = document.getElementById("acctList");
  if (!perm("accounts")){ admin.classList.add("hidden"); out.textContent = ""; out.innerHTML = ""; return; }
  admin.classList.remove("hidden");
  const r = await api("/api/accounts");
  if (r.error){ out.className = "status err"; out.textContent = r.error; return; }
  ACCT_CACHE = r.accounts || [];
  let html = "";
  // Buttons rufen per INDEX auf, nie mit der E-Mail im onclick-
  // Attribut: Entity-Escaping schuetzt JS-in-Attribut nicht (der
  // HTML-Parser dekodiert Entities VOR dem JS) - der Index ist Zahl.
  ACCT_CACHE.forEach((a, i) => {
    const pre = acctPre(a.email);
    html += '<div class="hint" style="margin-top:8px"><b>' + esc(a.email) + "</b> " +
      (a.totp ? '<span class="tag">' + t("acct_2fa") + "</span> " : "") +
      (a.self ? '<span class="tag">' + t("acct_you") + "</span>" : "") +
      '<div class="permrow" style="margin-top:6px">' + permBoxesHtml(pre, a.perms) + "</div>";
    if (!a.self){
      html += '<div style="margin-top:6px"><button class="sec" style="margin:0" onclick="acctSavePerms(' +
        i + ')">' + t("acct_save") + "</button> " +
        '<button class="sec" style="margin:0" onclick="acctDel(' + i + ')">' +
        t("acct_del") + "</button></div>";
    }
    html += "</div>";
  });
  out.className = "status";
  out.innerHTML = html;
  (r.accounts || []).forEach(a => {
    if (a.self) PERM_AREAS.forEach(p => {
      const el = document.getElementById(acctPre(a.email) + p);
      if (el) el.disabled = true;
    });
  });
}
window.acctSavePerms = async idx => {
  const a = ACCT_CACHE[+idx];
  if (!a) return;
  const email = a.email;
  const st = document.getElementById("acctStatus");
  const r = await api("/api/accountmod", {email: email, perms: readPerms(acctPre(email))});
  if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
  st.className = "status ok"; st.textContent = t("acct_saved");
  loadAccountList();
};
window.acctDel = async idx => {
  const a = ACCT_CACHE[+idx];
  if (!a) return;
  const email = a.email;
  const st = document.getElementById("acctStatus");
  if (delArm !== email){
    delArm = email;
    st.className = "status warn";
    st.textContent = email + ": " + t("acct_del_confirm");
    setTimeout(() => { delArm = null; }, 5000);
    return;
  }
  delArm = null;
  const r = await api("/api/accountdel", {email: email});
  if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
  st.className = "status ok"; st.textContent = t("acct_deleted");
  loadAccountList();
};
async function createAccount(){
  const st = document.getElementById("acctStatus");
  const b = document.getElementById("acctCreate");
  if (b.disabled) return;
  b.disabled = true;
  try {
    const r = await api("/api/accounts", {
      email: document.getElementById("newEmail").value.trim(),
      password: document.getElementById("newPass").value,
      perms: readPerms("pb_")});
    if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
    st.className = "status ok"; st.textContent = t("acct_created");
    document.getElementById("newEmail").value = "";
    document.getElementById("newPass").value = "";
    loadAccountList();
  } finally { b.disabled = false; }
}
async function saveSelf(){
  const st = document.getElementById("selfStatus");
  const b = document.getElementById("selfSave");
  if (b.disabled) return;
  b.disabled = true;
  try {
    const r = await api("/api/accountself", {
      email: document.getElementById("selfEmail").value.trim(),
      old: document.getElementById("selfOld").value,
      new: document.getElementById("selfNew").value});
    if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
    st.className = "status ok"; st.textContent = t("acct_saved");
    document.getElementById("selfOld").value = "";
    document.getElementById("selfNew").value = "";
    if (r.email && r.email !== ((data.state || {}).email || "")){
      await refreshState();
      render();
      showSetPage("accounts");
      document.getElementById("selfEmail").value = r.email;
    }
  } finally { b.disabled = false; }
}
function updNavVis(){
  // Dienste-Reiter erst nach der Ersteinrichtung anbieten (vorher liegt
  // die Konfiguration im Assistenten auf der Hauptseite); Mail-Import
  // ist auch vorher erreichbar (eigenes Recht).
  const st = data.state || {};
  const configured = !!st.configured;
  const svcPerm = perm("services");
  const showSvc = (svcPerm && configured) || perm("mailimport");
  document.getElementById("navMail").classList.toggle("hidden", !perm("mail"));
  document.getElementById("navServices").classList.toggle("hidden", !showSvc);
  // Untermenü: Auswahl und Zuordnung immer, Dienst-Unterseiten fuer
  // AKTIVE Dienste. Massgeblich ist der LIVE-Zustand der Schalter in
  // der Auswahl - ein frisch angeklickter Dienst ist sofort da (auch
  // vor dem Speichern), damit er konfiguriert werden kann.
  document.getElementById("svcSel").classList.toggle("hidden", false);
  const miEl = document.getElementById("miSelEnabled");
  const miOn = miEl ? miEl.checked : !!st.mailimport_enabled;
  document.getElementById("svcMailImport").classList.toggle(
    "hidden", !(perm("mailimport") && miOn));
  const svcOn = svcPerm && configured;
  const ppEl = document.getElementById("usePpCfg");
  const ppOn = ppEl ? ppEl.checked : ppEnabled();
  document.getElementById("svcPaperless").classList.toggle("hidden", !(svcOn && ppOn));
  document.getElementById("svcEbk").classList.toggle("hidden", !(svcOn && activeEbk()));
  document.getElementById("svcSparky").classList.toggle("hidden", !(svcOn && activeSparky()));
  document.getElementById("svcFirefly").classList.toggle("hidden", !(svcOn && activeFirefly()));
  document.getElementById("svcMap").classList.toggle("hidden", !svcOn);
  // Backups enthalten die Dienste-Konfiguration -> Recht 'services';
  // vor der Ersteinrichtung gibt es aber auch schon was zu sichern.
  document.getElementById("navBackup").classList.toggle("hidden", !perm("services"));
  document.getElementById("navUpdates").classList.toggle("hidden", !perm("updates"));
  // Reset loescht die Dienste-Konfiguration -> Recht 'services'; ohne
  // Konfiguration gibt es nichts zurueckzusetzen.
  document.getElementById("rstOpen").classList.toggle(
    "hidden", !perm("services") || !configured);
  document.getElementById("rstHint").classList.toggle(
    "hidden", !perm("services") || !configured);
}

const SVC_PAGES = ["svcsel", "mailimport", "paperless", "svcebk", "svcsparky",
                   "svcfirefly", "svcmap"];

function showSetPage(p){
  document.getElementById("pageGeneral").classList.toggle("hidden", p !== "general");
  document.getElementById("pageUpdates").classList.toggle("hidden", p !== "updates");
  document.getElementById("pageMail").classList.toggle("hidden", p !== "mail");
  document.getElementById("pageMailImport").classList.toggle("hidden", p !== "mailimport");
  document.getElementById("pageSvcSel").classList.toggle("hidden", p !== "svcsel");
  document.getElementById("pagePaperless").classList.toggle("hidden", p !== "paperless");
  document.getElementById("pageSvcEbk").classList.toggle("hidden", p !== "svcebk");
  document.getElementById("pageSvcSparky").classList.toggle("hidden", p !== "svcsparky");
  document.getElementById("pageSvcFirefly").classList.toggle("hidden", p !== "svcfirefly");
  document.getElementById("pageSvcMap").classList.toggle("hidden", p !== "svcmap");
  document.getElementById("pageBackup").classList.toggle("hidden", p !== "backup");
  document.getElementById("pageAccounts").classList.toggle("hidden", p !== "accounts");
  document.getElementById("svcNav").classList.toggle("hidden", !SVC_PAGES.includes(p));
  document.getElementById("navGeneral").classList.toggle("on", p === "general");
  document.getElementById("navUpdates").classList.toggle("on", p === "updates");
  document.getElementById("navMail").classList.toggle("on", p === "mail");
  document.getElementById("navServices").classList.toggle("on", SVC_PAGES.includes(p));
  document.getElementById("navBackup").classList.toggle("on", p === "backup");
  document.getElementById("navAccounts").classList.toggle("on", p === "accounts");
  document.getElementById("svcSel").classList.toggle("on", p === "svcsel");
  document.getElementById("svcMailImport").classList.toggle("on", p === "mailimport");
  document.getElementById("svcPaperless").classList.toggle("on", p === "paperless");
  document.getElementById("svcEbk").classList.toggle("on", p === "svcebk");
  document.getElementById("svcSparky").classList.toggle("on", p === "svcsparky");
  document.getElementById("svcFirefly").classList.toggle("on", p === "svcfirefly");
  document.getElementById("svcMap").classList.toggle("on", p === "svcmap");
  if (p === "mail" && data.logged) loadMail(false);
  if (p === "mailimport") loadMailImport();
  if (p === "svcsel") loadMailImport();
  if (p === "backup") loadBackups();
  if (p === "accounts"){
    totpLoad();
    document.getElementById("selfEmail").value = (data.state || {}).email || "";
    document.getElementById("permBoxes").innerHTML = permBoxesHtml("pb_", {});
    loadAccountList();
  }
}
document.getElementById("settingsBtn").onclick = function(){
  const card = document.getElementById("settingsCard");
  const open = !card.classList.toggle("hidden");
  if (open) showSetPage("general");
};
document.getElementById("setBack").onclick = function(){
  document.getElementById("settingsCard").classList.add("hidden");
};
document.getElementById("logoutBtn").onclick = logout;
document.getElementById("navGeneral").onclick = () => showSetPage("general");
document.getElementById("navUpdates").onclick = () => showSetPage("updates");
document.getElementById("navMail").onclick = () => showSetPage("mail");
document.getElementById("navServices").onclick = () => showSetPage("svcsel");
document.getElementById("navBackup").onclick = () => showSetPage("backup");
document.getElementById("navAccounts").onclick = () => showSetPage("accounts");
document.getElementById("svcSel").onclick = () => showSetPage("svcsel");
document.getElementById("svcMailImport").onclick = () => showSetPage("mailimport");
document.getElementById("svcPaperless").onclick = () => showSetPage("paperless");
document.getElementById("svcEbk").onclick = () => showSetPage("svcebk");
document.getElementById("svcSparky").onclick = () => showSetPage("svcsparky");
document.getElementById("svcFirefly").onclick = () => showSetPage("svcfirefly");
document.getElementById("svcMap").onclick = () => showSetPage("svcmap");
document.getElementById("selfSave").onclick = saveSelf;
document.getElementById("acctCreate").onclick = createAccount;
document.getElementById("mailSave").onclick = saveMail;
document.getElementById("mailTest").onclick = testMail;
document.getElementById("digTest").onclick = async function(){
  const st = document.getElementById("digStatus");
  const b = document.getElementById("digTest");
  if (b.disabled) return;
  b.disabled = true;
  st.className = "status"; st.textContent = t("testing");
  try {
    const r = await api("/api/digesttest", {
      bookings: document.getElementById("digBookings").checked,
      stats: document.getElementById("digStats").checked,
      updates: document.getElementById("digUpdates").checked,
      log: document.getElementById("digLog").checked
    });
    if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
    st.className = "status ok"; st.textContent = tf("dig_sent", {a: r.to || "?"});
  } catch (e) { st.className = "status err"; st.textContent = String(e); }
  finally { b.disabled = false; }
};
document.getElementById("miSave").onclick = saveMailImport;
document.getElementById("genSave").onclick = () => save("genSaveStatus");
document.getElementById("miTest").onclick = testMailImport;
document.getElementById("miForce").onclick = forceMailImport;
document.getElementById("totpOn").onclick = totpStart;
document.getElementById("totpOff").onclick = totpAskOff;
document.getElementById("totpGo").onclick = totpGoFn;
document.getElementById("selLang").onchange = function(){
  localStorage.setItem("pl_lang", this.value); LANG = this.value;
  applyI18n();
  init();
};
document.getElementById("selTheme").onchange = function(){
  localStorage.setItem("pl_theme", this.value); applyTheme();
};
document.getElementById("warnDays").onchange = function(){
  const v = parseInt(this.value, 10);
  if (!isNaN(v)) localStorage.setItem("pl_warn_days", String(v));
  renderExpiry();
};
async function auSave(){
  const st = document.getElementById("auStatus");
  if (st){ st.className = "status"; st.textContent = t("saving"); }
  try {
    const r = await api("/api/autoupdate", {
      enabled: document.getElementById("autoUpd").checked,
      freq: document.getElementById("auFreq").value,
      time: document.getElementById("auTime").value.trim(),
      nightly: document.getElementById("auNightly").checked});
    if (r.error){
      if (st){ st.className = "status err"; st.textContent = r.error; }
      return;
    }
    document.getElementById("autoUpd").checked = !!r.enabled;
    document.getElementById("auFreq").value = r.freq || "daily";
    document.getElementById("auTime").value = r.time || "04:30";
    document.getElementById("auNightly").checked = !!r.nightly;
    if (st){
      st.className = "status " + (r.timer_ok === false ? "warn" : "ok");
      // Zeiten sind durchgehend lokal - keine Zeitzonen-Hinweise mehr
      let msg = t("au_saved") + (r.timer_ok === false ? " " + t("au_timer_fail") : "");
      if (r.enabled && r.next_run) msg += " " + tf("au_next", {t: fmtDateLocal(r.next_run)});
      st.textContent = msg;
    }
  } catch (e) { if (st){ st.className = "status err"; st.textContent = String(e); } }
}
document.getElementById("autoUpd").onclick = auSave;
document.getElementById("auFreq").onchange = auSave;
document.getElementById("auTime").onchange = auSave;
document.getElementById("auNightly").onclick = auSave;
document.getElementById("selChan").onchange = async function(){
  // Kanal sofort im Container speichern. Auch ohne abgeschlossene
  // Einrichtung (Reset): der Server schreibt dann die Datei
  // 'update-channel', damit die Konsole den richtigen Zweig zieht.
  try { await api("/api/channel", {channel: this.value}); } catch (e) { /* Login-Fehler zeigt init() */ }
  updMainBtnVis();
};
document.getElementById("verBtn").onclick = async function(){
  const btn = this, res = document.getElementById("verRes");
  btn.disabled = true;
  res.textContent = t("ver_checking");
  try {
    const r = await api("/api/updatecheck", {lang: LANG});
    if (!r.ok){ res.textContent = r.error || ""; return; }
    let msg = r.update_available
      ? tf("ver_available", {i: r.installed, r: r.remote})
      : tf("ver_current", {i: r.installed, c: r.channel});
    if (r.note) msg += " " + r.note;
    res.textContent = msg;
    document.getElementById("verChgTitle").classList.remove("hidden");
    const chgEl = document.getElementById("verChg");
    chgEl.classList.remove("hidden");
    chgEl.textContent = r.latest || t("upd_nochg");
    data.upd = r.update_available ? r : null;
    document.getElementById("updRunBtn").classList.toggle("hidden", !r.update_available);
  } catch (e) { res.textContent = String(e); }
  finally { btn.disabled = false; }
};
function updMainBtnVis(){
  const ch = document.getElementById("selChan").value;
  document.getElementById("mainBtn").classList.toggle("hidden", ch !== "nightly");
}
document.getElementById("mainBtn").onclick = function(){
  document.getElementById("dgChk").checked = false;
  document.getElementById("dgGo").disabled = true;
  document.getElementById("dgModal").classList.remove("hidden");
};
document.getElementById("dgCancel").onclick = function(){
  document.getElementById("dgModal").classList.add("hidden");
};
document.getElementById("dgChk").onchange = function(){
  document.getElementById("dgGo").disabled = !this.checked;
};
document.getElementById("dgGo").onclick = async function(){
  const go = this, res = document.getElementById("verRes");
  go.disabled = true;
  try {
    const r = await api("/api/switchmain", {});
    if (r.ok){
      document.getElementById("dgModal").classList.add("hidden");
      document.getElementById("selChan").value = "main";
      updMainBtnVis();
      res.textContent = t("dg_done");
      await runUpdateDirect();
    } else { res.textContent = r.error || ""; go.disabled = false; }
  } catch (e) { res.textContent = String(e); go.disabled = false; }
};

// ---- Update direkt aus der Seite (transiente Unit, Fortschritt via Journal) ----
let updTimer = null;
document.getElementById("updRunBtn").onclick = function(){
  const r = data.upd;
  if (!r) return;
  const night = r.channel === "nightly";
  document.getElementById("updText").textContent =
    tf("upd_text", {r: r.remote, c: r.remote_channel || r.channel});
  document.getElementById("updChg").textContent = r.changelog || t("upd_nochg");
  document.getElementById("updNightWrap").classList.toggle("hidden", !night);
  document.getElementById("updChgTitle").classList.remove("hidden");
  document.getElementById("updChg").classList.remove("hidden");
  const chk = document.getElementById("updChk");
  chk.checked = false;
  const go = document.getElementById("updGo");
  go.classList.remove("hidden");
  go.disabled = night;
  const out = document.getElementById("updOut");
  out.textContent = "";
  out.classList.add("hidden");
  document.getElementById("updModal").classList.remove("hidden");
};
document.getElementById("updChk").onchange = function(){
  document.getElementById("updGo").disabled = !this.checked;
};
document.getElementById("updClose").onclick = function(){
  if (updTimer){ clearTimeout(updTimer); updTimer = null; }
  document.getElementById("updModal").classList.add("hidden");
};
document.getElementById("updGo").onclick = async function(){
  const go = this, out = document.getElementById("updOut");
  go.disabled = true;
  out.classList.remove("hidden");
  out.textContent = t("upd_started") + "\n";
  try {
    const r = await api("/api/updatestart",
      {nightly: document.getElementById("updChk").checked});
    if (!r.ok){ out.textContent += (r.error || "failed") + "\n"; go.disabled = false; return; }
  } catch (e) { out.textContent += String(e) + "\n"; go.disabled = false; return; }
  go.classList.add("hidden");
  updPoll(0, "");
};
function updPoll(n, seen){
  // alle 2s: Journal der transienten Unit lesen; waehrend des
  // Setup-Server-Neustarts schlaegt der Abruf kurz fehl -> weiter warten
  updTimer = setTimeout(async () => {
    let r = null;
    const out = document.getElementById("updOut");
    try { r = await api("/api/updatestatus", null); }
    catch (e) {
      out.textContent = t("upd_reconn") + "\n" + seen;
      if (n >= 300){ updFinish("timeout", ""); return; }
      updPoll(n + 1, seen);
      return;
    }
    const joined = (r.lines || []).join("\n");
    if (joined){ seen = joined; out.textContent = t("upd_started") + "\n" + joined; }
    if (/Update complete:/.test(joined)) { updFinish("done", r.version); return; }
    if (/Already up to date/.test(joined)) { updFinish("uptodate", r.version); return; }
    if (/^ERROR/m.test(joined) || /rolled back/.test(joined) || /Aborted/.test(joined)) {
      updFinish("fail", r.version); return;
    }
    if (!r.running && !joined && n >= 30) { updFinish("fail", r.version); return; }
    if (n >= 300) { updFinish("timeout", r.version); return; }
    updPoll(n + 1, seen);
  }, 2000);
}
function updFinish(kind, ver){
  updTimer = null;
  const out = document.getElementById("updOut");
  let msg = "";
  if (kind === "done") msg = tf("upd_done", {v: ver || "?"});
  else if (kind === "uptodate") msg = tf("upd_uptodate", {v: ver || "?"});
  else if (kind === "fail") msg = tf("upd_fail", {v: ver || "?"});
  else msg = t("upd_timeout");
  out.textContent += "\n" + msg;
  if (kind === "done" || kind === "uptodate") setTimeout(() => location.reload(), 2500);
}
async function runUpdateDirect(){
  // Main-Wechsel: Kanal und Einmal-Freigabe stehen bereits (dgGo hat
  // /api/switchmain aufgerufen); das Update wird sofort gestartet und im
  // Dialog verfolgt. Ein Changelog entfaellt hier bewusst: der Wechsel
  // fuehrt ein Downgrade auf eine aeltere Version aus.
  let target = "", chan = "main";
  try {
    const c = await api("/api/updatecheck", {});
    if (c.ok){ target = c.remote; chan = c.channel; }
  } catch (e) { /* Zielversion unbekannt - unkritisch */ }
  document.getElementById("updText").textContent =
    tf("upd_text", {r: target || "?", c: chan});
  document.getElementById("updChgTitle").classList.add("hidden");
  document.getElementById("updChg").classList.add("hidden");
  document.getElementById("updNightWrap").classList.add("hidden");
  const out = document.getElementById("updOut");
  out.classList.remove("hidden");
  out.textContent = t("upd_started") + "\n";
  document.getElementById("updGo").classList.add("hidden");
  document.getElementById("updModal").classList.remove("hidden");
  try {
    const r = await api("/api/updatestart", {nightly: false});
    if (!r.ok){ out.textContent += (r.error || "failed") + "\n"; return; }
  } catch (e) { out.textContent += String(e) + "\n"; return; }
  updPoll(0, "");
}

function showLogin(errMsg){
  app.innerHTML =
  '<div class="card"><h2>' + t("login_title") + '</h2>' +
  (errMsg ? '<div class="status err">' + esc(errMsg) + '</div>' : '') +
  '<form id="lform">' +
  '<label>' + t("email") + '</label>' +
  '<input type="text" id="lemail" autocomplete="username">' +
  '<label>' + t("password") + '</label>' +
  '<input type="password" id="lpass" autocomplete="current-password">' +
  (data.totp ? '<label>' + t("totp_login_label") + '</label>' +
   '<input type="text" id="ltotp" autocomplete="one-time-code" maxlength="12">' +
   '<div class="hint" style="margin-top:4px">' + t("totp_login_hint") + '</div>' : '') +
  '<button type="submit" id="go">' + t("login_btn") + '</button>' +
  '<div class="hint">' + t("login_hint") + '</form>' +
  '<div class="hint" style="margin-top:14px"><button class="sec" id="pwForgot" style="margin:0">' +
  t("pw_forgot") + '</button></div></div>';
  document.getElementById("pwForgot").onclick = () => showPwReset("");
  document.getElementById("lform").onsubmit = async function(ev){
    ev.preventDefault();
    const b = document.getElementById("go");
    if (b.disabled) return false;
    b.disabled = true;   // Doppel-Submit abfangen (Enter mehrfach / Enter+Klick)
    try {
      const res = await fetch("/api/login", {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify({email: document.getElementById("lemail").value.trim(),
                              password: document.getElementById("lpass").value,
                              totp: (document.getElementById("ltotp") || {}).value || ""})
      });
      if (res.status === 200) {
        const j = await res.json();
        if (j.backup_used) backupWarn = tf("backup_warn", {n: j.backup_left});
        data.logged = true; init();
      }
      else if (res.status === 429) { showLogin((await res.json()).error); }
      else { showLogin(t("login_wrong")); }
    } catch (e) { b.disabled = false; }
    return false;
  };
  document.getElementById("lemail").focus();
}

function showPwReset(errMsg){
  app.innerHTML =
  '<div class="card"><h2>' + t("pw_reset_title") + '</h2>' +
  (errMsg ? '<div class="status err">' + esc(errMsg) + '</div>' : '') +
  '<form id="rform">' +
  '<label>' + t("email") + '</label>' +
  '<input type="text" id="remail" autocomplete="username">' +
  '<button type="submit" id="rgo">' + t("pw_reset_btn") + '</button>' +
  '</form>' +
  '<div id="rout" class="status"></div>' +
  '<div class="hint">' + t("pw_reset_hint") + '</div>' +
  '<div class="hint" style="margin-top:14px"><button class="sec" id="rback" style="margin:0">' +
  t("pw_back") + '</button></div></div>';
  document.getElementById("rform").onsubmit = async function(ev){
    ev.preventDefault();
    const b = document.getElementById("rgo");
    if (b.disabled) return false;
    b.disabled = true;
    const out = document.getElementById("rout");
    out.className = "status"; out.textContent = t("pw_sending");
    try {
      const res = await fetch("/api/pwreset-request", {method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify({email: document.getElementById("remail").value.trim()})});
      const j = await res.json();
      if (res.status === 429){ out.className = "status err"; out.textContent = j.error; return false; }
      out.className = "status ok";
      out.textContent = t("pw_reset_sent");
    } catch (e) { out.className = "status err"; out.textContent = String(e); }
    finally { b.disabled = false; }
    return false;
  };
  document.getElementById("rback").onclick = () => showLogin("");
  document.getElementById("remail").focus();
}

function showCreateAccount(errMsg){
  app.innerHTML =
  '<div class="card"><h2>' + t("create_title") + '</h2>' +
  (errMsg ? '<div class="status err">' + esc(errMsg) + '</div>' : '') +
  '<form id="cform">' +
  '<label>' + t("email") + '</label>' +
  '<input type="text" id="cemail" autocomplete="username">' +
  '<label>' + t("password") + '</label>' +
  '<input type="password" id="cpass" autocomplete="new-password">' +
  '<label>' + t("pw_repeat") + '</label>' +
  '<input type="password" id="cpass2" autocomplete="new-password">' +
  '<button type="submit" id="cgo">' + t("create_btn") + '</button>' +
  '<div class="hint">' + t("create_hint") + '</form></div>';
  document.getElementById("cform").onsubmit = async function(ev){
    ev.preventDefault();
    const b = document.getElementById("cgo");
    if (b.disabled) return false;
    b.disabled = true;   // Doppel-Submit abfangen (Enter mehrfach / Enter+Klick)
    try {
      const res = await fetch("/api/firstuser", {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify({email: document.getElementById("cemail").value.trim(),
                              password: document.getElementById("cpass").value,
                              password2: document.getElementById("cpass2").value})
      });
      if (res.status === 200) { data.logged = true; init(); }
      else { showCreateAccount((await res.json()).error); }
    } catch (e) { b.disabled = false; }
    return false;
  };
  document.getElementById("cemail").focus();
}

async function logout(){
  await fetch("/api/logout", {method: "POST"});
  data.logged = false;
  document.getElementById("logoutBtn").classList.add("hidden");
  document.getElementById("settingsCard").classList.add("hidden");
  showLogin("");
}

function stepNav(n){
  return '<div class="steps">' +
   [1,2,3,4].map(i => "<span class='" + (i<=n?"on":"") + "'>" +
   t("steps")[i-1] + "</span>").join("") +
   '</div>';
}

function perm(p){ return ((data.state || {}).perms || {})[p] !== false; }

function ppEnabled(){
  const st = data.state || {};
  if (typeof st.paperless_enabled !== "undefined") return !!st.paperless_enabled;
  return ((st.config || {}).use_paperless !== false);
}

function svcSelectCard(){
  return '<div class="card"><h2>' + t("use_title") + '</h2>' +
   '<h3>' + t("src_lbl") + '</h3>' +
   '<div class="check"><input type="checkbox" id="usePp"' + (data.usePp !== false ? " checked" : "") + '><label style="margin:0" for="usePp">' + t("use_pp_lbl") + '</label></div>' +
   '<div class="check"><input type="checkbox" id="useMi"' + (data.useMi ? " checked" : "") + '><label style="margin:0" for="useMi">' + t("use_mi_lbl") + '</label></div>' +
   '<div class="hint' + (data.useMi ? "" : " hidden") + '" id="useMiNote">' + t("use_mi_note") + '</div>' +
   '<h3>' + t("dst_lbl") + '</h3>' +
   '<div class="check"><input type="checkbox" id="wTgtEbk"' + (activeEbk() ? " checked" : "") + '><label style="margin:0" for="wTgtEbk">' + t("tgt_ebk") + '</label></div>' +
   '<div class="check"><input type="checkbox" id="wTgtSparky"' + (activeSparky() ? " checked" : "") + '><label style="margin:0" for="wTgtSparky">' + t("tgt_sparky") + '</label></div>' +
   '<div class="check"><input type="checkbox" id="wTgtFirefly"' + (activeFirefly() ? " checked" : "") + '><label style="margin:0" for="wTgtFirefly">Firefly III (API-Token)</label></div>' +
   '<div class="hint">' + t("ff_note") + '</div>' +
   '<div class="hint">' + t("sel_save_hint") + '</div>' +
   '</div>';
}

function ppSectionHtml(){
  return '<h3>' + t("pp") + '</h3>' +
   '<div class="row"><div><label>' + t("url") + '</label><input type="text" id="ppUrl" placeholder="http://192.168.1.10:8000 or http://paperless.example.com"></div>' +
   '<div><label>' + t("api_token") + '</label><input type="password" id="ppTok"></div></div>' +
   '<div class="hint">' + t("pp_tok_hint") + '</div>' +
   '<button id="ppTest">' + t("test_conn") + '</button><div id="ppStatus" class="status"></div>';
}

function bookingTarget(){
  // HAUPTZIEL: das Standard-Ziel fuer Absender ohne eigene Zuordnung.
  // Auf der Auswahl-Seite steht es im Radio "Hauptziel"; sonst gilt der
  // gespeicherte Wert bzw. das erste aktive Ziel.
  return primaryTarget();
}

// Hauptziel-Auswahl (Auswahl-Tab): Radio ueber die aktiven Ziele,
// sichtbar erst ab zwei aktiven Zielen. Der gewaehlte Wert ist das
// Standard-Ziel fuer Absender ohne eigene Zuordnung.
function renderPrimarySel(){
  const box = document.getElementById("primarySel");
  if (!box) return;
  const act = activeSetRaw();
  if (act.length < 2){ box.innerHTML = ""; return; }
  const prim = primaryTarget();
  box.innerHTML = '<div class="hint" style="margin-top:10px"><b>' + t("prim_lbl") + '</b></div>' +
    act.map(k =>
      '<div class="check"><input type="radio" name="tgtPrimary" value="' + k + '"' +
      (k === prim ? " checked" : "") +
      '><label style="margin:0" for="prim-' + k + '">' + TGT_LABELS[k] + '</label></div>'
    ).join("");
}

// Aktive Ziele: die angehakten Checkboxen (Auswahl/Assistent) - ohne
// Checkboxen im DOM der gespeicherte Satz (active_targets, alter
// Fallback: aus booking_target abgeleitet).
function activeSetRaw(){
  const e = document.getElementById("tgtEbkChk") || document.getElementById("wTgtEbk");
  if (e){
    const on = (id) => {
      const el = document.getElementById(id);
      return el ? el.checked : false;
    };
    const ks = [];
    if (on("tgtEbkChk") || on("wTgtEbk")) ks.push("ebk");
    if (on("tgtSparkyChk") || on("wTgtSparkyChk")) ks.push("sparky");
    if (on("tgtFireflyChk") || on("wTgtFireflyChk")) ks.push("firefly");
    return ks;
  }
  const cfgSt = ((data.state || {}).config) || {};
  const at = String(cfgSt.active_targets || "").trim();
  if (at){
    return at.split(",").map(s => s.trim()).filter(s => TGT_LABELS[s]);
  }
  return tgtSetFromValue(cfgSt.booking_target || "ebk");
}

function primaryTarget(){
  const act = activeSetRaw();
  if (!act.length) return "";
  const pr = document.querySelector('input[name="tgtPrimary"]:checked');
  if (pr && act.includes(pr.value)) return pr.value;
  const cfgSt = ((data.state || {}).config) || {};
  const bt = String(cfgSt.booking_target || "").trim();
  if (act.includes(bt)) return bt;
  const derived = tgtSetFromValue(bt);
  if (derived.length === 1 && act.includes(derived[0])) return derived[0];
  return act[0];
}

function activeEbk(){ return activeSetRaw().includes("ebk"); }
function activeSparky(){ return activeSetRaw().includes("sparky"); }
function activeFirefly(){ return activeSetRaw().includes("firefly"); }

function sparkySectionHtml(){
  return '<h3>' + t("sparky") + '</h3>' +
   '<div class="row"><div><label>' + t("url") + '</label><input type="text" id="spUrl" placeholder="http://192.168.1.50:5050 or http://sparkybudget.example.com"></div></div>' +
   '<div class="row"><div><label>' + t("sp_user") + '</label><input type="text" id="spUser" autocomplete="off"></div>' +
   '<div><label>' + t("sp_pass") + '</label><input type="password" id="spPass" autocomplete="new-password"></div></div>' +
   '<div class="hint">' + t("sp_cred_hint") + '</div>' +
   '<button id="spTest">' + t("test_conn") + '</button><div id="spStatus" class="status"></div>';
}

function fireflySectionHtml(){
  return '<h3>Firefly III</h3>' +
   '<div class="row"><div><label>' + t("url") + '</label><input type="text" id="ffUrl" placeholder="http://firefly.example.com"></div></div>' +
   '<div class="row"><div><label>' + t("ff_tok_lbl") + '</label><input type="password" id="ffTok" autocomplete="new-password"></div></div>' +
   '<div class="hint">' + t("ff_hint") + '</div>' +
   '<button id="ffTest">' + t("test_conn") + '</button><div id="ffStatus" class="status"></div>';
}

function ebkSectionHtml(){
  return '<h3>' + t("ebk") + '</h3>' +
   '<div class="row"><div><label>' + t("url") + '</label><input type="text" id="ebkUrl" placeholder="https://192.168.1.20 or https://ezbookkeeping.example.com"></div>' +
   '<div><label>' + t("api_token") + '</label><input type="password" id="ebkTok"></div></div>' +
   '<div class="row"><div><label>' + t("tok_until") + '</label><input type="number" id="tokExp" min="1" max="365" step="1" placeholder="30"></div></div>' +
   '<div class="hint">' + t("ebk_tok_hint") + '</div>' +
   '<button id="ebkTest">' + t("test_conn") + '</button><div id="ebkStatus" class="status"></div>' +
   '<div id="expState" class="status"></div>';
}

function catSectionHtml(){
  return '<label>' + t("cat_lbl") + '</label>' +
   '<button class="sec" id="catLoad">' + t("cat_load") + '</button>' +
   '<div id="catRows" class="status"></div>' +
   '<div class="hint">' + t("cat_hint2") + '</div>';
}

function docFieldsHtml(){
  return '<div class="row"><div><label>' + t("tag_lbl") + '</label><input type="text" id="tag" value="paperledger"></div>' +
   '<div><label>' + t("reqtype_lbl") + '</label><input type="text" id="reqtype" placeholder="Rechnung"></div></div>' +
   '<div class="hint">' + t("tag_hint") + '</div>';
}

function wtokHtml(){
  return '<div class="row"><div><label>' + t("wtok_lbl") + '</label><input type="text" id="wtok"></div></div>' +
   '<button class="sec" id="wgen">' + t("wgen") + '</button>';
}

function attHtml(){
  return '<div class="check"><input type="checkbox" id="ebkAtt"><label style="margin:0" for="ebkAtt">' + t("att_lbl") + '</label></div>' +
   '<div class="hint">' + t("att_hint") + '</div>';
}

function wtokMaxHtml(){
  return '<div class="row"><div><label>' + t("wtok_lbl") + '</label><input type="text" id="wtok"></div>' +
   '<div><label>' + t("max_lbl") + '</label><input type="text" id="maxEur" placeholder="0"></div></div>' +
   '<div class="hint">' + t("max_hint") + '</div>' +
   attHtml() +
   '<button class="sec" id="wgen">' + t("wgen") + '</button>';
}

function wfHtml(){
  return '<h3>' + t("wf_title") + '</h3>' +
   '<div>' + t("wf_intro") + '</div>' +
   '<ol class="wf">' +
   '<li>' + t("wf_1") + '</li>' +
   '<li>' + t("wf_2") + '</li>' +
   '<li>' + t("wf_3") + '</li>' +
   '<li>' + t("wf_4") + '<ul class="wfkv">' +
   '<li class="mono" id="curl"></li>' +
   '<li>' + t("wf_url_note") + '</li>' +
   '<li>' + t("wf_toggles") + '</li>' +
   '<li>' + t("wf_params") + '</li>' +
   '<li class="mono">event &#8594; document_added<br>id &#8594; {{ doc_id }}<br>title &#8594; {{ doc_title }}<br>correspondent &#8594; {{ correspondent }}<br>doc_url &#8594; {{ doc_url }}</li>' +
   '<li>' + t("wf_header") + '</li></ul></li>' +
   '<li>' + t("wf_5") + '</li>' +
   '</ol>' +
   '<div class="hint"><button class="sec" id="reveal" style="margin:0">' + t("reveal_btn") + '</button> <span id="tokOut" class="mono"></span></div>' +
   '<div class="hint">' + t("wf_manual") +
   '<div class="mono" id="curl2"></div></div>';
}

function testPartHtml(configured){
  const pp = configured ? ppEnabled() : (data.usePp !== false);
  return '<div class="check"><input type="checkbox" id="delTest" checked><label style="margin:0" for="delTest">' + t("del_test_lbl") + '</label></div>' +
   '<button id="ctest">' + t(pp ? "ctest_btn" : "ctest_btn_mail") + '</button>' +
   '<div id="testStatus" class="status"></div>';
}

function rerenderWizard(){
  // Dienstauswahl umschalten: eingegebene Werte ueber den Re-Render retten
  const keep = {};
  ["ppUrl","ppTok","ebkUrl","ebkTok","tokExp","spUrl","spUser","spPass","tag","reqtype","tz","wtok","maxEur","acc","defcat","spAcc","spDefcat"].forEach(id => {
    const el = document.getElementById(id);
    if (el) keep[id] = el.value;
  });
  ["dry","strict","ebkAtt"].forEach(id => {
    const el = document.getElementById(id);
    if (el) keep[id] = el.checked;
  });
  render();
  for (const id in keep){
    const el = document.getElementById(id);
    if (el){ if (el.type === "checkbox") el.checked = keep[id]; else el.value = keep[id]; }
  }
  updateSummary();
  renderExpiry();
}

function render(){
  const bw = backupWarn; backupWarn = "";   // einmalig anzeigen
  const configured = !!((data.state || {}).configured);
  const svcPerm = perm("services");
  const logPerm = perm("log");
  let html = "";
  if (svcPerm && !configured){
    // ----- Ersteinrichtung: Dienstauswahl + Assistent -----
    const usePp = data.usePp !== false;
    html += svcSelectCard();
    html += '<div class="card">' + (bw ? '<div class="status warn">' + esc(bw) + '</div>' : '') +
     '<h2>1 &#183; ' + t("steps")[0] + '</h2>' +
     '<button class="sec" id="scan">' + t("scan_btn") + '</button>' +
     '<div id="scanout" class="status"></div>' +
     (usePp ? '<hr>' + ppSectionHtml() : '') +
     (activeEbk() ? '<hr>' + ebkSectionHtml() : '') +
     (activeSparky() ? '<hr>' + sparkySectionHtml() : '') +
     (activeFirefly() ? '<hr>' + fireflySectionHtml() : '') +
     (data.useMi ? '<div class="hint">' + t("use_mi_note") + '</div>' : '') +
     '</div>';
    html += '<div class="card"><h2>2 &#183; ' + t("steps")[1] + '</h2>' +
     '<div class="row' + (activeEbk() ? '' : ' hidden') + '"><div><label>' + t("acc_lbl") + '</label><select id="acc"></select></div>' +
     '<div><label>' + t("defcat_lbl") + '</label><select id="defcat"></select></div></div>' +
     '<div class="row' + (activeSparky() ? '' : ' hidden') + '"><div><label>' + t("sp_acc_lbl") + '</label><select id="spAcc"></select></div>' +
     '<div><label>' + t("sp_defcat_lbl") + '</label><select id="spDefcat"></select></div></div>' +
     '<div class="row' + (activeFirefly() ? '' : ' hidden') + '"><div><label>' + t("ff_acc_lbl") + '</label><select id="ffAcc"></select></div>' +
     '<div><label>' + t("ff_defcat_lbl") + '</label><select id="ffDefcat"></select></div></div>' +
     '<div class="hint">' + t("cat_hint") + '</div>' +
     (usePp ? catSectionHtml() : '') +
     (usePp ? docFieldsHtml() : '') +
     '<div class="row"><div><label>' + t("tz_lbl") + '</label><input type="text" id="tz" value="Europe/Berlin"></div></div>' +
     wtokMaxHtml() +
     '<div class="check"><input type="checkbox" id="dry" checked><label style="margin:0" for="dry">' + t("dry_lbl") + '</label></div>' +
     '<div class="check"><input type="checkbox" id="strict" checked><label style="margin:0" for="strict">' + t("strict_lbl") + '</label></div>' +
     '</div>';
    html += '<div class="card"><h2>3 &#183; ' + t("steps")[2] + '</h2>' +
     '<div id="sum" class="mono"></div>' +
     '<button id="save">' + t("save_btn") + '</button>' +
     '<div id="saveStatus" class="status"></div>' +
     '</div>';
    html += '<div class="card hidden" id="wf"><h2>4 &#183; ' + t("steps")[3] + '</h2>' +
     testPartHtml(false) +
     (usePp ? '<hr>' + wfHtml() : '') +
     '<hr><button class="sec" id="finish">' + t("finish_btn") + '</button>' +
     ' <button class="sec" id="logoutWf">' + t("logout") + '</button>' +
     '<div class="hint">' + t("finish_msg") + '</div>' +
     '</div>';
  } else if (svcPerm){
    // ----- Betrieb: Testfunktionen (Konfiguration liegt in den Einstellungen) -----
    html += '<div class="card">' + (bw ? '<div class="status warn">' + esc(bw) + '</div>' : '') +
     '<h2>' + t("op_test") + '</h2>' +
     testPartHtml(true) +
     (ppEnabled() ? '' : '<div class="hint">' + t("pp_off") + '</div>') +
     '</div>';
  } else {
    html += '<div class="card"><h2>' + t("no_perm_svc") + '</h2>' +
     '<div class="hint">' + t("no_perm_svc_hint") + '</div>' +
     '<button class="sec" id="logoutNoSvc">' + t("logout") + '</button></div>';
  }
  if (logPerm && configured && svcPerm){
    html += '<div class="card"><h2>' + t("stats_title") + '</h2>' +
     '<div id="statLine" class="status"></div></div>';
    html += '<div class="card"><h2>' + t("hist_title") + '</h2>' +
     '<button class="sec" id="histBtn">' + t("hist_btn") + '</button>' +
     ' <button class="sec hidden" id="histRefresh" style="margin-top:10px">' + t("hist_refresh") + '</button>' +
     '<div id="histOut" class="status"></div></div>';
  }
  if (logPerm){
    html += '<div class="card"><h2>' + t("log_title") + '</h2>' +
     (configured && svcPerm ? '' : '<div id="statLine" class="status"></div>') +
     '<button class="sec" id="logBtn">' + t("log_btn") + '</button>' +
     ' <button class="sec hidden" id="logRefresh" style="margin-top:10px">' + t("log_refresh") + '</button>' +
     ' <button class="sec" id="logExport" title="' + t("log_export_hint") + '">' + t("log_export") + '</button>' +
     '<div id="logOut" class="status"></div>' +
     '<button class="sec" id="infoBtn" style="margin-top:10px">' + t("about_btn") + '</button>' +
     '</div>';
  }
  app.innerHTML = html + (svcPerm && !configured ? stepNav(3) : "");

  // Dienste-Konfiguration: im Betrieb in den Einstellungen, sonst leer
  const ppBody = document.getElementById("ppPageBody");
  const selBody = document.getElementById("selPageBody");
  const ebkB = document.getElementById("ebkSvcBody");
  const spB = document.getElementById("spSvcBody");
  const ffB = document.getElementById("ffSvcBody");
  const mapB = document.getElementById("mapSvcBody");
  if (configured && svcPerm){
    // Untermenü "Auswahl": Dienste-Schalter + Buchungsziel an einem Ort
    selBody.innerHTML =
     '<div class="hint" style="margin-top:0">' + t("sel_hint") + '</div>' +
     '<h3>' + t("src_lbl") + '</h3>' +
     '<div class="check"><input type="checkbox" id="usePpCfg"' + (ppEnabled() ? " checked" : "") + '><label style="margin:0" for="usePpCfg">' + t("use_pp_toggle") + '</label></div>' +
     '<div class="hint' + (ppEnabled() ? " hidden" : "") + '" id="ppOffNote">' + t("pp_off") + '</div>' +
     (perm("mailimport") ?
       '<div class="check"><input type="checkbox" id="miSelEnabled"' + (((data.state || {}).mailimport_enabled) ? " checked" : "") + '><label style="margin:0" for="miSelEnabled">' + t("mi_enabled") + '</label></div>' +
       '<div class="hint">' + t("sel_mi_note") + '</div>' : "") +
     '<h3>' + t("dst_lbl") + '</h3>' +
     '<div class="check"><input type="checkbox" id="tgtEbkChk"' + (activeEbk() ? " checked" : "") + '><label style="margin:0" for="tgtEbkChk">' + t("tgt_ebk") + '</label></div>' +
     '<div class="check"><input type="checkbox" id="tgtSparkyChk"' + (activeSparky() ? " checked" : "") + '><label style="margin:0" for="tgtSparkyChk">' + t("tgt_sparky") + '</label></div>' +
     '<div class="check"><input type="checkbox" id="tgtFireflyChk"' + (activeFirefly() ? " checked" : "") + '><label style="margin:0" for="tgtFireflyChk">Firefly III (API-Token)</label></div>' +
     '<div id="primarySel"></div>' +
     '<div class="hint">' + t("ff_note") + '</div>' +
     '<div class="hint">' + t("sel_save_hint") + '</div>' +
     '<hr><button id="selSave">' + t("sv_save") + '</button>' +
     '<div id="selSaveStatus" class="status"></div>';
    // Paperless: nur noch die Konfiguration (der Schalter liegt in der Auswahl)
    ppBody.innerHTML =
     ppSectionHtml() + '<hr>' + docFieldsHtml() +
     wtokHtml() +
     '<div id="wfCfg">' + wfHtml() + '</div>' +
     '<hr><button id="ppSave">' + t("sv_save") + '</button>' +
     '<div id="ppSaveStatus" class="status"></div>';
    ebkB.innerHTML =
     ebkSectionHtml() + '<hr>' +
     '<div class="row"><div><label>' + t("acc_lbl") + '</label><select id="acc"></select></div>' +
     '<div><label>' + t("defcat_lbl") + '</label><select id="defcat"></select></div></div>' +
     '<hr><button id="ebkSave">' + t("sv_save") + '</button>' +
     '<div id="ebkSaveStatus" class="status"></div>';
    spB.innerHTML =
     sparkySectionHtml() + '<hr>' +
     '<div class="row"><div><label>' + t("sp_acc_lbl") + '</label><select id="spAcc"></select></div>' +
     '<div><label>' + t("sp_defcat_lbl") + '</label><select id="spDefcat"></select></div></div>' +
     '<hr><button id="spSave">' + t("sv_save") + '</button>' +
     '<div id="spSaveStatus" class="status"></div>';
    ffB.innerHTML =
     fireflySectionHtml() + '<hr>' +
     '<div class="row"><div><label>' + t("ff_acc_lbl") + '</label><select id="ffAcc"></select></div>' +
     '<div><label>' + t("ff_defcat_lbl") + '</label><select id="ffDefcat"></select></div></div>' +
     '<hr><button id="ffSave">' + t("sv_save") + '</button>' +
     '<div id="ffSaveStatus" class="status"></div>';
    mapB.innerHTML =
     catSectionHtml() +
     '<hr><button id="mapSave">' + t("sv_save") + '</button>' +
     '<div id="mapSaveStatus" class="status"></div>';
    renderPrimarySel();
  } else if (!svcPerm && perm("mailimport")){
    // Nur das Mail-Import-Recht: die Auswahl zeigt den Aktiv-Schalter,
    // der sofort gespeichert wird (kein /api/save ohne Dienste-Recht).
    selBody.innerHTML =
     '<div class="check"><input type="checkbox" id="miSelEnabled"' + (((data.state || {}).mailimport_enabled) ? " checked" : "") + '><label style="margin:0" for="miSelEnabled">' + t("mi_enabled") + '</label></div>' +
     '<div class="hint">' + t("sel_no_svc_note") + '</div>' +
     '<div class="status" id="selSaveStatus"></div>';
    ppBody.innerHTML = "";
    ebkB.innerHTML = ""; spB.innerHTML = ""; ffB.innerHTML = ""; mapB.innerHTML = "";
  } else {
    selBody.innerHTML = "";
    ppBody.innerHTML = "";
    ebkB.innerHTML = ""; spB.innerHTML = ""; ffB.innerHTML = ""; mapB.innerHTML = "";
  }

  if (svcPerm){
    if (!configured){
      const up = document.getElementById("usePp");
      if (up) up.onchange = function(){ data.usePp = this.checked; rerenderWizard(); };
      const um = document.getElementById("useMi");
      if (um) um.onchange = function(){ data.useMi = this.checked; rerenderWizard(); };
      ["wTgtEbk","wTgtSparky","wTgtFirefly"].forEach(id => {
        const el = document.getElementById(id);
        if (el) el.onchange = function(){ data.target = bookingTarget(); rerenderWizard(); };
      });
      document.getElementById("scan").onclick = () => scanNet("scanout", "ppUrl", "ebkUrl");
      document.getElementById("save").onclick = () => save("saveStatus");
      document.getElementById("finish").onclick = finish;
      document.getElementById("logoutWf").onclick = logout;
    } else {
      const upc = document.getElementById("usePpCfg");
      if (upc) upc.onchange = function(){
        document.getElementById("ppOffNote").classList.toggle("hidden", this.checked);
        updNavVis();   // Tab sofort ein-/ausblenden (auch vor dem Speichern)
      };
      const mseSvc = document.getElementById("miSelEnabled");
      if (mseSvc) mseSvc.onchange = updNavVis;
      document.getElementById("selSave").onclick = () => save("selSaveStatus");
      document.getElementById("ppSave").onclick = () => save("ppSaveStatus");
      document.getElementById("ebkSave").onclick = () => save("ebkSaveStatus");
      document.getElementById("spSave").onclick = () => save("spSaveStatus");
      document.getElementById("ffSave").onclick = () => save("ffSaveStatus");
      document.getElementById("mapSave").onclick = () => save("mapSaveStatus");
      // Buchungsziele als Checkboxen: das Ziel (auch parallel) ergibt
      // sich aus dem Kreuzchen-Set; die Tabs folgen sofort.
      ["tgtEbkChk","tgtSparkyChk","tgtFireflyChk"].forEach(id => {
        const el = document.getElementById(id);
        if (el) el.onchange = function(){
          data.target = bookingTarget();
          renderPrimarySel();
          updNavVis();
        };
      });
    }
    if (document.getElementById("ppTest")) document.getElementById("ppTest").onclick = testPp;
    if (document.getElementById("ebkTest")) document.getElementById("ebkTest").onclick = testEbk;
    if (document.getElementById("spTest")) document.getElementById("spTest").onclick = testSparky;
    if (document.getElementById("ffTest")) document.getElementById("ffTest").onclick = testFirefly;
    if (document.getElementById("catLoad")) document.getElementById("catLoad").onclick = loadCorrespondents;
    if (document.getElementById("wgen")) document.getElementById("wgen").onclick = genTok;
    if (document.getElementById("ctest")) document.getElementById("ctest").onclick = ctest;
    if (document.getElementById("reveal")) document.getElementById("reveal").onclick = reveal;
  } else {
    document.getElementById("logoutNoSvc").onclick = logout;
  }
  // Nur Mail-Import-Recht (ohne Dienste-Recht): der Aktiv-Schalter in
  // der Auswahl speichert sofort via /api/mailimport (Teil-Payload -
  // der Server laesst fehlende Regeln unveraendert).
  {
    const mse = document.getElementById("miSelEnabled");
    if (mse && !svcPerm) mse.onchange = async function(){
      const st = document.getElementById("selSaveStatus");
      try {
        const r = await api("/api/mailimport", {enabled: this.checked});
        if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
        st.className = "status ok"; st.textContent = t("mi_saved");
        updNavVis();   // Mail-Import-Tab sofort ein-/ausblenden
      } catch (e) { st.className = "status err"; st.textContent = String(e); }
    };
  }
  if (logPerm){
    document.getElementById("logBtn").onclick = loadLog;
    document.getElementById("logRefresh").onclick = loadLog;
    document.getElementById("logExport").onclick = exportLog;
    document.getElementById("infoBtn").onclick = function(){
      const ch = ((((data.state || {}).config) || {}).update_channel)
                  || PAGE_CHANNEL || "main";
      document.getElementById("aboutBody").innerHTML = tf("about_body", {
        version: PAGE_VERSION,
        channel: (ch === "nightly" ? "Nightly" : "Main")});
      document.getElementById("aboutModal").classList.remove("hidden");
    };
    document.getElementById("aboutClose").onclick = function(){
      document.getElementById("aboutModal").classList.add("hidden");
    };
    loadStats();
    if (configured && svcPerm){
      document.getElementById("histBtn").onclick = loadHistory;
      document.getElementById("histRefresh").onclick = loadHistory;
    }
  }
  if (svcPerm && configured){
    setWfUrl(data.state.webhook_url || "");
  }
  if (svcPerm && data.pp && data.pp.url){ const el = document.getElementById("ppUrl"); if (el) el.value = data.pp.url; }
  if (svcPerm && data.ebk && data.ebk.url){ const el = document.getElementById("ebkUrl"); if (el) el.value = data.ebk.url; }
  const teEl = document.getElementById("tokExp");
  if (teEl && data.state && data.state.token_expiry && data.state.token_expiry.days_left !== undefined) {
    teEl.value = data.state.token_expiry.days_left;
  }
  renderExpiry();
  updateSummary();
  ["ppUrl","ppTok","ebkUrl","ebkTok","tokExp","acc","defcat","tag","reqtype","tz","wtok","dry","strict","maxEur"]
    .forEach(id => { const el = document.getElementById(id); if (el) el.onchange = updateSummary; });
  const te = document.getElementById("tokExp");
  if (te) te.oninput = renderExpiry;
  updNavVis();
}


function fmtDateLocal(raw){
  // 'YYYY-MM-DD [HH:MM[:SS]] [Zone/CET...]' -> lokal uebliches Format
  // (de: 21.12.2026, 14:35); alles nach Datum/Uhrzeit (z.B. die Zone)
  // bleibt in Klammern erhalten. Nicht passendes bleibt unveraendert.
  const str = String(raw || "");
  const m = str.match(/^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?/);
  if (!m) return str;
  const rest = str.slice(m[0].length).trim();
  const dt = new Date(+m[1], +m[2] - 1, +m[3], +(m[4] || 0), +(m[5] || 0), +(m[6] || 0));
  const loc = LANG === "de" ? "de-DE" : "en-GB";
  let out = dt.toLocaleDateString(loc);
  if (m[4]) out += ", " + dt.toLocaleTimeString(loc, {hour: "2-digit", minute: "2-digit"});
  if (rest) out += " (" + rest + ")";
  return out;
}

function expiryDateFromDays(days){
  if (isNaN(days) || days < 1) return "";
  const d = new Date(); d.setHours(0,0,0,0);
  d.setDate(d.getDate() + days);
  return d.toISOString().slice(0, 10);
}

function renderExpiry(){
  const el = document.getElementById("expState");
  if (!el) return;
  const te = (data.state || {}).token_expiry;
  const input = document.getElementById("tokExp");
  const days = parseInt((input && input.value) || "", 10);
  // Live-Vorschau der Tage-Eingabe hat Vorrang vor dem gespeicherten Zustand
  if (!isNaN(days) && days >= 1) {
    const date = expiryDateFromDays(days);
    el.className = "status " + (days <= warnDays() ? "warn" : "ok");
    el.textContent = tf("tok_preview", {d: fmtDateLocal(date), n: days});
    return;
  }
  if (!te || !te.date) { el.className = "status"; el.textContent = t("tok_none"); return; }
  const d = new Date(te.date + "T00:00:00");
  const today = new Date(); today.setHours(0,0,0,0);
  const left = Math.round((d - today) / 86400000);
  if (left < 0) { el.className = "status err"; el.textContent = tf("tok_expired", {d: fmtDateLocal(te.date)}); }
  else { el.className = "status " + (left <= warnDays() ? "warn" : "ok");
         el.textContent = tf("tok_in", {d: fmtDateLocal(te.date), n: left}); }
}

function fillSelect(id, items, noneLabel){
  const s = document.getElementById(id);
  if (!s) return;
  // Aktuelle Auswahl bewahren: Der Verbindungstest fuellt die Liste
  // neu (ggf. identisch) - eine vorher gewaehlte Option bleibt
  // ausgewaehlt, solange sie noch existiert.
  const prev = s.value;
  s.innerHTML = (noneLabel ? "<option value=''>" + noneLabel + "</option>" : "") +
    items.map(i => "<option value='" + esc(i.id) + "'>" + esc(i.name) + "</option>").join("");
  if (prev && [...s.options].some(o => String(o.value) === String(prev)))
    s.value = prev;
}

async function scanNet(outId, ppField, ebkField){
  const out = document.getElementById(outId);
  if (!out) return;
  out.textContent = t("scanning");
  const r = await api("/api/scan", {});
  if (r.error){ out.className = "status err"; out.textContent = r.error; return; }
  let html = "";
  (r.paperless||[]).forEach(u => html += "<span class='tag' onclick='pick2(\"" + ppField + "\",\"" + u + "\")'>" + esc(u) + " &#183; " + t("pp") + "</span>");
  (r.ebk||[]).forEach(u => html += "<span class='tag' onclick='pick2(\"" + ebkField + "\",\"" + u + "\")'>" + esc(u) + " &#183; " + t("ebk") + "</span>");
  out.className = "status";
  out.innerHTML = html ? t("scan_pick") + "<br>" + html : t("scan_none");
}
window.pick2 = (fieldId, url) => {
  const el = document.getElementById(fieldId);
  if (el) el.value = url;
};;

async function testPp(){
  const st = document.getElementById("ppStatus");
  st.textContent = t("testing");
  const r = await api("/api/check/paperless",
    {url: document.getElementById("ppUrl").value.trim(),
     token: document.getElementById("ppTok").value.trim()});
  if (r.ok){
    data.pp = {url: r.url, token: document.getElementById("ppTok").value.trim()};
    document.getElementById("ppUrl").value = r.url;
    st.className = "status ok";
    st.textContent = tf("pp_ok", {n: r.count}) +
      (r.notes && r.notes.length ? " " + r.notes.join(" ") : "");
  } else {
    st.className = "status err";
    st.textContent = (r.error || "failed") +
      (r.notes && r.notes.length ? " " + r.notes.join(" ") : "");
  }
  updateSummary();
}

async function testEbk(){
  const st = document.getElementById("ebkStatus");
  st.textContent = t("testing");
  const r = await api("/api/check/ebk",
    {url: document.getElementById("ebkUrl").value.trim(),
     token: document.getElementById("ebkTok").value.trim()});
  if (r.ok){
    data.ebk = {url: r.url, token: document.getElementById("ebkTok").value.trim()};
    document.getElementById("ebkUrl").value = r.url;
    data.accounts = r.accounts || [];
    data.categories = r.categories || [];
    fillSelect("acc", data.accounts, t("choose_acc"));
    fillSelect("defcat", data.categories, t("no_cat"));
    // Vorauswahl: in EBK eingestelltes Standard-Konto, sofern vorhanden
    if (r.default_account_id){
      const acc = document.getElementById("acc");
      if ([...acc.options].some(o => o.value === r.default_account_id))
        acc.value = r.default_account_id;
    }
    // Vorauswahl: 'Verschiedenes > Andere Ausgaben' (EBK-Standard fuer
    // sonst nicht zugeordnete Ausgaben), sofern vorhanden
    const defcat = document.getElementById("defcat");
    const misc = data.categories.find(c =>
      (c.name || "").trim().toLowerCase() === "verschiedenes > andere ausgaben");
    if (misc) defcat.value = misc.id;
    if (data.correspondents) renderCatRows();
    st.className = "status ok";
    st.textContent = tf("ebk_ok", {a: data.accounts.length, c: data.categories.length}) +
      (r.notes && r.notes.length ? " " + r.notes.join(" ") : "");
  } else {
    st.className = "status err";
    st.textContent = (r.error || "failed") +
      (r.notes && r.notes.length ? " " + r.notes.join(" ") : "");
  }
  updateSummary();
}
async function testFirefly(){
  const st = document.getElementById("ffStatus");
  if (!st) return;
  st.textContent = t("testing");
  const r = await api("/api/check/firefly",
    {url: document.getElementById("ffUrl").value.trim(),
     token: document.getElementById("ffTok").value.trim()});
  if (r.ok){
    document.getElementById("ffUrl").value = r.url;
    data.ffAccounts = r.accounts || [];
    data.ffCategories = r.categories || [];
    fillSelect("ffAcc", data.ffAccounts, t("choose_acc"));
    fillSelect("ffDefcat", data.ffCategories, t("no_cat"));
    if (data.correspondents) renderCatRows();
    st.className = "status ok";
    st.textContent = tf("ff_ok", {a: data.ffAccounts.length,
                                   c: data.ffCategories.length});
  } else {
    st.className = "status err";
    st.textContent = r.error || "";
  }
}

async function testSparky(){
  const st = document.getElementById("spStatus");
  if (!st) return;
  st.textContent = t("testing");
  const r = await api("/api/check/sparky",
    {url: document.getElementById("spUrl").value.trim(),
     user: document.getElementById("spUser").value.trim(),
     password: document.getElementById("spPass").value.trim()});
  if (r.ok){
    document.getElementById("spUrl").value = r.url;
    data.sparky = {url: r.url, user: document.getElementById("spUser").value.trim()};
    data.spAccounts = r.accounts || [];
    data.accNames = {};
    (r.accounts || []).forEach(a => { data.accNames[String(a.id)] = a.name || ""; });
    data.spCategories = r.categories || [];
    fillSelect("spAcc", data.spAccounts, t("choose_acc"));
    fillSelect("spDefcat", data.spCategories, t("no_cat"));
    if (data.correspondents) renderCatRows();
    st.className = "status ok";
    st.textContent = tf("sp_ok", {a: data.accounts.length, c: data.categories.length}) +
      (r.notes && r.notes.length ? " " + r.notes.join(" ") : "");
  } else {
    st.className = "status err";
    st.textContent = (r.error || "failed") +
      (r.notes && r.notes.length ? " " + r.notes.join(" ") : "");
  }
  updateSummary();
}

async function loadCorrespondents(){
  const out = document.getElementById("catRows");
  // Gate: nur die Kategorienlisten der AKTIVEN Ziele muessen geladen
  // sein (per Verbindungstest) - nicht mehr zwingend ezBookkeeping.
  const catMissing =
    (activeEbk() && !(data.categories || []).length) ||
    (activeSparky() && !(data.spCategories || []).length) ||
    (activeFirefly() && !(data.ffCategories || []).length);
  if (catMissing){
    out.className = "status"; out.textContent = t("cat_need"); return;
  }
  out.className = "status"; out.textContent = t("testing");
  try {
    // ppUrl/ppTok liegen im Paperless-Untermenü; auf der Zuordnungs-Seite
    // greift der Aufruf auf die gespeicherte Konfiguration zurueck.
    const g = (id, key) => {
      const el = document.getElementById(id);
      return el ? el.value.trim() : (((data.state || {}).config || {})[key] || "");
    };
    const r = await api("/api/correspondents",
      {url: g("ppUrl", "paperless_url"),
       token: g("ppTok", "paperless_token")});
    if (!r.ok){ out.className = "status err"; out.textContent = r.error || ""; return; }
    data.correspondents = r.items || [];
    if (!data.correspondents.length){ out.className = "status"; out.textContent = t("cat_none"); return; }
    renderCatRows();
  } catch (e) { out.className = "status err"; out.textContent = String(e); }
}

function catTokens(s){
  // Nur alphanumerische Wortbestandteile, kurze Stopworte fallen weg
  return String(s).toLowerCase().split(/[^a-z0-9\u00c0-\u024f]+/)
    .filter(w => w.length >= 3);
}

function suggestRanked(corrName, cats){
  // Heuristik ohne LLM: aehnlichkeitsbasierte Rangliste.
  // Substring-Treffer zaehlen am meisten, Wortueberlappungen danach;
  // Praefix-Treffer (min. 3 Zeichen) geben einen Zusatzpunkt.
  const n = String(corrName).toLowerCase();
  const nTok = catTokens(corrName);
  const scored = [];
  for (const c of (cats || data.categories || [])){
    const b = (c.bare || "").trim().toLowerCase();
    if (!b) continue;
    let sc = 0;
    if (n.includes(b)) sc += 5 + b.length / 10;
    if (n.length >= 3 && b.includes(n)) sc += 4 + n.length / 10;
    const bTok = catTokens(c.bare);
    for (const w of nTok){
      if (bTok.includes(w)) sc += 2 + w.length / 10;
      else if (bTok.some(v => v.length >= 3 && (w.startsWith(v) || v.startsWith(w)))) sc += 1;
    }
    if (sc > 0) scored.push([sc, String(c.id)]);
  }
  scored.sort((a, b) => b[0] - a[0]);
  return scored.slice(0, 5).map(x => x[1]);
}

function suggestCat(corrName){
  return suggestRanked(corrName)[0] || "";
}

// Ziel-Mehrfachauswahl: nur die AKTIVEN Ziele stehen zur Auswahl
// ('' = wie das globale Buchungsziel). Kombinationen werden als
// kombinierte Ziel-Werte gespeichert (both / ebk_firefly / ...).
const TGT_LABELS = {ebk: "ezBookkeeping", sparky: "SparkyBudget",
                    firefly: "Firefly III"};
function activeTargetKeys(){
  const ks = [];
  if (activeEbk()) ks.push("ebk");
  if (activeSparky()) ks.push("sparky");
  if (activeFirefly()) ks.push("firefly");
  return ks;
}
function tgtSetFromValue(v){
  if (v === "both") return ["ebk", "sparky"];
  if (v === "all") return ["ebk", "sparky", "firefly"];
  if (v === "ebk_firefly") return ["ebk", "firefly"];
  if (v === "sparky_firefly") return ["sparky", "firefly"];
  if (["ebk", "sparky", "firefly"].includes(v)) return [v];
  return [];
}
function tgtValueFromSet(keys){
  const has = k => keys.includes(k);
  const e = has("ebk"), s = has("sparky"), f = has("firefly");
  if (e && s && f) return "all";
  if (e && s) return "both";
  if (e && f) return "ebk_firefly";
  if (s && f) return "sparky_firefly";
  if (e) return "ebk";
  if (s) return "sparky";
  if (f) return "firefly";
  return "";
}

function renderCatRows(){
  const out = document.getElementById("catRows");
  if (!out || !data.correspondents) return;
  const tgtEbk = activeEbk();
  const tgtSparky = activeSparky();
  const tgtFirefly = activeFirefly();
  data.catAssign = {};
  data.spCatAssign = {};
  data.spAcctAssign = {};
  data.ffCatAssign = {};
  data.ffAcctAssign = {};
  data.acctAssign = {};
  data.tgtSets = data.tgtSets || {};
  // Filter-Zeile: direkt ueber den zugehoerigen Spalten (gleiche
  // Tabelle => gleiche Spaltenbreiten). Absender-Textfeld ueber der
  // Absender-Spalte, Ziel-Mehrfachauswahl ueber der Ziel-Spalte.
  const actives0 = activeTargetKeys();
  const fBtnLabel = (data.tgtFilterKeys || []).length
    ? (data.tgtFilterKeys || []).map(k => TGT_LABELS[k]).join(" + ")
    : t("filter_all");
  const fChk = k =>
    '<label class="msOpt"><input type="checkbox" class="tgtFilterChk" data-key="' + k + '"' +
    ((data.tgtFilterKeys || []).includes(k) ? " checked" : "") + '> ' + TGT_LABELS[k] + '</label>';
  let html = '<table class="log">' +
    '<tr class="fltRow"><td>' +
    '<input type="text" id="senderFilter" placeholder="' + esc(t("filter_senders_lbl")) +
    '" value="' + esc(data.senderFilter || "") + '"></td><td>' +
    '<div class="msWrap"><button type="button" class="msBtn" id="tgtFilterBtn">' +
    esc(fBtnLabel) + ' &#9662;</button>' +
    '<div class="msPanel hidden" id="tgtFilterPanel">' +
    (actives0.length ? actives0.map(fChk).join("") :
      '<div class="msOff">' + esc(t("sel_tgt_none")) + '</div>') +
    '</div></div></td><td></td></tr>' +
    '<tr><th style="min-width:120px">' + t("cat_col_corr") + '</th><th style="min-width:130px">' +
    t("tgt_col") + '</th><th>' + t("cat_acc_lbl") + '</th></tr>';
  data.correspondents.forEach((c, i) => {
    // Gespeicherte Regel (sofern vorhanden) wiederherstellen
    let rule = null;
    for (const r of data.savedCatMap || []){
      if ((r.match || []).some(m =>
            c.name.toLowerCase().includes(String(m).toLowerCase()))){
        rule = r; break;
      }
    }
    // ezBookkeeping: Kategorie (mit Vorschlags-Ranking) + Konto
    const ranked = suggestRanked(c.name);
    let sel = ranked[0] || "";
    let acsel = "";
    if (rule && rule.category){
      const cat = (data.categories || []).find(x => x.bare === rule.category);
      if (cat){ sel = String(cat.id); if (!ranked.includes(sel)) ranked.unshift(sel); }
      acsel = String(rule.account_id || "");
      if (acsel && !(data.accounts || []).some(a => String(a.id) === acsel))
        acsel = "";
    }
    data.catAssign[c.name] = sel;
    data.acctAssign[c.name] = acsel;
    // SparkyBudget: Unterkategorie (Ranking gegen die Sparky-Liste)
    let spsel = "";
    if (rule && rule.sparky_category){
      const sc = (data.spCategories || [])
        .find(x => x.bare === rule.sparky_category);
      if (sc) spsel = String(sc.id);
    }
    if (!spsel && tgtSparky && (data.spCategories || []).length){
      const sr = suggestRanked(c.name, data.spCategories);
      spsel = sr[0] || "";
    }
    data.spCatAssign[c.name] = spsel;
    // SparkyBudget: Konto je Absender aus der gespeicherten Regel
    let spasel = "";
    if (rule && rule.sparky_account_id){
      const sa = (data.spAccounts || [])
        .find(x => String(x.id) === String(rule.sparky_account_id));
      if (sa) spasel = String(sa.id);
    }
    data.spAcctAssign[c.name] = spasel;
    // Firefly III: Kategorie (Ranking gegen die Firefly-Liste) + Konto
    let ffsel = "";
    if (rule && rule.firefly_category){
      const fc = (data.ffCategories || [])
        .find(x => x.bare === rule.firefly_category);
      if (fc) ffsel = String(fc.id);
    }
    if (!ffsel && tgtFirefly && (data.ffCategories || []).length){
      const fr = suggestRanked(c.name, data.ffCategories);
      ffsel = fr[0] || "";
    }
    data.ffCatAssign[c.name] = ffsel;
    // Firefly III: Konto je Absender aus der gespeicherten Regel
    let ffasel = "";
    if (rule && rule.firefly_account_id){
      const fa = (data.ffAccounts || [])
        .find(x => String(x.id) === String(rule.firefly_account_id));
      if (fa) ffasel = String(fa.id);
    }
    data.ffAcctAssign[c.name] = ffasel;
    // Ziel je Absender: Mehrfachauswahl ueber die AKTIVEN Ziele
    // ('' = wie das globale Buchungsziel). Gespeicherte Kombis werden
    // in die Menge zerlegt; nicht mehr aktive Ziele fallen weg.
    data.tgtSets = data.tgtSets || {};
    const actives = activeTargetKeys();
    // Vorhandene (ungefilterte) Auswahl bewahren - der Re-Render nach
    // einer Checkbox-Aenderung darf sie nicht auf die gespeicherte
    // Regel zuruecksetzen; nur nicht mehr aktive Ziele fallen weg.
    let tgtSet = tgtSetFromValue((rule && rule.target) || "")
      .filter(k => actives.includes(k));
    if (Object.prototype.hasOwnProperty.call(data.tgtSets, c.name)){
      tgtSet = (data.tgtSets[c.name] || []).filter(k => actives.includes(k));
    }
    data.tgtSets[c.name] = tgtSet;
    // Effektive Zielauswahl fuer die Felder: leer = Standard = HAUPTZIEL
    // (nicht mehr alle aktiven Ziele - das Standard-Ziel ist im
    // Auswahl-Tab als Hauptziel gewaehlt).
    const prim = primaryTarget();
    const effSet = tgtSet.length ? tgtSet : (prim ? [prim] : actives);
    const opt = (x, selId) =>
      "<option value='" + esc(String(x.id)) + "'" +
      (String(x.id) === String(selId) ? " selected" : "") +
      ">" + esc(x.name) + "</option>";
    const msBtnLabel = tgtSet.length
      ? tgtSet.map(k => TGT_LABELS[k]).join(" + ")
      : t("tgt_std");
    const msChk = key =>
      '<label class="msOpt"><input type="checkbox" class="tgtChk" data-idx="' + i +
      '" data-key="' + key + '"' + (tgtSet.includes(key) ? " checked" : "") +
      '> ' + TGT_LABELS[key] + '</label>';
    html += '<tr data-sender="' + esc(c.name) + '" data-effset="' + effSet.join(",") + '"><td>' + esc(c.name) + '</td><td>' +
      '<div class="msWrap"><button type="button" class="msBtn" data-idx="' + i +
      '">' + esc(msBtnLabel) + ' &#9662;</button>' +
      '<div class="msPanel hidden" data-idx="' + i + '">' +
      (actives.length ? actives.map(msChk).join("") :
        '<div class="msOff">' + esc(t("sel_tgt_none")) + '</div>') +
      '</div></div></td><td class="tgtFields">';
    // Felder je Ziel UNTEREINANDER: statt je Ziel zwei Tabellen-Spalten
    // (bei drei Zielen sechs enge Spalten) bekommt jedes (effektiv)
    // ausgewaehlte Ziel eine Zeile mit Kategorie + Konto.
    const lines = [];
    if (tgtEbk && effSet.includes("ebk")){
      const byId = id => (data.categories || []).find(x => String(x.id) === String(id));
      const sugg = ranked.map(byId).filter(Boolean);
      const suggIds = sugg.map(x => String(x.id));
      const rest = (data.categories || [])
        .filter(x => !suggIds.includes(String(x.id)));
      const optAcc = a =>
        "<option value='" + esc(String(a.id)) + "'" +
        (String(a.id) === String(acsel) ? " selected" : "") +
        ">" + esc(a.name) + "</option>";
      lines.push('<div class="tgtLine"><span class="tgtName">' +
        TGT_LABELS.ebk + '</span>' +
        '<select class="catSel" data-idx="' + i + '">' +
        "<option value=''>" + esc(t("cat_std")) + "</option>" +
        (sugg.length ? "<optgroup label='" + esc(t("cat_sugg")) + "'>" +
          sugg.map(x => opt(x, sel)).join("") + "</optgroup>" : "") +
        "<optgroup label='" + esc(t("cat_all")) + "'>" +
          rest.map(x => opt(x, sel)).join("") + "</optgroup>" +
        '</select>' +
        '<select class="accSel" data-idx="' + i + '">' +
        "<option value=''>" + esc(t("acc_std")) + "</option>" +
        (data.accounts || []).map(optAcc).join("") +
        '</select></div>');
    }
    if (tgtSparky && effSet.includes("sparky")){
      const spSugg = suggestRanked(c.name, data.spCategories)
        .map(id => (data.spCategories || [])
          .find(x => String(x.id) === String(id)))
        .filter(Boolean);
      const spSuggIds = spSugg.map(x => String(x.id));
      const spRest = (data.spCategories || [])
        .filter(x => !spSuggIds.includes(String(x.id)));
      lines.push('<div class="tgtLine"><span class="tgtName">' +
        TGT_LABELS.sparky + '</span>' +
        '<select class="spCatSel" data-idx="' + i + '">' +
        "<option value=''>" + esc(t("cat_std")) + "</option>" +
        (spSugg.length ? "<optgroup label='" + esc(t("cat_sugg")) + "'>" +
          spSugg.map(x => opt(x, spsel)).join("") + "</optgroup>" : "") +
        "<optgroup label='" + esc(t("cat_all")) + "'>" +
          spRest.map(x => opt(x, spsel)).join("") + "</optgroup>" +
        '</select>' +
        '<select class="spAccSel" data-idx="' + i + '">' +
        "<option value=''>" + esc(t("acc_std")) + "</option>" +
        (data.spAccounts || []).map(a =>
          "<option value='" + esc(String(a.id)) + "'" +
          (String(a.id) === String(spasel) ? " selected" : "") +
          ">" + esc(a.name) + "</option>").join("") +
        '</select></div>');
    }
    if (tgtFirefly && effSet.includes("firefly")){
      const ffSugg = suggestRanked(c.name, data.ffCategories)
        .map(id => (data.ffCategories || [])
          .find(x => String(x.id) === String(id)))
        .filter(Boolean);
      const ffSuggIds = ffSugg.map(x => String(x.id));
      const ffRest = (data.ffCategories || [])
        .filter(x => !ffSuggIds.includes(String(x.id)));
      lines.push('<div class="tgtLine"><span class="tgtName">' +
        TGT_LABELS.firefly + '</span>' +
        '<select class="ffCatSel" data-idx="' + i + '">' +
        "<option value=''>" + esc(t("cat_std")) + "</option>" +
        (ffSugg.length ? "<optgroup label='" + esc(t("cat_sugg")) + "'>" +
          ffSugg.map(x => opt(x, ffsel)).join("") + "</optgroup>" : "") +
        "<optgroup label='" + esc(t("cat_all")) + "'>" +
          ffRest.map(x => opt(x, ffsel)).join("") + "</optgroup>" +
        '</select>' +
        '<select class="ffAccSel" data-idx="' + i + '">' +
        "<option value=''>" + esc(t("acc_std")) + "</option>" +
        (data.ffAccounts || []).map(a =>
          "<option value='" + esc(String(a.id)) + "'" +
          (String(a.id) === String(ffasel) ? " selected" : "") +
          ">" + esc(a.name) + "</option>").join("") +
        '</select></div>');
    }
    html += (lines.length ? lines.join("") :
      '<div class="msOff">—</div>') + '</td></tr>';
  });
  html += '</table>';
  out.className = "status";
  out.innerHTML = html;
  const wire = (cls, store) => {
    out.querySelectorAll("select." + cls).forEach(sl => {
      sl.onchange = function(){
        store[data.correspondents[+this.dataset.idx].name] = this.value;
        updateSummary();
      };
    });
  };
  wire("catSel", data.catAssign);
  wire("spCatSel", data.spCatAssign);
  wire("spAccSel", data.spAcctAssign);
  wire("ffCatSel", data.ffCatAssign);
  wire("ffAccSel", data.ffAcctAssign);
  wire("accSel", data.acctAssign);
  // Ziel-Mehrfachauswahl: Button oeffnet das Panel, Checkboxen aendern
  // die Auswahl; die Tabelle wird neu aufgebaut (Felder je Auswahl).
  out.querySelectorAll("button.msBtn").forEach(btn => {
    btn.onclick = () => {
      out.querySelectorAll(".msPanel").forEach(p => {
        if (p.dataset.idx !== btn.dataset.idx) p.classList.add("hidden");
      });
      const panel = out.querySelector('.msPanel[data-idx="' + btn.dataset.idx + '"]');
      if (panel) panel.classList.toggle("hidden");
    };
  });
  out.querySelectorAll("input.tgtChk").forEach(chk => {
    chk.onchange = function(){
      const set = data.tgtSets[data.correspondents[+this.dataset.idx].name];
      const key = this.dataset.key;
      if (this.checked){ if (!set.includes(key)) set.push(key); }
      else { const p = set.indexOf(key); if (p >= 0) set.splice(p, 1); }
      const idx = this.dataset.idx;
      renderCatRows();
      const panel = out.querySelector('.msPanel[data-idx="' + idx + '"]');
      if (panel) panel.classList.remove("hidden");
    };
  });
  if (!document.msOutHandler){
    document.msOutHandler = (ev) => {
      document.querySelectorAll(".msPanel:not(.hidden)").forEach(p => {
        if (!p.parentElement.contains(ev.target)) p.classList.add("hidden");
      });
    };
    document.addEventListener("click", document.msOutHandler);
  }
  wireSenderFilter();
  applySenderFilter();
  updateSummary();
}

// Filter ueber der Absender-Tabelle: blendet Zeilen nur ein/aus -
// keine Neu-Render, damit ungespeicherte Zuordnungen erhalten bleiben.
// Textfilter (Absender, Groess-/Klein egal) UND Ziel-Filter (OR ueber
// die gewaehlten Ziele) kombinieren sich mit UND.
function applySenderFilter(){
  const out = document.getElementById("catRows");
  if (!out) return;
  const q = String(data.senderFilter || "").trim().toLowerCase();
  const keys = data.tgtFilterKeys || [];
  out.querySelectorAll("tr[data-sender]").forEach(tr => {
    let show = true;
    if (q) show = tr.dataset.sender.toLowerCase().includes(q);
    if (show && keys.length){
      const eff = String(tr.dataset.effset || "").split(",");
      show = keys.some(k => eff.includes(k));
    }
    tr.classList.toggle("hidden", !show);
  });
}

function wireSenderFilter(){
  const inp = document.getElementById("senderFilter");
  if (inp){
    inp.oninput = function(){
      data.senderFilter = this.value;
      applySenderFilter();
    };
  }
  const btn = document.getElementById("tgtFilterBtn");
  const panel = document.getElementById("tgtFilterPanel");
  if (btn && panel){
    btn.onclick = () => {
      document.querySelectorAll(".msPanel:not(.hidden)").forEach(p => {
        if (p !== panel) p.classList.add("hidden");
      });
      panel.classList.toggle("hidden");
    };
  }
  document.querySelectorAll("input.tgtFilterChk").forEach(chk => {
    chk.onchange = function(){
      const k = this.dataset.key;
      data.tgtFilterKeys = data.tgtFilterKeys || [];
      const p = data.tgtFilterKeys.indexOf(k);
      if (this.checked){ if (p < 0) data.tgtFilterKeys.push(k); }
      else { if (p >= 0) data.tgtFilterKeys.splice(p, 1); }
      const btn2 = document.getElementById("tgtFilterBtn");
      if (btn2){
        btn2.textContent = "";
        btn2.innerHTML = esc((data.tgtFilterKeys.length
          ? data.tgtFilterKeys.map(x => TGT_LABELS[x]).join(" + ")
          : t("filter_all"))) + " &#9662;";
      }
      applySenderFilter();
    };
  });
}

function buildCatMap(){
  // Kategorie-/Konto-/Ziel-Zuordnung aus der Tabelle; solange keine
  // Absender geladen sind, bleibt die gespeicherte CATEGORY_MAP
  // unveraendert.
  if (!data.correspondents){
    return (data.savedCatMap && data.savedCatMap.length)
      ? JSON.stringify(data.savedCatMap) : "[]";
  }
  const rules = [];
  for (const corr of data.correspondents){
    const id = data.catAssign[corr.name];
    const spid = data.spCatAssign[corr.name];
    const spaid = (data.spAcctAssign || {})[corr.name] || "";
    const ffid = (data.ffCatAssign || {})[corr.name] || "";
    const ffaid = (data.ffAcctAssign || {})[corr.name] || "";
    const cat = (data.categories || []).find(x => String(x.id) === String(id));
    const spcat = (data.spCategories || [])
      .find(x => String(x.id) === String(spid));
    const ffcat = (data.ffCategories || [])
      .find(x => String(x.id) === String(ffid));
    // Ziel je Absender aus der Mehrfachauswahl; entspricht die Auswahl
    // dem globalen Standard, wird sie als '' (wie Standard) gespeichert.
    let tgt = tgtValueFromSet((data.tgtSets || {})[corr.name] || []);
    if (tgt === bookingTarget()) tgt = "";
    if (!cat && !spcat && !ffcat && !tgt) continue;
    const rule = {category: cat ? cat.bare : "", match: [corr.name]};
    const aid = data.acctAssign[corr.name];
    if (aid) rule.account_id = aid;
    if (spcat) rule.sparky_category = spcat.bare;
    if (spaid) rule.sparky_account_id = spaid;
    if (ffcat) rule.firefly_category = ffcat.bare;
    if (ffaid) rule.firefly_account_id = ffaid;
    if (tgt) rule.target = tgt;
    rules.push(rule);
  }
  return JSON.stringify(rules);
}


function genTok(){
  const a = new Uint8Array(32);
  crypto.getRandomValues(a);
  document.getElementById("wtok").value =
    Array.from(a).map(b => b.toString(16).padStart(2, "0")).join("");
  updateSummary();
}

function cfg(){
  // Defensiv: Jede Einstellungs-Seite zeigt nur ihre eigenen Felder.
  // Existiert ein Element nicht im DOM, wird der Key gar nicht geschickt
  // - der Server behaelt dann den gespeicherten Wert (Datenverlust-
  // Schutz). Im Assistenten existieren alle Felder, er schickt alles wie
  // bisher.
  const val = (id, fn) => {
    const el = document.getElementById(id);
    return el ? fn(el.value) : undefined;
  };
  const chkv = (id) => {
    const el = document.getElementById(id);
    return el ? el.checked : undefined;
  };
  const el = (id) => document.getElementById(id);
  const c = {
    category_map: buildCatMap(),
    update_channel: val("selChan", v => v) || "main",
    booking_target: bookingTarget(),
    active_targets: activeSetRaw().join(",")
  };
  const set = (k, v) => { if (v !== undefined) c[k] = v; };
  const upEl = el("usePp") || el("usePpCfg");
  if (upEl) c.use_paperless = upEl.checked;
  set("paperless_url", val("ppUrl", v => v.trim()));
  set("paperless_token", val("ppTok", v => v.trim()));
  set("ebk_url", val("ebkUrl", v => v.trim()));
  set("ebk_token", val("ebkTok", v => v.trim()));
  set("ebk_token_expiry",
      el("tokExp") ? expiryDateFromDays(parseInt(el("tokExp").value, 10)) : undefined);
  set("account_id", val("acc", v => v));
  // Achtung: die Bridge matcht nackte Unterkategorie-Namen ('bare'),
  // nicht den vollen Pfad aus der Anzeige
  if (el("defcat"))
    c.default_category = ((data.categories || []).find(x =>
      String(x.id) === String(el("defcat").value)) || {}).bare || "";
  set("tag_name", val("tag", v => v.trim() || "paperledger"));
  set("required_document_type", val("reqtype", v => v.trim()));
  // Buchungs-Verhalten: im Assistenten die Wizard-Felder (tz/dry/...),
  // im Betrieb die Allgemein-Seite (genTz/genDry/...). setAny nimmt das
  // erste existierende Element - die IDs sind bewusst getrennt, weil
  // die Einstellungs-Karte im DOM vor dem Assistenten steht.
  const setAny = (k, ids, fn) => {
    for (const id of ids){
      const e2 = document.getElementById(id);
      if (e2){ c[k] = fn(e2.value); return; }
    }
  };
  const chkAny = (k, ids) => {
    for (const id of ids){
      const e2 = document.getElementById(id);
      if (e2){ c[k] = e2.checked; return; }
    }
  };
  setAny("timezone", ["tz", "genTz"], v => v.trim() || "Europe/Berlin");
  chkAny("dry_run", ["dry", "genDry"]);
  chkAny("amount_strict", ["strict", "genStrict"]);
  setAny("max_booking_eur", ["maxEur", "genMax"], v => v.trim() || "0");
  chkAny("ebk_attachments", ["ebkAtt", "genAtt"]);
  set("webhook_token", val("wtok", v => v.trim()));
  set("sparky_url", val("spUrl", v => v.trim()));
  set("sparky_user", val("spUser", v => v.trim()));
  set("sparky_pass", val("spPass", v => v.trim()));
  set("sparky_account_id", val("spAcc", v => v));
  if (el("spDefcat"))
    c.sparky_default_category = ((data.spCategories || []).find(x =>
      String(x.id) === String(el("spDefcat").value)) || {}).bare || "";
  if (el("spAcc"))
    c.account_name = (data.accNames || {})[el("spAcc").value] || "";
  set("firefly_url", val("ffUrl", v => v));
  set("firefly_token", val("ffTok", v => v));
  set("firefly_account_id", val("ffAcc", v => v));
  if (el("ffDefcat"))
    c.firefly_default_category = ((data.ffCategories || []).find(x =>
      String(x.id) === String(el("ffDefcat").value)) || {}).bare || "";
  // Assistent oder Dienst-Auswahl: der Mail-Import-Haken aktiviert den
  // Import dauerhaft; ohne das Feld bleibt der gespeicherte Zustand.
  const um = el("useMi") || el("miSelEnabled");
  if (um) c.mailimport_enabled = um.checked;
  return c;
}

function updateSummary(){
  const sumEl = document.getElementById("sum");
  if (!sumEl) return;
  const c = cfg();
  // Ziel-Checkboxen: Zusammenstellung analog bookingTarget()
  const tgt = bookingTarget();
  const tgtLine =
    tgt === "sparky" ? "SparkyBudget:  " + (c.sparky_url || "") :
    tgt === "firefly" ? "Firefly III:   " + (c.firefly_url || "") :
    tgt === "both" ? "ezBookkeeping: " + (c.ebk_url || "") + " + SparkyBudget: " + (c.sparky_url || "") :
    tgt === "all" ? "ezBookkeeping: " + (c.ebk_url || "") + " + SparkyBudget: " + (c.sparky_url || "") + " + Firefly III: " + (c.firefly_url || "") :
    tgt === "ebk_firefly" ? "ezBookkeeping: " + (c.ebk_url || "") + " + Firefly III: " + (c.firefly_url || "") :
    tgt === "sparky_firefly" ? "SparkyBudget: " + (c.sparky_url || "") + " + Firefly III: " + (c.firefly_url || "") :
    tgt === "ebk" ? "ezBookkeeping: " + (c.ebk_url || "") :
    "(" + t("sel_tgt_none") + ")";
  sumEl.textContent =
    "Paperless:     " + (c.paperless_url || "") + "\n" +
    tgtLine + "\n" +
    "Account ID:    " + (c.account_id || "") + "\n" +
    "Demo-Modus:    " + (c.dry_run ? "ja" : "nein") + "\n" +
    "Token bis:     " + (c.ebk_token_expiry ? c.ebk_token_expiry + " (" + (document.getElementById("tokExp").value || "?") + "d)" : "-") + "\n" +
    "Webhook token: " + (c.webhook_token ? "(set)" :
      ((data.state || {}).configured ? "(kept)" : "(missing)")) + "\n" +
    "Limit:        " + (parseFloat(String(c.max_booking_eur).replace(",", ".")) > 0
      ? c.max_booking_eur + " EUR" : "-") + "\n" +
    t("sum_acct") + ": " + (data.correspondents
      ? Object.values(data.acctAssign || {}).filter(Boolean).length : 0);
}

function setWfUrl(u){
  const el = document.getElementById("curl");
  if (el && u) el.textContent = u;
  const c2 = document.getElementById("curl2");
  if (c2 && u) c2.textContent =
      "curl -X POST " + u + " \\\n" +
      "  -H 'Content-Type: application/json' \\\n" +
      "  -H 'X-Webhook-Token: <WEBHOOK_TOKEN>' \\\n" +
      "  -d '{\"event\":\"document_added\",\"id\":\"<DOCUMENT-ID>\"}'";
}

async function refreshState(){
  try { data.state = await api("/api/state"); applyBanner(); } catch (e) { /* handled via login */ }
}

async function save(statusId){
  const st = document.getElementById(statusId || "saveStatus");
  if (!st) return;
  const c = cfg();
  // Buchungsziele sind Checkboxen: gar kein Kreuz heisst kein Ziel -
  // dann nichts schicken, der Server wuerde nur mit einem kryptischen
  // Fehler antworten.
  if (!c.booking_target){
    st.className = "status err"; st.textContent = t("sel_tgt_none"); return;
  }
  if (!c.webhook_token && c.use_paperless && !(data.state || {}).configured){
    st.className = "status err"; st.textContent = t("wtok_missing"); return;
  }
  st.textContent = t("saving");
  const r = await api("/api/save", c);
  if (r.ok){
    st.className = "status " + (r.healthz ? "ok" : "err");
    st.textContent = (r.service_started ? t("saved_ok") : tf("saved_start_fail", {s: r.service_started})) +
      (r.healthz ? "" : t("saved_health_fail")) +
      (r.notes && r.notes.length ? "\n" + r.notes.join("\n") : "");
    const wf = document.getElementById("wf");
    if (wf){
      wf.classList.remove("hidden");
      setWfUrl(r.webhook_url);
      wf.scrollIntoView({behavior: "smooth"});
    }
    if (r.ebk_url){ const el = document.getElementById("ebkUrl"); if (el) el.value = r.ebk_url; }
    if (r.paperless_url){ const el = document.getElementById("ppUrl"); if (el) el.value = r.paperless_url; }
    await refreshState();
    renderExpiry();
    if ((data.state || {}).configured && document.getElementById("statLine")) loadStats();
  } else {
    st.className = "status err";
    st.textContent = r.error || "failed";
  }
}

async function ctest(){
  const st = document.getElementById("testStatus");
  if (!st) return;
  const delEl = document.getElementById("delTest");
  st.textContent = t("ctest_run");
  let r = null;
  try {
    // Schutz gegen haengende Tests: Der Verbindungstest soll maximal
    // 120 s laufen - danach gibt es eine klare Fehlermeldung statt
    // einem endlos laufenden "Verbindungstest laeuft ...".
    r = await Promise.race([
      api("/api/test", {keep: !(delEl || {}).checked}),
      new Promise((_, rej) =>
        setTimeout(() => rej(new Error("__timeout__")), 120000))
    ]);
  } catch (e) {
    if (String(e.message) === "not logged in") throw e;
    st.className = "status err";
    st.textContent = String(e.message) === "__timeout__"
      ? t("ctest_timeout")
      : t("ctest_err") + " " + String(e.message || e);
    return;
  }
  let extra = "";
  if (r.category_used) extra = " " + tf("cat_used", {c: r.category_used});
  if (r.error){ st.className = "status err"; st.textContent = r.error + extra; return; }
  let msg = "";
  if (r.paperless_read !== null && r.paperless_read !== undefined)
    msg += t("ct_pp") + ": " + (r.paperless_read ? t("ct_ok") : t("ct_fail")) + " | ";
  const bid = r.booked_id || r.sparky_booked_id || r.firefly_booked_id;
  msg += t("ct_book") + ": " + (bid ? tf("ct_created", {i: bid}) : t("ct_fail"));
  if (r.booked_id && r.sparky_booked_id)
    msg += " | SparkyBudget: " + tf("ct_created", {i: r.sparky_booked_id});
  if ((r.booked_id || r.sparky_booked_id) && r.firefly_booked_id)
    msg += " | Firefly III: " + tf("ct_created", {i: r.firefly_booked_id});
  if (r.deleted !== undefined) msg += " | " + (r.deleted ? t("ct_del") : t("ct_nodel"));
  if (r.no_delete) msg += " | " + t("ct_sparky_nodel");
  msg += extra;
  const ppOk = r.paperless_read === null || r.paperless_read === undefined || r.paperless_read;
  st.className = "status " + (bid && ppOk ? "ok" : "err");
  st.textContent = msg;
}

async function reveal(){
  const r = await api("/api/reveal", {});
  document.getElementById("tokOut").textContent = r.token || t("tok_notconf");
}

async function finish(){
  await api("/api/finish", {});
  document.getElementById("testStatus").className = "status ok";
  document.getElementById("testStatus").textContent = t("finish_msg");
}

async function loadHistory(){
  const out = document.getElementById("histOut");
  if (!out) return;
  try {
    const r = await api("/api/history", null);
    const rf = document.getElementById("histRefresh");
    if (rf) rf.classList.remove("hidden");
    if (r.error){ out.className = "status err"; out.textContent = r.error; return; }
    const items = r.items || [];
    if (!items.length){ out.className = "status"; out.textContent = t("hist_none"); return; }
    let html = '<table class="log"><tr>' + t("hist_cols").map(c => "<th>" + c + "</th>").join("") + "</tr>";
    items.forEach(it => {
      const d = it.time ? fmtDateLocal(it.time) : "?";
      html += "<tr><td>" + esc(d) + "</td><td>" +
        esc(it.source === "mail" ? t("hist_mail") : t("hist_doc")) + "</td><td>" +
        esc(it.title || "") + (it.sender ? " &#183; " + esc(it.sender) : "") + "</td><td>" +
        esc((it.amount_cents / 100).toFixed(2) + " EUR") + "</td><td>" +
        esc(it.category || "-") + "</td></tr>";
    });
    html += "</table>";
    out.className = "status";
    out.innerHTML = html;
  } catch (e) { out.className = "status err"; out.textContent = String(e); }
}

async function exportLog(){
  // Protokoll als Textdatei herunterladen; der Server maskiert vor
  // dem Export IP-Adressen, Domains und E-Mail-Adressen.
  try {
    const r = await api("/api/logexport", {});
    if (r.error){
      const out = document.getElementById("logOut");
      if (out){ out.className = "status err"; out.textContent = r.error; }
      return;
    }
    const blob = new Blob([r.text || ""], {type: "text/plain"});
    const a = document.createElement("a");
    a.href = URL.createObjectURL(blob);
    const d = new Date();
    const p = (n) => String(n).padStart(2, "0");
    a.download = "paperledger-log-" + d.getFullYear() + p(d.getMonth() + 1) +
      p(d.getDate()) + "-" + p(d.getHours()) + p(d.getMinutes()) +
      p(d.getSeconds()) + ".txt";
    document.body.appendChild(a);
    a.click();
    a.remove();
  } catch (e) {
    const out = document.getElementById("logOut");
    if (out){ out.className = "status err"; out.textContent = String(e); }
  }
}

async function showUpdateNotice(n){
  // Deutliches PopUp nach einem (Auto-)Update: Versionssprung + Changelog.
  // Das Modal oeffnet zuerst - ein Fehler beim Text (Datumsformat,
  // Uebersetzung) kann das PopUp dann nicht mehr verhindern.
  document.getElementById("noteModal").classList.remove("hidden");
  try {
    document.getElementById("noteText").textContent =
      tf("note_text", {f: n.from || "?", t: n.to || "?",
                       d: fmtDateLocal(n.date || "?"), c: n.channel || "?"});
  } catch (e) {
    document.getElementById("noteText").textContent =
      (n.from || "?") + " -> " + (n.to || "?") + " (" + (n.date || "?") + ")";
  }
  const chg = document.getElementById("noteChg");
  chg.textContent = t("upd_nochg");
  if (perm("updates")){
    try {
      const r = await api("/api/updatecheck", {lang: LANG});
      if (r.ok && r.latest) chg.textContent = r.latest;
    } catch (e) { /* Changelog-Hinweis bleibt stehen */ }
  }
}

// ---- Backups (Anwendungsdaten im Container als tar.gz) ----
let buArm = null;        // Zwei-Klick-Bestaetigung: Name der aangeforderten Aktion
let buArmLast = false;   // dito fuer "Letztes Backup wiederherstellen"

function buRender(r){
  const list = document.getElementById("buList");
  const items = r.backups || [];
  if (!items.length){
    list.className = "status";
    list.textContent = t("bu_none");
    return;
  }
  let html = '<table class="log"><tr>' +
    t("bu_cols").map(c => "<th>" + c + "</th>").join("") + "</tr>";
  items.forEach(b => {
    html += "<tr><td class='mono' style='font-size:12px'>" + esc(b.name) + "</td>" +
      "<td>" + esc(fmtDateLocal(b.created)) + "</td>" +
      "<td>" + esc(Math.max(1, Math.round((b.size || 0) / 1024)) + " KB") + "</td>" +
      "<td style='white-space:nowrap'>" +
      "<button class='sec' style='margin:0;padding:2px 8px' title='" + esc(t("bu_restore_title")) +
      "' onclick='buRestore(\"" + esc(b.name) + "\")'>&#8635;</button> " +
      "<button class='sec' style='margin:0;padding:2px 8px' title='" + esc(t("bu_rename_title")) +
      "' onclick='buRename(\"" + esc(b.name) + "\")'>&#9998;</button> " +
      "<button class='sec' style='margin:0;padding:2px 8px' title='" + esc(t("bu_delete_title")) +
      "' onclick='buDelete(\"" + esc(b.name) + "\")'>&#10005;</button>" +
      "</td></tr>";
  });
  html += "</table>";
  list.className = "status";
  list.innerHTML = html;
}

async function loadBackups(){
  const st = document.getElementById("buStatus");
  try {
    const r = await api("/api/backup", null);
    if (r.error){ st.className = "status err"; st.textContent = r.error; return; }
    buRender(r);
  } catch (e) { st.className = "status err"; st.textContent = String(e); }
}

async function buAction(payload){
  const st = document.getElementById("buStatus");
  const r = await api("/api/backup", payload);
  if (r.error){ st.className = "status err"; st.textContent = r.error; return null; }
  if (r.backups) buRender(r);
  return r;
}

async function buCreate(){
  const st = document.getElementById("buStatus");
  st.className = "status"; st.textContent = t("saving");
  const r = await buAction({action: "create"});
  if (r){ st.className = "status ok"; st.textContent = tf("bu_created", {n: r.created}); }
}

window.buRestore = async (name) => {
  const st = document.getElementById("buStatus");
  if (buArm !== name){
    buArm = name;
    st.className = "status warn";
    st.textContent = tf("bu_restore_arm1", {n: name});
    setTimeout(() => { buArm = null; }, 8000);
    return;
  }
  buArm = null;
  st.className = "status"; st.textContent = t("saving");
  const r = await buAction({action: "restore", name: name});
  if (r){
    st.className = "status ok";
    st.textContent = tf("bu_restored", {n: r.restored});
    await refreshState();
    // Das Wiederherstellen ersetzt .env/Accounts/Verlauf - die Seite
    // laedt sich neu, damit alle Formulare den Stand zeigen
    setTimeout(() => { location.reload(); }, 1500);
  }
};

async function buRestoreLast(){
  const st = document.getElementById("buStatus");
  if (!buArmLast){
    buArmLast = true;
    st.className = "status warn"; st.textContent = t("bu_restore_arm");
    setTimeout(() => { buArmLast = false; }, 8000);
    return;
  }
  buArmLast = false;
  let items = [];
  try { items = ((await api("/api/backup", null)) || {}).backups || []; }
  catch (e) { st.className = "status err"; st.textContent = String(e); return; }
  if (!items.length){ st.className = "status err"; st.textContent = t("bu_none"); return; }
  st.className = "status"; st.textContent = t("saving");
  const r = await buAction({action: "restore", name: items[0].name});
  if (r){
    st.className = "status ok";
    st.textContent = tf("bu_restored", {n: r.restored});
    await refreshState();
    // Das Wiederherstellen ersetzt .env/Accounts/Verlauf - die Seite
    // laedt sich neu, damit alle Formulare den Stand zeigen
    setTimeout(() => { location.reload(); }, 1500);
  }
}

window.buRename = async (name) => {
  const nn = prompt(t("bu_rename_prompt"), name.replace(/\.tar\.gz$/, ""));
  if (!nn) return;
  const st = document.getElementById("buStatus");
  const r = await buAction({action: "rename", name: name, new_name: nn});
  if (r){ st.className = "status ok"; st.textContent = tf("bu_renamed", {n: r.renamed}); }
};

window.buDelete = async (name) => {
  const st = document.getElementById("buStatus");
  if (buArm !== "del:" + name){
    buArm = "del:" + name;
    st.className = "status warn";
    st.textContent = tf("bu_del_arm", {n: name});
    setTimeout(() => { buArm = null; }, 8000);
    return;
  }
  buArm = null;
  const r = await buAction({action: "delete", name: name});
  if (r){ st.className = "status ok"; st.textContent = tf("bu_deleted", {n: r.deleted}); }
};

document.getElementById("buCreate").onclick = buCreate;

// ---- Reset: komplette Dienst-Konfiguration loeschen (Ersteinrichtung) ----
document.getElementById("rstOpen").onclick = function(){
  ["rstMail", "rstHist", "rstBu", "rstAu"].forEach(id => {
    document.getElementById(id).checked = false;   // Opt-In: immer aus
  });
  document.getElementById("rstChk").checked = false;
  document.getElementById("rstGo").disabled = true;
  document.getElementById("rstText").textContent = t("rst_text");
  document.getElementById("rstModal").classList.remove("hidden");
};
document.getElementById("rstClose").onclick = function(){
  document.getElementById("rstModal").classList.add("hidden");
};
document.getElementById("rstChk").onchange = function(){
  document.getElementById("rstGo").disabled = !this.checked;
};
document.getElementById("rstGo").onclick = async function(){
  const go = this;
  go.disabled = true;
  try {
    const r = await api("/api/reset", {
      mail: document.getElementById("rstMail").checked,
      history: document.getElementById("rstHist").checked,
      backups: document.getElementById("rstBu").checked,
      autoupdate: document.getElementById("rstAu").checked
    });
    if (r.ok){ location.reload(); return; }
    go.disabled = false;
    document.getElementById("rstText").textContent = r.error || "error";
  } catch (e) {
    go.disabled = false;
    document.getElementById("rstText").textContent = String(e);
  }
};
document.getElementById("buRestoreLast").onclick = buRestoreLast;
document.getElementById("noteClose").onclick = async function(){
  document.getElementById("noteModal").classList.add("hidden");
  try { await api("/api/updatenotice", {dismiss: true}); } catch (e) {}
};

async function loadStats(){
  const out = document.getElementById("statLine");
  if (!out) return;
  try {
    const r = await api("/api/stats");
    if (r.error){ out.textContent = ""; return; }
    const s = r.stats || {};
    out.className = "status";
    out.textContent = tf("stat_line", {
      n: (s.bookings || 0) + (s.mail_bookings || 0),
      m: s.mail_bookings || 0,
      sum: ((s.total_cents || 0) / 100).toFixed(2),
      last: s.last ? fmtDateLocal(s.last) : "-"});
    if (typeof r.disk_free_gb === "number" && r.disk_free_gb < 0.5){
      out.className = "status warn";
      out.textContent += " " + tf("stat_disk", {g: r.disk_free_gb});
    }
  } catch (e) { out.textContent = ""; }
}

async function loadLog(){
  const out = document.getElementById("logOut");
  const r = await api("/api/log", {});
  document.getElementById("logRefresh").classList.remove("hidden");
  let html = "";
  if (r.dry_run) html += '<div class="status warn">' + t("log_dry") + '</div>';
  if (!r.ok){
    out.innerHTML = ""; out.className = "status err"; out.textContent = r.error || ""; return;
  }
  html += '<div class="hint">' + t("log_hint") + '</div>';
  if (!r.items.length){ out.className = "status"; out.textContent = t("log_none"); return; }
  const cols = t("log_cols");
  html += '<table class="log"><tr>' + cols.map(c => "<th>" + c + "</th>").join("") + "</tr>";
  r.items.forEach(it => {
    const d = it.time ? new Date(it.time * 1000).toLocaleString() : "?";
    html += "<tr><td>" + esc(d) + "</td><td class=" + "lvl-" + (it.level || "info") + "" + ">" +
            esc(it.msg) + "</td></tr>";
  });
  html += "</table>";
  out.className = "status";
  out.innerHTML = html;
}

applyI18n();
document.getElementById("selLang").value = LANG;
document.getElementById("selTheme").value = localStorage.getItem("pl_theme") || "system";
document.getElementById("warnDays").value = warnDays();

async function init(){
  let mode = {account: true};
  try { mode = await (await fetch("/api/authmode")).json(); } catch (e) {}
  data.totp = !!mode.totp;
  if (!mode.account) { showCreateAccount(""); return; }
  try {
    data.state = await api("/api/state");
    data.logged = true;
    applyBanner();
    // Cache-Selbstheilung nach Updates: Seite aelter als die installierte
    // Version -> genau EINMAL neu laden (der Server liefert jetzt
    // no-store; das Flag verhindert Schleifen, falls etwas schiefaeuft).
    if (data.state.version && PAGE_VERSION !== data.state.version){
      if (!sessionStorage.getItem("pl_reloaded_for_version")){
        sessionStorage.setItem("pl_reloaded_for_version", "1");
        location.reload();
        return;
      }
    } else {
      sessionStorage.removeItem("pl_reloaded_for_version");
    }
    document.getElementById("logoutBtn").classList.remove("hidden");
    render();
    prefillForm();
    const un = (data.state || {}).update_notice;
    if (un && un.to) showUpdateNotice(un);
  } catch (e) {
    if (String(e).indexOf("not logged in") !== -1) return;
    // Kein Session-Problem: Die Anmeldung war erfolgreich, aber das
    // Rendern schlug fehl. Das darf sich NICHT als Login-Seite
    // tarnen - sonst sucht man das Problem an der falschen Stelle.
    app.innerHTML =
     '<div class="card"><h2>' + t("err_title") + '</h2>' +
     '<div class="status err" style="white-space:pre-wrap">' +
     esc(String(e && e.stack || e)) + '</div>' +
     '<div class="hint">' + t("err_hint") + '</div></div>';
  }
}

function setVal(id, v){
  // Null-sicher: Nicht gerenderte Felder einfach uebergehen. Felder
  // koennen fehlen, wenn das Buchungsziel ganze Sektionen ausblendet
  // (Sparky-only: kein EBK-Formular) oder Rechte den Betriebsteil
  // reduzieren - gespeicherte Werte bleiben davon unberuehrt.
  const el = document.getElementById(id);
  if (el) el.value = v;
}
function setChk(id, v){
  const el = document.getElementById(id);
  if (el) el.checked = !!v;
}

function prefillForm(){
  // Nach einem Seiten-Reload das Formular aus der gespeicherten
  // Konfiguration fuellen. Geheimnisse (Tokens) kommen nie zurueck -
  // ihre Felder zeigen einen Hinweis und leer = gespeicherten Wert behalten.
  // config ist null, wenn die Instanz unkonfiguriert ist ODER der Account
  // kein Services-Recht hat - jeder Zugriff muss das aushalten.
  if ((data.state || {}).version)
    document.getElementById("verOut").textContent = data.state.version;
  updMainBtnVis();
  const c = ((data.state || {}).config) || {};
  if (typeof c.auto_update !== "undefined")
    setChk("autoUpd", c.auto_update);
  if (c.auto_update_freq)
    setVal("auFreq", c.auto_update_freq);
  if (c.auto_update_time)
    setVal("auTime", c.auto_update_time);
  if (typeof c.auto_update_nightly !== "undefined")
    setChk("auNightly", c.auto_update_nightly);
  // Ohne Services-Recht existieren die Formular-Elemente (Wizard bzw.
  // Dienste-Reiter) nicht im DOM - ihr Vorbelegen muss komplett entfallen.
  if (!perm("services")) return;
  if (c.paperless_url) setVal("ppUrl", c.paperless_url);
  if (c.ebk_url) setVal("ebkUrl", c.ebk_url);
  if (c.sparky_url) setVal("spUrl", c.sparky_url);
  if (c.sparky_user) setVal("spUser", c.sparky_user);
  if (c.firefly_url) setVal("ffUrl", c.firefly_url);
  if (typeof c.max_booking_eur !== "undefined"){
    setVal("maxEur", c.max_booking_eur || "0");
    setVal("genMax", c.max_booking_eur || "0");
  }
  if (typeof c.ebk_attachments !== "undefined"){
    setChk("ebkAtt", c.ebk_attachments);
    setChk("genAtt", c.ebk_attachments);
  }
  setVal("tag", c.tag_name || "paperledger");
  setVal("reqtype", c.required_document_type || "");
  setVal("tz", c.timezone || "Europe/Berlin");
  setVal("genTz", c.timezone || "Europe/Berlin");
  try { data.savedCatMap = JSON.parse(c.category_map || "[]"); } catch (e) { data.savedCatMap = []; }
  if (data.state.dry_run !== null && data.state.dry_run !== undefined)
    setChk("dry", data.state.dry_run);
  if (data.state.dry_run !== null && data.state.dry_run !== undefined)
    setChk("genDry", data.state.dry_run);
  if (c.amount_strict !== undefined){
    setChk("strict", c.amount_strict);
    setChk("genStrict", c.amount_strict);
  }
  if (c.update_channel) setVal("selChan", c.update_channel);
  ["ppTok", "ebkTok", "spPass", "ffTok", "wtok"].forEach(id => {
    const el = document.getElementById(id);
    if (el) el.placeholder = t("tok_kept");
  });
  loadEbkLists(c);
}

async function loadEbkLists(c){
  // Konten/Kategorien still vom Server laden lassen (der nutzt bei leeren
  // Feldern die gespeicherten Werte aus der .env) und die gespeicherte
  // Auswahl wiederherstellen. Keine Statusmeldungen - der manuelle
  // Verbindungstest zeigt Fehler im Detail. Je Buchungsziel wird der
  // passende Pruef-Endpunkt aufgerufen.
  try {
    const tgt = ((c || {}).booking_target || "ebk");
    if (tgt !== "sparky"){
      const r = await api("/api/check/ebk", {url: "", token: ""});
      if (r.ok){
        data.accounts = r.accounts || [];
        data.categories = r.categories || [];
        fillSelect("acc", data.accounts, t("choose_acc"));
        fillSelect("defcat", data.categories, t("no_cat"));
        const acc = document.getElementById("acc");
        if (acc){
          if (c.account_id &&
              [...acc.options].some(o => o.value === c.account_id)){
            acc.value = c.account_id;
          } else if (r.default_account_id &&
                     [...acc.options].some(o => o.value === r.default_account_id)){
            acc.value = r.default_account_id;
          }
        }
        const defcat = document.getElementById("defcat");
        if (defcat){
          if (c.default_category){
            const cat = data.categories.find(x =>
              (x.bare || "").toLowerCase() ===
              String(c.default_category).toLowerCase());
            if (cat) defcat.value = cat.id;
          } else {
            const misc = data.categories.find(x =>
              (x.name || "").trim().toLowerCase() ===
              "verschiedenes > andere ausgaben");
            if (misc) defcat.value = misc.id;
          }
        }
        if (r.url) setVal("ebkUrl", r.url);
      }
    }
    if (tgt !== "ebk"){
      const r2 = await api("/api/check/sparky", {url: "", user: "", password: ""});
      if (r2.ok){
        data.accNames = {};
        (r2.accounts || []).forEach(a => {
          data.accNames[String(a.id)] = a.name || ""; });
        data.spAccounts = r2.accounts || [];
        data.spCategories = r2.categories || [];
        fillSelect("spAcc", data.spAccounts, t("choose_acc"));
        fillSelect("spDefcat", data.spCategories, t("no_cat"));
        const spAcc = document.getElementById("spAcc");
        if (spAcc && c.sparky_account_id &&
            [...spAcc.options].some(o => o.value === c.sparky_account_id)){
          spAcc.value = c.sparky_account_id;
        }
        const spDefcat = document.getElementById("spDefcat");
        if (spDefcat && c.sparky_default_category){
          const sc = data.spCategories.find(x =>
            (x.bare || "").toLowerCase() ===
            String(c.sparky_default_category).toLowerCase());
          if (sc) spDefcat.value = sc.id;
        }
        if (r2.url){ const el = document.getElementById("spUrl");
          if (el) el.value = r2.url; }
        if (c.sparky_user){ const u = document.getElementById("spUser");
          if (u) u.value = c.sparky_user; }
      }
    }
    if (["firefly", "all"].includes(tgt)){
      const r3 = await api("/api/check/firefly", {url: "", token: ""});
      if (r3.ok){
        data.ffAccounts = r3.accounts || [];
        data.ffCategories = r3.categories || [];
        fillSelect("ffAcc", data.ffAccounts, t("choose_acc"));
        fillSelect("ffDefcat", data.ffCategories, t("no_cat"));
        const ffAcc = document.getElementById("ffAcc");
        if (ffAcc && c.firefly_account_id &&
            [...ffAcc.options].some(o => o.value === c.firefly_account_id)){
          ffAcc.value = c.firefly_account_id;
        }
        const ffDefcat = document.getElementById("ffDefcat");
        if (ffDefcat && c.firefly_default_category){
          const fc = data.ffCategories.find(x =>
            (x.bare || "").toLowerCase() ===
            String(c.firefly_default_category).toLowerCase());
          if (fc) ffDefcat.value = fc.id;
        }
        if (r3.url) setVal("ffUrl", r3.url);
      }
    }
    updateSummary();
  } catch (e) { /* still leer - Verbindungstest zeigt Details */ }
}

// Hintergrund-Uhr: Ein offen stehender Tab bemerkt so automatische
// Updates - das Update-PopUp blendet sich ein, und bei neuer Version
// laedt die Seite sich neu. Normaltakt 15 s; antwortet der Server
// nicht (Neustart waehrend eines Updates), wird alle 3 s nachgeprueft
// - der Reload und das PopUp kommen damit direkt nach dem Neustart.
// Bewusst ohne api()-Helfer: bei abgelaufener Session soll der Poll
// nicht ins Login springen und laufende Eingaben zerstoeren. Die
// Versionspruefung laeuft notfalls ueber den oeffentlichen Status-
// Endpunkt - auch ohne gueltige Session (Update-Neustart, TTL) bemerkt
// der Tab so den Versionswechsel und laedt sich genau einmal neu.
async function plBgPoll(){
  setTimeout(plBgPoll, await plBgPollOnce());
}
async function plBgPollOnce(){
  let alive = false;
  if (data.logged){
    try {
      const res = await fetch("/api/state");
      if (res.status === 200){
        alive = true;
        const st = await res.json();
        const un = st.update_notice;
        if (un && un.to &&
            document.getElementById("noteModal").classList.contains("hidden")){
          try { showUpdateNotice(un); } catch (e) { /* nie den Poll werfen */ }
        }
        if (st.version && PAGE_VERSION === st.version) return 15000;
        if (st.version && PAGE_VERSION !== st.version &&
            !sessionStorage.getItem("pl_reloaded_for_version")){
          sessionStorage.setItem("pl_reloaded_for_version", "1");
          location.reload();
          return 3000;
        }
      }
    } catch (e) { /* Server nicht erreichbar: evtl. laeuft ein Update */ }
  }
  try {
    const res2 = await fetch("/api/updatestatus");
    if (res2.status === 200){
      alive = true;
      const r2 = await res2.json();
      if (r2.version && PAGE_VERSION !== r2.version &&
          !sessionStorage.getItem("pl_reloaded_for_version")){
        sessionStorage.setItem("pl_reloaded_for_version", "1");
        location.reload();
        return 3000;
      }
      if (r2.version && PAGE_VERSION === r2.version)
        sessionStorage.removeItem("pl_reloaded_for_version");
    }
  } catch (e) { /* Server startet gerade neu */ }
  return alive ? 15000 : 3000;
}
plBgPoll();
init();
</script>
</body>
</html>
"""


RESET_PAGE = r"""<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>PaperLedger</title>
<style>
 body{font-family:system-ui,"Segoe UI",sans-serif;background:#111418;color:#eee;margin:0}
 .card{max-width:430px;margin:60px auto;background:#1a1e24;border:1px solid #2a2f36;border-radius:10px;padding:24px}
 input{width:100%;box-sizing:border-box;padding:9px;margin:6px 0 14px;background:#111418;border:1px solid #2a2f36;border-radius:6px;color:#eee}
 button{padding:10px 16px;border:0;border-radius:6px;background:#2f6fed;color:#fff;cursor:pointer}
 .msg{margin-top:14px;padding:10px;border-radius:6px;display:none}
 .err{background:#3d0f0f;border:1px solid #b91c1c}
 .ok{background:#0f2d16;border:1px solid #22c55e}
 a{color:#7aa2f7}
 .hint{color:#9aa3ad;font-size:.9em;margin-top:14px}
</style>
</head>
<body>
<div class="card">
<h2 id="h"></h2>
<div id="intro" class="hint" style="margin-top:0"></div>
<form id="f">
<label id="l1"></label>
<input type="password" id="p1" autocomplete="new-password">
<label id="l2"></label>
<input type="password" id="p2" autocomplete="new-password">
<button type="submit" id="go"></button>
</form>
<div id="out" class="msg"></div>
</div>
<script>
"use strict";
const T = {
 en: {h: "New password",
      intro: "Set a new password for the PaperLedger setup page.",
      l1: "New password (min. 8 characters)", l2: "Repeat password",
      go: "Save password",
      ok: "Password changed. You can log in now.",
      to_login: "To the login page",
      err_token: "Invalid or expired reset link."},
 de: {h: "Neues Passwort",
      intro: "Lege ein neues Passwort f\u00fcr die PaperLedger-Einrichtungsseite fest.",
      l1: "Neues Passwort (min. 8 Zeichen)", l2: "Passwort wiederholen",
      go: "Passwort speichern",
      ok: "Passwort ge\u00e4ndert. Du kannst dich jetzt anmelden.",
      to_login: "Zur Anmeldeseite",
      err_token: "Ung\u00fcltiger oder abgelaufener Reset-Link."}
};
const L = (navigator.language || "en").toLowerCase().indexOf("de") === 0 ? "de" : "en";
const t = k => T[L][k];
[["h","h"],["intro","intro"],["l1","l1"],["l2","l2"],["go","go"]]
  .forEach(p => { document.getElementById(p[0]).textContent = t(p[1]); });
const TOK = __TOKEN__;
document.getElementById("f").onsubmit = async function(ev){
  ev.preventDefault();
  const b = document.getElementById("go");
  if (b.disabled) return false;
  b.disabled = true;
  const out = document.getElementById("out");
  try {
    const res = await fetch("/api/pwreset", {method: "POST",
      headers: {"Content-Type": "application/json"},
      body: JSON.stringify({token: TOK,
                            password: document.getElementById("p1").value,
                            password2: document.getElementById("p2").value})});
    const j = await res.json();
    out.style.display = "block";
    if (res.status === 200) {
      out.className = "msg ok";
      out.textContent = t("ok");
      const a = document.createElement("a");
      a.href = "/";
      a.textContent = t("to_login");
      out.appendChild(document.createElement("br"));
      out.appendChild(a);
    } else {
      out.className = "msg err";
      out.textContent = j.error || t("err_token");
      b.disabled = false;
    }
  } catch (e) { b.disabled = false; out.style.display = "block";
               out.className = "msg err"; out.textContent = String(e); }
  return false;
};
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
        """Liefert die Account-E-Mail der Session (oder None)."""
        tok = self._session_token()
        return session_valid(tok) if tok else None

    def _session_account(self):
        email = self._authed()
        return find_account(email) if email else None

    def _perm(self, area):
        a = self._session_account()
        return bool(a and (a.get("perms") or {}).get(area))

    def _body(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
            return json.loads(self.rfile.read(length).decode("utf-8", "replace") or "{}")
        except Exception:
            return {}

    def do_GET(self):
        if self.path == "/" or self.path.startswith("/index"):
            # __PL_CHANNEL__: Kanal dieser Instanz - Nightly-Instanzen zeigen
            # im Banner oben NIGHTLY statt BETA (siehe applyBanner in PAGE).
            body = PAGE.replace("__PL_VERSION__", app_version()).replace(
                "__PL_CHANNEL__", current_channel()).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            # no-store: der Browser darf die Seite NIEMALS cachen - nach
            # einem Update zeigt er sonst die alte Version mit alten
            # Texten/Fehlern, bis ein hartes Neuladen erfolgt.
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
        elif self.path.startswith("/reset"):
            # public: password reset page. The token is embedded as a
            # JSON string - json.dumps() defuses quotes and backslashes,
            # but NOT '<' and '/': a token containing '</script>' would
            # break out of the script block (reflected XSS). The unicode
            # escapes close that gap without changing the value.
            token = urllib.parse.parse_qs(
                urllib.parse.urlsplit(self.path).query).get("token", [""])[0]
            tok_js = json.dumps(token) \
                .replace("<", "\\u003c").replace(">", "\\u003e") \
                .replace("&", "\\u0026")
            body = RESET_PAGE.replace("__TOKEN__", tok_js).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/api/authmode":
            # public: tells the page whether to show the first-run account
            # creation or the login form (and whether ANY account uses 2FA)
            accts = load_accounts()
            self._json(200, {"account": bool(accts),
                             "totp": any(a.get("totp_secret") for a in accts)})
        elif self.path == "/api/updatestatus":
            # public BY DESIGN: during an update the setup server restarts,
            # which discards every login session - the page must still be
            # able to follow the update run. The journal of the transient
            # update unit contains no secrets (file names, versions, timing).
            self._json(200, do_updatestatus())
        elif self.path == "/api/state":
            if not self._authed():
                self._json(401, {"error": "not logged in"})
                return
            me = self._session_account() or {}
            configured = os.path.exists(ENV_PATH)
            # Update-Hinweis: der update-Befehl schreibt nach jedem
            # erfolgreichen Lauf eine Marker-Datei; die Seite zeigt
            # daraus ein PopUp mit Changelog und loescht sie beim Wegklicken.
            update_notice = None
            try:
                with open(os.path.join(APP_DIR, "update-notice"),
                          "r", encoding="utf-8") as fh:
                    vals = dict(line.split("=", 1)
                                for line in fh.read().splitlines() if "=" in line)
                update_notice = {"from": vals.get("from", ""),
                                 "to": vals.get("to", ""),
                                 "date": vals.get("date", ""),
                                 "channel": vals.get("channel", "")}
            except OSError:
                pass
            if update_notice is None:
                # Fallback: der Marker wird vom update-Kommando geschrieben,
                # das gerade laeuft - das erste Update nach der Einfuehrung
                # des Markers lief noch mit dem alten Kommando und schreibt
                # ihn nicht. Die Seite erkennt einen Versionswechsel daher
                # zusaetzlich selbst: zuletzt gesehene Version gegen die
                # installierte. Beim allerersten Besuch nur still vermerken
                # (kein PopUp ohne echten Wechsel).
                try:
                    with open(LAST_SEEN_PATH, "r", encoding="utf-8") as fh:
                        last_seen = fh.read().strip()
                except OSError:
                    last_seen = ""
                cur = app_version()
                if not last_seen:
                    # Erstbesuch. Falls ein Update-Backup einer AELTEREN
                    # Version existiert, hat der Wechsel stattgefunden,
                    # bevor diese Seite zum ersten Mal eine Version
                    # gesehen hat (alte update-Kommandos schreiben keinen
                    # Marker - die stille Initialisierung darf den Wechsel
                    # nicht verschlucken). Rollbacks (Backup NEUER als
                    # installiert) und frische Installationen (kein
                    # Backup) bleiben still.
                    prev = newest_update_backup_version()
                    ka, kb = version_key(prev), version_key(cur)
                    if prev and ka and kb and ka < kb:
                        last_seen = prev
                    else:
                        try:
                            with open(LAST_SEEN_PATH, "w",
                                      encoding="utf-8") as fh:
                                fh.write(cur + "\n")
                        except OSError:
                            pass
                if last_seen and last_seen != cur and cur != "0.0.0":
                    try:
                        stamp = time.strftime(
                            "%Y-%m-%d %H:%M:%S",
                            time.localtime(os.path.getmtime(
                                os.path.join(
                                    os.path.dirname(
                                        os.path.abspath(__file__)),
                                    "VERSION"))))
                    except OSError:
                        stamp = time.strftime("%Y-%m-%d %H:%M:%S")
                    update_notice = {"from": last_seen, "to": cur,
                                     "date": stamp,
                                     "channel": current_channel()}
                    LOG("Update notice synthesized (%s -> %s)"
                        % (last_seen, cur))
            config = None
            if configured and (me.get("perms") or {}).get("services"):
                # Non-secret values for re-filling the form after a page
                # reload. Tokens deliberately NOT included.
                config = {
                    "paperless_url": env_read("PAPERLESS_URL"),
                    "use_paperless": (env_read("PAPERLESS_ENABLED") or "true")
                                     .strip().lower() not in ("0", "false", "no", "off"),
                    "ebk_url": env_read("EBK_URL"),
                    "account_id": env_read("EBK_ACCOUNT_ID"),
                    "sparky_account_id": env_read("SPARKY_ACCOUNT_ID"),
                    "booking_target": env_read("BOOKING_TARGET") or "ebk",
                    "active_targets": env_read("ACTIVE_TARGETS") or "",
                    "sparky_url": env_read("SPARKY_URL") or "",
                    "sparky_user": env_read("SPARKY_USER") or "",
                    "sparky_account_name": env_read("SPARKY_ACCOUNT_NAME") or "",
                    "sparky_default_category": env_read("SPARKY_DEFAULT_CATEGORY") or "",
                    "sparky_account_id": env_read("SPARKY_ACCOUNT_ID") or "",
                    "firefly_url": env_read("FIREFLY_URL") or "",
                    "firefly_account_id": env_read("FIREFLY_ACCOUNT_ID") or "",
                    "firefly_default_category": env_read("FIREFLY_DEFAULT_CATEGORY") or "",
                    "default_category": env_read("EBK_DEFAULT_CATEGORY"),
                    "category_map": env_read("CATEGORY_MAP") or "[]",
                    "tag_name": tag_name_read(),
                    "required_document_type": env_read("REQUIRED_DOCUMENT_TYPE") or "",
                    "timezone": env_read("EBK_TIMEZONE") or "Europe/Berlin",
                    "amount_strict": (env_read("AMOUNT_STRICT") or "true").lower() != "false",
                    "max_booking_eur": (env_read("MAX_BOOKING_EUR") or "0").strip() or "0",
                    "ebk_attachments": (env_read("EBK_ATTACHMENTS") or "false").lower()
                    in ("1", "true", "yes", "on"),
                    "update_channel": current_channel(),
                    "auto_update": (env_read("AUTO_UPDATE") or "false").lower() in ("1", "true", "yes", "on"),
                    "auto_update_freq": env_read("AUTO_UPDATE_FREQ") or "daily",
                    "auto_update_time": env_read("AUTO_UPDATE_TIME") or "04:30",
                    "auto_update_nightly": (env_read("AUTO_UPDATE_NIGHTLY") or "false").lower() in ("1", "true", "yes", "on"),
                }
            self._json(200, {"configured": configured,
                             "version": app_version(),
                             "bridge_running": service_active(BRIDGE_SERVICE),
                             "paperless_enabled": (env_read("PAPERLESS_ENABLED") or "true")
                                                   .strip().lower()
                                                   not in ("0", "false", "no", "off"),
                             "mailimport_enabled": (env_read("MAILIMPORT_ENABLED")
                                                    or "false").lower()
                             in ("1", "true", "yes", "on"),
                             "dry_run": (env_read("DRY_RUN") or "true").lower() != "false"
                                        if configured else None,
                             "token_expiry": token_expiry_info(),
                             "config": config,
                             "email": me.get("email", ""),
                             "perms": me.get("perms") or {},
                             "update_notice": update_notice,
                             "webhook_url": "http://%s:%d/webhook/paperless"
                                            % (container_ip(), BRIDGE_PORT)})
        elif self.path == "/api/mailconfig":
            if not self._authed():
                self._json(401, {"error": "not logged in"})
                return
            if not self._perm("mail"):
                self._json(403, {"error": "no permission for the mail account"})
                return
            self._json(200, do_mailconfig_get())
        elif self.path == "/api/mailimport":
            if not self._authed():
                self._json(401, {"error": "not logged in"})
                return
            if not self._perm("mailimport"):
                self._json(403, {"error": "no permission for the mail import"})
                return
            self._json(200, mailimport_rules())
        elif self.path == "/api/stats":
            if not self._authed():
                self._json(401, {"error": "not logged in"})
                return
            if not self._perm("log"):
                self._json(403, {"error": "no permission for the log"})
                return
            self._json(200, do_stats())
        elif self.path == "/api/history":
            if not self._authed():
                self._json(401, {"error": "not logged in"})
                return
            if not self._perm("log"):
                self._json(403, {"error": "no permission for the log"})
                return
            self._json(200, do_history())
        elif self.path == "/api/backup":
            if not self._authed():
                self._json(401, {"error": "not logged in"})
                return
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, {"backups": _backup_list()})
        elif self.path == "/api/totpstate":
            if not self._authed():
                self._json(401, {"error": "not logged in"})
                return
            a = self._session_account()
            self._json(200, {"enabled": bool(a and a.get("totp_secret")),
                             "backup_left": len((a or {}).get("backup_codes") or [])})
        elif self.path == "/api/accounts":
            # Accountverwaltung: Liste (nur mit dem Recht 'accounts')
            if not self._authed():
                self._json(401, {"error": "not logged in"})
                return
            if not self._perm("accounts"):
                self._json(403, {"error": "no permission for the account management"})
                return
            me = self._session_account() or {}
            self._json(200, {"accounts": [
                {"email": a.get("email", ""),
                 "perms": a.get("perms") or {},
                 "totp": bool(a.get("totp_secret")),
                 "self": a.get("email") == me.get("email")}
                for a in load_accounts()]})
        else:
            self._json(404, {"error": "not found"})

    def do_POST(self):
        # Sicherheitsnetz: Jede unbehandelte Exception in einem Endpoint
        # wird als JSON-Fehler mit Traceback zurueckgegeben statt die
        # Verbindung still zu schliessen (der Browser sieht sonst nur
        # 'NetworkError', der Fehler ist im Journal kaum zuzuordnen).
        try:
            self._do_post_inner()
        except Exception:
            import traceback as _tb
            _tb_str = _tb.format_exc()
            try:
                LOG("UNBEHANDELTER FEHLER in %s: %s"
                    % (self.path, _tb_str))
            except Exception:
                pass
            try:
                self._json(500, {"error": "Internal error: %s"
                                 % _tb_str.strip()[-1500:]})
            except Exception:
                pass

    def _do_post_inner(self):
        if self.path == "/api/firstuser":
            # first run: create the login account; only possible while no
            # account exists (fail-closed afterwards). The first account
            # gets ALL permissions.
            if load_accounts():
                self._json(409, {"error": "An account already exists."})
                return
            payload = self._body()
            email = norm_email(payload.get("email", ""))
            password = payload.get("password", "")
            if not re.match(r"^[^@\s]+@[^@\s]+\.[^@\s]+$", email):
                self._json(400, {"error": "Please enter a valid e-mail address."})
                return
            if len(password) < 8:
                self._json(400, {"error": "Password too short (min. 8 characters)."})
                return
            if password != payload.get("password2", ""):
                self._json(400, {"error": "Passwords do not match."})
                return
            write_auth(email, password)
            LOG("Setup login account created (first run): %s" % email)
            tok = create_session(email)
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
            return
        if self.path == "/api/login":
            ip = self.client_address[0]
            left = fail_lockout_left(ip)
            if left:
                self._json(429, {"error": "Too many failed attempts. "
                                          "Try again in %d seconds." % left})
                return
            payload = self._body()
            acct, backup_used = check_login(payload.get("email", ""),
                                            payload.get("password", ""),
                                            payload.get("totp", ""))
            if acct:
                fail_reset(ip)
                tok = create_session(acct["email"])
                body = json.dumps({"ok": True, "backup_used": backup_used,
                                   "backup_left": len(acct.get("backup_codes") or [])}).encode("utf-8")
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
        if self.path == "/api/pwreset-request":
            # public BY DESIGN (the login is lost, after all): asks for a
            # reset link by mail. Throttled per IP; the answer is always
            # ok so the endpoint cannot be used to enumerate accounts.
            ip = self.client_address[0]
            if reset_throttled(ip):
                self._json(429, {"error": "Too many reset requests. Try again later."})
                return
            payload = self._body()
            email = norm_email(payload.get("email", ""))
            a = find_account(email)
            if a and hmac.compare_digest(email, a["email"]):
                cfg = mail_config()
                if cfg["smtp_host"]:
                    tok = pwreset_token_create(email)
                    scheme = "https" if TLS_ON else "http"
                    link = "%s://%s:%d/reset?token=%s" % (
                        scheme, container_ip(), RESOLVED_PORT or SETUP_PORT, tok)
                    body = ("Hello,\n\n"
                            "a new password was requested for the PaperLedger "
                            "setup page.\n"
                            "Open the following link within 30 minutes to set it:\n\n"
                            "%s\n\n"
                            "The request came from IP address %s.\n"
                            "If you did not request this, you can ignore this mail.\n"
                            % (link, ip))
                    try:
                        smtp_send(cfg, email, "PaperLedger: password reset", body)
                        LOG("Password reset mail sent to the stored login address")
                    except Exception as exc:
                        LOG("Password reset mail could not be sent: %s" % exc)
            self._json(200, {"ok": True})
            return
        if self.path == "/api/pwreset":
            # public: set a new password with a valid single-use token
            payload = self._body()
            rec = pwreset_token_pop(payload.get("token", ""))
            if not rec:
                self._json(400, {"error": "Invalid or expired reset link."})
                return
            password = payload.get("password", "")
            if len(password) < 8:
                self._json(400, {"error": "Password too short (min. 8 characters)."})
                return
            if password != payload.get("password2", ""):
                self._json(400, {"error": "Passwords do not match."})
                return
            write_auth(rec[0], password)
            with SESSIONS_LOCK:
                SESSIONS.clear()
                # Auch die PERSISTIERTEN Sessions loeschen: sonst laedt
                # ein Dienst-Neustart die alten Tokens aus der
                # sessions.json zurueck, und eine zurueckgesetzte
                # Anmeldung lebt weiter (CWE-613).
                sessions_save_locked()
            LOG("Password reset completed - all sessions invalidated")
            self._json(200, {"ok": True})
            return
        if not self._authed():
            self._json(401, {"error": "not logged in"})
            return
        payload = self._body()
        if self.path == "/api/scan":
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            subnet = payload.get("subnet") or (container_ip().rsplit(".", 1)[0] + ".0/24")
            self._json(200, do_scan(subnet))
        elif self.path == "/api/check/paperless":
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, do_check_paperless(payload.get("url", ""), payload.get("token", "")))
        elif self.path == "/api/correspondents":
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, do_correspondents(payload.get("url", ""), payload.get("token", "")))
        elif self.path == "/api/check/ebk":
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, do_check_ebk(payload.get("url", ""), payload.get("token", "")))
        elif self.path == "/api/check/sparky":
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, do_check_sparky(payload.get("url", ""),
                                            payload.get("user", ""),
                                            payload.get("password", "")))
        elif self.path == "/api/check/firefly":
            # Gleiches Rechte-Gate wie die Paperless-/EBK-/Sparky-Checks:
            # ein Test-Endpoint mit URL-/Token-Parametern gehoert hinter
            # die Dienste-Berechtigung, sonst kann JEDE angemeldete
            # Sitzung beliebige URLs ansteuern lassen.
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, do_check_firefly(payload.get("url", ""),
                                             payload.get("token", "")))
        elif self.path == "/api/save":
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, do_save(payload))
        elif self.path == "/api/test":
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, do_test(bool(payload.get("keep"))))
        elif self.path == "/api/reveal":
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, {"token": env_read("WEBHOOK_TOKEN")})
        elif self.path == "/api/finish":
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, do_finish())
        elif self.path == "/api/channel":
            # Update-Kanal (main/nightly) ohne komplettes Speichern aendern.
            # Ohne .env (nach Reset / vor der Ersteinrichtung) landet der
            # Kanal in der Datei 'update-channel' - sie ueberlebt den Reset,
            # damit auch das Konsolen-Update im unkonfigurierten Zustand
            # den richtigen Zweig zieht statt still auf main zu fallen.
            if not self._perm("updates"):
                self._json(403, {"error": "no permission for updates"})
                return
            ch = payload.get("channel", "")
            if ch not in ("main", "nightly"):
                self._json(400, {"error": "channel must be 'main' or 'nightly'"})
                return
            ch_file = os.path.join(APP_DIR, "update-channel")
            try:
                with open(ch_file, "w", encoding="utf-8") as fh:
                    fh.write(ch + "\n")
                os.chmod(ch_file, 0o600)
            except OSError as exc:
                LOG("Could not write update-channel: %s" % exc)
                self._json(500, {"error": "could not save the update channel"})
                return
            if not os.path.exists(ENV_PATH):
                LOG("Update channel set to '%s' (setup file - no .env yet)" % ch)
                self._json(200, {"ok": True, "channel": ch})
            elif env_update("UPDATE_CHANNEL", ch):
                LOG("Update channel set to '%s'" % ch)
                self._json(200, {"ok": True, "channel": ch})
            else:
                self._json(500, {"error": "could not write the .env"})
        elif self.path == "/api/autoupdate":
            # Auto-Update: Schalter + Frequenz + Uhrzeit + Nightly-Freigabe.
            # Der systemd-Timer ruft 'update --auto' auf, der Guard im
            # update-Befehl entscheidet anhand dieser .env-Zeilen.
            if not self._perm("updates"):
                self._json(403, {"error": "no permission for updates"})
                return
            enabled = bool(payload.get("enabled"))
            freq = str(payload.get("freq") or "daily").strip().lower()
            if freq not in ("daily", "weekly", "monthly"):
                self._json(400, {"error": "freq must be daily, weekly or monthly"})
                return
            raw_time = str(payload.get("time") or "04:30").strip()
            # Trennzeichen : . , - und die schreibfaule Form ohne
            # Trennzeichen (1500) sind erlaubt; normalisiert wird immer
            # zu HH:MM, damit der Nutzer nicht formatieren muss.
            m = re.match(r"^(\d{1,2})[:.,](\d{2})$", raw_time) or \
                re.match(r"^(\d{1,2})(\d{2})$", raw_time)
            if not m or not (0 <= int(m.group(1)) <= 23) or not (0 <= int(m.group(2)) <= 59):
                self._json(400, {"error": "time must be HH:MM (e.g. 04:30; "
                                         "1500 and 15.00 work as well)"})
                return
            au_time = "%02d:%s" % (int(m.group(1)), m.group(2))
            nightly = bool(payload.get("nightly"))
            if not os.path.exists(ENV_PATH):
                self._json(409, {"error": "not configured yet - saved with the main configuration"})
                return
            ok = env_update("AUTO_UPDATE", "true" if enabled else "false") and \
                env_update("AUTO_UPDATE_FREQ", freq) and \
                env_update("AUTO_UPDATE_TIME", au_time) and \
                env_update("AUTO_UPDATE_NIGHTLY", "true" if nightly else "false")
            if not ok:
                self._json(500, {"error": "could not write the .env"})
                return
            LOG("Auto-update %s (freq=%s, time=%s, nightly=%s)"
                % ("enabled" if enabled else "disabled", freq, au_time, nightly))
            timer_ok = ensure_autoupdate_timer(freq, au_time) if enabled else None
            # Anzeige in der Zeitzone des Nutzers: der Timer feuert dank
            # Zeitzonen-Suffix korrekt lokal - die fruehere UTC-Anzeige
            # (systemctl-Formatierung) war nur verwirrend
            au_zone = (env_read("EBK_TIMEZONE") or "").strip()
            if au_zone:
                try:
                    from zoneinfo import ZoneInfo
                    ZoneInfo(au_zone)
                except Exception:
                    au_zone = ""
            next_run = autoupdate_next_run(freq, au_time, au_zone) \
                if enabled else None
            self._json(200, {"ok": True, "enabled": enabled, "freq": freq,
                             "time": au_time, "nightly": nightly,
                             "timer_ok": timer_ok, "next_run": next_run,
                             "zone": au_zone or None,
                             "server_now": time.strftime("%Y-%m-%d %H:%M:%S"),
                             "server_tz": (time.tzname or [""])[0]})
        elif self.path == "/api/updatecheck":
            # lang waehlt die Changelog-Sprache (CHANGELOG_DE.md / CHANGELOG.md)
            if not self._perm("updates"):
                self._json(403, {"error": "no permission for updates"})
                return
            self._json(200, do_updatecheck(payload.get("lang", "en")))
        elif self.path == "/api/updatestart":
            # Update als transiente Unit starten (siehe do_updatestart)
            if not self._perm("updates"):
                self._json(403, {"error": "no permission for updates"})
                return
            self._json(200, do_updatestart(bool(payload.get("nightly"))))
        elif self.path == "/api/switchmain":
            # Kanal auf Main stellen und EINMALIG ein Downgrade freigeben;
            # der update-Befehl entfernt die Freigabe nach dem Lauf selbst.
            if not self._perm("updates"):
                self._json(403, {"error": "no permission for updates"})
                return
            if not os.path.exists(ENV_PATH):
                self._json(409, {"error": "not configured yet"})
            elif env_update("UPDATE_CHANNEL", "main") and \
                    env_update("UPDATE_ALLOW_DOWNGRADE", "true"):
                LOG("Update channel set to 'main' (one-time downgrade allowed)")
                self._json(200, {"ok": True})
            else:
                self._json(500, {"error": "could not write the .env"})
        elif self.path == "/api/mailconfig":
            if not self._perm("mail"):
                self._json(403, {"error": "no permission for the mail account"})
                return
            self._json(200, do_mailconfig_post(payload))
        elif self.path == "/api/mailtest":
            if not self._perm("mail"):
                self._json(403, {"error": "no permission for the mail account"})
                return
            self._json(200, do_mailtest((self._session_account() or {}).get("email", "")))
        elif self.path == "/api/digesttest":
            # Info-Mail sofort senden (Test-Button, Nightly) - ohne den
            # Zeitstempel der letzten Mail zu veraendern. Der Request
            # fuehrt den aktuellen Stand der Baustein-Checkboxen mit.
            if not self._perm("mail"):
                self._json(403, {"error": "no permission for the mail account"})
                return
            self._json(200, do_digesttest(payload))
        elif self.path == "/api/mailimport":
            if not self._perm("mailimport"):
                self._json(403, {"error": "no permission for the mail import"})
                return
            r = do_mailimport_save(payload)
            self._json(200 if r.get("ok") else 400, r)
        elif self.path == "/api/mailimporttest":
            if not self._perm("mailimport"):
                self._json(403, {"error": "no permission for the mail import"})
                return
            if payload.get("force"):
                # Nightly-Test-Button: ALLE Mails erneut, echte Buchung
                self._json(200, do_mailimport_force())
            else:
                self._json(200, do_mailimport_test())
        elif self.path == "/api/totpstart":
            # generate a secret that is NOT yet active; it becomes active
            # only after a successful /api/totpverify. Bound to the session.
            a = self._session_account()
            if not a:
                self._json(401, {"error": "not logged in"})
                return
            if a.get("totp_secret"):
                self._json(409, {"error": "2FA is already enabled"})
                return
            secret = totp_generate_secret()
            tok = self._session_token()
            with TOTP_PENDING_LOCK:
                now = time.time()
                for k in [k for k, v in TOTP_PENDING.items() if v[1] < now]:
                    del TOTP_PENDING[k]
                TOTP_PENDING[tok] = [secret, now + TOTP_PENDING_TTL]
            uri = totp_uri(secret, a["email"])
            self._json(200, {"secret": secret, "uri": uri, "qr": qr_svg(uri)})
        elif self.path == "/api/totpverify":
            # activate 2FA (pending start) or - with mode="disable" -
            # disable it; both need a valid current code. Gleiche
            # Fehler-Bremse wie der Login: MAX_FAILS falsche Codes
            # sperren den Endpunkt fuer diesen Account.
            a = self._session_account()
            if not a:
                self._json(401, {"error": "not logged in"})
                return
            left = totp_fail_left(a["email"])
            if left:
                self._json(429, {"error": "Too many wrong codes. "
                                          "Try again in %d seconds." % left})
                return
            code = str(payload.get("code", "")).strip()
            if payload.get("mode") == "disable":
                if not a.get("totp_secret"):
                    self._json(409, {"error": "2FA is not enabled"})
                    return
                # Authenticator-Code ODER Backup-Code (wird dabei verbraucht)
                if not totp_ok(a["totp_secret"], code) and not backup_code_use(a, code):
                    totp_fail_register(a["email"])
                    self._json(400, {"error": "code wrong or expired"})
                    return
                totp_fail_reset(a["email"])
                del a["totp_secret"]
                a.pop("backup_codes", None)
                account_save(a)
                LOG("2FA disabled from the setup page (%s)" % a["email"])
                self._json(200, {"enabled": False})
                return
            tok = self._session_token()
            with TOTP_PENDING_LOCK:
                rec = TOTP_PENDING.get(tok)
            if not rec or rec[1] < time.time():
                self._json(400, {"error": "no 2FA activation started (or expired)"})
                return
            if not totp_ok(rec[0], code):
                totp_fail_register(a["email"])
                self._json(400, {"error": "code wrong or expired"})
                return
            totp_fail_reset(a["email"])
            a["totp_secret"] = rec[0]
            codes = backup_codes_generate()
            a["backup_codes"] = [backup_code_hash(backup_code_norm(c))
                                for c in codes]
            account_save(a)
            with TOTP_PENDING_LOCK:
                TOTP_PENDING.pop(tok, None)
            LOG("2FA enabled for the login account (%s)" % a["email"])
            self._json(200, {"enabled": True, "backup_codes": codes})
        elif self.path == "/api/accountself":
            # Selbstverwaltung: eigenes Passwort und/oder eigene E-Mail
            # aendern - verlangt das aktuelle Passwort.
            a = self._session_account()
            if not a:
                self._json(401, {"error": "not logged in"})
                return
            old = payload.get("old", "")
            calc = hash_password(old, a["salt"], int(a.get("iterations") or PBKDF2_ITERATIONS))
            if not hmac.compare_digest(calc, a["hash"]):
                self._json(400, {"error": "current password is wrong"})
                return
            newpass = payload.get("new") or ""
            newemail = norm_email(payload.get("email") or a["email"])
            if newpass and len(newpass) < 8:
                self._json(400, {"error": "New password too short (min. 8 characters)."})
                return
            if newemail != a["email"]:
                if not re.match(r"^[^@\s]+@[^@\s]+\.[^@\s]+$", newemail):
                    self._json(400, {"error": "Please enter a valid e-mail address."})
                    return
                if find_account(newemail):
                    self._json(400, {"error": "An account with this e-mail already exists."})
                    return
            old_email = a["email"]
            if newpass:
                a["salt"] = secrets.token_hex(16)
                a["hash"] = hash_password(newpass, a["salt"])
                a["iterations"] = PBKDF2_ITERATIONS
            if newemail != a["email"]:
                accounts = [x for x in load_accounts() if x.get("email") != old_email]
                a["email"] = newemail
                accounts.append(a)
                save_accounts(accounts)
                sessions_rename(old_email, newemail)
                drop_sessions_of(newemail, keep=self._session_token())
                LOG("Login e-mail changed from '%s' to '%s'" % (old_email, newemail))
            else:
                account_save(a)
                if newpass:
                    drop_sessions_of(a["email"], keep=self._session_token())
                    LOG("Password changed from the setup page (%s)" % a["email"])
            self._json(200, {"ok": True, "email": a["email"]})
        elif self.path == "/api/accounts":
            # Account anlegen (nur mit dem Recht 'accounts')
            if not self._perm("accounts"):
                self._json(403, {"error": "no permission for the account management"})
                return
            email = norm_email(payload.get("email", ""))
            password = payload.get("password", "")
            if not re.match(r"^[^@\s]+@[^@\s]+\.[^@\s]+$", email):
                self._json(400, {"error": "Please enter a valid e-mail address."})
                return
            if len(password) < 8:
                self._json(400, {"error": "Password too short (min. 8 characters)."})
                return
            if find_account(email):
                self._json(400, {"error": "An account with this e-mail already exists."})
                return
            given = payload.get("perms") or {}
            perms = {p: bool(given.get(p)) for p in PERM_AREAS}
            salt = secrets.token_hex(16)
            account_save({"email": email, "salt": salt,
                          "hash": hash_password(password, salt),
                          "iterations": PBKDF2_ITERATIONS, "perms": perms})
            LOG("Account '%s' created from the setup page" % email)
            self._json(200, {"ok": True})
        elif self.path == "/api/accountmod":
            # Rechte eines Accounts aendern (nur mit dem Recht 'accounts')
            if not self._perm("accounts"):
                self._json(403, {"error": "no permission for the account management"})
                return
            target = find_account(payload.get("email", ""))
            if not target:
                self._json(400, {"error": "Unknown account."})
                return
            given = payload.get("perms") or {}
            perms = {p: bool(given.get(p)) for p in PERM_AREAS}
            me = self._session_account() or {}
            if target["email"] == me.get("email") and not perms.get("accounts"):
                self._json(400, {"error": "You cannot revoke your own "
                                          "account management right."})
                return
            target["perms"] = perms
            account_save(target)
            LOG("Permissions of '%s' changed from the setup page" % target["email"])
            self._json(200, {"ok": True})
        elif self.path == "/api/accountdel":
            # Account loeschen (nur mit dem Recht 'accounts')
            if not self._perm("accounts"):
                self._json(403, {"error": "no permission for the account management"})
                return
            target_email = norm_email(payload.get("email", ""))
            me = self._session_account() or {}
            if target_email == me.get("email"):
                self._json(400, {"error": "You cannot delete your own account."})
                return
            accounts = load_accounts()
            if len(accounts) <= 1:
                self._json(400, {"error": "The last account cannot be deleted."})
                return
            if not any(x.get("email") == target_email for x in accounts):
                self._json(400, {"error": "Unknown account."})
                return
            save_accounts([x for x in accounts if x.get("email") != target_email])
            drop_sessions_of(target_email)
            LOG("Account '%s' deleted from the setup page" % target_email)
            self._json(200, {"ok": True})
        elif self.path == "/api/log":
            if not self._perm("log"):
                self._json(403, {"error": "no permission for the log"})
                return
            self._json(200, do_log())
        elif self.path == "/api/logexport":
            # Protokoll als anonymisierte Textdatei (Bugfixing/Support)
            if not self._perm("log"):
                self._json(403, {"error": "no permission for the log"})
                return
            self._json(200, do_logexport())
        elif self.path == "/api/backup":
            # Backup anlegen / wiederherstellen / umbenennen / loeschen
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, do_backup(payload))
        elif self.path == "/api/reset":
            # Komplette Dienst-Konfiguration loeschen und zur
            # Ersteinrichtung zurueckkehren (Accounts bleiben)
            if not self._perm("services"):
                self._json(403, {"error": "no permission for the service configuration"})
                return
            self._json(200, do_reset(payload))
        elif self.path == "/api/updatenotice":
            # Update-PopUp weggeklickt -> Marker-Datei loeschen und die
            # Fallback-Erkennung quittieren (sonst erscheint das PopUp
            # beim naechsten Laden wieder). Wie alle Update-Aktionen
            # hinter der updates-Berechtigung - sonst klickt jedes
            # Konto das PopUp fuer alle anderen weg.
            if not self._perm("updates"):
                self._json(403, {"error": "no permission for updates"})
                return
            try:
                os.remove(os.path.join(APP_DIR, "update-notice"))
                LOG("Update notice dismissed")
            except OSError:
                pass
            try:
                with open(LAST_SEEN_PATH, "w", encoding="utf-8") as fh:
                    fh.write(app_version() + "\n")
            except OSError:
                pass
            self._json(200, {"ok": True})
        else:
            self._json(404, {"error": "not found"})


def main():
    if "--set-login" in sys.argv:
        sys.exit(cmd_set_login())
    if "--reset-login" in sys.argv:
        sys.exit(cmd_reset_login())
    if "--disable-2fa" in sys.argv:
        sys.exit(cmd_disable_2fa())
    global TLS_ON
    global RESOLVED_PORT
    RESOLVED_PORT = None
    sessions_load()
    if not load_accounts():
        LOG("No login account yet (%s missing)." % AUTH_PATH)
        LOG("The setup page will offer to create the account on first visit.")
    # Server settings: setup.ini overrides the environment (the installer
    # writes the env; the ini is the hand-editable single settings file).
    host = ini_read("server", "listen_host", os.environ.get("SETUP_HOST", "0.0.0.0"))
    try:
        port = int(ini_read("server", "listen_port", str(SETUP_PORT)))
    except ValueError:
        port = SETUP_PORT
    RESOLVED_PORT = port
    cert = ini_read("server", "tls_cert", os.environ.get("SETUP_TLS_CERT", ""))
    key = ini_read("server", "tls_key", os.environ.get("SETUP_TLS_KEY", ""))
    scheme = "http"
    httpd = ThreadingHTTPServer((host, port), Handler)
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
        % (scheme, container_ip(), port))
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
SETUP_PY_EOF


printf '%s\n' '0.1.1b' > "$TMP/stage/VERSION"


# Settings file for the setup page (hand-editable; [mail] is managed by
# the settings page). The update command never touches this file.
cat > "$TMP/stage/setup.ini" <<'SETUPINIEOF'
# PaperLedger setup page - settings file
# Hand-editable; the settings page manages the [mail] section.
# After changing [server]: systemctl restart paperledger-setup

[server]
# Listen address and TLS certificate of the setup page. Empty = the
# values the installer wrote (environment of the systemd service).
#listen_host = 0.0.0.0
#listen_port = 8081
#tls_cert = /opt/paperledger/setup-cert.pem
#tls_key = /opt/paperledger/setup-key.pem

[mail]
# SMTP - sending (password reset mails)
smtp_host =
smtp_port = 587
smtp_tls = starttls
# IMAP - reading; reserved for the later option to fetch invoices
# directly from the mailbox. Nothing reads it yet.
imap_host =
imap_port = 993
imap_tls = ssl
imap_folder = INBOX
# Shared mailbox login (used by both protocols; overrides below)
mail_user =
mail_pass =
# Sender address for mails from PaperLedger (default: mail_user)
mail_from =
# Optional per-protocol overrides (empty = shared login above)
smtp_user =
smtp_pass =
imap_user =
imap_pass =
SETUPINIEOF

cat > "$TMP/stage/update" <<'UPDATE_EOF'
#!/bin/bash
# paperledger update - run in the container console (or: pct exec <ID> -- update)
# Pulls from the channel configured on the setup page (UPDATE_CHANNEL in
# the .env: 'main' or 'nightly'), downloads paperledger.py, setup_server.py,
# VERSION and the update command itself, verifies their syntax, backs up the
# previous version, restarts the services and rolls back on failure.
set -u
APP_DIR="/opt/paperledger"
ENV_FILE="$APP_DIR/.env"
TOKEN_FILE="/root/.paperledger_github_token"
CHANNEL="$(grep '^UPDATE_CHANNEL=' "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '[:space:]')"
# Ohne .env (Reset/Ersteinrichtung): die Kanal-Datei uebernimmt den
# Kanal - sie ueberlebt den Reset, damit die Konsole im unkonfigurierten
# Zustand weiterhin den richtigen Zweig zieht.
if [ -z "$CHANNEL" ] && [ -f "$APP_DIR/update-channel" ]; then
  CHANNEL="$(tr -d '[:space:]' < "$APP_DIR/update-channel")"
fi
case "$CHANNEL" in
  nightly) ;;
  *) CHANNEL="main" ;;
esac
BRANCH="$CHANNEL"
ALLOW_DG="$(grep '^UPDATE_ALLOW_DOWNGRADE=' "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '[:space:]')"
# Auto-Update-Modus (systemd-Timer): AUTO_UPDATE=true; der Nightly-Kanal
# nur mit zusaetzlicher Freigabe AUTO_UPDATE_NIGHTLY=true (Warnhinweis
# auf der Einrichtungsseite).
if [ "${1:-}" = "--auto" ]; then
  AUTO_UPD="$(grep '^AUTO_UPDATE=' "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '[:space:]')"
  AUTO_NIGHT="$(grep '^AUTO_UPDATE_NIGHTLY=' "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '[:space:]')"
  if [ "$AUTO_UPD" != "true" ] || { [ "$CHANNEL" != "main" ] && [ "$AUTO_NIGHT" != "true" ]; }; then
    echo "auto-update: skipped (channel=$CHANNEL, AUTO_UPDATE=$AUTO_UPD, nightly allowed=$AUTO_NIGHT)."
    exit 0
  fi
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

[ -d "$APP_DIR" ] || { echo "ERROR: $APP_DIR not found - is this the paperledger container?"; exit 1; }

LOCAL_VER="$(tr -d '\r' < "$APP_DIR/VERSION" 2>/dev/null || echo unknown)"
echo "paperledger update - channel: $CHANNEL - installed version: $LOCAL_VER"
PL_GH_TOKEN=""
[ -f "$TOKEN_FILE" ] && PL_GH_TOKEN="$(cat "$TOKEN_FILE")"

dl() { # $1 = file name; $2 = optional branch; $3 = optional destination
  local branch="${2:-$BRANCH}" dest="${3:-$TMP/$1}"
  local t0="$(date +%s%N)"
  echo "  downloading $1 ..."
  if BRANCH="$branch" PL_GH_TOKEN="$PL_GH_TOKEN" DEST="$dest" FILE="$1" \
     python3 - <<'DLPYEOF'
import os, socket, sys, urllib.request, urllib.error
# IPv4 bevorzugen: ein kaputtes IPv6-Routing laesst urllib auf jeder
# AAAA-Adresse erst den vollen Timeout verstreichen, bevor IPv4 versucht
# wird - das war die Ursache fuer minutenlange scheinbare Haenger.
_orig_getaddrinfo = socket.getaddrinfo
def _ipv4_first(*a, **k):
    res = _orig_getaddrinfo(*a, **k)
    res.sort(key=lambda x: 0 if x[0] == socket.AF_INET else 1)
    return res
socket.getaddrinfo = _ipv4_first
# Downloads laufen ueber die GitHub-Contents-API (api.github.com):
# der raw-Host wird von manchen DNS-Filtern gedrosselt oder geblockt
# (im Test: 80s gegen 0.3s). Die API liefert mit
# "Accept: application/vnd.github.raw" denselben Inhalt.
url = ("https://api.github.com/repos/Athanasie/paperledger/contents/"
       + os.environ["FILE"] + "?ref=" + os.environ["BRANCH"])
req = urllib.request.Request(url)
req.add_header("Accept", "application/vnd.github.raw")
tok = os.environ.get("PL_GH_TOKEN", "").strip()
if tok:
    req.add_header("Authorization", "Bearer " + tok)
try:
    with urllib.request.urlopen(req, timeout=15) as r:
        open(os.environ["DEST"], "wb").write(r.read())
except urllib.error.HTTPError as e:
    print("Download of %s failed (HTTP %s)." % (os.environ["FILE"], e.code))
    if e.code in (401, 403):
        print("If the repository is private, store a read-only GitHub token")
        print("(fine-grained, 'Contents: Read') in /root/.paperledger_github_token")
    elif e.code == 404:
        print("File or branch not found on GitHub (wrong channel?)")
    sys.exit(1)
except Exception as e:
    print("Download of %s failed: %s" % (os.environ["FILE"], e))
    sys.exit(1)
DLPYEOF
  then
    awk -v a="$t0" -v b="$(date +%s%N)" -v f="$1" 'BEGIN{printf "  %s ok (%.1fs)\n", f, (b-a)/1000000000}'
    return 0
  fi
  return 1
}

rollback() {
  echo "Rolling back to version $LOCAL_VER ..."
  cp -a "$BAK/paperledger.py" "$BAK/setup_server.py" "$BAK/VERSION" "$APP_DIR/" 2>/dev/null
  systemctl restart paperledger 2>/dev/null || true
  systemctl restart paperledger-setup 2>/dev/null || true
}

# Versionsvergleich im Spreadsheet-Schema: 0.0.9 < 0.0.9a < ... < 0.0.9z
# < 0.0.9aa < 0.0.9ab < ... GNU sort -V sortiert 'aa' vor 'z' und ist
# fuer mehrbuchstabige Suffixe damit unbrauchbar; python3 steht im
# Container ohnehin zur Verfuegung (nutzt es auch fuer die Downloads).
ver_max() {
  python3 - "$@" <<'VERPYEOF'
import re, sys
def key(v):
    m = re.match(r"^(\d+)\.(\d+)\.(\d+)([a-z]*)$", v.strip())
    if not m:
        return None
    n = 0
    for ch in m.group(4):
        n = n * 26 + (ord(ch) - 96)
    return (int(m.group(1)), int(m.group(2)), int(m.group(3)), n)
vals = sys.argv[1:]
keys = [key(v) for v in vals]
best = max(range(len(vals)),
           key=lambda i: (keys[i] is not None, keys[i] or ()))
print(vals[best])
VERPYEOF
}

dl VERSION || exit 1
REMOTE_VER="$(tr -d '\r' < "$TMP/VERSION")"

# Nightly darf niemals aelter sein als main: ist main aktueller, folgt der
# Kanal nightly main (kein Downgrade ueber den nightly-Kanal).
if [ "$CHANNEL" = "nightly" ] && dl VERSION "main" "$TMP/VERSION.main"; then
  MAIN_VER="$(tr -d '\r' < "$TMP/VERSION.main")"
  NEWEST="$(ver_max "$MAIN_VER" "$REMOTE_VER")"
  if [ "$NEWEST" != "$REMOTE_VER" ]; then
    echo "  nightly ($REMOTE_VER) is behind main ($MAIN_VER) - using main."
    REMOTE_VER="$MAIN_VER"
    BRANCH="main"
  fi
fi

# Self-Heal VOR dem Version-Abgleich-Exit: poppler-utils nachziehen
# (pdftoppm rendert Rechnungs-PDFs zu PNG fuer die Buchungsbelege bei
# ezBookkeeping - EBK nimmt nur Bilder). Laeuft bei JEDEM update-Aufruf,
# auch ohne neue Version - der Bootstrap des Belege-Features ging mit
# aelteren update-Befehlen ohne diesen Block. Best effort: schlaegt es
# fehl, bucht die Bruecke weiterhin, nur ohne Beleg.
if ! command -v pdftoppm >/dev/null 2>&1; then
  echo "  installing poppler-utils (receipt rendering) ..."
  apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq poppler-utils >/dev/null 2>&1 \
    && echo "  poppler-utils installed." \
    || echo "  NOTE: poppler-utils could not be installed - bookings work, but no receipts are attached to ezBookkeeping bookings."
fi

# OS-Sicherheitsupdates: unattended-upgrades (nur Security-Updates)
# sicherstellen - laeuft bei JEDEM update-Aufruf. Der Rest des OS bleibt
# sonst auf dem Stand der Container-Erstellung; hier wird nur nachgezogen,
# was Debian als Sicherheitsupdate einsortiert (kein normales Upgrade).
# Best effort: schlaegt es fehl, aendert das am Dienst nichts.
if [ ! -f /var/log/dpkg/status ] || ! dpkg -s unattended-upgrades >/dev/null 2>&1; then
  echo "  installing unattended-upgrades (OS security updates) ..."
  apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq unattended-upgrades >/dev/null 2>&1 \
    && echo "  unattended-upgrades installed." \
    || echo "  NOTE: unattended-upgrades could not be installed - run 'apt-get install unattended-upgrades' manually."
fi
if dpkg -s unattended-upgrades >/dev/null 2>&1; then
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'AU_EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
AU_EOF
  unattended-upgrade --help >/dev/null 2>&1 || true
  apt-get -qq update >/dev/null 2>&1 && unattended-upgrade -d --apt-options='-o Dpkg::Options::=--force-confold' >/dev/null 2>&1 \
    && echo "  OS security updates applied (unattended-upgrade)." \
    || echo "  NOTE: unattended-upgrade run failed - security updates will still apply via the daily timer."
fi

if [ "$REMOTE_VER" = "$LOCAL_VER" ]; then
  echo "Already up to date ($LOCAL_VER, channel $CHANNEL)."
  exit 0
fi
echo "New version available: $LOCAL_VER -> $REMOTE_VER (channel $CHANNEL)"

# Downgrade-Schutz (Spreadsheet-Schema via ver_max, s.o.). Der nightly-
# Kanal downgraded niemals (er folgt main, sobald main aktueller ist);
# auf main nur nach ausdruecklicher Rueckfrage (bewusster Wechsel zum
# stabilen Release).
if [ "$LOCAL_VER" != "unknown" ] && \
   [ "$REMOTE_VER" != "$(ver_max "$LOCAL_VER" "$REMOTE_VER")" ]; then
  if [ "$CHANNEL" = "nightly" ]; then
    echo "ERROR: channel nightly would downgrade $LOCAL_VER -> $REMOTE_VER - refusing."
    echo "Nightly never installs older versions. To switch to the stable release,"
    echo "set the update channel to 'Main' on the setup page and run 'update' again."
    exit 1
  fi
  echo "WARNING: $REMOTE_VER (channel $CHANNEL) is OLDER than the installed $LOCAL_VER."
  if [ "$ALLOW_DG" = "true" ]; then
    echo "Downgrade allowed via the setup page (one-time) - continuing."
  elif [ -t 0 ]; then
    read -r -p "Downgrade anyway? [y/N] " ANS
    case "$ANS" in y|Y|yes|YES) ;; *) echo "Aborted - nothing was changed."; exit 0;; esac
  else
    echo "Refusing to downgrade without confirmation (run 'update' in the"
    echo "container console, or switch the update channel on the setup page)."
    exit 1
  fi
fi

for f in paperledger.py setup_server.py; do
  dl "$f" || exit 1
  if ! python3 -m py_compile "$TMP/$f" 2>/dev/null; then
    echo "ERROR: downloaded $f failed the syntax check - aborting (nothing was changed)."
    exit 1
  fi
done

# update command selbst aktualisieren (falls im Kanal vorhanden); wird erst
# am Ende - nach erfolgreichem Health-Check - eingebaut, niemals waehrend
# der eigene Ablauf noch aus der Datei liest.
NEW_UPDATE=""
if dl update && bash -n "$TMP/update" 2>/dev/null; then
  NEW_UPDATE="$TMP/update"
fi

BAK="$APP_DIR/backup/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BAK"
cp -a "$APP_DIR/paperledger.py" "$APP_DIR/setup_server.py" "$APP_DIR/VERSION" "$BAK/"

echo "  installing ..."
install -m 0644 "$TMP/paperledger.py" "$APP_DIR/paperledger.py"
install -m 0644 "$TMP/setup_server.py" "$APP_DIR/setup_server.py"
install -m 0644 "$TMP/VERSION" "$APP_DIR/VERSION"

echo "  restarting services ..."
systemctl daemon-reload 2>/dev/null || true
# Unkonfigurierter Zustand (Reset/Ersteinrichtung, .env fehlt): die
# Bruecke kann ohne Konfiguration nicht starten - dann nur den
# Setup-Server neu starten und im Healthcheck gegen Port 8081 pruefen.
UNCONFIGURED=0
[ -f "$ENV_FILE" ] || UNCONFIGURED=1
# Gesundheit der Bruecke VOR dem Update festhalten: War sie schon
# vorher krank (z. B. Konfigurationsfehler, Restart-Schleife), wuerde
# der Healthcheck auch nach einem erfolgreichen Update fehlschlagen
# und jede neue Version endlos zurueckrollen. In dem Fall behalten wir
# die neue Version und protokollieren deutlich.
HC_BEFORE_OK=1
if [ "$UNCONFIGURED" = "0" ]; then
  if ! HC_URL="http://127.0.0.1:8080/healthz" python3 - <<'HCPYEOF'
import os, sys, urllib.request
try:
    with urllib.request.urlopen(os.environ["HC_URL"], timeout=10) as r:
        r.read()
    sys.exit(0)
except Exception:
    sys.exit(1)
HCPYEOF
  then
    HC_BEFORE_OK=0
  fi
fi
if [ "$UNCONFIGURED" = "1" ]; then
  echo "  no .env yet (first-run after install or reset) - skipping the bridge service."
  systemctl restart paperledger-setup 2>/dev/null || true
else
  systemctl restart paperledger || { rollback; echo "ERROR: service restart failed - rolled back to $LOCAL_VER."; exit 1; }
  systemctl restart paperledger-setup 2>/dev/null || true
fi

sleep 2
echo "  health check ..."
if [ "$UNCONFIGURED" = "1" ]; then
  HC_URL="http://127.0.0.1:8081/"
else
  HC_URL="http://127.0.0.1:8080/healthz"
fi
HC_OK=1
if ! HC_URL="$HC_URL" python3 - <<'HCPYEOF'
import os, sys, urllib.request
try:
    with urllib.request.urlopen(os.environ["HC_URL"], timeout=10) as r:
        r.read()
    sys.exit(0)
except Exception:
    sys.exit(1)
HCPYEOF
then
  HC_OK=0
fi
if [ "$HC_OK" = "0" ] && [ "$HC_BEFORE_OK" = "0" ]; then
  echo "NOTE: the bridge was already unhealthy BEFORE the update - the failure is not caused by the new version."
  echo "      Keeping the new version; check the configuration with 'journalctl -u paperledger' (e.g. a missing booking category)."
  HC_OK=1
fi
if [ "$HC_OK" = "1" ]; then
  if [ -n "$NEW_UPDATE" ]; then
    install -m 0755 "$NEW_UPDATE" /usr/local/bin/update 2>/dev/null \
      && echo "  update command refreshed."
  fi
  sed -i '/^UPDATE_ALLOW_DOWNGRADE=/d' "$ENV_FILE" 2>/dev/null || true
  # Auto-Update-Timer mit den .env-Werten neu schreiben (Frequenz,
  # Uhrzeit, Zeitzone). systemd bewertet OnCalendar in der Zeitzone
  # des Ausdrucks - ohne Suffix gilt die Container-Zeitzone (Debian-LXC
  # laufen standardmaessig auf UTC). Die Buchungs-Zeitzone
  # (EBK_TIMEZONE) wird daher als Suffix angehaengt, wenn systemd-analyze
  # den Ausdruck akzeptiert.
  AU_FREQ="$(grep '^AUTO_UPDATE_FREQ=' "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '[:space:]')"
  AU_TIME="$(grep '^AUTO_UPDATE_TIME=' "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '[:space:]')"
  AU_TZ="$(grep '^EBK_TIMEZONE=' "$ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '[:space:]')"
  [ -n "$AU_TIME" ] || AU_TIME="04:30"
  case "$AU_FREQ" in
    weekly)  AU_CAL="Mon *-*-* $AU_TIME:00" ;;
    monthly) AU_CAL="*-*-01 $AU_TIME:00" ;;
    *)       AU_CAL="*-*-* $AU_TIME:00" ;;
  esac
  if [ -n "$AU_TZ" ] && systemd-analyze calendar "$AU_CAL $AU_TZ" >/dev/null 2>&1; then
    AU_CAL="$AU_CAL $AU_TZ"
  fi
  cat > /etc/systemd/system/paperledger-autoupdate.service <<'AU_SVC_EOF'
[Unit]
Description=Paperledger - automatic update (guard: AUTO_UPDATE in the .env)

[Service]
Type=oneshot
ExecStart=/usr/local/bin/update --auto
AU_SVC_EOF
  cat > /etc/systemd/system/paperledger-autoupdate.timer <<AU_TMR_EOF
[Unit]
Description=Paperledger - automatic update check

[Timer]
OnCalendar=$AU_CAL
Persistent=true

[Install]
WantedBy=timers.target
AU_TMR_EOF
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable paperledger-autoupdate.timer >/dev/null 2>&1 || true
  systemctl restart paperledger-autoupdate.timer 2>/dev/null || true
  echo "  auto-update timer set to: $AU_CAL (guard: AUTO_UPDATE=true, nightly additionally with AUTO_UPDATE_NIGHTLY=true)."
  # Update-Hinweis fuer die Einrichtungsseite: Das PopUp zeigt beim
  # naechsten Aufruf von/to/Datum und blendet den Changelog ein; das
  # Wegklicken loescht die Datei. Das Datum in der ZEITZONE DES NUTZERS
  # (AU_TZ aus EBK_TIMEZONE) - der Nutzer soll nie in UTC rechnen muessen.
  printf '%s\n' "from=$LOCAL_VER" "to=$REMOTE_VER" \
    "date=$(TZ="${AU_TZ:-UTC}" date '+%Y-%m-%d %H:%M:%S %Z')" "channel=$CHANNEL" \
    > "$APP_DIR/update-notice" 2>/dev/null || true
  echo "Update complete: $LOCAL_VER -> $REMOTE_VER (channel $CHANNEL, health check passed)."
  echo "Backup of the previous version: $BAK"
else
  rollback
  echo "ERROR: health check failed after the update - rolled back to $LOCAL_VER."
  exit 1
fi
UPDATE_EOF
chmod +x "$TMP/stage/update"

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
Description=Paperledger - automatic bookings (documents and mails)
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
pct push "$CTID" "$TMP/stage/setup.ini" "$APP_DIR/setup.ini" >/dev/null || die "Upload of setup.ini failed."
pct exec "$CTID" -- chmod 600 "$APP_DIR/setup.ini"
pct push "$CTID" "$TMP/stage/VERSION" "$APP_DIR/VERSION" >/dev/null || die "Upload of VERSION failed."
pct push "$CTID" "$TMP/stage/update" "/usr/local/bin/update" >/dev/null || die "Upload of the update command failed."
pct exec "$CTID" -- chmod 755 /usr/local/bin/update
msg_ok "Update command installed (run 'update' in the container console)."

if [ "$WEB_MODE" = 1 ]; then
  msg_info "The setup page login is created on the first visit in the browser."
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
cat > "$TMP/stage/paperledger-autoupdate.service" <<'AU_SVC_EOF'
[Unit]
Description=Paperledger - automatic update (guard: channel main + AUTO_UPDATE)

[Service]
Type=oneshot
ExecStart=/usr/local/bin/update --auto
AU_SVC_EOF
cat > "$TMP/stage/paperledger-autoupdate.timer" <<'AU_TMR_EOF'
[Unit]
Description=Paperledger - daily automatic update check

[Timer]
OnCalendar=*-*-* 04:30:00
Persistent=true

[Install]
WantedBy=timers.target
AU_TMR_EOF
pct push "$CTID" "$TMP/stage/paperledger-autoupdate.service" "/etc/systemd/system/paperledger-autoupdate.service" >/dev/null || die "Upload of the autoupdate service unit failed."
pct push "$CTID" "$TMP/stage/paperledger-autoupdate.timer" "/etc/systemd/system/paperledger-autoupdate.timer" >/dev/null || die "Upload of the autoupdate timer failed."
if [ -d "$TMP/stage/$SERVICE_NAME.service.d" ]; then
  pct push "$CTID" "$TMP/stage/$SERVICE_NAME.service.d/override.conf" "/etc/systemd/system/$SERVICE_NAME.service.d/override.conf" >/dev/null
fi
pct exec "$CTID" -- systemctl daemon-reload
pct exec "$CTID" -- systemctl enable --now paperledger-autoupdate.timer >/dev/null 2>&1 || true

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
  echo "   2. First visit: create your login directly on the page"
  echo "      (e-mail address + password, min. 8 characters; stored"
  echo "       only as a PBKDF2 hash in the container)"
  echo "   3. The page validates the selected services (URLs, tokens,"
  echo "      optional network scan), lets you pick the booking target and"
  echo "      account, writes the .env, starts the bridge service and runs"
  echo "      the 0.01 EUR connection test."
  echo "   4. At the end the page shows the exact webhook configuration"
  echo "      for the Paperless-ngx workflow."
  echo ""
  echo " The setup page stays available for later adjustments (language,"
  echo " light/dark theme, API token expiry reminder, activity log)."
  echo " Stop it - if you ever need to - with:"
  echo "   pct exec $CTID -- systemctl stop $SETUP_SERVICE"
  echo ""
  echo " Change the setup page password later with:"
  echo "   pct exec $CTID -- python3 $APP_DIR/setup_server.py --set-login"
  echo ""
  echo " Show bridge logs:"
  echo "   pct exec $CTID -- journalctl -u $SERVICE_NAME -f"
  echo ""
  echo " Update the app later (from the container console):"
  echo "   pct exec $CTID -- update"
else
  echo " DRY_RUN in the container: ${DRY_NOW:-not set}"
  echo " Show logs     : pct exec $CTID -- journalctl -u $SERVICE_NAME -f"
  echo " Update later  : pct exec $CTID -- update"
  echo ""
  echo " The setup web page is installed but disabled. To use it later,"
  echo " start it and create the login directly in the browser:"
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
  echo '        {"event":"document_added","id":"{{ doc_id }}","title":"{{ doc_title }}","correspondent":"{{ correspondent }}","doc_url":"{{ doc_url }}"}'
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
    echo " booked would be booked again if the workflow"
    echo " fires for them again. Use the trigger 'Document Added'"
    echo " or import a state.db."
  fi
fi
echo "==============================================================="
