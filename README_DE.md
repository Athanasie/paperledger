> **STATUS: ALPHA (v0.0.1) — NOCH NICHT FERTIG.** Dieses Projekt befindet
> sich in der frühen Testphase. Es kann unvollständig oder fehlerhaft sein
> und die Brücke kann falsche, fehlende oder doppelte Buchungen erzeugen.
> **Nicht** mit echten Buchhaltungsdaten verwenden. Keine Gewährleistung —
> siehe `LICENSE` und `NOTICE`.

[English](README.md) | Deutsch

# Paperledger

Ein kleiner, selbst gehosteter Dienst, der Rechnungen und Belege aus der
Dokumentenverwaltung automatisch in die Buchhaltung verbucht — aktuell aus Paperless-ngx
automatisch in ezBookkeeping verbucht. Er läuft vollständig lokal im eigenen
Netzwerk und benötigt weder Cloud-Dienste noch KI-Modelle.

```
Mail-Anhang (PDF)
      |
      v
Paperless-ngx (OCR, Tag/Dokumenttyp "Rechnung")
      |  Workflow-Webhook (Document Added)
      v
Brückendienst (dieses Skript)
   |  1. Dokument + OCR-Text über die Paperless-REST-API laden
   |  2. Betrag und Datum aus dem OCR-Text extrahieren (Regeln, kein LLM)
   |  3. Kategorie anhand des Absenders zuordnen
   |  4. Buchung über die ezBookkeeping-REST-API anlegen
   v
ezBookkeeping (Ausgangsbuchung mit Tag "Paperless")
```

## Eigenschaften

- Nur Python-Standardbibliothek, keine pip-Abhängigkeiten (Python ≥ 3.9)
- Idempotent: jede Paperless-Dokument-ID wird nur genau einmal gebucht (SQLite)
- Doppelte Absicherung: der Dokumenttyp wird serverseitig noch einmal geprüft
- Konservativ: wird kein Betrag gefunden, wird nicht gebucht, sondern geloggt
- Alle automatisch erzeugten Buchungen erhalten ein Tag (Standard: "Paperless")
  und einen Kommentar mit Referenz auf das Paperless-Dokument

## Vorbereitung

### 1. ezBookkeeping: API-Token aktivieren und erzeugen

Der API-Token muss manuell erzeugt werden, bevor die Brücke (oder der
LXC-Installer) konfiguriert wird:

1. API-Token-Funktion in der Serverkonfiguration aktivieren und
   ezBookkeeping neu starten – ohne diesen Schritt fehlt die Funktion in
   der Weboberfläche:
   - LXC-Installation: in `/opt/ezbookkeeping/conf/ezbookkeeping.ini`
     im Abschnitt `[security]` den Eintrag `enable_generate_api_token = true`
     ergänzen
   - Docker: Umgebungsvariable `EBK_SECURITY_ENABLE_API_TOKEN=true` setzen
2. In der Weboberfläche: Benutzer-Einstellungen → Sicherheit →
   „API-Token generieren“. Das Token wird **nur einmal** angezeigt und muss
   sofort kopiert werden. Es wird später als `EBK_TOKEN` gesetzt.
3. Notieren Sie die ID des Kontos, auf das die Ausgaben gebucht werden sollen
   (`EBK_ACCOUNT_ID`). Die ID steht in der URL, wenn Sie ein Konto in der
   Weboberfläche öffnen. Der LXC-Installer liest die Kontenliste per API ein
   und bietet die Konten zur Auswahl an.

### 2. Paperless-ngx: API-Token erzeugen

1. Als Administrator: Einstellungen → API-Zugriff → Token erstellen.
   Das Token wird später als `PAPERLESS_TOKEN` gesetzt.

### 3. Workflow in Paperless-ngx anlegen

Einstellungen → Workflows → Neuer Workflow:

- Trigger: Document Added
- Filter: Dokumenttyp = Rechnung (oder Ihr entsprechender Typ/Tag)
- Aktion: Webhook
  - URL: `http://<bruecken-host>:8080/webhook/paperless`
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
  - Header: `X-Webhook-Token: <Ihr-Webhook-Token>` (gleicher Wert wie
    `WEBHOOK_TOKEN` in der .env)

Hinweis: Da die Webhook-URL nur aus Ihrem internen Netz aufgerufen wird,
braucht der Brückendienst keine öffentliche Erreichbarkeit; Paperless erlaubt
Webhooks an interne Adressen standardmäßig.

## Konfiguration

Kopieren Sie `.env.example` zu `.env` und tragen Sie Ihre Werte ein:

| Variable | Pflicht | Bedeutung |
| --- | --- | --- |
| `WEBHOOK_TOKEN` | ja | Geheimnis für den Webhook (Header `X-Webhook-Token`) |
| `PAPERLESS_URL` | ja | Basis-URL der Paperless-ngx-Instanz |
| `PAPERLESS_TOKEN` | ja | Paperless-API-Token |
| `EBK_URL` | ja | Basis-URL der ezBookkeeping-Instanz |
| `EBK_TOKEN` | ja | ezBookkeeping-API-Token (Bearer) |
| `EBK_ACCOUNT_ID` | ja | ID des Buchungskontos für Ausgaben |
| `EBK_DEFAULT_CATEGORY` | nein | Kategorie für nicht zugeordnete Absender |
| `CATEGORY_MAP` | nein | JSON: Absender-Schlüsselwörter → Kategoriename (siehe unten) |
| `EBK_TAG_NAME` | nein | Tag für Auto-Buchungen (Standard: `Paperless`; wird bei Bedarf angelegt) |
| `EBK_TIMEZONE` | nein | Zeitzone (Standard: `Europe/Berlin`) |
| `REQUIRED_DOCUMENT_TYPE` | nein | Zusätzliche Prüfung des Dokumenttyps aufseiten der Brücke |
| `STATE_DB` | nein | Pfad der SQLite-Idempotenz-Datenbank (Standard: `state.db`) |
| `BRIDGE_HOST` / `BRIDGE_PORT` | nein | Listen-Adresse (Standard: `0.0.0.0:8080`) |
| `DRY_RUN` | nein | `true`: nur loggen, nicht buchen (zum Testen) |
| `AMOUNT_STRICT` | nein | `true` (Standard): nur Stichwort-gebundene Beträge; `false`: Rückfall auf größten Währungsbetrag |

Beispiel für `CATEGORY_MAP`:

```json
[{"category": "Strom", "match": ["Stadtwerke", "Energie"]},
 {"category": "Internet", "match": ["Vodafone", "Telekom"]}]
```

Die Schlüsselwörter werden gegen Absendername und Dokumenttitel geprüft
(Groß-/Kleinschreibung ist egal). Die Kategorienamen müssen in ezBookkeeping
existieren (Unterkategorien werden einbezogen).

## Betrieb

### Proxmox-LXC (Installer-Skript)

`paperledger-installer.sh` wird auf dem Proxmox-VE-Host als root ausgeführt,
legt einen kleinen unprivilegierten Debian-12-LXC an und installiert den
Dienst vollständig automatisch:

- alle Werte werden interaktiv abgefragt (URLs, API-Tokens, Konto,
  Kategorien) oder aus einer fertigen `.env` per `--env-file` übernommen
- optionaler Netzwerk-Scan nach Paperless-ngx und ezBookkeeping im lokalen /24
- Konto-Auswahl (EBK_ACCOUNT_ID) direkt per ezBookkeeping-API
- Token-Validierung gegen beide APIs schon während der Installation
- automatischer Verbindungstest nach der Installation: Paperless-Lesezugriff
  und Testbuchung von 0,01 EUR auf das Buchungskonto (optional wird die
  Testbuchung sofort wieder entfernt)
- holt das TLS-Zertifikat der ezBookkeeping-Instanz, prüft den Hostnamen
  gegen das SAN und richtet bei Abweichung automatisch einen
  `/etc/hosts`-Eintrag im Container ein (keine Code-Änderung am Dienst nötig)
- installiert den Dienst als systemd-Unit (`paperledger`) und
  prüft am Ende `/healthz`

```bash
bash paperledger-installer.sh                       # interaktiv
bash paperledger-installer.sh --env-file .env      # fertige .env verwenden
bash paperledger-installer.sh --env-file .env --state-db state.db
```

Geheimnisse landen ausschließlich in `/opt/paperledger/.env` im
Container (chmod 600); der Installer gibt sie nie aus. Mit `--state-db`
eine bestehende Idempotenz-Datenbank übernehmen, damit bereits gebuchte
Dokumente nicht ein zweites Mal gebucht werden.

### Direkt

```bash
python3 paperledger.py
```

### Systemd-Dienst (LXC/VM)

```ini
# /etc/systemd/system/paperledger.service
[Unit]
Description=Paperless-ngx zu ezBookkeeping Bruecke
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

(Dabei das Skript nach `/app` mounten und `STATE_DB=/data/state.db` setzen.)

## Testen

```bash
# Extraktionstests (ohne Server und ohne Konfiguration)
python3 paperledger.py --selftest

# Kompletter Ablauf gegen simulierte APIs (ohne echte Systeme)
python3 test_paperledger.py

# Erster Probelauf gegen die echten Systeme: nur loggen, nicht buchen
DRY_RUN=true python3 paperledger.py

# Webhook von Hand auslösen
curl -X POST http://<bruecken-host>:8080/webhook/paperless \
  -H "Content-Type: application/json" \
  -H "X-Webhook-Token: <Ihr-Webhook-Token>" \
  -d '{"event": "document_added", "id": "42", "title": "Testrechnung"}'
```

## Empfohlene Arbeitsweise

1. Starten Sie zunächst mit `DRY_RUN=true` und schicken Sie einige
   Rechnungen durch die Pipeline, bis Betrag und Datum zuverlässig erkannt
   werden.
2. Lassen Sie den Standard `AMOUNT_STRICT=true` aktiviert. Rechnungen ohne
   erkannten Betrag landen dann bewusst nicht in der Buchhaltung, sondern
   nur im Log.
3. Prüfen Sie vor dem Monatsabschluss die Buchungen mit dem Tag `Paperless`.
   Die Kommentarzeile enthält die Paperless-Dokument-ID und den Titel, sodass
   jede Buchung dem Beleg eindeutig zugeordnet werden kann.
4. Erweitern Sie `CATEGORY_MAP` schrittweise um Ihre wiederkehrenden
   Rechnungssteller.

## Grenzen und Ausblick

- Die Betragsextraktion basiert auf OCR-Text und Stichworten („Rechnungsbetrag“,
  „Gesamtbetrag“, „Total due“ usw.). Bei ungewöhnlich formatierten Rechnungen
  kann sie scheitern; dann wird nicht gebucht (im Strict-Modus).
- E-Rechnungen (ZUGFeRD/Factur-X) enthalten die Rechnungsdaten als
  strukturiertes XML. Eine spätere Erweiterung kann dieses XML direkt
  auswerten, was die Extraktion fehlerfrei machen würde; die dazu passenden
  Daten lassen sich über benutzerdefinierte Felder aus einem
  E-Rechnungs-Plugin in Paperless-ngx in den Workflow bringen.
- Gelöschte Paperless-Dokumente werden in ezBookkeeping nicht automatisch
  mitgelöscht; die Buchung trägt jedoch die Referenz für einen manuellen
  Abgleich.

## Lizenz & Hinweise

- **Lizenz:** MIT — siehe `LICENSE`. Nutzung, Änderung und Weitergabe mit
  Namensnennung erlaubt.
- **KI-Erstellung:** Alle Inhalte wurden mit Unterstützung eines großen
  Sprachmodells (Mistral AI) auf Anweisung des Repository-Inhabers erstellt
  und von ihm in einer echten Umgebung geprüft — siehe `NOTICE`.
- **Keine automatisierte KI-Verarbeitung:** Crawling, Aufnahme in
  Trainingsdaten oder Nachtrainieren von Modellen mit diesen Inhalten ist
  ausdrücklich nicht gestattet; die Lizenz gilt für die Nutzung durch
  natürliche Personen (Details: `NOTICE`).
- **Keine Gewährleistung:** Bereitstellung „wie besehen“ ohne Haftung;
  vor Produktivbetrieb `DRY_RUN=true` verwenden und Buchungen (Tag
  „Paperless“) regelmäßig gegenprüfen.
- **Keine Verbindung** zu Paperless-ngx oder ezBookkeeping; beide sind
  unabhängige Projekte ihrer Betreiber.
- Der Brückendienst vertraut dem Workflow-Filter, prüft aber zusätzlich den
  Dokumenttyp (`REQUIRED_DOCUMENT_TYPE`), falls konfiguriert.
