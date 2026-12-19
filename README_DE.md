> **STATUS: ALPHA (v0.0.1) — NOCH NICHT FERTIG.** Dieses Projekt befindet
> sich in der frühen Testphase. Es kann unvollständig oder fehlerhaft sein
> und die Brücke kann falsche, fehlende oder doppelte Buchungen erzeugen.
> **Nicht** mit echten Buchhaltungsdaten verwenden. Keine Gewährleistung —
> siehe `LICENSE` und `NOTICE`.

[English](README.md) | Deutsch

# Paperless-ngx â†’ ezBookkeeping BrÃ¼cke

Ein kleiner, selbst gehosteter BrÃ¼ckendienst, der Rechnungen aus Paperless-ngx
automatisch in ezBookkeeping verbucht. Er lÃ¤uft vollstÃ¤ndig lokal im eigenen
Netzwerk und benÃ¶tigt weder Cloud-Dienste noch KI-Modelle.

```
Mail-Anhang (PDF)
      |
      v
Paperless-ngx (OCR, Tag/Dokumenttyp "Rechnung")
      |  Workflow-Webhook (Document Added)
      v
BrÃ¼ckendienst (dieses Skript)
   |  1. Dokument + OCR-Text Ã¼ber die Paperless-REST-API laden
   |  2. Betrag und Datum aus dem OCR-Text extrahieren (Regeln, kein LLM)
   |  3. Kategorie anhand des Absenders zuordnen
   |  4. Buchung Ã¼ber die ezBookkeeping-REST-API anlegen
   v
ezBookkeeping (Ausgangsbuchung mit Tag "Paperless")
```

## Eigenschaften

- Nur Python-Standardbibliothek, keine pip-AbhÃ¤ngigkeiten (Python â‰¥ 3.9)
- Idempotent: jede Paperless-Dokument-ID wird nur genau einmal gebucht (SQLite)
- Doppelte Absicherung: der Dokumenttyp wird serverseitig noch einmal geprÃ¼ft
- Konservativ: wird kein Betrag gefunden, wird nicht gebucht, sondern geloggt
- Alle automatisch erzeugten Buchungen erhalten ein Tag (Standard: "Paperless")
  und einen Kommentar mit Referenz auf das Paperless-Dokument

## Vorbereitung

### 1. ezBookkeeping: API-Token aktivieren und erzeugen

Der API-Token muss manuell erzeugt werden, bevor die BrÃ¼cke (oder der
LXC-Installer) konfiguriert wird:

1. API-Token-Funktion in der Serverkonfiguration aktivieren und
   ezBookkeeping neu starten â€“ ohne diesen Schritt fehlt die Funktion in
   der WeboberflÃ¤che:
   - LXC-Installation: in `/opt/ezbookkeeping/conf/ezbookkeeping.ini`
     im Abschnitt `[security]` den Eintrag `enable_generate_api_token = true`
     ergÃ¤nzen
   - Docker: Umgebungsvariable `EBK_SECURITY_ENABLE_API_TOKEN=true` setzen
2. In der WeboberflÃ¤che: Benutzer-Einstellungen â†’ Sicherheit â†’
   â€žAPI-Token generierenâ€œ. Das Token wird **nur einmal** angezeigt und muss
   sofort kopiert werden. Es wird spÃ¤ter als `EBK_TOKEN` gesetzt.
3. Notieren Sie die ID des Kontos, auf das die Ausgaben gebucht werden sollen
   (`EBK_ACCOUNT_ID`). Die ID steht in der URL, wenn Sie ein Konto in der
   WeboberflÃ¤che Ã¶ffnen. Der LXC-Installer liest die Kontenliste per API ein
   und bietet die Konten zur Auswahl an.

### 2. Paperless-ngx: API-Token erzeugen

1. Als Administrator: Einstellungen â†’ API-Zugriff â†’ Token erstellen.
   Das Token wird spÃ¤ter als `PAPERLESS_TOKEN` gesetzt.

### 3. Workflow in Paperless-ngx anlegen

Einstellungen â†’ Workflows â†’ Neuer Workflow:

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
braucht der BrÃ¼ckendienst keine Ã¶ffentliche Erreichbarkeit; Paperless erlaubt
Webhooks an interne Adressen standardmÃ¤ÃŸig.

## Konfiguration

Kopieren Sie `.env.example` zu `.env` und tragen Sie Ihre Werte ein:

| Variable | Pflicht | Bedeutung |
| --- | --- | --- |
| `WEBHOOK_TOKEN` | ja | Geheimnis fÃ¼r den Webhook (Header `X-Webhook-Token`) |
| `PAPERLESS_URL` | ja | Basis-URL der Paperless-ngx-Instanz |
| `PAPERLESS_TOKEN` | ja | Paperless-API-Token |
| `EBK_URL` | ja | Basis-URL der ezBookkeeping-Instanz |
| `EBK_TOKEN` | ja | ezBookkeeping-API-Token (Bearer) |
| `EBK_ACCOUNT_ID` | ja | ID des Buchungskontos fÃ¼r Ausgaben |
| `EBK_DEFAULT_CATEGORY` | nein | Kategorie fÃ¼r nicht zugeordnete Absender |
| `CATEGORY_MAP` | nein | JSON: Absender-SchlÃ¼sselwÃ¶rter â†’ Kategoriename (siehe unten) |
| `EBK_TAG_NAME` | nein | Tag fÃ¼r Auto-Buchungen (Standard: `Paperless`; wird bei Bedarf angelegt) |
| `EBK_TIMEZONE` | nein | Zeitzone (Standard: `Europe/Berlin`) |
| `REQUIRED_DOCUMENT_TYPE` | nein | ZusÃ¤tzliche PrÃ¼fung des Dokumenttyps aufseiten der BrÃ¼cke |
| `STATE_DB` | nein | Pfad der SQLite-Idempotenz-Datenbank (Standard: `state.db`) |
| `BRIDGE_HOST` / `BRIDGE_PORT` | nein | Listen-Adresse (Standard: `0.0.0.0:8080`) |
| `DRY_RUN` | nein | `true`: nur loggen, nicht buchen (zum Testen) |
| `AMOUNT_STRICT` | nein | `true` (Standard): nur Stichwort-gebundene BetrÃ¤ge; `false`: RÃ¼ckfall auf grÃ¶ÃŸten WÃ¤hrungsbetrag |

Beispiel fÃ¼r `CATEGORY_MAP`:

```json
[{"category": "Strom", "match": ["Stadtwerke", "Energie"]},
 {"category": "Internet", "match": ["Vodafone", "Telekom"]}]
```

Die SchlÃ¼sselwÃ¶rter werden gegen Absendername und Dokumenttitel geprÃ¼ft
(GroÃŸ-/Kleinschreibung ist egal). Die Kategorienamen mÃ¼ssen in ezBookkeeping
existieren (Unterkategorien werden einbezogen).

## Betrieb

### Proxmox-LXC (Installer-Skript)

`create-bridge-lxc.sh` wird auf dem Proxmox-VE-Host als root ausgefÃ¼hrt,
legt einen kleinen unprivilegierten Debian-12-LXC an und installiert den
Dienst vollstÃ¤ndig automatisch:

- alle Werte werden interaktiv abgefragt (URLs, API-Tokens, Konto,
  Kategorien) oder aus einer fertigen `.env` per `--env-file` Ã¼bernommen
- optionaler Netzwerk-Scan nach Paperless-ngx und ezBookkeeping im lokalen /24
- Konto-Auswahl (EBK_ACCOUNT_ID) direkt per ezBookkeeping-API
- Token-Validierung gegen beide APIs schon wÃ¤hrend der Installation
- automatischer Verbindungstest nach der Installation: Paperless-Lesezugriff
  und Testbuchung von 0,01 EUR auf das Buchungskonto (optional wird die
  Testbuchung sofort wieder entfernt)
- holt das TLS-Zertifikat der ezBookkeeping-Instanz, prÃ¼ft den Hostnamen
  gegen das SAN und richtet bei Abweichung automatisch einen
  `/etc/hosts`-Eintrag im Container ein (keine Code-Ã„nderung am Dienst nÃ¶tig)
- installiert den Dienst als systemd-Unit (`paperless-ebk-bridge`) und
  prÃ¼ft am Ende `/healthz`

```bash
bash create-bridge-lxc.sh                       # interaktiv
bash create-bridge-lxc.sh --env-file .env      # fertige .env verwenden
bash create-bridge-lxc.sh --env-file .env --state-db state.db
```

Geheimnisse landen ausschlieÃŸlich in `/opt/paperless-ebk-bridge/.env` im
Container (chmod 600); der Installer gibt sie nie aus. Mit `--state-db`
eine bestehende Idempotenz-Datenbank Ã¼bernehmen, damit bereits gebuchte
Dokumente nicht ein zweites Mal gebucht werden.

### Direkt

```bash
python3 paperless_ebk_bridge.py
```

### Systemd-Dienst (LXC/VM)

```ini
# /etc/systemd/system/paperless-ebk-bridge.service
[Unit]
Description=Paperless-ngx zu ezBookkeeping Bruecke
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

(Dabei das Skript nach `/app` mounten und `STATE_DB=/data/state.db` setzen.)

## Testen

```bash
# Extraktionstests (ohne Server und ohne Konfiguration)
python3 paperless_ebk_bridge.py --selftest

# Kompletter Ablauf gegen simulierte APIs (ohne echte Systeme)
python3 test_bridge.py

# Erster Probelauf gegen die echten Systeme: nur loggen, nicht buchen
DRY_RUN=true python3 paperless_ebk_bridge.py

# Webhook von Hand auslÃ¶sen
curl -X POST http://<bruecken-host>:8080/webhook/paperless \
  -H "Content-Type: application/json" \
  -H "X-Webhook-Token: <Ihr-Webhook-Token>" \
  -d '{"event": "document_added", "id": "42", "title": "Testrechnung"}'
```

## Empfohlene Arbeitsweise

1. Starten Sie zunÃ¤chst mit `DRY_RUN=true` und schicken Sie einige
   Rechnungen durch die Pipeline, bis Betrag und Datum zuverlÃ¤ssig erkannt
   werden.
2. Lassen Sie den Standard `AMOUNT_STRICT=true` aktiviert. Rechnungen ohne
   erkannten Betrag landen dann bewusst nicht in der Buchhaltung, sondern
   nur im Log.
3. PrÃ¼fen Sie vor dem Monatsabschluss die Buchungen mit dem Tag `Paperless`.
   Die Kommentarzeile enthÃ¤lt die Paperless-Dokument-ID und den Titel, sodass
   jede Buchung dem Beleg eindeutig zugeordnet werden kann.
4. Erweitern Sie `CATEGORY_MAP` schrittweise um Ihre wiederkehrenden
   Rechnungssteller.

## Grenzen und Ausblick

- Die Betragsextraktion basiert auf OCR-Text und Stichworten (â€žRechnungsbetragâ€œ,
  â€žGesamtbetragâ€œ, â€žTotal dueâ€œ usw.). Bei ungewÃ¶hnlich formatierten Rechnungen
  kann sie scheitern; dann wird nicht gebucht (im Strict-Modus).
- E-Rechnungen (ZUGFeRD/Factur-X) enthalten die Rechnungsdaten als
  strukturiertes XML. Eine spÃ¤tere Erweiterung kann dieses XML direkt
  auswerten, was die Extraktion fehlerfrei machen wÃ¼rde; die dazu passenden
  Daten lassen sich Ã¼ber benutzerdefinierte Felder aus einem
  E-Rechnungs-Plugin in Paperless-ngx in den Workflow bringen.
- GelÃ¶schte Paperless-Dokumente werden in ezBookkeeping nicht automatisch
  mitgelÃ¶scht; die Buchung trÃ¤gt jedoch die Referenz fÃ¼r einen manuellen
  Abgleich.

## Lizenz & Hinweise

- **Lizenz:** MIT â€” siehe `LICENSE`. Nutzung, Ã„nderung und Weitergabe mit
  Namensnennung erlaubt.
- **KI-Erstellung:** Alle Inhalte wurden mit UnterstÃ¼tzung eines groÃŸen
  Sprachmodells (Mistral AI) auf Anweisung des Repository-Inhabers erstellt
  und von ihm in einer echten Umgebung geprÃ¼ft â€” siehe `NOTICE`.
- **Keine automatisierte KI-Verarbeitung:** Crawling, Aufnahme in
  Trainingsdaten oder Nachtrainieren von Modellen mit diesen Inhalten ist
  ausdrÃ¼cklich nicht gestattet; die Lizenz gilt fÃ¼r die Nutzung durch
  natÃ¼rliche Personen (Details: `NOTICE`).
- **Keine GewÃ¤hrleistung:** Bereitstellung â€žwie besehenâ€œ ohne Haftung;
  vor Produktivbetrieb `DRY_RUN=true` verwenden und Buchungen (Tag
  â€žPaperlessâ€œ) regelmÃ¤ÃŸig gegenprÃ¼fen.
- **Keine Verbindung** zu Paperless-ngx oder ezBookkeeping; beide sind
  unabhÃ¤ngige Projekte ihrer Betreiber.
- Der BrÃ¼ckendienst vertraut dem Workflow-Filter, prÃ¼ft aber zusÃ¤tzlich den
  Dokumenttyp (`REQUIRED_DOCUMENT_TYPE`), falls konfiguriert.
