#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
End-to-End-Test der Bruecke gegen simulierte Paperless-ngx- und
ezBookkeeping-APIs. Prueft den kompletten Ablauf: Webhook -> Paperless-API ->
Extraktion -> ezBookkeeping-Buchung -> Idempotenz.

Ausfuehrung:  python3 test_paperledger.py
"""

import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import types
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BRIDGE_PORT = 18080
PAPERLESS_PORT = 18081
EBK_PORT = 18082

WEBHOOK_TOKEN = "test-token-123"

DOC = {
    "id": 1,
    "title": "Stadtwerke Musterstadt Rechnung Maerz",
    "content": (
        "Stadtwerke Musterstadt GmbH\n"
        "Rechnungsdatum: 15.03.2026\n"
        "Grundpreis 12,90 EUR\n"
        "Rechnungsbetrag 143,87 EUR\n"
    ),
    "correspondent": 7,
    "document_type": 3,
    "created": "2026-03-15",
    "added": "2026-03-20T10:00:00+01:00",
}

received_add_payloads = []

# Dynamischer Tag-Bestand des Mock-EBK: die Liste ist die autoritative
# Quelle (genau wie im echten ezBookkeeping die UI daraus liest).
MOCK_TAGS = {
    "501": {"id": "501", "name": "paperledger"},
    "502": {"id": "502", "name": "paperless"},
    "503": {"id": "503", "name": "mail"},
}


class MockHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send(self, obj, status=200):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.server.role == "paperless":
            if self.path == "/api/documents/1/":
                self._send(DOC)
            elif self.path == "/api/correspondents/7/":
                self._send({"id": 7, "name": "Stadtwerke Musterstadt"})
            elif self.path == "/api/document_types/3/":
                self._send({"id": 3, "name": "Rechnung"})
            else:
                self._send({"error": "not found"}, 404)
        elif self.server.role == "ebk":
            if self.path == "/api/v1/transaction/categories/list.json":
                self._send({"result": [
                    {"id": "100", "name": "Haushalt", "subCategories": [
                        {"id": "101", "name": "Strom", "subCategories": []},
                        {"id": "102", "name": "Internet", "subCategories": []},
                    ]},
                    {"id": "200", "name": "Sonstiges", "subCategories": []},
                ], "success": True})
            elif self.path == "/api/v1/transaction/tags/list.json":
                self._send({"result": list(MOCK_TAGS.values()),
                            "success": True})
            else:
                self._send({"error": "not found"}, 404)
        else:
            self._send({"error": "not found"}, 404)

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length).decode("utf-8")
        if self.server.role == "ebk" and self.path == "/api/v1/transactions/add.json":
            payload = json.loads(raw)
            received_add_payloads.append(payload)
            self._send({"result": {"id": "9001"}, "success": True})
        elif self.server.role == "ebk" and \
                self.path == "/api/v1/transaction/tags/add.json":
            # Simuliert das echte ezBookkeeping-Verhalten, das den Bug
            # ausgeloest hat: Die Anlege-Antwort liefert einen ANDEREN
            # (unbrauchbaren) ID als die Tag-Liste - die Bruecke muss
            # den ID aus der Liste verwenden.
            payload = json.loads(raw)
            real_id = str(500 + len(MOCK_TAGS) + 1)
            MOCK_TAGS[real_id] = {"id": real_id,
                                  "name": payload.get("name", "")}
            self._send({"result": {"id": real_id + "0"},
                        "success": True})
        else:
            self._send({"error": "not found"}, 404)


def start_mock(role, port):
    server = ThreadingHTTPServer(("127.0.0.1", port), MockHandler)
    server.role = role
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def wait_for_health(port, timeout=15):
    import urllib.request
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with urllib.request.urlopen("http://127.0.0.1:%d/healthz" % port, timeout=2) as r:
                if r.status == 200:
                    return True
        except Exception:
            time.sleep(0.2)
    return False


def post_webhook(body, token=WEBHOOK_TOKEN):
    import urllib.request
    import urllib.error
    data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(
        "http://127.0.0.1:%d/webhook/paperless" % BRIDGE_PORT,
        data=data, method="POST")
    req.add_header("Content-Type", "application/json")
    if token is not None:
        req.add_header("X-Webhook-Token", token)
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read().decode("utf-8"))


def main():
    failures = []

    def check(name, condition, detail=""):
        if condition:
            print("OK    %s" % name)
        else:
            failures.append(name)
            print("FAIL  %s %s" % (name, detail))

    start_mock("paperless", PAPERLESS_PORT)
    start_mock("ebk", EBK_PORT)

    tmpdir = tempfile.mkdtemp(prefix="bridge_test_")
    env = os.environ.copy()
    env.update({
        "BRIDGE_HOST": "127.0.0.1",
        "BRIDGE_PORT": str(BRIDGE_PORT),
        "WEBHOOK_TOKEN": WEBHOOK_TOKEN,
        "PAPERLESS_URL": "http://127.0.0.1:%d" % PAPERLESS_PORT,
        "PAPERLESS_TOKEN": "paperless-api-token",
        "EBK_URL": "http://127.0.0.1:%d" % EBK_PORT,
        "EBK_TOKEN": "ebk-api-token",
        "EBK_ACCOUNT_ID": "acc-1",
        "EBK_DEFAULT_CATEGORY": "Sonstiges",
        "EBK_TAG_NAME": "Paperless",
        "REQUIRED_DOCUMENT_TYPE": "Rechnung",
        "CATEGORY_MAP": json.dumps([{"category": "Strom",
                                     "match": ["Stadtwerke", "Energie"]}]),
        "STATE_DB": os.path.join(tmpdir, "state.db"),
    })
    env.pop("DRY_RUN", None)

    bridge = subprocess.Popen(
        [sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                      "paperledger.py")],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

    try:
        check("Bruecke startet", wait_for_health(BRIDGE_PORT))

        # 1. Falsches Token wird abgewiesen
        status, body = post_webhook({"id": "1"}, token="falsch")
        check("Ungueltiges Token -> 401", status == 401, str((status, body)))

        # 2. Gueltiger Webhook -> Buchung
        status, body = post_webhook({
            "event": "document_added", "id": "1",
            "title": "Stadtwerke Musterstadt Rechnung Maerz",
            "correspondent": "Stadtwerke Musterstadt",
            "doc_url": "http://paperless/documents/1/"})
        check("Buchung erfolgreich", status == 200 and body.get("status") == "booked",
              str((status, body)))
        check("Buchung: Betrag 143,87", body.get("amount_cents") == 14387, str(body))
        check("Buchung: Datum 2026-03-15", body.get("date") == "2026-03-15", str(body))
        check("Buchung: Kategorie Strom", body.get("category") == "Strom", str(body))

        # 3. ezBookkeeping-Payload pruefen
        check("Genau eine Buchung an ezBookkeeping gesendet", len(received_add_payloads) == 1)
        if received_add_payloads:
            p = received_add_payloads[0]
            check("Payload: Typ Expense (3)", p.get("type") == 3, str(p))
            check("Payload: Betrag in Cent", p.get("sourceAmount") == 14387, str(p))
            check("Payload: Kategorie-ID 101", p.get("categoryId") == "101", str(p))
            check("Payload: Konto-ID", p.get("sourceAccountId") == "acc-1", str(p))
            check("Payload: Tag-IDs paperledger + paperless",
                  p.get("tagIds") == ["501", "502"], str(p))
            check("Payload: Kommentar enthaelt Paperless-Referenz",
                  "Paperless #1" in p.get("comment", ""), str(p))

        # 4. Erneuter Webhook -> Idempotenz
        status, body = post_webhook({"event": "document_added", "id": "1"})
        check("Zweiter Webhook -> duplicate", status == 200 and body.get("status") == "duplicate",
              str((status, body)))
        check("Keine zweite Buchung gesendet", len(received_add_payloads) == 1)

        # 5. Konfiguration: Kategorie-Pflicht nur, wenn ezBookkeeping
        #    ein aktives Ziel ist (firefly/sparky starten ohne)
        import paperledger as pl_mod
        _keys = ("BOOKING_TARGET", "EBK_DEFAULT_CATEGORY", "CATEGORY_MAP",
                 "PAPERLESS_ENABLED", "EBK_URL", "EBK_TOKEN", "EBK_ACCOUNT_ID",
                 "FIREFLY_URL", "FIREFLY_TOKEN", "FIREFLY_ACCOUNT_ID",
                 "SPARKY_URL", "SPARKY_USER", "SPARKY_PASS", "SPARKY_ACCOUNT_ID",
                 "WEBHOOK_TOKEN")
        _saved = {k: os.environ.get(k) for k in _keys}
        try:
            os.environ["PAPERLESS_ENABLED"] = "false"
            os.environ["WEBHOOK_TOKEN"] = "test-wtok"
            os.environ.pop("EBK_DEFAULT_CATEGORY", None)
            os.environ.pop("CATEGORY_MAP", None)
            os.environ["FIREFLY_URL"] = "http://127.0.0.1:9"
            os.environ["FIREFLY_TOKEN"] = "fftok"
            os.environ["FIREFLY_ACCOUNT_ID"] = "1"
            os.environ["BOOKING_TARGET"] = "firefly"
            try:
                pl_mod.Config()
                check("Config: firefly ohne EBK-Kategorie startet", True)
            except pl_mod.ConfigError as e:
                check("Config: firefly ohne EBK-Kategorie startet", False, str(e))
            os.environ["BOOKING_TARGET"] = "ebk"
            os.environ["EBK_URL"] = "http://127.0.0.1:9"
            os.environ["EBK_TOKEN"] = "tok"
            os.environ["EBK_ACCOUNT_ID"] = "1"
            try:
                pl_mod.Config()
                check("Config: ebk ohne Kategorie abgewiesen", False, "kein Fehler")
            except pl_mod.ConfigError as e:
                check("Config: ebk ohne Kategorie abgewiesen",
                      "CATEGORY_MAP" in str(e), str(e))
            os.environ["CATEGORY_MAP"] = json.dumps(
                [{"category": "Strom", "match": ["Stadtwerke"]}])
            try:
                pl_mod.Config()
                check("Config: ebk mit Absender-Regel startet", True)
            except pl_mod.ConfigError as e:
                check("Config: ebk mit Absender-Regel startet", False, str(e))
            # Parallele Kombinationen ohne ezBookkeeping: sparky_firefly
            # verlangt Sparky- UND Firefly-Zugangsdaten, aber keine
            # EBK-Kategorie.
            os.environ.pop("CATEGORY_MAP", None)
            os.environ.pop("EBK_DEFAULT_CATEGORY", None)
            os.environ.pop("EBK_URL", None)
            os.environ.pop("EBK_TOKEN", None)
            os.environ.pop("EBK_ACCOUNT_ID", None)
            os.environ["SPARKY_URL"] = "http://127.0.0.1:9"
            os.environ["SPARKY_USER"] = "u"
            os.environ["SPARKY_PASS"] = "p"
            os.environ["SPARKY_ACCOUNT_ID"] = "1"
            os.environ["BOOKING_TARGET"] = "sparky_firefly"
            try:
                pl_mod.Config()
                check("Config: sparky_firefly ohne EBK startet", True)
            except pl_mod.ConfigError as e:
                check("Config: sparky_firefly ohne EBK startet", False, str(e))
            check("Ziele: sparky_firefly",
                  pl_mod.booking_targets(
                      types.SimpleNamespace(booking_target="sparky_firefly"),
                      {}) == ["sparky", "firefly"])
            check("Ziele: ebk_firefly",
                  pl_mod.booking_targets(
                      types.SimpleNamespace(booking_target="ebk_firefly"),
                      {}) == ["ebk", "firefly"])
            os.environ["BOOKING_TARGET"] = "ungueltig"
            try:
                pl_mod.Config()
                check("Config: ungueltiges Ziel abgewiesen", False, "kein Fehler")
            except pl_mod.ConfigError as e:
                check("Config: ungueltiges Ziel abgewiesen",
                      "sparky_firefly" in str(e), str(e))
        finally:
            for _k, _v in _saved.items():
                if _v is None:
                    os.environ.pop(_k, None)
                else:
                    os.environ[_k] = _v

        # 6. SMTP-Fallback der Bruecke: leere smtp_user/smtp_pass muessen
        #    auf das gemeinsame Postfach-Login (mail_user/mail_pass)
        #    zurueckfallen, sonst antwortet der Server mit 530.
        import smtplib as _smtplib

        class _FakeSMTP:
            instances = []

            def __init__(self, host, port, timeout=None):
                self.logins = []
                self.sent = []
                _FakeSMTP.instances.append(self)

            def ehlo(self):
                pass

            def starttls(self):
                pass

            def login(self, user, pw):
                self.logins.append((user, pw))

            def sendmail(self, frm, to, data):
                self.sent.append((frm, to))

            def quit(self):
                pass

        _orig_smtp = _smtplib.SMTP
        _smtplib.SMTP = _FakeSMTP
        try:
            _ini = {"smtp_host": "smtp.example.com", "smtp_port": "587",
                    "mail_user": "postfach@example.com",
                    "mail_pass": "geheim",
                    "mail_from": "paperledger@example.com"}
            pl_mod._mail_send_ini(dict(_ini), "an@example.com", "B",
                                  "T")
            _fake = _FakeSMTP.instances[-1]
            check("SMTP: Login faellt auf mail_user zurueck",
                  _fake.logins == [("postfach@example.com", "geheim")],
                  str(_fake.logins))
            check("SMTP: Absender aus mail_from",
                  _fake.sent == [("paperledger@example.com", ["an@example.com"])],
                  str(_fake.sent))
            # Explizite smtp_*-Felder haben Vorrang vor dem Postfach-Login.
            _FakeSMTP.instances = []
            _ini2 = dict(_ini)
            _ini2.update({"smtp_user": "smtp-user@example.com",
                          "smtp_pass": "smtp-geheim"})
            pl_mod._mail_send_ini(_ini2, "an@example.com", "B", "T")
            _fake2 = _FakeSMTP.instances[-1]
            check("SMTP: explizite smtp_*-Felder haben Vorrang",
                  _fake2.logins == [("smtp-user@example.com", "smtp-geheim")],
                  str(_fake2.logins))
        except Exception as e:
            check("SMTP: Login faellt auf mail_user zurueck", False, str(e))
        finally:
            _smtplib.SMTP = _orig_smtp

        # 7. Digest-Testbutton: die Baustein-Checkboxen kommen aus dem
        #    Request als Override - nicht aus der Prozess-Umgebung.
        import datetime as _dt
        import tempfile as _tfmod
        _db = os.path.join(_tfmod.gettempdir(), "pl_test_digest.db")
        _st = pl_mod.State(_db)
        try:
            _, _b1 = pl_mod.build_digest(
                _st, _dt.datetime.now(), test=True,
                flags={"DIGEST_STATS": True})
            check("Digest: Override True aktiviert Baustein",
                  "== Statistiken ==" in _b1, _b1[:200])
            _, _b2 = pl_mod.build_digest(
                _st, _dt.datetime.now(), test=True,
                flags={"DIGEST_STATS": False})
            check("Digest: Override False deaktiviert Baustein",
                  "== Statistiken ==" not in _b2
                  and "Kein Baustein aktiviert" in _b2, _b2[:200])
        except Exception as e:
            check("Digest: Override True aktiviert Baustein", False, str(e))
        finally:
            try:
                _st.conn.close()
            except Exception:
                pass
            try:
                os.unlink(_db)
            except OSError:
                pass

        # 8. Interne Absender-Datenbank: JEDE gesehene Mail traegt ihren
        #    Absender ein - auch mehrfach gesehene genau einmal, leere
        #    Absender gar nicht.
        _db2 = os.path.join(_tfmod.gettempdir(), "pl_test_senders.db")
        _st2 = pl_mod.State(_db2)
        try:
            _st2.remember_sender("shop@example.com")
            _st2.remember_sender("shop@example.com")
            _st2.remember_sender("")
            _st2.remember_sender(None)
            _rows = _st2.conn.execute(
                "SELECT sender, first_seen, last_seen "
                "FROM mail_senders").fetchall()
            check("Absender-DB: jeder Absender genau einmal",
                  len(_rows) == 1 and _rows[0][0] == "shop@example.com",
                  str(_rows))
            check("Absender-DB: first_seen und last_seen gefuellt",
                  bool(_rows) and bool(_rows[0][1]) and bool(_rows[0][2]),
                  str(_rows))
        except Exception as e:
            check("Absender-DB: jeder Absender genau einmal", False, str(e))
        finally:
            try:
                _st2.conn.close()
            except Exception:
                pass
            try:
                os.unlink(_db2)
            except OSError:
                pass

        # 9. ensure_tag: Nach dem Anlegen zaehlt der ID aus der Tag-LISTE,
        #    nicht der (bewusst vergiftete) ID aus der Anlege-Antwort -
        #    sonst zeigt ezBookkeeping '# <ID>' statt des Tag-Namens.
        _ebk = pl_mod.EzBookkeeping(types.SimpleNamespace(
            ebk_url="http://127.0.0.1:%d" % EBK_PORT, ebk_token="tok",
            ebk_timezone="Europe/Berlin"))
        _tid = _ebk.ensure_tag("neuertest")
        check("ensure_tag: ID aus der Liste statt der Anlege-Antwort",
              _tid == "504", _tid)
        _tid2 = _ebk.ensure_tag("neuertest")
        check("ensure_tag: zweiter Aufruf ohne Neuanlage",
              _tid2 == "504" and len(MOCK_TAGS) == 4,
              str((_tid2, sorted(MOCK_TAGS))))
    finally:
        bridge.terminate()
        try:
            out, _ = bridge.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            bridge.kill()
            out, _ = bridge.communicate()
        print("--- Bruecken-Log ---")
        print(out)

    if failures:
        print("\n%d Test(s) fehlgeschlagen." % len(failures))
        return 1
    print("\nAlle End-to-End-Tests bestanden.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
