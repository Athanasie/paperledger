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
from datetime import datetime, date, time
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
            account_id = str(entry.get("account_id", "") or "").strip()
            if category and matches:
                rules.append({"category": category, "match": matches,
                              "account_id": account_id})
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
# kein \b am Ende: ISO-Zeitstempel haengen ein 'T' an den Tag an
DATE_ISO_RE = re.compile(r"\b(\d{4})-(\d{1,2})-(\d{1,2})(?!\d)")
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
        return time(hour, minute, second)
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

    # Kategorie und Konto bestimmen (Konto je Absender, sonst Standardkonto)
    category_name = cfg.match_category("%s %s" % (correspondent, title))
    if not category_name:
        category_name = cfg.default_category
    account_id = cfg.match_account_id("%s %s" % (correspondent, title)) \
        or cfg.ebk_account_id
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
                 "Konto '%s', Kommentar '%s'", amount_cents / 100.0,
                 when.strftime("%Y-%m-%d %H:%M"), category_name, account_id,
                 comment)
        return {"status": "dry_run", "document_id": doc_id,
                "amount_cents": amount_cents, "date": when.date().isoformat(),
                "time": when.strftime("%H:%M:%S"),
                "category": category_name, "account_id": account_id}

    ebk_id = ebk.add_expense(
        amount_cents=amount_cents, when=when, category_id=category_id,
        account_id=account_id, tag_ids=[tag_id], comment=comment)
    state.record(doc_id, ebk_id, title, amount_cents, category_name)
    LOG.info("Dokument %d gebucht: %.2f in Kategorie '%s' auf Konto '%s' "
             "(ezBookkeeping-ID %s).",
             doc_id, amount_cents / 100.0, category_name, account_id,
             ebk_id or "?")
    return {"status": "booked", "document_id": doc_id,
            "transaction_id": ebk_id, "amount_cents": amount_cents,
            "date": when.date().isoformat(),
            "time": when.strftime("%H:%M:%S"),
            "category": category_name, "account_id": account_id}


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
            LOG.warning("Webhook mit ungueltigem JSON abgewiesen (%s): %s",
                        self.client_address[0], exc)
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
