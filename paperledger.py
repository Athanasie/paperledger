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
        return _rule_category(self.match_rule(haystack), "category")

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


def _rule_category(rule: dict, key: str) -> str:
    """Kategorie aus einer Regel; der Auto-Merchant-Sentinel zaehlt als
    'keine feste Kategorie' - die Heuristik darf dann entscheiden."""
    value = str((rule or {}).get(key) or "")
    return "" if value == AUTO_MERCHANT_CATEGORY else value


def booking_fields(cfg, rule: dict, target: str):
    """(Kategorie, Konto) fuer ein Buchungsziel: Absender-Regel vor den
    Standardwerten des jeweiligen Ziels."""
    if target == "sparky":
        category = (_rule_category(rule, "sparky_category")
                    or getattr(cfg, "sparky_default_category", "")
                    or cfg.default_category) or ""
        account = (rule.get("sparky_account_id")
                   or cfg.sparky_account_id) or ""
        return category, account
    if target == "firefly":
        category = (_rule_category(rule, "firefly_category")
                    or getattr(cfg, "firefly_default_category", "")
                    or cfg.default_category) or ""
        account = (rule.get("firefly_account_id")
                   or getattr(cfg, "firefly_account_id", "")) or ""
        return category, account
    category = _rule_category(rule, "category") or cfg.default_category or ""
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


# Zahlungsdienstleister: Bei diesen Absendern steht der eigentliche
# Geldempfaenger (Haendler) im Mailtext statt im Absender. Erkannt wird
# ueber Schluesselwoerter in der Absender-Domain - das deckt alle TLDs
# und Subdomains ab (paypal.de, mail.klarna.com, ...). Die
# Absender-Hints greifen dort zusaetzlich auf den Mailtext, und der
# erkannte Haendler wird als Payee uebernommen. Die Einrichtungsseite
# nutzt dieselben Konstanten (einzige Quelle: diese Datei).
PAYMENT_PROVIDER_KEYWORDS = ("paypal", "klarna", "wero")

# Sentinel-Kategorie in CATEGORY_MAP-Regeln: "keine feste Kategorie -
# die Heuristik entscheidet" (bei Zahlungsdienstleistern: Haendler aus
# dem Mailtext). Die Einrichtungsseite speichert ihn ueber die Option
# "Haendler automatisch erkennen".
AUTO_MERCHANT_CATEGORY = "@auto-merchant"


def _sender_domain(sender: str) -> str:
    addr = (sender or "").strip().lower()
    return addr.rsplit("@", 1)[-1] if "@" in addr else addr


def is_payment_provider(sender) -> bool:
    """True, wenn der Absender ein Zahlungsdienstleister ist (Domain
    enthaelt eines der Provider-Schluesselwoerter)."""
    domain = _sender_domain(sender)
    return any(k in domain for k in PAYMENT_PROVIDER_KEYWORDS)


def infer_intent(sender, title, text):
    """(Intent, Quelle) - Absender-Muster gehen vor Inhalts-Keywords.
    Bei Zahlungsdienstleistern (PayPal & Co.) steht der Haendler im
    Mailtext: die Absender-Muster greifen dort zusaetzlich auf den Text,
    bevor die allgemeinen Inhalts-Keywords geprueft werden."""
    intent = _intent_from_haystacks([sender], SENDER_HINTS)
    if intent:
        return intent, "sender"
    if is_payment_provider(sender):
        intent = _intent_from_haystacks([text], SENDER_HINTS)
        if intent:
            return intent, "content-merchant"
    intent = _intent_from_haystacks([title, text], CONTENT_HINTS)
    if intent:
        return intent, "content"
    return "", ""


def extract_payee_name(sender, text):
    """Bei Zahlungsdienstleistern (z.B. PayPal) steht der eigentliche
    Geldempfaenger im Mailtext. Liefert den bekannten Haendler-Namen so,
    wie er im Text steht (z.B. 'REWE'), oder '' - unbekannte Empfaenger
    werden bewusst nicht geraten, dafuer bleibt der Absender als Payee."""
    if not is_payment_provider(sender):
        return ""
    text = text or ""
    low = text.lower()
    for pattern, _intent in SENDER_HINTS:
        m = re.search(r"(?<![a-z0-9&])%s(?![a-z0-9&])" % re.escape(pattern), low)
        if m:
            return text[m.start():m.end()]
    return ""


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
        "ebk": _rule_category(rule, "category"),
        "sparky": _rule_category(rule, "sparky_category"),
        "firefly": _rule_category(rule, "firefly_category"),
    }
    missing = [t for t in (todo or []) if not explicit.get(t)]
    if not missing:
        return rule
    intent, source = infer_intent(sender, title, text)
    if not intent:
        return rule
    # Der Analyse-Test der Einrichtungsseite arbeitet ohne Backends
    # (backends=None) - die Heuristik darf dort nicht abbrechen.
    backends = backends or {}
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
                    "auftrag", "beleg", "abrechnung", "statement",
                    "bestellt")


class MailImportConfig:
    """Regeln und Zugangsdaten des Mail-Imports. Regeln stehen in der
    .env (MAILIMPORT_*), Zugangsdaten in der setup.ini ([mail])."""

    def __init__(self, env=None) -> None:
        # env: Zugriff auf die Konfigurationswerte (Standard: os.environ).
        # Die Einrichtungsseite uebergibt hier einen Leser, der die .env
        # direkt befragt - ihr Prozess laedt die .env nie in os.environ
        # (load_env_file laeuft nur im main() der Bruecke). Ohne das
        # wuerde die Analyse der Einrichtungsseite mit den Default-Regeln
        # statt mit den gespeicherten Regeln arbeiten.
        env = env or os.environ.get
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
    # Bei Zahlungsdienstleistern (PayPal & Co.) steht der eigentliche
    # Geldempfaenger im Mailtext - als Payee und im Kommentar uebernehmen.
    payee_name = extract_payee_name(from_addr, text)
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
    if payee_name:
        comment += " | Empfänger: %s" % payee_name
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
                    payee=payee_name or from_addr or subject or "unbekannter Absender",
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
                    payee=payee_name or from_addr or subject or "unbekannter Absender",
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
                  force: bool = False, mc: MailImportConfig = None) -> dict:
    """Ein Abruf: Mails im Postfach pruefen, passende buchen.
    Test-Modus: readonly, nichts buchen (dry), nichts markieren.
    `force`: auch bereits verarbeitete Mails (Seen-Flag und Message-ID-
    Sperre ignorieren) erneut verarbeiten - Test-Button der Einrichtungs-
    seite, erzeugt bewusst Doppelte Buchungen.
    `mc`: fertige Mail-Regeln uebergeben (Einrichtungsseite: Regeln aus
    der .env); ohne Angabe werden sie aus os.environ gebaut."""
    mc = mc or MailImportConfig()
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

    # Mail-Regeln ueber injizierten Leser: Die Einrichtungsseite liest so
    # die .env, die ihr Prozess nie in os.environ laedt (load_env_file
    # laeuft nur im main() der Bruecke). os.environ dient hier als Koeder,
    # um zu zeigen, dass tatsaechlich der Leser befragt wird.
    os.environ["MAILIMPORT_SUBJECTS"] = "newsletter"
    os.environ["MAILIMPORT_BLOCKED"] = ""
    _env_file = {"MAILIMPORT_SUBJECTS": "bestellbestätigung",
                 "MAILIMPORT_BLOCKED": "spam.example"}
    mc_env = MailImportConfig(env=lambda k, d="": _env_file.get(k) or d)
    check("Mail-Regel: injizierter Leser schlaegt os.environ (Keyword)",
          mc_env.matches("noreply@koro.com", "Bestellbestätigung #1"), True)
    check("Mail-Regel: Koeder in os.environ entscheidet anders",
          MailImportConfig().matches("noreply@koro.com", "Bestellbestätigung #1"), False)
    check("Mail-Regel: injizierter Leser (Blacklist)",
          mc_env.matches("x@spam.example", "Bestellbestätigung #1"), False)
    os.environ.pop("MAILIMPORT_SUBJECTS", None)
    os.environ.pop("MAILIMPORT_BLOCKED", None)

    # Zahlungsdienstleister (PayPal & Co.): der Haendler steht im Mailtext
    _pp_text = ("Sie haben eine Zahlung gesendet.\n"
                "Empfänger: REWE Markt GmbH\n"
                "Betrag: 24,90 EUR\n")
    check("PayPal: Intent aus dem Mailtext (REWE -> food)",
          infer_intent("service@paypal.de", "Zahlung gesendet", _pp_text),
          ("food", "content-merchant"))
    check("PayPal: Payee aus dem Mailtext (Originalschreibweise)",
          extract_payee_name("service@paypal.de", _pp_text), "REWE")
    check("PayPal: LIDL wird ebenfalls erkannt",
          extract_payee_name("service@paypal.com", "Zahlung an LIDL gesendet"), "LIDL")
    check("PayPal ohne bekannten Haendler: kein Payee",
          extract_payee_name("service@paypal.de", "Zahlung an Unbekannt GmbH"), "")
    check("PayPal ohne bekannten Haendler: kein Intent",
          infer_intent("service@paypal.de", "Zahlung", "Zahlung an Unbekannt GmbH"),
          ("", ""))
    check("Kein Provider: Absender-Hints unveraendert",
          infer_intent("news@rewe.de", "Angebot", "irgendwas"),
          ("food", "sender"))
    check("Kein Provider: kein Payee aus dem Text",
          extract_payee_name("news@rewe.de", _pp_text), "")
    check("Heuristik ohne Backends (Analyse-Test) bricht nicht ab",
          enrich_rule_with_hints(object(), None, {}, ["ebk"],
                                 "service@paypal.de", "Zahlung", _pp_text),
          {})

    # Auto-Merchant-Sentinel und Provider-Erkennung (Klarna, Wero, ...)
    check("Provider: paypal.de erkannt",
          is_payment_provider("service@paypal.de"), True)
    check("Provider: Subdomain mail.klarna.com erkannt",
          is_payment_provider("news@mail.klarna.com"), True)
    check("Provider: wero-Domain erkannt",
          is_payment_provider("no-reply@wero-wallet.eu"), True)
    check("Provider: normaler Absender nicht erkannt",
          is_payment_provider("rechnung@stadtwerke.de"), False)
    _auto_rule = {"category": AUTO_MERCHANT_CATEGORY,
                  "match": ["service@paypal.de"]}
    _old_defcat = cfg.default_category
    cfg.default_category = "Standard"
    check("Sentinel: booking_fields faellt auf Standard zurueck",
          booking_fields(cfg, _auto_rule, "ebk"), ("Standard", "1"))
    cfg.default_category = _old_defcat

    class _FakeEbk:
        def categories(self):
            return {"Lebensmittel": 1, "Servicegebühr": 2}
    _enriched = enrich_rule_with_hints(
        cfg, {"ebk": _FakeEbk()}, dict(_auto_rule), ["ebk"],
        "service@paypal.de", "Zahlung", _pp_text)
    check("Sentinel: Heuristik ueberschreibt ihn mit Haendler-Kategorie",
          _enriched.get("category"), "lebensmittel")
    _explicit = enrich_rule_with_hints(
        cfg, {"ebk": _FakeEbk()},
        {"category": "Servicegebühr", "match": ["service@paypal.de"]},
        ["ebk"], "service@paypal.de", "Zahlung", _pp_text)
    check("Explizite Regel bleibt trotz Heuristik unveraendert",
          _explicit.get("category"), "Servicegebühr")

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

    # Amazon 'Bestellt:'-Keyword (Default): Bestellbestaetigungen mit
    # dem Betreff 'Bestellt: "..."' sollen erkannt werden; 'Versendet:'
    # bleibt bewusst draussen (Dubletten-Risiko zur Bestellbestaetigung).
    _saved_subj = os.environ.get("MAILIMPORT_SUBJECTS")
    _saved_block = os.environ.get("MAILIMPORT_BLOCKED")
    os.environ.pop("MAILIMPORT_SUBJECTS", None)
    os.environ.pop("MAILIMPORT_BLOCKED", None)
    mc_def = MailImportConfig()
    check("Amazon: 'Bestellt:' wird mit Default-Keywords erkannt",
          mc_def.matches("versandbestaetigung@amazon.de",
                         'Bestellt: "Hama Politurpaste"'), True)
    check("Amazon: Case-insensitiv ('BESTELLT:')",
          mc_def.matches("versandbestaetigung@amazon.de", 'BESTELLT: "X"'), True)
    check("Amazon: 'Versendet:' bleibt abgelehnt",
          mc_def.matches("versandbestaetigung@amazon.de",
                         'Versendet: "Hama Politurpaste"'), False)
    if _saved_subj is None:
        os.environ.pop("MAILIMPORT_SUBJECTS", None)
    else:
        os.environ["MAILIMPORT_SUBJECTS"] = _saved_subj
    if _saved_block is None:
        os.environ.pop("MAILIMPORT_BLOCKED", None)
    else:
        os.environ["MAILIMPORT_BLOCKED"] = _saved_block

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
