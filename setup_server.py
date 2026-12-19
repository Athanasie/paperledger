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
