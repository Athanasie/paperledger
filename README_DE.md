> **STATUS: BETA (v0.1.0) — IN TESTPHASE.** Die Kernfunktionen stehen, aber
> dieses Projekt befindet sich weiterhin in der Beta-Phase. Die Brücke kann
> falsche, fehlende oder doppelte Buchungen erzeugen — prüfen Sie die
> Buchungen mit dem Tag „Paperless“, bevor Sie den Monat abschließen.
> Keine Gewährleistung — siehe `LICENSE` und `NOTICE`.

[English](README.md) | Deutsch | [Changelog](CHANGELOG.md)

# Paperledger

Ein kleiner, selbst gehosteter Dienst, der Rechnungen und Belege aus der
Dokumentenverwaltung automatisch in die Buchhaltung verbucht — aktuell von
Paperless-ngx nach ezBookkeeping oder SparkyBudget (frei wählbares
Buchungsziel). Er läuft vollständig lokal im eigenen
Netzwerk und benötigt weder Cloud-Dienste noch KI-Modelle.

**Community:** Zum [Paperledger-Discord](https://discord.gg/xyuwy6znat) —
Fragen, Bug-Meldungen und alles rund ums Projekt.

```
Mail-Postfach (IMAP) ───────────┐  Rechnungsmails: Mailtext oder PDF-
                                 |  Anhang (auch via Paperless)
Paperless-ngx (OCR, Tag/         |
Dokumenttyp "Rechnung")         |
      |  Workflow-Webhook        |
      v                          v
Brückendienst (dieses Skript)
   |  1. Dokument + OCR-Text über die Paperless-REST-API laden
   |     oder die Mail über IMAP abrufen
   |  2. Betrag und Datum aus dem Text extrahieren (Regeln, kein LLM)
   |  3. Kategorie anhand des Absenders zuordnen
   |  4. Buchung über die ezBookkeeping-REST-API und/oder SparkyBudget
   |     anlegen — je Instanz und je Absender
      v
ezBookkeeping / SparkyBudget (Ausgangsbuchung mit Tag "paperledger")
```

## Eigenschaften

- Nur Python-Standardbibliothek, keine pip-Abhängigkeiten (Python ≥ 3.9)
- Zwei Quellen: der Paperless-ngx-Webhook und ein direkter Mail-Import
  (IMAP) — entweder oder beide; PDF-Anhänge können zuerst nach
  Paperless-ngx gehen (OCR + Webhook) oder direkt aus dem Mailtext
  gebucht werden; ignorierte Mails bleiben ungelesen im Postfach
- Frei wählbares Buchungsziel je Instanz UND je Absender: ezBookkeeping,
  SparkyBudget oder Firefly III — einzeln oder parallel
- Idempotent: jedes Paperless-Dokument und jede Mail wird nur genau
  einmal gebucht (SQLite)
- Doppelte Absicherung: der Dokumenttyp wird serverseitig noch einmal geprüft
- Konservativ: wird kein Betrag gefunden, wird nicht gebucht, sondern
  geloggt; ein optionaler Betrags-Limit (`MAX_BOOKING_EUR`) lehnt
  unplausible Beträge ab
- Alle automatisch erzeugten Buchungen erhalten zwei Tags — den Basis-Tag
  (Standard: "paperledger") und den Quellen-Tag ("paperless" oder "mail") —
  sowie einen Kommentar mit Referenz auf Dokument oder Mail
- Einrichtungsseite mit E-Mail-Login, optionaler 2FA (TOTP), weiteren
  Accounts mit feinen Rechten, Backups, Auto-Updates, einem Reset
  und einer optionalen periodischen Info-Mail (gebuchte Rechnungen,
  Statistiken, Updates, Warnungen aus dem Log)

## Screenshots

**Login: E-Mail + Passwort (optional 2FA); der Account wird beim ersten
Besuch angelegt**
![Login](docs/img/login.png)

**Ersteinrichtung: Dienste wählen, URLs und Token eintragen - alles
wird live geprüft**
![Ersteinrichtung](docs/img/setup-initial.png)

**Hauptseite einer konfigurierten Instanz: Verbindungstest mit
0,01-EUR-Testbuchung, Verlauf und Protokoll**
![Hauptseite](docs/img/main-page.png)

**Verbindungstest: Paperless-Lesezugriff, 0,01-EUR-Testbuchung und die
Workflow-Anleitung**
![Verbindungstest](docs/img/connection-test.png)

**Verlauf: die letzten Buchungen der Brücke**
![Verlauf](docs/img/history.png)

**Einstellungen - Allgemein: Sprache, Erscheinungsbild, Warnfrist für
den Token und das Buchungs-Verhalten (Zeitzone, Betrags-Limit,
Demo-Modus (DRY_RUN), strenge Beträge, Beleg-Anhänge)**
![Einstellungen: Allgemein](docs/img/settings-general.png)

**Einstellungen - Dienste -> Auswahl: Quellen (Paperless-ngx,
Mail-Import) und Buchungsziele (ezBookkeeping, SparkyBudget,
Firefly III) per Häkchen - mehrere Ziele buchen einfach parallel;
ein frisch angekreuzter Dienst zeigt seine Unterseite sofort**
![Einstellungen: Dienste](docs/img/settings-booking.png)

**Einstellungen - Account: eigene E-Mail/Passwort, 2FA und weitere
Accounts mit ihren Rechten**
![Einstellungen: Account](docs/img/settings-account.png)

**Einstellungen - Mail-Konto: SMTP zum Senden (Passwort-Reset-Mails
und die periodische Info-Mail), IMAP für den Rechnungs-Import, mit
Sende-/Empfangstest - dazu die Info-Mail mit Häufigkeit und
Inhalt-Häkchen**
![Einstellungen: Mail](docs/img/settings-mail.png)

**Einstellungen - Dienste -> Mail-Import: Prüfintervall, Blacklist,
Betreff-Keywords und eine Analyse ohne Buchung**
![Einstellungen: Mail-Import](docs/img/settings-mailimport.png)

**Einstellungen - Dienste -> Paperless-ngx: optional, ohne Verlust der
gespeicherten Daten ein-/ausschaltbar**
![Einstellungen: Paperless-ngx](docs/img/settings-paperless.png)

**Einstellungen - Dienste -> Zuordnung: Kategorie, Konto und
Buchungsziel je Absender - erkannt aus Paperless-ngx-Korrespondenten
und bereits verarbeiteten Mails**
![Einstellungen: Zuordnung](docs/img/settings-booking.png)

**Einstellungen - Backups: anlegen, wiederherstellen, umbenennen und
löschen - und der Reset (Signalfarbe Rot), der die
Dienst-Konfiguration löscht**
![Einstellungen: Backups](docs/img/settings-backups.png)

**Einstellungen - Updates: Kanal, Update-Knopf, Auto-Updates mit
Häufigkeit und Uhrzeit**
![Einstellungen: Updates](docs/img/settings-updates.png)

**Workflow-Anleitung für den Paperless-ngx-Webhook (mit kopierfertigen
Platzhaltern)**
![Workflow-Anleitung für Paperless-ngx](docs/img/workflow-instructions.png)

**Aktivitätsprotokoll: empfangene Webhooks, verarbeitete Dokumente,
Buchungen und Update-Läufe - ohne Daten aus Paperless-ngx oder
ezBookkeeping auszulesen**
![Aktivitätsprotokoll](docs/img/activity-log.png)

## Referenz für die Einrichtung

**Vor der Installation muss nichts vorbereitet werden.** Der LXC-Installer
fragt nur die Proxmox-Daten ab (CT-ID, Storage, Netzwerk). Alle URLs,
API-Tokens und Buchungsoptionen werden danach auf der Einrichtungsseite
(`http(s)://<LXC-IP>:8081`, durch ein E-Mail- und Passwort-Login geschützt)
eingetragen — jeder Wert wird dort live gegen Ihre Dienste geprüft, und
Hinweise zeigen, wo er zu finden ist. Die Abschnitte unten sind die
Referenz für diese Phase — die Schritte sind erst nötig, wenn die
Einrichtungsseite die Werte abfragt. Welche davon gelten, hängt davon ab,
was Sie auf der ersten Seite gewählt haben: **ezBookkeeping** nur als
Buchungsziel (Abschnitt 1), **Paperless-ngx** für den Dokument-Weg
(Abschnitte 2–3), **SparkyBudget** braucht gar keine Vorbereitung — es
hat keine API-Tokens; die Einrichtungsseite meldet sich mit den
Web-Zugangsdaten an und liest Konten und Unterkategorien aus der
Weboberfläche. Das **Mail-Konto** (SMTP zum Senden, IMAP für den
Mail-Import) wird auf der Einstellungsseite eingerichtet — auch dafür
ist keine Vorbereitung nötig.

### 1. ezBookkeeping (nur wenn es eines Ihrer Buchungsziele ist): API-Token aktivieren und erzeugen

Der API-Token wird manuell erzeugt; die Einrichtungsseite fragt ihn später
als `EBK_TOKEN` ab:

1. API-Token-Funktion in der Serverkonfiguration aktivieren und
   ezBookkeeping neu starten – ohne diesen Schritt fehlt die Funktion in
   der Weboberfläche:
   - LXC-Installation: in `/opt/ezbookkeeping/conf/ezbookkeeping.ini`
     im Abschnitt `[security]` den Eintrag `enable_generate_api_token = true`
     ergänzen
   - Docker: Umgebungsvariable `EBK_SECURITY_ENABLE_API_TOKEN=true` setzen
2. In der Weboberfläche: Einstellungen → Sicherheit → Abschnitt
   „Gerätesitzungen“ → „Token generieren“. Das Token wird **nur einmal**
   angezeigt und muss sofort kopiert werden. Gültigkeit 1–365 Tage, ein
   dauerhaftes Token gibt es nicht. Tragen Sie das Ablaufdatum auch auf der
   Einrichtungsseite ein — sie zeigt einen Countdown und erinnert Sie
   rechtzeitig, ein neues Token zu erzeugen.
3. Notieren Sie die ID des Kontos, auf das die Ausgaben gebucht werden sollen
   (`EBK_ACCOUNT_ID`). Die Einrichtungsseite liest die Kontenliste per API
   ein und bietet die Konten zur Auswahl an.
4. Hinweis: ezBookkeeping akzeptiert für Buchungen nur **Unterkategorien**.
   Die Kategorien-Auswahl der Einrichtungsseite zeigt deshalb nur
   Ausgabe-Unterkategorien mit vollem Pfad; auch `CATEGORY_MAP`-Einträge
   müssen Unterkategorien benennen.

### Buchungsbelege (ezBookkeeping)

Paperledger kann jede ezBookkeeping-Buchung mit dem Beleg als Bild
versehen — einschalten unter Einstellungen → Allgemein
(`EBK_ATTACHMENTS`):

- Was angehängt wird: die Seiten der Rechnungs-PDF (Dokumente und
  Mail-Anhänge, bis 3 Seiten) oder bei reinen Text-Mails ein Rendering
  der Mail (Betreff, Absender, Datum, Text). ezBookkeeping nimmt nur
  Bilder — PDFs werden als JPEG gerendert (Qualität 85, 110 DPI, klein
  genug für Body-Limits von Reverse Proxys); `poppler-utils` installieren
  der Installer und der `update`-Befehl.
- Voraussetzungen: die ezBookkeeping-Adresse muss **https** sein (Belege
  werden nie unverschlüsselt gesendet, auch nicht im LAN), und in der
  `ezbookkeeping.ini` von ezBookkeeping muss `[features]
  enable_transaction_picture = true` stehen (Standard: aus).
- Best effort: Schlägt etwas fehl (Proxy, Feature deaktiviert, PDF ohne
  Text), wird trotzdem gebucht — nur ohne Beleg.
- Zeigt ezBookkeeping nach erfolgreichem Upload „Bild konnte nicht
  geladen werden": die ezBookkeeping-eigene Konfiguration
  `domain`/`root_url` prüfen — sie muss auf die externe https-URL
  zeigen. Abgebrochene Uploads mit irreführendem SSL-Fehler deuten auf
  ein kleines `client_max_body_size` am Reverse Proxy (ein 413 steht
  explizit im Protokoll).

### 2. Paperless-ngx: API-Token erzeugen

1. Oben rechts auf den Benutzernamen klicken → „Mein Profil“ →
   „API-Authentifizierungstoken“. Token kopieren oder neu generieren — der
   Token bleibt im Profil dauerhaft sichtbar und kann jederzeit kopiert
   werden; beim Neugenerieren wird der alte Token ungültig. Es gibt keine
   separaten Tokens; dieses Token wird als `PAPERLESS_TOKEN` gesetzt.

### 3. Workflow in Paperless-ngx anlegen

Dieser Schritt erfolgt nach der Einrichtungsseite: Sie zeigt diese
Anleitung am Ende noch einmal an — mit der echten Webhook-URL und dem
tatsächlichen Token Ihrer Installation.

In der Seitenleiste links: Arbeitsabläufe → „Arbeitsablauf hinzufügen“:

- Name (z. B. `Paperledger`), Sortierreihenfolge (z. B. `1`),
  „Aktiviert“ einschalten
- Auslöser: „Auslöser hinzufügen“ → Typ **Dokument hinzugefügt**.
  Optional Filter: „Erweiterte Filter“ → „Hat beliebige dieser Tags“ →
  z. B. Ihr Rechnungs-Tag
- Aktion: „Aktion hinzufügen“ → Typ **Webhook**
  - Webhook-URL: `http://<container-ip>:8080/webhook/paperless`
    (**http**, nicht https, Port **8080** — der Brückendienst, nicht die
    Einrichtungsseite auf Port 8081)
  - „Parameter für Webhook-Inhalt verwenden“ und
    „Webhook-Payload als JSON senden“ einschalten
  - Webhook-Parameter einzeln als Schlüssel/Wert-Paare anlegen (es gibt
    kein JSON-Eingabefeld). Die Platzhalter müssen exakt so heißen wie
    angegeben (`{{ doc_id }}`, **nicht** `{{ id }}` — unbekannte
    Platzhalter veranlassen Paperless, den kompletten Payload zu
    verwerfen, und die Bridge lehnt ihn ab):
    | Schlüssel | Wert |
    | --- | --- |
    | `event` | `document_added` |
    | `id` | `{{ doc_id }}` |
    | `title` | `{{ doc_title }}` |
    | `correspondent` | `{{ correspondent }}` |
    | `doc_url` | `{{ doc_url }}` |
  - Webhook-Kopfzeile: `X-Webhook-Token: <Ihr-Webhook-Token>` (gleicher Wert
    wie `WEBHOOK_TOKEN` in der .env)

„Dokument hinzugefügt“ feuert nur für **neue** Dokumente; vorhandene
Dokumente lassen sich mit dem auf der Einrichtungsseite gezeigten
manuellen `curl`-Befehl verarbeiten.

Hinweis: Da die Webhook-URL nur aus Ihrem internen Netz aufgerufen wird,
braucht der Brückendienst keine öffentliche Erreichbarkeit; Paperless erlaubt
Webhooks an interne Adressen standardmäßig.

## Konfiguration

Kopieren Sie `.env.example` zu `.env` und tragen Sie Ihre Werte ein:

| Variable | Pflicht | Bedeutung |
| --- | --- | --- |
| `WEBHOOK_TOKEN` | ja | Geheimnis für den Webhook (Header `X-Webhook-Token`) |
| `BOOKING_TARGET` | nein | Hauptziel (Standard-Ziel für Absender ohne eigene Zuordnung): `ebk` (Standard), `sparky` oder `firefly`; parallele Buchungen werden je Absender festgelegt (Kombinationen wie `both`/`all` bleiben in den Absender-Regeln gültig) |
| `ACTIVE_TARGETS` | nein | Komma-Liste der aktiven Ziele (z. B. `ebk,sparky,firefly`): welche Dienste zur Auswahl stehen; gepflegt von der Einrichtungsseite |
| `PAPERLESS_ENABLED` | nein | `false`: reiner Mail-Import ohne Paperless-ngx (der Webhook bleibt inaktiv) |
| `PAPERLESS_URL` | ja\*\* | Basis-URL der Paperless-ngx-Instanz |
| `PAPERLESS_TOKEN` | ja\*\* | Paperless-API-Token |
| `EBK_URL` | ja\* | Basis-URL der ezBookkeeping-Instanz |
| `EBK_TOKEN` | ja\* | ezBookkeeping-API-Token (Bearer) |
| `EBK_TOKEN_EXPIRY` | nein | Ablaufdatum (JJJJ-MM-TT) des EBK-Tokens; die Einrichtungsseite zeigt einen Countdown und warnt rechtzeitig |
| `EBK_ACCOUNT_ID` | ja\* | ID des Buchungskontos für Ausgaben |
| `EBK_DEFAULT_CATEGORY` | nein | Kategorie für nicht zugeordnete Absender |
| `SPARKY_URL` | ja\* | Basis-URL der SparkyBudget-Instanz |
| `SPARKY_USER` / `SPARKY_PASS` | ja\* | SparkyBudget-Web-Login (SparkyBudget hat keine API-Tokens) |
| `SPARKY_ACCOUNT_ID` | ja\* | SparkyBudget-Konto (AccountID), auf das gebucht wird |
| `SPARKY_ACCOUNT_NAME` | nein | Anzeigename des Kontos (wird automatisch gefüllt) |
| `SPARKY_DEFAULT_CATEGORY` | nein | SparkyBudget-Unterkategorie für nicht zugeordnete Absender |
| `FIREFLY_URL` | ja\* | Basis-URL der Firefly-III-Instanz |
| `FIREFLY_TOKEN` | ja\* | Firefly-III-Personal-Access-Token (Benutzermenü oben rechts → „Remote access and tokens" → „Create new token"; wird nur einmal angezeigt) |
| `FIREFLY_ACCOUNT_ID` | ja\* | Firefly-III-Konto (Asset), auf das gebucht wird |
| `FIREFLY_DEFAULT_CATEGORY` | nein | Firefly-III-Kategorie für nicht zugeordnete Absender |
| `CATEGORY_MAP` | nein | JSON: Absender-Regeln mit Kategorie (und bei Bedarf Konto, Ziel und Sparky-Kategorie); wird von der Einrichtungsseite aus der Absender-Zuordnung erzeugt (siehe unten) |
| `EBK_TAG_NAME` | nein | Basis-Tag für Auto-Buchungen (Standard: `paperledger`; wird bei Bedarf angelegt); jede Buchung erhält zusätzlich den Quellen-Tag `paperless` oder `mail`; der alte Standard "Paperless" wird automatisch migriert |
| `EBK_TIMEZONE` | nein | Zeitzone (Standard: `Europe/Berlin`) |
| `REQUIRED_DOCUMENT_TYPE` | nein | Zusätzliche Prüfung des Dokumenttyps aufseiten der Brücke |
| `MAX_BOOKING_EUR` | nein | Obergrenze je Buchung (Standard `0` = aus); größere Beträge werden nur geloggt |
| `MAILIMPORT_ENABLED` | nein | `true`: Rechnungsmails direkt aus dem Postfach (IMAP) buchen |
| `MAILIMPORT_INTERVAL` | nein | Prüfintervall in Sekunden (Standard `300`, mindestens 60) |
| `MAILIMPORT_MODE` | nein | `auto` (Standard: PDF-Anhang nach Paperless-ngx, sonst aus dem Mailtext buchen), `text` (nur Mailtext) oder `pdf` (nur PDF-Anhänge) |
| `MAILIMPORT_SINCE_DAYS` | nein | Wie viele Tage zurück das Postfach gescannt wird (Standard `7`) |
| `MAILIMPORT_UNSEEN_ONLY` | nein | `true` (Standard): nur ungelesene Mails berücksichtigen; ignorierte Mails bleiben ungelesen und werden beim nächsten Prüflauf wieder angesehen |
| `MAILIMPORT_BLOCKED` | nein | Blacklist: Komma-getrennte Absender/Domains, die nie gebucht werden (leer = alle erlaubt) |
| `MAILIMPORT_SUBJECTS` | nein | Komma-getrennte Betreff-Keywords; leer = Standardbegriffe (Rechnung, Invoice, ...) |
| `DIGEST_FREQ` | nein | Periodische Info-Mail an die `notify_to`-Adresse: `never` (Standard), `daily`, `weekly` oder `monthly` |
| `DIGEST_BOOKINGS` | nein | `true`: Info-Mail enthält die seit der letzten Mail gebuchten Rechnungen |
| `DIGEST_STATS` | nein | `true`: Info-Mail enthält Buchungs-Statistiken und den Fehler-Zähler |
| `DIGEST_UPDATES` | nein | `true`: Info-Mail enthält Version, Kanal, das letzte Update und das Update-Journal |
| `DIGEST_LOG` | nein | `true`: Info-Mail enthält Warnungen und Fehler aus dem Log |
| `STATE_DB` | nein | Pfad der SQLite-Idempotenz-Datenbank (Standard: `state.db`) |
| `BRIDGE_HOST` / `BRIDGE_PORT` | nein | Listen-Adresse (Standard: `0.0.0.0:8080`) |
| `DRY_RUN` | nein | `true`: nur loggen, nicht buchen (zum Testen) |
| `AMOUNT_STRICT` | nein | `true` (Standard): nur Stichwort-gebundene Beträge; `false`: Rückfall auf größten Währungsbetrag |
| `UPDATE_CHANNEL` | nein | Branch für den `update`-Befehl: `main` (Standard) oder `nightly` — auf der Einrichtungsseite einstellbar |
| `AUTO_UPDATE` | nein | `true`: ein systemd-Timer installiert neue Versionen automatisch (Backup + Rollback wie beim manuellen Update) |
| `AUTO_UPDATE_FREQ` | nein | `daily` (Standard), `weekly` (montags) oder `monthly` (jeweils am 1.) |
| `AUTO_UPDATE_TIME` | nein | Update-Uhrzeit in der lokalen Zeitzone (Standard `04:30`) |
| `AUTO_UPDATE_NIGHTLY` | nein | `true`: der Timer installiert auch Nightly-Builds (standardmäßig aus) |

\* nur für das gewählte Buchungsziel erforderlich; die Zugangsdaten des
anderen Ziels bleiben gespeichert, damit sich ohne Datenverlust
hin- und herwechseln lässt.

\*\* nur erforderlich, solange Paperless-ngx aktiviert ist.

Beispiel für `CATEGORY_MAP`:

```json
[{"category": "Strom", "match": ["Stadtwerke", "Energie"]},
 {"category": "Internet", "match": ["Vodafone", "Telekom"]},
 {"category": "SAV1", "target": "sparky", "sparky_category": "SAV1",
  "match": ["Streamingdienst"]}]
```

Die Schlüsselwörter werden gegen Absendername und Dokumenttitel geprüft
(Groß-/Kleinschreibung ist egal). Die Kategorienamen müssen in ezBookkeeping
existieren (Unterkategorien werden einbezogen); eine Regel mit
`"target": "sparky"` bucht stattdessen nach SparkyBudget mit eigener
Kategorie.

Dieses JSON müssen Sie nicht selbst schreiben: Die Einrichtungsseite
(„Absender aus Paperless-ngx laden“) listet jeden Absender mit
Kategorie-Auswahl — automatisch anhand des Namens vorbelegt — und erzeugt
genau diese Zuordnung aus der Auswahl (inklusive Ziel und Kategorie je
Absender).

## Betrieb

### Proxmox-LXC (Installer-Skript)

`paperledger-installer.sh` wird auf dem Proxmox-VE-Host als root ausgeführt.
Es legt einen kleinen unprivilegierten Debian-12-LXC an und installiert
alles vollständig automatisch:

- Einstiegsmenü wie bei den Proxmox-VE-Community-Scripts:
  **Default Install** (empfohlene Einstellungen — es wird nur das Storage
  abgefragt), **Advanced Install** (Schritt-für-Schritt-Assistent mit
  Zurück-Navigation: Containertyp, Root-Passwort, ID, Hostname, Disk,
  CPU, RAM, Storage, Bridge, IPv4 inkl. freier-IP-Bereichsscan, IPv6,
  TLS-Zertifikat) oder **User Defaults** (die bei einer früheren
  Installation gespeicherten Einstellungen); alles Weitere wird danach
  auf einer login-geschützten Einrichtungsseite unter
  `http(s)://<LXC-IP>:8081` konfiguriert — das Login
  (E-Mail-Adresse + Passwort) wird beim **Erstaufruf** der Seite angelegt
  und liegt nur als PBKDF2-Hash im Container (Änderung später mit
  `setup_server.py --set-login`)
- die Einrichtungsseite kann per HTTPS ausgeliefert werden: bei der
  Installation wählen zwischen einem automatisch erzeugten selbstsignierten
  Zertifikat (im LAN empfohlen), dem Zertifikat des Proxmox-Hosts oder
  HTTP mit einem eigenen Reverse Proxy davor (z.B. Nginx Proxy Manager)
- die Einrichtungsseite (`setup_server.py`, nur Python-Standardbibliothek)
  führt durch die komplette Konfiguration und zeigt an jedem Feld, wo der
  Wert zu finden ist:
  - Browsersprache wird automatisch erkannt (Deutsch/Englisch), mit
    Einstellungen für Sprache und Darstellung (hell/dunkel/System)
  - optionaler /24-Netzwerkscan nach Paperless-ngx und ezBookkeeping
  - Live-Validierung beider Dienste mit konkreten Fehlermeldungen (falscher
    Token, serverseitig deaktivierte API-Tokens, falsche URL)
  - Konto- und Kategorie-Auswahl direkt aus der ezBookkeeping-API (nur
    Ausgabe-Unterkategorien — ezBookkeeping lehnt Hauptkategorien bei
    Buchungen ab)
  - optionales Ablaufdatum für den ezBookkeeping-API-Token mit Countdown
    und Erinnerungswarnung
  - TLS-Behandlung für selbstsignierte Zertifikate (Zertifikatsbundle plus
    automatischer `/etc/hosts`-Eintrag — keine Code-Änderung am Dienst)
  - schreibt die .env, startet den Dienst und prüft `/healthz`
  - Verbindungstest mit einer 0,01-EUR-Testbuchung (automatisch entfernbar)
  - Regeln je Absender: Die Absender werden aus Paperless-ngx oder dem
    Postfach geladen, die Kategorie wird anhand des Namens vorbelegt und
    ist je Absender umstellbar — inklusive Buchungsziel (ezBookkeeping,
    SparkyBudget oder beide) je Absender; die CATEGORY_MAP wird daraus
    erzeugt
  - Mail-Import: IMAP-Zugang, Blacklist, Betreff-Keywords, Prüfintervall
    und eine Analyse ohne Buchung
  - Updates: installierte Version mit Update-Prüfung, Update-Kanal
    (Main/Nightly), Update-Knopf, „Zur letzten Main-Version wechseln“ mit
    Bestätigungsdialog und Auto-Updates (systemd-Timer mit Häufigkeit
    und Uhrzeit)
  - Backups: Anwendungsdaten anlegen, wiederherstellen, umbenennen und
    löschen
  - Accounts: weitere Logins mit feinen Rechten, optionale 2FA (TOTP) mit
    Backup-Codes, Passwort-Reset per Mail
  - Reset: komplette Dienst-Konfiguration löschen und zur Ersteinrichtung
    zurückkehren (Accounts bleiben; Opt-Ins für Mail-Konto,
    Buchungsverlauf, Backups und Auto-Update-Timer)
  - Protokoll: das eigene Journal des Brückendienstes (journalctl) —
    empfangene Webhooks, verarbeitete oder übersprungene Dokumente,
    Buchungen bzw. Demo-Modus-Notizen und Fehler; es werden keine Daten aus
    Paperless-ngx oder ezBookkeeping gelesen
  - Schritt-für-Schritt-Anleitung für den Paperless-ngx-Workflow
- Alternative ohne Oberfläche: `--env-file .env` spielt eine bestehende
  `.env` ein und bietet einen Verbindungstest im Terminal

Einzeiler auf dem Proxmox-Host:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Athanasie/paperledger/main/paperledger-installer.sh)
```

Oder Schritt für Schritt herunterladen und ausführen:

```bash
curl -fsSL -o paperledger-installer.sh https://raw.githubusercontent.com/Athanasie/paperledger/main/paperledger-installer.sh
bash -n paperledger-installer.sh   # optional: vorher Syntax pruefen
bash paperledger-installer.sh
```

Hinweis: Die bekannte Form `bash -c "$(curl ...)"` funktioniert hier
**nicht** — Linux begrenzt ein einzelnes Argument auf 128 KB, und der
Installer ist größer (alles steckt in einer Datei). Die
Prozess-Substitution wie oben umgeht das Limit.

Nur wenn Sie von Ihrer eigenen **privaten** Kopie dieses Repositories
laden: Fine-grained PAT mit „Contents: Read-only" als
`Authorization`-Header an die obigen curl-Aufrufe anhängen.

```bash
bash paperledger-installer.sh                       # Einrichtung per Weboberfläche
bash paperledger-installer.sh --env-file .env      # bestehende .env verwenden
bash paperledger-installer.sh --env-file .env --state-db state.db
```

Geheimnisse landen ausschließlich in `/opt/paperledger/.env` im
Container (chmod 600); weder der Installer noch die Einrichtungsseite geben
sie in Protokolle aus. Mit `--state-db` eine bestehende
Idempotenz-Datenbank übernehmen, damit bereits gebuchte Dokumente nicht ein
zweites Mal gebucht werden. Die Einrichtungsseite bleibt für spätere
Anpassungen verfügbar (bei Bedarf im Container mit
`systemctl stop paperledger-setup` anhalten).

### Installiertes LXC aktualisieren

Der Installer legt im Container einen Befehl `update` ab. Er lädt die
aktuellsten `paperledger.py`, `setup_server.py`, `VERSION` und den
update-Befehl selbst aus diesem Repository (über die GitHub-Contents-API),
prüft ihre Syntax, zeigt die Dauer jedes Downloads an, sichert die
vorherige Version nach `/opt/paperledger/backup/`, startet die Dienste
neu und macht bei einem fehlgeschlagenen Gesundheitscheck automatisch
ein Rollback:

```bash
pct exec <CTID> -- update   # oder 'update' in der Container-Konsole
```

Der Update-Kanal wird auf der Einrichtungsseite (Optionen) gewählt:
`Main` für stabile Versionen, `Nightly` für Test-Builds. Der
Nightly-Kanal downgraded nie — er folgt `main`, sobald `main` aktueller
ist. Der Weg zurück zur stabilen Version wird über den Button „Zur
letzten Main-Version wechseln“ (Bestätigungsdialog) vorbereitet und vom
nächsten `update`-Lauf ausgeführt.

Die `.env`, das Login-Konto und die Idempotenz-Datenbank bleiben
unangetastet. Nur wenn Sie Ihre eigene **private** Kopie dieses
Repositories betreiben: vorher einen schreibgeschützten
Fine-grained-Token („Contents: Read“) im Container in
`/root/.paperledger_github_token` ablegen.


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

## Fehlerbehebung (FAQ)

**Der Webhook scheitert mit „400 Bad Request", und das Brücken-Protokoll
zeigt nichts.**
Der Schalter „Webhook-Payload als JSON senden" in der Webhook-Aktion des
Paperless-Workflows ist aus. Ohne ihn sendet Paperless Formulardaten
statt JSON - die Brücke lehnt das still ab. Beide Schalter in der
Webhook-Aktion müssen an sein („Parameter für Webhook-Inhalt verwenden"
und „Webhook-Payload als JSON senden").

**Der Webhook scheitert mit 400, und im Protokoll steht „keine brauchbare
Dokument-ID".**
Die Platzhalter. Paperless-ngx 3.x kennt `{{ doc_id }}` und
`{{ doc_title }}` - `{{ id }}` und `{{ title }}` existieren nicht und
werden als leere Werte gesendet. Die Parameter exakt von der
Einrichtungsseite (Schritt 4) übernehmen.

**Der Webhook scheitert - welche URL ist die richtige?**
Der Workflow muss die **Brücke** aufrufen:
`http://<container-ip>:8080/webhook/paperless` - plain HTTP, Port 8080.
Die Einrichtungsseite (8081, HTTPS) ist ein anderer Dienst und nimmt
keine Webhooks an.

**Vorhandene Dokumente werden nicht gebucht.**
Der Auslöser „Dokument hinzugefügt" feuert nur für Dokumente, die NACH
dem Anlegen des Workflows hinzugekommen sind. Für vorhandene Dokumente
den manuellen Test (curl-Befehl) von der Einrichtungsseite nutzen.

**`bash -c "$(curl ...)"` scheitert mit „Argument list too long".**
Linux begrenzt ein einzelnes Argument auf 128 KB, und der Installer
ist eine große, in sich geschlossene Datei. Den Einzeiler aus dieser
README verwenden (`bash <(curl -fsSL <url>)`) oder die Datei erst
herunterladen und dann ausführen.

**Updates sind extrem langsam oder hängen.**
DNS-basierte Adblock- und Privacy-Filter drosseln oder blocken
`raw.githubusercontent.com` häufig. PaperLedger lädt stattdessen über
die GitHub-Contents-API (`api.github.com`) - wenn der DNS-Filter auch
dort interferiert, kriechen die Downloads. Die Download-Zeiten stehen
im Update-Protokoll; jeder Download zeigt seine Dauer.

**ezBookkeeping: Der Button „Token generieren" erscheint nicht.**
`enable_api_token = true` muss in der `ezbookkeeping.ini` unter
`[security]` stehen, gefolgt von einem Dienst-Neustart. Die Sichtbarkeit
des Buttons kommt aus der `server_settings.js`, die die ezBookkeeping-
PWA **pro Ursprung** cacht - Hostname und IP-Adresse sind zwei
getrennte Caches. Erscheint der Button via IP, aber nicht via
Hostname: Hard-Reload oder Service Worker abmelden
(F12 -> Application -> Service Workers -> Unregister).

**Buchungen oder die 0,01-EUR-Testbuchung scheitern mit HTTP 422.**
ezBookkeeping akzeptiert für Buchungen nur **Unterkategorien**. Die
Einrichtungsseite zeigt den vollen Pfad zur Klarheit
(„Verschiedenes > Andere Ausgaben"), speichert aber den schlichten
Unterkategorienamen - eine Hauptkategorie kann nicht funktionieren.

**Welche Instanz habe ich gerade aktualisiert?**
Bei mehr als einem Container (Test und produktiv): die IP in der URL
der Einrichtungsseite prüfen oder `cat /opt/paperledger/VERSION` in der
Container-Konsole vor und nach dem Update - die Konsole allein
unterscheidet die Instanzen nicht.

**Kann ich gleichzeitig in ezBookkeeping und SparkyBudget buchen?**
Ja. Stelle das Buchungsziel auf **beide** - global auf der Einstellungs-
seite Buchhaltung oder je Absender in der Absender-Tabelle. Beide Ziele
erhalten dieselbe Buchung (Betrag, Datum, Kategorie, Kommentar mit
Dokument- bzw. Mail-Referenz). Die Ziele werden unabhängig voneinander
gebucht: Schlägt eines fehl, bleibt das erfolgreiche gebucht. Die
Brücke merkt sich, welche Ziele erledigt sind, und bucht beim nächsten
Versuch nur die fehlenden nach - Wiederholungen erzeugen also nie
Doppelungen.

**Kann ich einen bestimmten Absender in ein anderes Ziel buchen?**
Einstellungen → Dienste → Zuordnung: Absender erkennen (Button
„Absender erkennen“, aus Paperless-ngx oder dem Postfach) und die
Spalte **Ziel** der Absender-Tabelle nutzen.
„Wie Standard" folgt dem globalen Buchungsziel; die anderen Optionen
(ezBookkeeping, SparkyBudget, beide) überschreiben es genau für diesen
Absender. Die Auswahl wird in der Absender-Regel gespeichert.

**SparkyBudget hat keinen API-Token - wie authentifiziert Paperledger?**
SparkyBudget hat kein API-System. Paperledger meldet sich mit den
normalen Web-Zugangsdaten (Benutzername + Passwort) an, exakt wie der
Browser, und liest Konten und Unterkategorien aus der Web-Oberfläche.
Es gibt kein Ablaufdatum zu verwalten - anders als bei den
ezBookkeeping-Tokens (1–365 Tage).

## Empfohlene Arbeitsweise

1. Starten Sie zunächst mit `DRY_RUN=true` und schicken Sie einige
   Rechnungen durch die Pipeline, bis Betrag und Datum zuverlässig erkannt
   werden.
2. Lassen Sie den Standard `AMOUNT_STRICT=true` aktiviert. Rechnungen ohne
   erkannten Betrag landen dann bewusst nicht in der Buchhaltung, sondern
   nur im Log.
3. Prüfen Sie vor dem Monatsabschluss die Buchungen mit dem Tag `paperledger`
   (und dem Quellen-Tag `paperless`/`mail`).
   Die Kommentarzeile enthält die Paperless-Dokument-ID und den Titel, sodass
   jede Buchung dem Beleg eindeutig zugeordnet werden kann.
4. Ordnen Sie Ihren wiederkehrenden Rechnungsstellern auf der
   Einrichtungsseite Kategorien zu (Schritt 2, „Absender aus Paperless-ngx
   laden“) — die `CATEGORY_MAP` wird daraus erzeugt.

## Grenzen und Ausblick

- Die Betragsextraktion basiert auf OCR-Text und Stichworten („Rechnungsbetrag“,
  „Gesamtbetrag“, „Total due“ usw.). Bei ungewöhnlich formatierten Rechnungen
  kann sie scheitern; dann wird nicht gebucht (im Strict-Modus).
- E-Rechnungen (ZUGFeRD/Factur-X) enthalten die Rechnungsdaten als
  strukturiertes XML. Eine spätere Erweiterung kann dieses XML direkt
  auswerten, was die Extraktion fehlerfrei machen würde; die dazu passenden
  Daten lassen sich über benutzerdefinierte Felder aus einem
  E-Rechnungs-Plugin in Paperless-ngx in den Workflow bringen.
- Gelöschte Paperless-Dokumente werden im Buchungsziel bzw. den
  Buchungszielen nicht automatisch mitgelöscht; die Buchung trägt jedoch
  die Referenz für einen manuellen Abgleich.

## Lizenz & Hinweise

- **Lizenz:** MIT — siehe `LICENSE`. Nutzung, Änderung und Weitergabe mit
  Namensnennung erlaubt.
- **KI-Erstellung:** Der gesamte Code und die gesamte Dokumentation wurden
  von Mistral Vibe (KI-Coding-Agent von Mistral AI) geschrieben. Der
  Repository-Inhaber hat die Ideen, Anforderungen und die Testarbeit
  beigetragen — keinen Code. Siehe `NOTICE`.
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
