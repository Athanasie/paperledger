# Changelog (deutsche Übersetzung)

Alle nennenswerten Änderungen an diesem Projekt werden in dieser Datei
dokumentiert. Dies ist die deutsche Übersetzung - die englische
Originaldatei `CHANGELOG.md` ist maßgeblich und wird zuerst gepflegt.

Das Format basiert auf [Keep a Changelog](https://keepachangelog.com/de/1.1.0/),
und dieses Projekt folgt
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Behoben
- **Security-Fixes aus dem Sunfire-Depth-Scan - UNGETESTET freigegeben;
  vor dem naechsten Main-Release ist ein manueller Durchgang durch
  Login-/Reset-/Konten-Seiten und die Absender-Zuordnung noetig**:
  - **Drei XSS-Loecher geschlossen.** Der esc()-Helfer der Seite
    escaped jetzt auch Anfuehrungszeichen (gespeicherte Payloads in
    HTML-Attributen brechen nicht mehr aus); die Konto-Buttons rufen
    ihre Handler per Index auf statt der E-Mail im onclick-Attribut
    (Entity-Escaping schuetzt JS-in-Attribut nicht); das
    Passwort-Reset-Token wird unicode-escaped eingebettet - ein
    praeparierter Reset-Link kann nicht mehr aus dem Script-Block der
    Seite ausbrechen.
  - **Fehlendes Rechte-Gate:** /api/check/firefly verlangt jetzt die
    Dienste-Berechtigung wie seine Paperless-/ezBookkeeping-/Sparky-
    Geschwister - vorher konnte jede angemeldete Sitzung darueber
    beliebige URLs ansteuern.
  - **Sessions nach Passwort-Reset:** der Reset leert jetzt auch die
    persistierte Session-Datei - ein Dienst-Neustart belebt die alten
    Tokens nicht wieder auf (CWE-613).
  - **Update-Hinweis wegklicken** verlangt jetzt die
    Updates-Berechtigung.
  - **Multipart-Upload gehaertet:** Steuerzeichen und Quotes fallen
    aus Anhang-Dateinamen, bevor sie in den Part-Header des Uploads
    gehen (CRLF-Injection, CWE-113).
  - **Begrenztes HTML-Parsing:** Mail-HTML wird vor dem
    Script-/Style-Strip-Regex auf 1 MB gekappt (ReDoS-artiger
    quadratischer Worst Case bei crafteten Riesenmails, CWE-1333).
- **Security-Haertung (aus dem Security-Review)**:
  Konfigurationswerte mit Zeilenumbruechen werden auf allen
  Schreibwegen abgewiesen (vollstaendiges .env-Speichern, chirurgische
  EinzelSchreib-Zugriffe und die [mail]-Sektion der setup.ini) - ein
  Umbruch im Wert konnte eine zusaetzliche Zeile in die
  zeilenbasierten KEY=VALUE-Formate injizieren, die die Bruecke als
  Umgebung laedt. Der 2FA-Verify-Endpunkt (aktivieren/deaktivieren)
  hat jetzt dieselbe Fehler-Bremse wie der Login: 5 falsche Codes
  sperren den Endpunkt fuer diesen Account fuer 15 Minuten.
- **Mail-Import: Die Analyse auf der Einrichtungsseite („Letzte Mails
  analysieren") hat die gespeicherten Regeln ignoriert.** Der
  Setup-Prozess laedt die .env nie in seine Umgebung
  (`load_env_file` laeuft nur im `main()` der Bruecke) - die Analyse
  filterte daher mit den Standard-Betreff-Keywords statt mit den
  gespeicherten: manuell eingetragene Betreff-Keywords und die
  Absender-Blacklist wurden nicht angewendet. `MailImportConfig`
  nimmt jetzt einen Konfigurations-Leser entgegen, `mail_run_once`
  eine fertige Regel-Konfiguration; die Einrichtungsseite uebergibt
  einen Leser, der die .env direkt befragt. Nebenbei behoben: die
  Kategorie-Heuristik brach den Analyse-Lauf mit `AttributeError` ab,
  sobald ein Intent erkannt wurde (backends=None).
- **Mail-Import: PayPal-Mails werden jetzt anhand des echten
  Empfaengers kategorisiert statt pauschal ueber den Absender.** Bei
  Zahlungsdienstleistern (paypal.de/paypal.com) greifen die
  Absender-Hints (REWE, LIDL, ...) zusaetzlich auf den Mailtext - der
  erkannte Haendler wird als Payee (Sparky/Firefly) uebernommen und
  im Buchungskommentar vermerkt („Empfaenger: ..."). Unbekannte
  Empfaenger werden weiter nicht geraten; explizite CATEGORY_MAP-
  Regeln haben weiterhin Vorrang.
- **Mail-Import: „bestellt" ist jetzt ein Standard-Betreff-Keyword.**
  Amazon-Bestellbestaetigungen („Bestellt: ...") passten auf keines
  der Standard-Keywords („bestellung" ist kein Substring von
  „bestellt") und wurden ignoriert. „versendet" (Versandmails) ist
  bewusst NICHT aufgenommen - beides zu buchen birgt
  Dubletten-Risiko. Hinweis: Eigene Keyword-Listen ersetzen die
  Standards, bestehende eigene Listen muessen „bestellt" von Hand
  ergaenzen.
- **Mail-Import: Zahlungsdienstleister bekommen auf der
  Einrichtungsseite keine geratene Kategorie mehr, die
  Händler-Erkennung gilt jetzt auch für Klarna und Wero.** Die
  Absender-Tabelle wählte bisher eine Namens-Ähnlichkeits-Suggestion
  vor (aus „service@paypal.de“ wurde „Servicegebühr“), die beim
  Speichern eine explizite CATEGORY_MAP-Regel wurde und alles
  übersteuerte. Provider-Absender (Domain enthält paypal/klarna/wero,
  inkl. Subdomains) bekommen jetzt keine Suggestion; stattdessen
  bieten die Kategorie-Dropdowns „Händler automatisch erkennen“ (bei
  Providern vorausgewählt), gespeichert als Sentinel-Kategorie
  `@auto-merchant`. Die Bridge behandelt den Sentinel als „keine
  feste Kategorie - die Heuristik entscheidet“: bei Provider-Mails
  wird der Händler aus dem Mailtext gelesen (Kategorie + Payee).
  Explizit gewählte Kategorien behalten Vorrang. Bestehende falsche
  Regeln (z. B. paypal -> Servicegebühr) müssen einmal von Hand auf
  die neue Option umgestellt werden.

## [0.1.1] - 2026-12-23

### Hinzugefügt
- **Firefly III ist live in der UI**: die Buchungsziel-Liste erhaelt
  die freigeschaltete Option "Firefly III (API-Token)" und "alle drei
  (parallel buchen)". Die Firefly-Sektion (URL, Personal Access Token,
  live Verbindungstest) erscheint in der Ersteinrichtung und unter
  Einstellungen -> Buchhaltung; der Test laedt die Asset-Konten und
  Kategorien in die Auswahllisten (Konto fuer Ausgaben,
  Standard-Kategorie). Die Absender-Tabelle erhaelt "Firefly III" und
  "alle drei" in der Ziel-Spalte. Alles landet in der .env (FIREFLY_URL,
  FIREFLY_TOKEN, FIREFLY_ACCOUNT_ID, FIREFLY_DEFAULT_CATEGORY). Actual
  Budget bleibt als "kommt bald" gesperrt.
- Nebenbei gefixt: die Sparky-Kontoauswahl wurde beim
  Seiten-Neuladen nicht wiederhergestellt (sparky_account_id fehlte in
  der State-Konfiguration).
- Info-Button ganz unten auf der Hauptseite: oeffnet ein 'Ueber
  Paperledger'-Modal mit Version und Kanal (dynamisch), Links zum
  Repository und zur Discord-Community, der Datenschutzerklaerung
  (alles bleibt lokal, kein Tracking), dem Beta-Status-Hinweis und
  den Lizenzen (MIT fuer Paperledger, PSF fuer die
  Python-Standardbibliothek, GPL-2.0 fuer poppler-utils,
  Unabhaengigkeitshinweis fuer die angebundenen Dienste,
  KI-Erstellungs-Hinweis). Zweisprachig (DE/EN).
- Mail-Buchungen landen nicht mehr auf 00:00 Uhr: enthaelt der
  Mailtext keine Uhrzeit (wie bei PayPal-Belegen), gilt die
  Empfangszeit aus dem Date-Kopf der Mail. Eine im Rechnungstext
  gefundene Uhrzeit schlaegt weiterhin; die Datum-Logik ist
  unveraendert (Rechnungsdatum zuerst, Maildatum als Fallback).
- Formulierung: der Absender-Button heisst jetzt "Absender erkennen",
  und der Hinweis erklaert, dass die Absender aus allen Quellen kommen
  (Korrespondenten aus Paperless-ngx und Absender bereits
  verarbeiteter Mails) - der Endpunkt machte genau das schon, das
  Label behauptete bisher nur Paperless.
- Die Absender-Tabelle (Kategorie, Konto und Ziel je Absender) ist von
  der Paperless-ngx-Einstellungsseite auf die Seite Buchhaltung
  umgezogen - nach der Ersteinrichtung war sie praktisch versteckt
  (nur im Paperless-Tab sichtbar UND nur bei eingeschaltetem
  Paperless). Absender neu zuordnen geht jetzt dort, wo es hingehoert:
  Einstellungen -> Buchhaltung, Button "Absender aus Paperless-ngx
  laden". Der Lade-Aufruf greift auf die gespeicherten
  Paperless-Zugangsdaten zurueck, wenn die URL-/Token-Felder nicht auf
  der aktuellen Seite liegen.
- **Kategorie-Heuristik**: passt keine Absender-Regel, wird die
  Kategorie jetzt aus dem Kontext erkannt - bekannte Absender
  (Super- und Diskonter wie Lidl, REWE, Netto, Aldi, Edeka, Penny,
  Kaufland -> Lebensmittel; Flaschenpost -> Getränke; Drogerien,
  Tankstellen, Mobilfunk, Kleidungslaeden, Apotheken, Technik,
  Buchhaendler) und ersatzweise Inhalts-Keywords aus Betreff und Text
  (Shirt, Jeans, Jacke -> Kleidung; Brot, Milch, Gemuese -> Lebensmittel;
  Bier, Cola -> Getraenke; Tanken -> Kraftstoff ...). Der Intent wird
  gegen die tatsaechlichen Kategorienamen des jeweiligen Ziels
  (ezBookkeeping, SparkyBudget, Firefly III) aufgeloest - ohne Treffer
  gilt weiterhin die Standardkategorie. Explizite Absender-Regeln
  schlagen die Heuristik immer; jede Erkennung wird protokolliert;
  abschaltbar ueber CATEGORY_HINTS=false. Funktioniert fuer Dokumente
  und Mails, im Probelauf und in der echten Buchung.
- Behoben: Syntaxfehler auf der Einstellungsseite (seit 0.1.0i) - die
  SparkyBudget-Hinweistexte (DE und EN) enthielten unescapepte
  doppelte Anfuehrungszeichen in doppelten JavaScript-Strings; der
  Browser brach das Parsen des gesamten Skripts ab ("missing } after
  property list") und die Seite blieb leer. Die Anfuehrungszeichen
  sind jetzt einfache. Zusaetzlich scannt die Release-Pipeline jeden
  Uebersetzungswert vor dem Ausliefern auf unescapepte innere
  Anfuehrungszeichen.
- Mail-Import: Betreffs mit MIME encoded-words (=?UTF-8?B?...?=,
  Base64 - z.B. PayPal-Belege) werden VOR der Betreff-Keyword-Pruefung
  dekodiert. Zuvor wurde der rohe kodierte Betreff geprueft - die
  Keywords konnten nicht passen und die Mail wurde mit "passt nicht zu
  den Regeln" uebersprungen; Protokoll und Analyse-Tabelle zeigten die
  Kodierbloecke. Q-kodierte Betreffs (bei denen die Keywords als
  lesbares ASCII erhalten blieben) funktionierten zufaellig - beide
  Kodierungen werden jetzt dekodiert, Protokoll/UI zeigen den
  lesbaren Betreff.
- Protokoll-Ansicht: journalds eigenes Meta-Rauschen wird gefiltert - das Abfragen der transienten Update-Unit (paperledger-update existiert nur WAEHREND eines Web-Updates) liess journald bei jedem Seitenaufruf 'Failed to open /run/systemd/transient/...' ins Journal schreiben, auf Instanzen ohne jemals gelaufenes Web-Update. Nur kosmetisch, aber verwirrend.
- UI (WIP, gesperrt): die Einstellungsseite Mail-Import zeigt
  'Direkt-Import (PDF/Foto)' und 'Nextcloud-Import' mit deaktivierten
  Feldern (kommt bald); die Buchungsziel-Liste erhält neben Firefly III
  eine gesperrte Option 'Actual Budget'.
- Direkt-Import (Skelett): die Brücke akzeptiert POST /import/doc
  (X-Webhook-Token wie beim Webhook, roher Body bis 10 MB, Dateiname via
  X-Filename) und protokolliert SHA256 und Empfang - die Verarbeitung
  durch die Buchungs-Pipeline folgt beim Entsperren des Features.
- Sicherheit: der update-Befehl aktiviert unattended-upgrades im
  Container (nur OS-Sicherheitsupdates) - zuvor wurde nur der Dienst
  selbst aktualisiert, das OS blieb auf dem Stand der
  Container-Erstellung.
- UI: die Buchungsziel-Liste auf der Einstellungsseite Buchhaltung
  zeigt 'Firefly III' als gesperrte, mit 'Kommt bald (Work in
  Progress)' markierte Option; ein Hinweis listet die laufenden
  Features (Firefly III, Actual Budget, Nextcloud, direkter
  PDF-/Foto-Import). Solange die Integrationen in Arbeit sind,
  lassen sich die Felder nicht auswählen.
- Firefly III als Buchungsziel (Backend): BOOKING_TARGET erhält die
  Werte 'firefly' und 'all' (ezBookkeeping + SparkyBudget + Firefly
  parallel; 'both' bleibt EBK + Sparky). Ausgaben werden über die
  Firefly-REST-API v1 mit einem Personal Access Token gebucht - als
  Withdrawal mit dem Konto FIREFLY_ACCOUNT_ID als Quelle, dem Absender
  als Gegenkonto (legt Firefly bei Bedarf selbst an), der Kategorie
  nach Namen und dem üblichen Tag. Funktioniert für Dokumente und
  Mail-Import; Absender-Regeln unterstützen firefly_category /
  firefly_account_id / Ziel 'firefly' und 'all' bereits. Konfiguration
  per .env (siehe env.example: FIREFLY_URL, FIREFLY_TOKEN,
  FIREFLY_ACCOUNT_ID, FIREFLY_DEFAULT_CATEGORY) oder headless-Installer
  (--env-file) - die Einstellungs-UI für Firefly folgt im nächsten
  Nightly.

- FAQ: drei neue Einträge im README (EN + DE) - parallele Buchung in
  ezBookkeeping und SparkyBudget ("both", Teilerfolg bleibt erhalten,
  Wiederholungen erzeugen nie Doppelungen), das Buchungsziel je Absender
  und wie der SparkyBudget-Login ohne API-Token funktioniert.

### Geändert
- **Zwei Tags je Buchung**: Jede Buchung trägt jetzt den Basis-Tag
  `paperledger` (Standard von `EBK_TAG_NAME`) plus einen Quellen-Tag -
  `paperless` für Webhook-Dokumente oder `mail` für Mail-Buchungen.
  Zuvor bekam jede Buchung pauschal das einzelne Tag "Paperless",
  egal aus welcher Quelle sie stammte. Der alte Standard wird
  automatisch migriert (ein gespeichertes `Paperless` wird zu
  `paperledger`); bestehende Buchungen behalten ihre alten Tags.
  Auch Firefly-III-Buchungen erhalten beide Tags; SparkyBudget hat
  keine Tags.
### Hinzugefügt
- **Info-Mail (Protokoll)**: Unter Einstellungen -> Mail kann
  Paperledger jetzt periodisch eine Info-Mail an die Adresse aus
  "Fehler-Mail an" senden - niemals / täglich / wöchentlich /
  monatlich. Vier Checkboxen wählen den Inhalt aus: Protokoll der
  seit der letzten Mail gebuchten Rechnungen, Statistiken,
  durchgeführte und ausstehende Updates (Version, Kanal, letztes
  Update, Update-Journal) sowie wichtige Log-Einträge (Warnungen
  und Fehler). Ein Nightly-Testbutton versendet die Mail sofort,
  ohne den Zeitplan zu beeinflussen.
### Behoben
- **Ignorierte Mails bleiben ungelesen**: Der Mail-Import rief Mails
  per RFC822-IMAP-Fetch ab, den die meisten Server implizit als
  gelesen markieren - am Ende war jede Mail im Posteingang gelesen,
  auch keine-Rechnung-Mails, die korrekt verworfen wurden. Der
  Import liest jetzt per BODY.PEEK; nur wirklich gebuchte oder
  hochgeladene Mails werden markiert, ignorierte und übersprungene
  behalten ihren ungelesenen Zustand.
### Behoben
- **Absturz-Schleife nach schneller Einrichtung**: Die Bruecke
  verweigerte den Start mit "Weder EBK_DEFAULT_CATEGORY noch
  CATEGORY_MAP konfiguriert" - selbst dann, wenn ezBookkeeping
  gar nicht Teil des Buchungsziels war. Die Kategorie-Pflicht gilt
  jetzt nur, wenn ezBookkeeping ein aktives Ziel ist (ebk/both/all);
  SparkyBudget und Firefly III starten auch ohne. Der
  Einrichtungsserver lehnt eine Speicherung ab, die diesen kaputten
  Zustand fuer ein ezBookkeeping-Ziel erzeugen wuerde - mit Hinweis
  auf die Kategorie-Auswahl.
- **Endlose Update-Rollbacks bei bereits kaputter Konfiguration**:
  War die Bruecke schon VOR dem Update krank (z. B.
  Konfigurationsfehler), schlug der Healthcheck auch nach einem
  erfolgreichen Update fehl und jede neue Version wurde ewig
  zurueckgerollt. Das Update merkt sich den Zustand vorher: Ein
  Fehler, der schon bestand, wird klar protokolliert ("nicht durch
  die neue Version verursacht") und das Update bleibt installiert
  statt zurueckgerollt zu werden.
### Behoben
- Der Update-Kanal ueberlebt jetzt einen Reset: Der Kanal-Wechsel auf
  der Einrichtungsseite funktioniert auch ohne abgeschlossene
  Konfiguration (nach "Zuruecksetzen auf Werkseinstellungen" blieb die
  Auswahl still auf "main" stehen). Ohne .env schreibt der Server den
  Kanal in die Datei `update-channel`, die vom Reset verschont wird -
  die Versionspruefung, das Update von der Seite und der Konsolen-Befehl
  greifen darauf zurueck. Ein Konsolen-Update im unkonfigurierten
  Zustand downgraded nicht mehr auf main und rollt zurueck: der
  Bruecken-Neustart entfaellt, der Healthcheck prueft stattdessen den
  Einrichtungsserver.
### Geändert
- **Auswahl-Seite überarbeitet**: Sie ist in "Quellen" (Paperless-ngx,
  Mail-Import) und "Ziele" (ezBookkeeping, SparkyBudget, Firefly III)
  aufgeteilt. Die Buchungsziele sind Checkboxen statt Radio-Buttons -
  mehrere angekreuzte Ziele buchen automatisch parallel. Neuer
  Hinweis über dem Speichern-Button: Die Buchungsziele erhalten die
  erkannten Buchungen aus den ausgewählten Quellen; beim Umschalten
  bleiben die Zugangsdaten aller Dienste erhalten. Der Assistent
  nutzt dieselbe Struktur.
- **Dienst-Tabs reagieren sofort**: Ein frisch angekreuzter Dienst in
  der Auswahl zeigt seine Unterseite sofort (auch vor dem Speichern)
  und kann direkt konfiguriert werden - zuvor ließ sich ein neu
  aktiviertes Paperless-ngx nirgends konfigurieren und das Speichern
  scheiterte an "Missing value: paperless_url".
- "Zuordnung" steht im Untermenü direkt hinter "Auswahl". Die
  ausgegrauten "Kommt bald"-Tabs für Actual Budget, Nextcloud und den
  direkten PDF-/Foto-Import sind weg - Work in Progress wird nur auf
  der Auswahl-Seite erwähnt.
- Speichern ohne ein einziges Buchungsziel wird mit klarer Meldung
  abgewiesen, bevor es den Server erreicht.
### Geändert
- **Einstellungs-Menü umgebaut**: Die Reiter sind jetzt Allgemein -
  Account - Mail - Dienste - Backups - Updates. Alles Dienst-Bezogene
  liegt unter "Dienste" mit Untermenü: "Auswahl" (Dienst-Schalter und
  Buchungsziel an einem Ort), je aktiver Dienst eine Unterseite
  (Mail-Import, Paperless-ngx, ezBookkeeping, SparkyBudget, Firefly
  III) plus eine "Zuordnung"-Seite für die Absender-Tabelle
  (Kategorien & Ziele). Inaktive Dienste behalten ihre Zugangsdaten
  und verschwinden aus dem Untermenü, bis sie wieder aktiviert werden;
  Work-in-Progress-Dienste (Actual Budget, Nextcloud, direkter
  PDF-/Foto-Import) erscheinen ausgegraut als "Kommt bald"-Einträge
  mit gesperrten Feldern. Der Reset-Button ist auf die Backups-Seite
  gewandert, das Buchungs-Verhalten (Zeitzone, Maximalbetrag, Dry-Run,
  strenge Beträge, Beleg-Anhänge) auf Allgemein.
- Das Speichern einer Einstellungs-Seite schickt nur noch die Felder,
  die auf dieser Seite existieren - der Server behält für alles andere
  den gespeicherten Wert (zuvor setzte z. B. das Speichern der
  Paperless-Seite still den Dry-Run-Schalter und den Maximalbetrag
  auf die Defaults zurück).
### Behoben
- Die Buchungsziele "Firefly III" und "alle drei" ließen sich nicht
  speichern: Der Einrichtungsserver lehnte sie mit "booking_target
  must be 'ebk', 'sparky' or 'both'" ab, obwohl die UI sie anbietet.
  Beide Ziele sind jetzt gültig, die nötigen Zugangsdaten werden je
  aktivem Ziel geprüft und die Firefly-URL bekommt dieselben
  TLS-Korrekturen wie die anderen.
- Die Firefly-III-Sektion wurde auf der Buchhaltungs-Seite doppelt
  gerendert.
### Behoben
- Die Buchungs-Backends werden jetzt nach den vorhandenen Zugangsdaten
  gebaut statt nur nach dem globalen Buchungsziel. Zuvor konnte eine
  Absender-Regel ein Ziel wählen, dessen Backend nicht konstruiert
  wurde (z. B. global 'ebk' mit Absender-Regel auf 'sparky') - diese
  Buchung lief dann gegen ein nicht vorhandenes Backend.
- Sparky Budget: Konto je Absender. Die Absender-Tabelle auf der
  Einstellungsseite 'Buchhaltung' erhält die Spalte "Konto
  (SparkyBudget)" (sichtbar, sobald SparkyBudget als Buchungsziel aktiv
  ist). Die Auswahl wird je Regel als sparky_account_id gespeichert und
  der Brückendienst bucht den Absender in das gewählte Sparky-Konto
  statt in das globale (SPARKY_ACCOUNT_ID). Bereits gespeicherte Regeln
  behalten ihre Werte; Absender ohne Auswahl buchen weiter auf das
  Standardkonto.
- Nightly-only Test-Button auf der Mail-Import-Seite: "ALLE Mails
  verarbeiten" arbeitet jedes Mail im Postfach erneut ab - bewusst
  OHNE Dubletten-Schutz (Message-ID-Sperre und Unseen-Filter werden
  uebergangen), mit echten Buchungen. Zum Testen (z.B. der Belege);
  ein Bestaetigungsdialog warnt vor den Doppelten Buchungen. Nur im
  Nightly-Kanal sichtbar; wie der Webhook token-geschuetzt, der Lauf
  passiert im Brueckendienst selbst.

- Belege an ezBookkeeping-Buchungen: Das Rechnungs-PDF (Dokumente und
  Mail-Anhänge, bis zu 3 Seiten) bzw. ein Rendering der Mail (Betreff,
  Absender, Datum, Text) wird als Bild hochgeladen und an die Buchung
  angehängt (EBK nimmt nur Bilder - PDFs werden im Container per
  poppler-utils/pdftoppm zu PNG gerendert; Installer und update-Befehl
  installieren es mit). Schalter auf der Einstellungs-Seite 'Buchung';
  erfordert eine https-Adresse von ezBookkeeping - unverschlüsselt
  werden keine Belege versendet. Best effort: bei jedem Fehler wird
  ohne Beleg gebucht.

### Geändert
- Formulierungen generalisiert: Texte, die nur von Paperless-ngx und
  ezBookkeeping sprachen, nennen SparkyBudget jetzt gleichberechtigt mit -
  der Protokoll-Hinweis und die Verlauf-/Log-Docstrings ("keine Daten
  aus den angebundenen Diensten"), der Mail-Import-Hinweis (bucht ins
  Buchungsziel; der englische Text beschrieb noch die Phase-1-Whitelist),
  die Zielwechsel-Notiz ("Zugangsdaten aller Dienste"), der
  Mail-Verbindungstest und der Downgrade-Dialog. Die systemd-Unit
  beschreibt sich als "automatic bookings (documents and mails)" und
  Installer-Kopf und -Zusammenfassung nennen beide Buchungsziele.

### Behoben
### Behoben
- Der Mail-Import ignorierte den Paperless-ngx-Ein-/Aus-Schalter: Im
  Modus "Auto" und "Nur PDF" wurde jeder PDF-Anhang hochgeladen, auch
  bei PAPERLESS_ENABLED=false. Bei deaktiviertem Paperless-ngx
  verarbeitet die Bruecke das PDF jetzt selbst: Betrag und Datum
  werden aus dem PDF-Text gelesen (pdftotext aus poppler-utils), der
  Anhang wird als Beleg an die Buchung angehaengt - genau ein Weg je
  Mail. Ohne Text im PDF (Scans) faellt "Auto" auf den Mailtext
  zurueck, "Nur PDF" ueberspringt die Mail (Grund: no_pdf_text); die
  Modus-Tooltips beschreiben das Verhalten. Der Analyse-Button
  bildet den Schalter ebenfalls ab.

- Beleg-Upload: Der ezBookkeeping-Endpunkt lautet /api/v1/transaction/
  pictures/upload.json (SINGULAER 'transaction', lt. ezBookkeeping-
  Quelle) - die erste Implementierung nutzte 'transactions' und
  bekam bei jedem Upload ein 404. Die 404-Warnung nennt jetzt auch
  die zweite Ursache: Transaktionsbilder muessen in der
  ezbookkeeping.ini aktiviert sein ([features]
  enable_transaction_picture = true - Standard ist aus).

- Beleg-Uploads scheiterten an Proxys mit kleinem Body-Limit: Als
  120-DPI-PNGs sind gescannte Seiten schnell groesser als 1 MB (nginx-
  Standard client_max_body_size) - der Proxy bricht die Verbindung
  mitten im Upload ab, was clientseitig als irrefuehrender SSL-EOF-
  Fehler erscheint. Belege werden jetzt als JPEG gerendert (Qualitaet
  85, 110 DPI), typischerweise 5-10x kleiner; die Warnung loggt die
  Bildgroesse und den HTTP-Status (eine 413 wird mit dem Hinweis auf
  client_max_body_size ausdruecklich benannt).

### Behoben
- Belege-Bootstrap: Der update-Befehl installiert poppler-utils jetzt
  bei JEDEM Aufruf - auch bei 'Already up to date'. Die mit 0.1.0c
  ausgelieferte Installation lief nur beim Einspielen einer neuen
  Version, aber der update-Befehl wird ja erst AM ENDE eines Updates
  ersetzt - das erste Update auf 0.1.0c lief somit noch mit dem alten
  Befehl ohne den Block, der Container blieb ohne pdftoppm.

- Backups: Die Spalte "Erstellt" zeigte die Container-Zeit (UTC) - die
  Zeitstempel werden jetzt in der konfigurierten Zeitzone formatiert
  (EBK_TIMEZONE, wie beim Auto-Update-Timer) und entsprechen der
  lokalen Zeit.
- Docs: Die Firefly-III-Token-Anleitung (Hinweis auf der
  Einstellungsseite und in beiden READMEs) nannte einen Menuepfad, den
  aktuelle Firefly-III-Versionen nicht mehr haben ("Profile -> OAuth ->
  Personal Access Tokens"). Korrekt ist: Benutzermenue oben rechts ->
  "Remote access and tokens" -> im Abschnitt "Personal Access Tokens"
  "Create new token" (der Token wird nur einmal angezeigt).
- **Absender-Zuordnung mit Firefly III**: Der Button "Absender erkennen"
  verweigerte den Dienst, solange die ezBookkeeping-Verbindung nicht
  getestet war - selbst wenn ezBookkeeping gar nicht Teil des
  Buchungsziels war ("Zuerst beide Verbindungen testen"). Der Gate
  prueft jetzt nur die Kategorienlisten der AKTIVEN Ziele
  (ezBookkeeping, SparkyBudget, Firefly III - je nach Haken). Die
  Absender-Tabelle erhaelt zudem die Spalten "Kategorie (Firefly III)"
  und "Konto (Firefly III)", sobald Firefly III ein aktives Ziel ist -
  mit dem gleichen Vorschlags-Ranking wie bei den anderen Zielen,
  Wiederherstellung aus gespeicherten Regeln und Schreiben von
  firefly_category / firefly_account_id in die Absender-Regeln (die
  Bruecke verstand beide bereits).
- **Lokalisierte Server-Fehlermeldungen**: Bekannte Backend-Fehler
  (z. B. die ezBookkeeping-Meldung "No expense sub-category found ..."
  aus dem Verbindungstest, SparkyBudget-Login-/Konto-Fehler,
  fehlgeschlagene Testbuchungen) erschienen unabhaengig von der
  UI-Sprache auf Englisch. Das Frontend uebersetzt die bekannten
  Meldungen jetzt zentral in der API-Schicht; unbekannte Meldungen
  werden unveraendert durchgereicht.
- **Verbindungstest bucht auf die aktiven Ziele**: Der Button
  "Verbindungstest ausfuehren (0,01-EUR-Testbuchung)" buchte immer auf
  ezBookkeeping, egal welches Buchungsziel konfiguriert war - ein
  Firefly-only-Setup scheiterte mit einem ezBookkeeping-
  Unterkategorie-Fehler. Der Test folgt jetzt BOOKING_TARGET:
  'firefly' bucht eine 0,01-EUR-Testbuchung (Withdrawal) auf
  FIREFLY_ACCOUNT_ID (ohne Haken wird sie ueber den Firefly-III-
  Loesch-Endpunkt wieder entfernt), 'all' testet ezBookkeeping,
  SparkyBudget und Firefly III nacheinander und stoppt beim ersten
  Fehler mit Nennung des betroffenen Ziels.
- **Paperless-Verbindungstest nach Seiten-Reload**: Das Token-Feld
  zeigt nach dem Speichern nur einen Platzhalter ("gespeichert - leer
  lassen zum Beibehalten"), und der Verbindungstest schickte das leere
  Feld - ein simpler Reload (F5) machte aus einer funktionierenden
  Einrichtung "Token rejected (HTTP 401)". Der serverseitige Check
  faellt jetzt bei fehlender URL/Token im Request auf die gespeicherten
  .env-Werte zurueck, wie es die Checks fuer ezBookkeeping,
  SparkyBudget, Firefly III und die Absender bereits taten.
- **Verbindungstest kann nicht mehr still haengen**: Der Test bricht
  nach 120 s ohne Antwort mit klarer Meldung ab, Netzwerk-/JS-Fehler
  erscheinen ebenfalls in der Statuszeile - vorher blieb der Stand
  endlos bei "Verbindungstest laeuft ...".
- **"Dry-Run" heisst jetzt "Demo-Modus"**: Der Anzeigename des Modus
  ist ueberall in UI und READMEs "Demo-Modus"; der Haken unter
  Einstellungen -> Allgemein -> Buchungs-Verhalten liest sich jetzt
  "Demo-Modus (DRY_RUN=true): nur loggen, keine echten Buchungen" -
  damit ist auch klar, dass er sich AUSSERHALB des Assistenten
  ein- und ausschalten laesst. Die .env-Variable bleibt DRY_RUN.
- **Sonderzeichen im Speichern-Button**: Der Button auf der
  Allgemein-Seite zeigte roh "Speichern &amp; Dienst neu starten" -
  das Label wurde per textContent gesetzt, das HTML-Entities nicht
  dekodiert. Label (plus Wizard-Schritttitel und zugehoeriger Hinweis)
  verwenden jetzt ein normales "&".
- **Crash im Verbindungstest (Browser: "NetworkError")**: Ein nicht
  konfiguriertes ezBookkeeping liess den Test-Handler abstuerzen -
  das HTTP-Request-Objekt lag AUSSERHALB des try-Blocks des API-
  Helfers, eine leere EBK_URL warf also eine unbehandelte ValueError,
  der Handler-Thread starb und der Browser sah eine abgebrochene
  Verbindung. Der Request-Aufbau liegt jetzt im try, und der Test
  meldet "ezBookkeeping ist nicht konfiguriert (EBK_URL)".
- **Parallele Ziele ohne ezBookkeeping**: Die Checkbox-Kombinationen
  SparkyBudget + Firefly III und ezBookkeeping + Firefly III hatten
  keinen BOOKING_TARGET-Wert - die UI speicherte still "sparky"
  bzw. "ebk", alle Firefly-Buchungen fielen weg. Neue Werte:
  ebk_firefly und sparky_firefly (Bridge-Validierung, Absender-
  Ziel-Aufloesung, Verbindungstest-Routing, Speicher-Validierung
  und UI-Mapping verstehen alle beide).
- **Dropdowns verlieren die Auswahl nicht mehr**: Ein erneuter
  Verbindungstest fuellte die Konto-/Kategorie-Dropdowns neu, ohne
  die gewaehlte Option zu erhalten - "Konto fuer Ausgaben" und
  "Standard-Kategorie" erschienen danach leer. fillSelect bewahrt
  die vorherige Auswahl, solange die Option noch existiert.
- **Firefly-III-Buchungs-Crash (der echte "NetworkError")**: Aktuelle
  Firefly-III-Versionen (v6.x) antworten auf POST /api/v1/transactions
  mit der angelegten Transaktion als OBJEKT im Feld "data" - der Parser
  erwartete eine Liste, stuerzte mit KeyError: 0 ab und riss den
  Request-Handler mit (Browser: "NetworkError when attempting to fetch
  resource"); dieselbe Auswertung stand in der Bruecke und machte JEDE
  echte Firefly-Buchung unbrauchbar. Beide Parser akzeptieren jetzt
  beide Formate - live gegen eine Firefly-III-v6.7.20-Testinstanz
  verifiziert (Testbuchung angelegt und geloescht).
- **Sicherheitsnetz im Einrichtungsserver**: Unbehandelte Exceptions
  in einem POST-Endpoint töteten den Handler-Thread und schlossen die
  Verbindung still - der Browser sah nur "NetworkError", die Ursache
  war unsichtbar. Jeder POST-Endpoint liefert jetzt stattdessen einen
  JSON-Fehler mit Traceback (und loggt ihn).
- **Absender-Tabelle: Ziel-Mehrfachauswahl**: Die Spalte "Ziel" je
  Absender war ein Einzeldropdown mit allen Diensten samt der alten
  Kombos "beide" und "alle drei" - inklusive inaktiver, nicht
  konfigurierter Ziele. Sie ist jetzt eine Checkbox-Mehrfachauswahl
  ueber die AKTIVEN Buchungsziele; mehrere angekreuzte Ziele werden
  als kombinierter Ziel-Wert gespeichert (ebk+sparky = "both",
  sparky+firefly = "sparky_firefly", ...). Kategorie- und Konto-
  Felder erscheinen je Absender passend zur Auswahl - nicht
  ausgewaehlte Ziele zeigen einen Platzhalter. Eine Auswahl
  identisch zum globalen Standard wird als "wie Standard" gesichert;
  gespeicherte Regeln mit inzwischen inaktiven Zielen fallen beim
  erneuten Speichern der Tabelle auf den Standard zurueck.
- **Absender-Tabelle: eine Zeile je Ziel statt Spalten-Paare**: Bei
  mehreren aktiven Zielen stauchten die Kategorie-/Konto-Spalten die
  Tabelle (bei drei Zielen sechs enge Spalten). Die dritte Spalte
  stapelt jetzt eine Zeile je ausgewaehltem Ziel - Zielname, daneben
  Kategorie- und Konto-Dropdown. Labels gekuerzt:
  "wie Standard"/"(Standardkategorie)"/"(Standardkonto)" heissen
  jetzt alle "Standard"/"(Standard)".
- **Hauptziel-Modell**: Bei mehreren aktiven Zielen verlangt der
  Auswahl-Tab ein Hauptziel (Radio-Gruppe unter den Ziel-Checkboxen) -
  das Standard-Ziel fuer Absender ohne eigene Zuordnung. BOOKING_TARGET
  speichert das Hauptziel, die neue .env-Variable ACTIVE_TARGETS den
  kommagetrennten aktiven Satz; jedes aktive Ziel muss vollstaendig
  konfiguriert sein (es ist in der Zuordnung anwaehlbar). Die
  Zuordnung zeigt bei "Standard"-Absendern nur noch die Felder des
  HAUPTZIELS statt aller aktiven Ziele; paralleles Bucken bleibt die
  Mehrfachauswahl je Absender. Alte Kombinations-Werte migrieren
  automatisch: in den aktiven Satz zerlegt, Hauptziel ist der erste
  Eintrag (ebk vor sparky vor firefly).
- **Filter in der Zuordnung**: Ueber der Absender-Tabelle sitzen zwei
  Filter - ein Textfeld fuer Absender (Gross-/Kleinschreibung egal)
  und ein Mehrfachauswahl-Dropdown ueber die aktiven Ziele (OR-Logik:
  ein Absender erscheint, wenn IRGENDEIN gewaehltes Ziel Teil seiner
  effektiven Auswahl ist). Filter blenden nur Zeilen ein/aus -
  ungespeicherte Zuordnungen bleiben unberuehrt; beide Filter
  kombinieren sich mit UND. Die Filter-Steuerlemente sitzen als erste
  Zeile der Tabelle - das Absender-Feld direkt ueber der Absender-
  Spalte, die Ziel-Mehrfachauswahl ueber der Ziel-Spalte - und haben
  eine einheitliche Hoehe von 34 px wie die Dropdown-Buttons.
- **Digest- und Fehler-Mails: SMTP-Login gefixt**: Waren die eigenen
  smtp_user/smtp_pass-Felder leer gelassen (der Regelfall - dasselbe
  Login bedient IMAP und SMTP), uebersprangen die Digest- und
  Fehler-Mails den SMTP-Login still, und der Server wies die Mail mit
  "530 Authentication required" ab. Die Mail-Bruecke faellt jetzt auf
  das gemeinsame Postfach-Login (mail_user/mail_pass) zurueck -
  exakt wie der Testbrief der Einrichtungsseite und der IMAP-Import
  es bereits tun; explizite smtp_*-Felder haben weiterhin Vorrang.
- **Digest-Testbutton beachtet die Checkboxen**: Der Button
  "Info-Mail jetzt senden (Test)" schickte die Mail unabhaengig von
  den angehakten Bausteinen als "(Kein Baustein aktiviert)" los -
  der Setup-Server-Prozess sieht die gespeicherten DIGEST_*-Werte
  erst nach einem Dienst-Neustart. Der Test-Request fuehrt jetzt den
  aktuellen Checkbox-Stand mit, und die Mail entsteht genau aus
  dieser Auswahl; die regelmaessigen (echten) Mails nutzen weiterhin
  die gespeicherte Konfiguration.
- **Digest-Testbutton: Fallback auf die gespeicherte Konfiguration**:
  Enthaelt der Test-Request keinen Checkbox-Stand (eine veraltete,
  nach einem Update noch offene Browser-Seite schickt keine Werte
  mit), faellt der Test jetzt auf die GESPEICHERTE Baustein-
  Konfiguration zurueck, statt "(Kein Baustein aktiviert)" zu
  mailen. Die Checkboxen auf dem Bildschirm haben weiterhin
  Vorrang, wenn sie mitgesendet werden.
- **Interne Absender-Datenbank**: Jede beim Import gesehene Mail
  traegt ihren Absender ab sofort in eine neue `mail_senders`-Tabelle
  der state.db ein - auch ignorierte Mails und Mails ohne Rechnung.
  'Absender erkennen' liest daraus, sodass sich Absender Kategorien/
  Zielen zuordnen lassen, bevor ueberhaupt etwas gebucht wurde und
  ohne Paperless-ngx.
- **Zugeordnete Absender bleiben sichtbar**: Absender mit
  gespeicherter Zuordnung (Kategorie-Zuordnung) verschwinden nicht
  mehr aus der Absender-Tabelle, wenn ihre Quelle wegfällt -
  Paperless-ngx deaktiviert, Korrespondent geloescht oder die Liste
  nur aus dem Postfach gespeist wird.
- **Analyse-Button gefixt (Regression aus 0.1.0at)**: 'Letzte Mails
  analysieren (ohne Buchung)' brach mit "'NoneType' object has no
  attribute 'remember_sender'" ab - die Analyse laeuft bewusst ohne
  state.db und bleibt damit echt read-only; die Absender-Datenbank
  fuellen nur echte Import-Laefe.
- **ezBookkeeping-Tags zeigten '# <ID>' statt des Namens**: Der Tag-ID
  aus der Anlege-Antwort liess sich beim Buchen vom Backend nicht
  aufloesen (die Weboberflaeche zeigt dann die rohe ID). Die Bruecke
  verifiziert den ID nach dem Anlegen gegen die Tag-LISTE - dieselbe
  autoritative Quelle, aus der die Weboberflaeche liest - und nutzt
  diesen ID; Abweichungen werden protokolliert. Das Tag-Listen-Parsing
  versteht ausserdem verschachtelte Formen (Tag-Gruppen). Bestehende
  Buchungen behalten ihre kaputten Tag-Verweise; neue Buchungen
  erhalten korrekte.

## [0.1.0] - 2026-12-20

### Hinzugefügt
- Nightly-Banner: Instanzen im Nightly-Kanal zeigen oben ein
  deutliches NIGHTLY-Banner statt des Beta-Banners - sofort sichtbar,
  auch auf der Login-Seite, weil der Server den Kanal bei jedem
  Seitenabruf in die Seite injiziert. Ein Kanalwechsel in den
  Einstellungen aktualisiert das Banner ohne Neuladen.

- Reset-Knopf auf der Allgemein-Einstellungsseite (in Signalfarbe Rot,
  wie auch der Bestaetigen-Knopf im Dialog): Loescht die
  komplette Dienst-Konfiguration (.env: Paperless-ngx, ezBookkeeping,
  SparkyBudget, Mail-Import, Buchungsziel, Absender-Regeln, Webhook-
  Token), stoppt die Bruecke und kehrt zur Ersteinrichtung zurueck.
  Bewusst erhalten bleiben STANDARDMAESSIG: Accounts (immer), Mail-
  Konto, Backups, der Buchungsverlauf (state.db) und der Auto-Update-
  Timer - die letzten vier sind per Opt-In-Checkbox im Reset-Dialog
  zusaetzlich loeschbar (mit Warnhinweisen: Der Buchungsverlauf schützt
  vor Doppelbuchungen, Backups sind der einzige Weg zurueck). Der
  Knopf braucht das 'Dienste'-Recht und eine Bestaetigungs-Checkbox;
  er erscheint nur auf konfigurierten Instanzen.

- Sessions überleben Update-Neustarts: Der Setup-Server speichert seine
  Logins jetzt in `sessions.json` im Container (0600, Teil der
  Backups). Ein automatisches Update hat bisher jede Session mit dem
  Server-Neustart gekillt - der offene Tab wurde auf die Login-Seite
  geworfen und lud sich nie selbst neu. Sessions bleiben jetzt
  erhalten, und die Hintergrund-Prüfung der Seite bemerkt den
  Versionswechsel und lädt genau einmal neu - direkt nach dem Update,
  noch angemeldet. Das Update-PopUp mit dem Changelog erscheint damit
  ohne jede Interaktion.

- Blind-Tab-Fix der Versionsprüfung: Der Hintergrund-Poll fragt jetzt
  auch den öffentlichen Update-Status ab, wenn die Session weg ist
  (abgelaufen oder durch einen Update-Neustart beendet). Ein offener
  Tab bemerkt so in jedem Fall die neue Version und lädt sich genau
  einmal neu - auch aus der Login-Ansicht heraus.

- Update-PopUp robuster: Das Modal öffnet zuerst, der Text wird
  danach zugewiesen (mit Klartext-Fallback) - kein Formatierungs- oder
  Übersetzungsfehler kann das PopUp mehr verhindern.

- Das Aktivitätsprotokoll zeigt jetzt auch die Läufe des Auto-Update-
  Timers: Dessen Unit heisst `paperledger-autoupdate` - bisher fehlte
  sie im Journal-Filter, deshalb waren automatische Updates im
  Protokoll (und im Log-Export) nicht sichtbar.

- Parallele Buchung in BEIDE Systeme: Das Buchungsziel ist jetzt
  ezBookkeeping, SparkyBudget oder beide. Assistent und Reiter
  'Buchhaltung' fragen Konto und Standard-Kategorie jedes aktiven
  Ziels ab; je Absender waehlst du, wohin gebucht wird (wie Standard /
  ezBookkeeping / SparkyBudget / beide) - zusammen mit der Kategorie
  je Ziel. Die Absender-Liste ergaenzt sich selbst: Neben den
  Paperless-Korrespondenten enthaelt sie jeden Absender, den der
  Mail-Import bereits verarbeitet hat (funktioniert auch ohne
  Paperless). Faellt ein Dienst waehrend der Buchung aus, bleibt die
  andere Buchung erhalten und ein erneuter Versuch bucht nur das
  fehlende Ziel nach - keine Dubletten durch Wiederholungen.

- SparkyBudget als alternatives Buchungsziel: Das Buchungsziel
  (ezBookkeeping oder SparkyBudget) ist im Assistenten und im neuen
  Reiter "Buchhaltung" der Einstellungen wählbar - beim Umschalten
  bleiben die Zugangsdaten beider Dienste erhalten. SparkyBudget hat
  keine API-Tokens: Die Brücke meldet sich mit dem Web-Login an
  (SPARKY_USER/SPARKY_PASS) und bucht über /addTransaction, wobei die
  Unterkategorie direkt gesetzt wird (der Payee ist der Absender);
  Ausgaben werden wie beim Bankkonto negativ gebucht. Konten und
  Unterkategorien laden über die JSON-Endpunkte der Weboberfläche.
  Verbindungstest mit 0,01-EUR-Testbuchung (SparkyBudget hat keinen
  Lösch-Endpunkt - die Testbuchung bleibt sichtbar und ist
  gekennzeichnet).

- Update-PopUp jetzt zuverlässig: Das update-Kommando schreibt seinen
  Hinweis-Marker erst seit 0.0.9o - das erste Update danach lief noch
  mit dem alten Kommando und zeigte daher kein PopUp. Der Server merkt
  sich jetzt die zuletzt gesehene Version (`last-seen-version`) und
  blendet das Update-PopUp selbst ein, sobald sich die installierte
  Version ändert - unabhängig davon, welche update-Skript-Version
  gelaufen ist. Wegklicken quittiert beide Quellen.

- Automatisches Neuladen der Seite nach Backup-Wiederherstellung und
  Updates: Ein Restore ersetzt .env, Accounts und Verlauf - die Seite
  lädt sich danach selbst neu (alle Formulare zeigen den
  wiederhergestellten Stand statt veralteter Werte). Die aus der Seite
  angestoßenen Updates luden schon bei Abschluss neu; nun bemerkt auch
  ein offen stehender Tab automatische Updates - eine langsame
  Hintergrund-Prüfung (alle 60 s) blendet das Update-PopUp ein und
  lädt die Seite neu, sobald sich die installierte Version ändert.

- Uhrzeit-Eingabe ohne Fummeln: Die Auto-Update-Zeit akzeptiert auch
  1500, 15.00 und 9,30 und normalisiert selbst auf HH:MM - ungültige
  Werte (24:00 und ähnliches) werden weiterhin abgewiesen.

- Datum überall im lokal üblichen Format (Deutsch: 21.12.2026,
  14:35): geplanter Auto-Update-Lauf, Update-PopUp, Verlauf-Karte,
  Backup-Liste, Token-Ablauf und die „letzte Buchung" der Statistik.
  Der Protokoll-Export behält absichtlich ISO-Daten (technische
  Datei).

- Update-PopUp: Jedes abgeschlossene Update (manuell oder automatisch)
  schreibt einen Marker; beim nächsten Seitenaufruf blendet ein
  deutliches PopUp den Versionssprung ein (von → nach, Datum, Kanal)
  samt Changelog. Wegklicken entfernt den Marker - automatische
  Nightly-Installationen sind damit nicht mehr still.

- Backups: neue Einstellungs-Unterseite. „Backup anlegen" schreibt ein
  komprimiertes Archiv der Anwendungsdaten (.env, setup.ini,
  setup.auth, state.db) in den Container (backups/, Dateirechte 0600 -
  enthält Geheimnisse). Dazu „Letztes Backup wiederherstellen" und
  eine Liste der 10 letzten Backups mit Icons zum Wiederherstellen,
  Umbenennen und Löschen. Eine Wiederherstellung stoppt den
  Brückendienst, während state.db ersetzt wird, und legt vorher
  automatisch ein Sicherheits-Backup des aktuellen Zustands an - ein
  Restore ist damit selbst wieder rückgängig zu machen.

- Paperless-ngx als verlustfreier Ein-/Aus-Schalter: Auf der
  Einstellungs-Unterseite liegen Schalter, Status-Hinweis und
  Speichern-Button jetzt OBERHALB der einklappbaren Konfiguration.
  Der Haken setzt nur PAPERLESS_ENABLED=false (Webhook inaktiv) -
  URL, Token, Tag, Dokumenttyp, Webhook-Token und Kategorie-Zuordnung
  bleiben gespeichert, das erneute Einschalten erfordert keine
  erneute Eingabe. Der Hinweis auf der Seite sagt das ausdrücklich.

- Der Mail-Import-Haken der Ersteinrichtung wird gespeichert: „Mail-
  Import einrichten" aktiviert den Import (MAILIMPORT_ENABLED=true)
  mit dem ersten Speichern; Postfach und Regeln folgen danach unter
  Einstellungen, wie der Hinweis erklärt. Der Schalter auf der
  Mail-Import-Seite war bereits verlustfrei.

- Protokoll-Export: Das Aktivitätsprotokoll lässt sich über die
  Protokoll-Karte als Textdatei herunterladen („Exportieren
  (anonymisiert)"). IP-Adressen, Host-/Domainnamen und E-Mail-Adressen
  werden vor dem Download automatisch verschleiert - jeder distinct
  Wert erhält ein stabiles Pseudonym ([IP-1], [Host-1], [E-Mail-1],
  ...), damit Zusammenhänge im Log lesbar bleiben. Zeitstempel,
  Versionen, Dateipfade, systemd-Units und der öffentliche GitHub-
  Update-Host bleiben sichtbar; der Dateikopf dokumentiert Version,
  Kanal und Dry-Run-Status für Bugreports.

- Dienstauswahl bei der Ersteinrichtung: Der Assistent fragt jetzt,
  welche Dienste PaperLedger nutzen soll - Paperless-ngx und/oder
  Mail-Import (ezBookkeeping wird immer benötigt, dort landen die
  Buchungen). Der Assistent zeigt nur die Dialoge der gewählten
  Dienste, und Paperless-ngx ist insgesamt optional: Ohne Paperless
  läuft die Brücke als reiner Mail-Import (PAPERLESS_ENABLED=false),
  der Webhook bleibt inaktiv, URL und Token sind nicht erforderlich.

- Betriebsansicht nach der Einrichtung: Nach dem Speichern zeigt die
  Hauptseite nur noch Testfunktionen, Verlauf, Statistik und
  Protokoll. Die Dienste-Konfiguration ist in die neuen
  Einstellungs-Unterseiten „Paperless-ngx" und „ezBookkeeping"
  gewandert (Nav-Reihenfolge: Allgemein, Konto, Mail, Mail-Import,
  Paperless-ngx, ezBookkeeping, Updates).

- Verlauf: Die letzten von PaperLedger erzeugten Buchungen
  (Dokumente und Mails, aus der state.db über /api/history) als
  eigene Karte auf der Hauptseite - ausschließlich eigene Vorgänge,
  nichts wird aus ezBookkeeping zurückgelesen.

- Auto-Update konfigurierbar: Häufigkeit (täglich, wöchentlich
  montags, monatlich am 1.) und Uhrzeit (HH:MM) lassen sich auf der
  Updates-Seite einstellen; der systemd-Timer wird entsprechend
  neu geschrieben. Ein separater, mit Warnung versehener Schalter
  erlaubt Auto-Updates im Nightly-Kanal (AUTO_UPDATE_NIGHTLY) -
  ohne ihn bleibt das Auto-Update auf Main beschränkt.

- Mail-Import, Phase 1 (Mailtext): Der Brückendienst kann das
  Postfach (IMAP aus der setup.ini) in einem einstellbaren Intervall
  beobachten und Betrag und Datum aus dem Mailtext direkt in
  ezBookkeeping buchen - mit der gewohnten Kategorie und dem Konto je
  Absender, der Buchungszeit aus der Mail, dem Paperless-Tag und
  Dry-Run-Unterstützung. Sicherheitsregeln: Ohne Absender-Whitelist
  wird nichts gebucht, Mails werden nie gelöscht, sondern nur als
  gelesen markiert, jede Mail wird über ihre Message-ID dedupliziert
  (state.db), übersprungene Mails werden protokolliert. PDF-Anhänge
  sind noch nicht Bestandteil (Phase 2: Upload nach Paperless-ngx).

- Neue Unterseite „Mail-Import" in den Einstellungen: Aktivierung,
  Intervall, Absender-Whitelist, Betreff-Keywords, nur-ungelesen,
  Erst-Abruf-Zeitraum - plus Analyse-Button, der die letzten ~10
  Mails untersucht, ohne etwas zu buchen oder Flags zu setzen
  (readonly, Trockenlauf, funktioniert ohne ezBookkeeping-
  Verbindung). Das Speichern startet die Brücke neu.

- Neues granulares Recht „Mail-Import"; Bestandsaccounts erhalten es
  zusammen mit dem Mail-Recht (wer das Postfach verwalten darf, darf
  den Mail-Import einrichten), explizite Zuweisungen bleiben
  unberührt.

- Buchungs-Rückhalter: einstellbarer Maximalbetrag pro Buchung
  (MAX_BOOKING_EUR, Feld auf der Buchungsseite, 0 = aus). Beträge
  darüber werden bewusst NICHT gebucht, sondern nur protokolliert.

- Doppelungs-Hinweis: Wurde ein identischer Betrag in den letzten
  3 Tagen bereits gebucht, erscheint eine Warnung im Protokoll und
  ein Hinweis im Buchungskommentar - fängt Rechnungen, die doppelt
  ankommen (Papier und Mail bzw. erneut gesendete Mails).

- Rechnungsnummern werden aus dem Dokument-/Mailtext extrahiert und
  an den Buchungskommentar angehängt („| Nr: ...").

- Statistik auf der Protokoll-Karte: Buchungen gesamt (Dokumente +
  Mails), deren Summe, die letzte Buchung - und eine Warnung, wenn
  der freie Speicherplatz im Container unter 500 MB fällt.

- Mail-Import, Phase 2 (PDF-Anhänge): Im Modus „Auto" wird ein
  PDF-Anhang aus einer freigegebenen Mail über die API nach
  Paperless-ngx hochgeladen - OCR und der bestehende Workflow
  übernehmen die Buchung, gescannte Rechnungen landen also mit der
  kompletten Pipeline (Absender-Erkennung, Kategorie, Konto) in
  ezBookkeeping. Mails ohne PDF werden weiter aus dem Mailtext
  gebucht; pro Nachricht genau ein Weg. Der Modus ist auf der
  Unterseite „Mail-Import" wählbar (Auto / nur Mailtext), der
  Analyse-Button zeigt, was hochgeladen würde.

- Fehler-Benachrichtigungen per Mail: neues Feld „Benachrichtigungen
  an" auf der Unterseite „Mail" (setup.ini, [mail] notify_to). Schlägt
  eine Buchung oder der Mail-Import fehl, sendet die Brücke über das
  konfigurierte SMTP-Konto eine kurze Fehlermail - gedrosselt auf
  höchstens eine Mail alle 30 Minuten; leeres Feld = aus.

- Prometheus-Endpoint: Die Brücke liefert /metrics auf Port 8080
  (bookings_total je Quelle, errors_total, dry_run, up) - nutzbar mit
  Prometheus oder Home-Assistant-RESTful-Sensoren. Wie /healthz ohne
  Token (nur LAN, keine Beträge oder Secrets enthalten).

- Auto-Update (Main-Kanal): Ein täglicher systemd-Timer im Container
  (04:30, Persistent) führt „update --auto" aus. Ein Schalter auf der
  Unterseite „Updates" steuert das (AUTO_UPDATE in der .env); der
  Timer prüft Kanal und Schalter selbst und tut auf dem
  Nightly-Kanal oder bei deaktiviertem Schalter nichts. Updates
  laufen mit Backup und Rollback wie ein manuelles Update. Der Timer
  wird bei Neuinstallationen mitgeliefert und installiert sich auf
  bestehenden Containern beim nächsten Update-Lauf selbst.

- Mail-Import, Regeln umgebaut: Der Absender-Filter ist jetzt eine
  Blacklist (leer = alle Absender erlaubt; Adressen oder Domains) -
  bei vielen potenziellen Rechnungsabsendern wäre eine Whitelist zu
  aufwendig. Betreff-Keywords werden jetzt IMMER angewendet, mit
  sinnvollen Standard-Begriffen vorausgewählt (Rechnung, Invoice,
  Zahlung, Bestellung, ...). Das Modus-Dropdown hat jetzt drei kurze
  Optionen - Auto / Nur Mailtext / Nur PDF-Anhang - mit den Details
  als Tooltip, und bei Auto/PDF erscheint bei konfiguriertem
  Paperless-ngx eine Warnung vor möglichen Doppelbuchungen (dieselbe
  Rechnung als Dokument UND aus dem Postfach).

### Geändert
- Versionsnummerierung: Die Beta geht mit 0.1.0 weiter; die
  folgenden Main-Releases zaehlen 0.1.1, 0.1.2, ... und massgebliche
  neue Funktionen (weitere Dienste wie Nextcloud) erhoehen die
  mittlere Nummer (0.2.0). Nightly-Builds behalten den
  Buchstaben-Suffix ihres Main-Releases (0.1.0a, 0.1.0b, ...,
  0.1.0z, 0.1.0aa, ...); das erste stabile Release wird 1.0.0.

- Der Seitenkopf heisst jetzt nur noch 'Paperledger' - der Zusatz
  'Einrichtung (Paperless-ngx -> ezBookkeeping)' entfaellt.

- Konto- und Standardkategorie-Felder folgen jetzt dem Buchungsziel:
  Ist nur SparkyBudget ausgewaehlt, werden die ezBookkeeping-Felder
  ('Konto fuer Ausgaben', 'Standardkategorie') ausgeblendet (und
  umgekehrt) - im Assistenten und in den Einstellungen. Gespeicherte
  Werte bleiben erhalten: Das Ausblenden betrifft nur das Formular,
  und Speichern mit leerem Feld behaelt wie bisher den gespeicherten
  Wert.

- Versionsschema: Nach `0.0.9z` geht der Buchstaben-Suffix mit zwei
  Buchstaben weiter (`0.0.9aa`, `0.0.9ab`, ...), wie in einer
  Tabellenkalkulation. Der Versionsvergleich in der Einrichtungsseite
  und im update-Befehl behandelt mehrbuchstabige Suffixe korrekt (GNU
  `sort -V` wuerde `aa` vor `z` sortieren und wird dafuer nicht mehr
  verwendet).

### Behoben
- Seiten-Fehler nach der Anmeldung mit SparkyBudget als einzigem
  Buchungsziel: Die gespeicherte ezBookkeeping-URL bleibt beim
  Zielwechsel bewusst erhalten (kein Datenverlust), aber das
  Vorbelegen des Formulars schrieb sie weiterhin in das
  ezBookkeeping-URL-Feld - das bei Ziel 'nur SparkyBudget' gar nicht
  gerendert wird. Das Vorbelegen schreibt jetzt null-sicher in jedes
  Feld und uebergeht Felder, die nicht auf der Seite existieren; die
  gespeicherten Werte bleiben unberuehrt. Behoben ist auch die
  Statistik-Karte, die ihren Endpunkt mit POST statt GET aufrief (404
  in der Netzwerkanalyse).

- 0.0.9ac enthielt eine kaputte Seite: Die neuen Texte der Fehlerseite
  wurden ohne das trennende Komma nach dem vorherigen Eintrag in die
  Uebersetzungs-Tabellen eingefuegt - damit war das komplette
  Seiten-Skript unparsebar ('Uncaught SyntaxError'). Die Seite zeigte
  nur das unbeschriftete Beta-Banner und ueberhaupt keine Logik.
  Behoben; die Release-Pruefung umfasst jetzt einen vollstaendigen
  JavaScript-Syntax-Check der Seite in einer echten JS-Engine (der
  bisherige Klammer-Check kann fehlende Kommas nicht erkennen).

- Die Anmeldung mit einem Account OHNE das 'Dienste'-Recht blieb auf
  der Login-Seite haengen: Der Server liefert die Dienst-Konfiguration
  nur an Accounts mit diesem Recht, und das Vorbelegen des Formulars
  crashte an der null-Konfiguration - der Fehler-Handler zeigte dann
  erneut die Login-Seite und tarnte so einen Darstellungs-Fehler als
  Anmelde-Problem. Das Vorbelegen kommt jetzt auch ohne Konfiguration
  klar und entfaellt ohne das Recht komplett (die Formular-Felder
  existieren dort ohnehin nicht). Und Darstellungs-Fehler zeigen
  künftig eine klare Fehlerseite mit Details statt der Login-Maske -
  diese Fehlerklasse kann sich nicht mehr verkleiden. Mit dem echten
  Seiten-Code in einer JS-Engine reproduziert und verifiziert.

- Plain-Text-Mails, die Label und Wert auf getrennte Zeilen setzen
  ('Rechnungsbetrag:' und darunter '24,90 EUR' - typisch fuer den
  text/plain-Teil, den viele HTML-Mails mitfuehren, z.B. o2), wurden
  mit 'kein Betrag gefunden' uebersprungen: Die Betragssuche
  verlangte Stichwort und Betrag in derselben Zeile. Ein zweiter
  Durchlauf liest den Betrag jetzt aus der naechsten nicht-leeren
  Zeile unter einer Stichwort-Zeile. Rabatt-Labels auf eigener Zeile
  bleiben ignoriert; Treffer in derselben Zeile haben Vorrang. Per
  Selftest mit einer quoted-printable/Windows-1252-o2-Mail getestet,
  wie sie real ankommt.

- Das Update-PopUp erschien nie: Das Hinweis-Modal war im Seiten-Markup
  versehentlich INNERHALB des Update-Modals verschachtelt. Es öffnete
  sich planmäßig, blieb aber im unsichtbaren Elternelement verborgen -
  ohne jeden JavaScript-Fehler, weshalb jede bisherige Prüfung grün
  blieb (der Server lieferte den Hinweis, die Logik öffnete das Modal).
  Das Modal ist jetzt ein eigenständiges Element. Ein neuer
  Struktur-Check (Modals dürfen nie ineinander liegen) läuft gegen den
  Seiten-Quelltext und die ausgelieferte Seite, damit sich diese
  Fehlerklasse nie wieder einschleichen kann.

- HTML-Mails, deren Rechnungsbetrag nur in einer Karten-Tabelle steht
  (Label und Wert in getrennten Zellen, z.B. 'Rechnungsbetrag' |
  '24,90 EUR'), wurden mit 'kein Betrag im Mailtext erkannt'
  übersprungen: Die HTML-zu-Text-Umwandlung ersetzte jeden Tag durch
  ein Leerzeichen und kollabierte die ganze Mail zu EINER Riesenzeile
  - ein einziges Rabatt-Wort im Footer unterdrückte dann jeden
  Stichwort-Treffer, und CSS-Zahlen konnten als Beträge matchen. Die
  Umwandlung erhält jetzt die Zeilenstruktur (Block-Enden werden zu
  Zeilenumbrüchen, Tabellen-Zellen verbinden sich zu einer Zeile,
  Script/Style-Blöcke werden entfernt, HTML-Entities dekodiert). Durch
  Selftests mit einer O2-artigen Karten-Mail abgedeckt.

- Das Update auf eine Version mit Mail-Abschnitt schlug fehl und
  rollte zurück, wenn das Mail-Passwort in der `setup.ini` ein `%`
  enthält: Die configparser-Interpolation scheiterte mit einem
  `InterpolationSyntaxError`, die Brücke konnte nicht starten und der
  Health-Check des Updates hat die Installation zurückgerollt. Alle
  Ini-Lesungen (Brücke und Einrichtungsseite) laufen jetzt ohne
  Interpolation - `%` in Passwörtern und Hosts bleibt unverändert
  erhalten. Durch einen Selftest und einen Rauch-Test abgedeckt.

- Absturz in der Mail-Import-Schleife behoben („type object
  'datetime.time' has no attribute 'sleep'") - der datetime-Import
  überschattete das time-Modul.

- Der Wechsel des Buchungsziels loescht keine Zugangsdaten anderer
  Dienste mehr: Leere Dienst-Felder bedeuten jetzt immer "gespeicherten
  Wert behalten" (zuvor konnte eine leere Paperless-URL beim Speichern
  von einem anderen Reiter die gespeicherte URL loeschen), und die
  Seite fuellt nach dem Zielswitch alle Felder wieder vor, statt sie
  leer anzuzeigen.

- Update-PopUpp jetzt wirklich in allen Faellen: Der Versions-Tracker
  hatte eine zweite Bootstrap-Luecke - lief der Versionswechsel, bevor
  die Seite je eine Version gesehen hat (Auto-Update mit einem
  update-Kommando vor 0.0.9o, das noch keinen Marker schreibt),
  verschluckte die stille Erstbesuch-Initialisierung genau diesen
  Wechsel. Der Server liest die Vorgaengerversion jetzt aus dem
  neuesten Update-Backup (das update-Kommando sichert immer die alte
  Version) und zeigt dafuer das PopUp; Rollbacks bleiben still.

- Auto-Update-Zeiten sind jetzt durchgehend lokal: Die eingegebene
  Uhrzeit gilt in deiner Zeitzone, die Umrechnung bleibt vollkommen
  unsichtbar. Der geplante nächste Lauf wird von der Anwendung selbst
  berechnet und in deiner Zeitzone angezeigt (z. B.
  „2026-12-21 14:35 Europe/Berlin") - bisher formatierte ihn systemd
  in der Container-Zone (UTC), was wie eine Stunde Versatz aussah,
  obwohl der Timer korrekt feuerte. Auch das Datum im Update-PopUp
  wird in deiner Zeitzone geschrieben, und die Statuszeile nach dem
  Speichern zeigt nur die Bestätigung und den nächsten Lauf - keine
  Zeitzonen-Hinweise, kein Kopfrechnen.

- Die Einrichtungsseite wird jetzt mit Cache-Control: no-store
  ausgeliefert - der Browser kann nach einem Update keine alte Seite
  mehr vorhalten. Genau diese Stale-Seite war der Grund, warum das
  Banner oben eine alte Version zeigte (z. B. v0.0.9i), während das
  Version-Badge bereits aktuell war, und warum längst behobene Texte
  (Umlaute) weiter zu sehen waren. Darüber hinaus heilt sich die
  Seite jetzt selbst: Sie kennt die Version, mit der sie ausgeliefert
  wurde, und lädt sich genau einmal neu, wenn die installierte Version
  abweicht - selbst eine bereits gecachte Alt-Seite verschwindet nach
  dem nächsten Update also automatisch.

- Der Mail-Analyse-Test stürzte mit „'Config' object has no attribute
  'max_booking_cents'" ab: Der rein fuer den Test aufgebaute
  Config-Schim trug die Betragsschranken-Attribute nicht. Der Schim
  entsteht jetzt an einer Stelle, und der Smoke-Test laeuft
  process_mail dagegen - so kann der Analyse-Pfad nicht mehr von der
  echten Config abweichen.

- Deutsche Oberfläche (fortgesetzt): Der Mail-Hinweis enthielt noch
  doppelt escapte Anführungszeichen („\u201eGesendet\u201c" wurde
  literal angezeigt); alle doppelten Unicode-Escapes sind entfernt
  und ein Check verbietet sie ab jetzt.

- Zeitzone des Auto-Update-Timers: systemd bewertet OnCalendar in der
  eigenen Zeitzone des Containers - Debian-LXC laufen standardmäßig
  auf UTC, ein eingestelltes „14:10" feuerte also um 14:10 UTC
  (15:10 deutsche Zeit) und wirkte wie „keine Reaktion". Der
  Kalenderausdruck trägt jetzt die konfigurierte Buchungs-Zeitzone
  als explizites Suffix (OnCalendar=... Europe/Berlin) - die Uhrzeit
  gilt damit immer in deiner lokalen Zeit, unabhängig von der
  Container-Uhr. Der update-Befehl schreibt den Timer bei jedem Lauf
  mit den .env-Werten neu, jedes Dienste-Speichern gleicht ihn ab,
  und die Updates-Seite zeigt nach dem Speichern die Containerzeit
  sowie den geplanten nächsten Lauf an.

- Deutsche Oberfläche: 14 in jüngsten Nightly-Builds ergänzte Texte
  zeigten Literal-Sequenzen wie „\u00e4" statt Umlaute (doppelt
  escapte Unicode-Escapes in der eingebetteten Seite) - u. a. bei der
  Auto-Update-Häufigkeit („T\u00e4glich") und im Export-Hinweis des
  Protokolls. Alle normalisiert.

- Datenverlust: Das Speichern der Dienste-Konfiguration (Paperless-
  ngx-/ezBookkeeping-Einstellungsseiten oder Assistent) schrieb die
  .env komplett neu und LOESCHTE dabei alle Mail-Import-Regeln
  (MAILIMPORT_*). env_write generiert die Mail-Import-Schlüssel jetzt
  mit - ein Dienste-Speichern erhält Schalter, Intervall, Blacklist,
  Keywords, „nur ungelesene", Modus und Zeitfenster; der Smoke-Test
  prüft den Roundtrip.

- Mail-Import: Bestellbestätigungen wurden mit „kein Betrag im
  Mailtext erkannt" übersprungen, obwohl der Gesamtbetrag klar
  vorhanden war (z. B. „Gesamtbestellwert: 13.44 €") - die
  Betragsextraktion kannte nur Rechnungs-typische Stichworte.
  Ergänzt: Shop-typische Gesamt-Stichworte (order total, total
  amount, Gesamtbestellwert, Bestellwert, Gesamt, Betrag, Amount)
  sowie ein Schutz, der Rabatt-/Gutschein-/Coupon-Zeilen ignoriert -
  der Rabatt wird also nie statt des Gesamtbetrags gebucht. Der
  Selbsttest deckt jetzt eine Shop-Bestätigung (Punkt-Dezimal,
  €-Symbol, mehrere Artikelpreise, Rabattzeile) und reine
  HTML-Mails ab.

- Der Brückendienst stürzte beim Start ab, wenn der Mail-Import
  aktiviert war: Die Start-Meldung griff noch auf das mit dem
  Blacklist-Umbau entfernte Whitelist-Attribut (mc.senders) zu,
  deshalb scheiterte jedes Update am Health-Check und wurde
  zurückgerollt. Die Meldung loggt jetzt Ordner und Import-Modus.

- Der Mail-Import-Thread kann nicht mehr still sterben: Unerwartete
  Abstürze (wie der frühere `time.sleep`-AttributeError) werden
  abgefangen, protokolliert UND lösen die gedrosselte Fehler-Mail
  (notify_to) aus - die Schleife läuft weiter, statt ohne Meldung
  stehen zu bleiben.

- Der Abmelden-Button in Einrichtungsschritt 4 funktioniert jetzt
  tatsächlich (er teilte sich die Element-ID mit dem Top-Button,
  Klicks hatten also keine Wirkung); der Top-Logout ist zusätzlich
  ausdrücklich verdrahtet.

- 2FA: Der Deaktivieren-Button steht jetzt linksbündig neben dem
  Aktivieren-Button statt in einer rechten Spalte.

- Update-Seite: „Letzte Änderungen" war nach einem Release leer - die
  Box zeigte nur die leere Überschrift `[Unreleased]`. Sie zeigt
  jetzt den neuesten Changelog-Abschnitt MIT Inhalt (direkt nach
  einem Release der aktuelle Release, sobald Nightly-Arbeit
  anfällt, die Unreleased-Einträge). Auch der Changelog-Auszug im
  Update-Dialog überspringt leere Abschnitte - auch dort erscheint
  keine nackte `[Unreleased]`-Überschrift mehr.
## [0.0.9] - 2026-12-20

### Hinzugefügt

- Pull-Request-Vorlage (`.github/PULL_REQUEST_TEMPLATE.md`): Was wurde
  geändert und warum, verlinktes Issue und eine Checkliste
  (Nightly-Branch, beide Changelogs, Syntax-Prüfungen, keine Secrets,
  Projekt-Scope, End-to-End-Installation).
- README (EN/DE): Fehlerbehebungs-/FAQ-Abschnitt mit den bisher
  aufgetretenen Stolpersteinen - Webhook-Schalter „Payload als JSON
  senden" aus (stilles 400), Platzhalternamen in Paperless-ngx 3.x,
  Brücke vs. Einrichtungsseite (URL), „Dokument hinzugefügt" feuert
  nur für neue Dokumente, das 128-KB-Argumentlimit des Installers,
  langsame Downloads durch DNS-Filter, der ezBookkeeping-
  Token-Button (Config-Neustart und PWA-Cache pro Ursprung), nur
  Unterkategorien für Buchungen (422) und die Unterscheidung von
  Test- und Produktiv-Instanz.
- README (EN/DE): Screenshot-Abschnitte mit der Einrichtungsseite
  (Live-Validierung), dem Options-/Update-Bereich und dem
  Aktivitätsprotokoll (EN) sowie der Kategorie-Zuordnung je Absender,
  der Workflow-Anleitung für Paperless-ngx und dem Aktivitätsprotokoll
  (DE).
- Aktivitätsprotokoll: das Journal der transienten Update-Unit
  (paperledger-update) fließt in das Brückendienst-Protokoll mit ein -
  Update-Läufe (Downloads, Health-Check, „Update complete") erscheinen
  damit ebenfalls im Protokoll. Vorher waren nur die von einem Update
  verursachten Dienst-Neustarts sichtbar.
- Passwort-Reset, Grundlagen (Teil 1 von 3): Einstellungsdatei
  `setup.ini` (hand-editierbar, chmod 600). `[server]`: Listen-Adresse
  und TLS-Zertifikat der Einrichtungsseite (leere Werte behalten die
  Einstellungen des Installers). `[mail]`: SMTP-Konto zum Senden
  (später die Passwort-Reset-Mails) sowie IMAP-Felder - reserviert für
  die spätere Option, Rechnungen direkt aus dem Postfach zu laden,
  bisher liest sie nichts. Gemeinsamer Postfach-Login mit optionalen
  Overrides je Protokoll; der Installer legt die Datei an.
  Konsolen-Fallback für den Passwort-Reset: `--reset-login` entfernt
  das Nutzerkonto, sodass die Einrichtungsseite beim nächsten Aufruf
  wieder die Kontoerstellung anbietet (die E-Mail-Adresse wird
  ausgegeben).
- Passwort-Reset, Teil 2 von 3: die Optionsseite hat eine neue
  Sektion „Mail-Konto" (Öffnen/Schließen) - SMTP-Felder zum Senden
  (Server, Port, Verschlüsselung, optionaler Login je Protokoll)
  und IMAP-Felder, reserviert für die spätere Option, Rechnungen
  direkt aus dem Postfach zu laden. Gemeinsamer Postfach-Login mit
  optionalen Overrides je Protokoll, Absender-Adresse und ein
  kombinierter Test-Button: eine Testmail an die Login-Adresse plus
  IMAP-Login-/Ordnerprüfung (sofern konfiguriert). Passwörter werden
  nie an die Seite zurückgegeben; leere Passwort-Felder behalten die
  gespeicherten. Beim Speichern bleiben Kommentare und die
  [server]-Sektion der setup.ini unangetastet.
- Passwort-Reset, Teil 3 von 3: „Passwort vergessen?" auf der
  Anmeldeseite verschickt einen Reset-Link per Mail (nutzt das
  Mail-Konto aus Teil 2). Einmal-Token, 30 Minuten gültig,
  Anfrage-Drossel pro IP; der Endpunkt antwortet immer ok (keine
  Account-Enumeration). Die Reset-Seite setzt das neue Passwort und
  verwirft alle bestehenden Sitzungen. Ohne konfiguriertes Mail-Konto
  bleibt der Konsolen-Fallback: --reset-login.
- Einstellungsseite: die Optionen sind jetzt eine eigene Seite mit
  Navigation („Allgemein" / „Mail-Konto") und Schließen-Button - das
  Mail-Konto ist damit eine vollwertige Unterseite statt einer
  ausklappbaren Sektion (Felder und Test-Button unverändert).
- Anmeldung: optionale Zwei-Faktor-Authentifizierung (TOTP, RFC 6238,
  nur Standardbibliothek). Aktivieren in den Einstellungen (Seite
  „Allgemein"): die Seite zeigt den Geheimschlüssel für die
  Authenticator-App (Google Authenticator, Aegis, 2FAS, ...) und
  aktiviert 2FA nach einem geprüften Code; das Deaktivieren verlangt
  einen gültigen aktuellen Code. Das Anmeldeformular fragt den
  Einmalcode ab, solange 2FA aktiv ist. Konsolen-Fallback bei
  verlorenem Authenticator: --disable-2fa (entfernt nur das
  2FA-Geheimnis; ein Passwort-Reset behält 2FA).
- 2FA-Aktivierung: die Einrichtungsseite zeigt die otpauth-URI jetzt
  als QR-Code neben dem Geheimschlüssel - direkt in die
  Authenticator-App scannen. Der QR-Encoder ist Teil des Projekts
  (reine Standardbibliothek, Byte-Modus, ECC-Stufe M, Versionen 1-10)
  und wurde Modul für Modul gegen eine Referenz-Implementierung
  geprüft; im Produkt steckt kein Drittanbieter-Code.
- Einstellungsseite: Update-Kanal, Versionsanzeige und die
  Changelog-/Update-Aktionen sind auf eine eigene Unterseite
  „Updates" gewandert - „Allgemein" hält nur noch Darstellung,
  Sprache und 2FA.
- Accountverwaltung: mehrere Accounts mit feingranularen Rechten.
  Neue Unterseite „Konto" in den Einstellungen: eigene E-Mail
  und/oder eigenes Passwort ändern (das aktuelle Passwort wird
  verlangt; bei einer E-Mail-Änderung ziehen die bestehenden
  Sitzungen mit), und mit dem Recht „Accounts": Accounts anlegen,
  die fünf Rechte je Account vergeben (Dienste, Mail-Konto,
  Updates, Accounts, Protokoll) und Accounts löschen (nie der
  eigene, nie der letzte). Jeder Endpunkt erzwingt die Rechte
  (403); die Seite blendet die Bereiche ohne Recht aus. setup.auth
  speichert jetzt eine Account-Liste - das alte Einzel-Format wird
  mit allen Rechten migriert. --reset-login entfernt alle
  Accounts; --disable-2fa wählt den Account über SETUP_EMAIL (oder
  den einzigen Account mit 2FA).
- Buchungen: die Buchungs-Uhrzeit kommt jetzt aus der Rechnung
  (Uhrzeit in der Datumszeile, ISO-Zeitstempel) - vorher landete
  jede Buchung um 00:00 Uhr. Ohne Uhrzeit im Dokument greift der
  Paperless-Erfassungszeitstempel (created/added, umgerechnet in
  die eingestellte Zeitzone); Dry-Run und Ergebnis enthalten die
  Uhrzeit.
- Buchungen: Konto je Absender. Die Absender-Tabelle auf der
  Einrichtungsseite hat eine dritte Spalte für ein
  ezBookkeeping-Konto je Absender; Absender ohne Auswahl werden
  auf das Standardkonto gebucht (EBK_ACCOUNT_ID). Die
  CATEGORY_MAP-Einträge tragen ein optionales „account_id";
  Dry-Run und Ergebnis nennen das verwendete Konto.
- Einstellungsseite umstrukturiert: Die Unterseiten heißen jetzt
  „Allgemein" - „Account" - „Mail" - „Updates" (in dieser
  Reihenfolge), die Buttons liegen in einer Reihe. Die
  Zwei-Faktor-Authentifizierung (2FA) ist von „Allgemein" in die
  Unterseite „Account" gewandert (sie gehört zum Login-Account,
  nicht zum Seiten-Look). Die Navigations-Labels sind kürzer
  („Account", „Mail"), und die Rechte-Checkboxen der
  Accountverwaltung liegen kompakt in einer Zeile statt im
  bisherigen breiten Drei-Spalten-Raster.
- 2FA-Backup-Codes: Die Aktivierung der Zwei-Faktor-
  Authentifizierung erzeugt jetzt 10 einmalige Backup-Codes
  (Format XXXXX-XXXXX, genau einmal sichtbar, gespeichert nur als
  SHA-256-Hashes). Ein Backup-Code kann beim Login anstelle des
  Authenticator-Codes eingegeben werden und deaktiviert auch 2FA
  (jeweils einmalig nutzbar) - ein verlorenes Telefon sperrt also
  weder aus noch erfordert es die Konsole. Das Login-Feld nimmt
  beides an, der 2FA-Status zeigt die übrigen Codes, und ein Login
  per Backup-Code zeigt eine Warnung mit Anleitung (2FA deaktivieren
  und auf dem neuen Gerät neu aktivieren liefert neue Codes). Der
  Konsolen-Fallback (--disable-2fa) und der 2FA-Tag in der
  Accountliste bleiben unverändert.
- Mail-Test: Testmails tragen jetzt die vorgeschriebenen Date- und
  Message-ID-Kopfzeilen (RFC 5322) - ohne sie schoben viele
  Provider die Mail still in den Spam-Ordner. Ist ein
  IMAP-Postfach konfiguriert, durchsucht der Test das Postfach
  (inkl. Junk/Spam) nach der Testmail und verifiziert damit die
  tatsächliche Zustellung - und der Ergebnistext erklärt, dass SMTP
  bewusst keine Kopie im Ordner „Gesendet" ablegt (Mail-Client-
  Funktion, kein Fehler).
- „Abmelden"-Button neben dem Einstellungen-Button in der Kopfzeile
  - vorher war das Abmelden nur am Ende der Einrichtungsschritte
  möglich.
- Mail-Test: Nutzt die konfigurierte Absender-Adresse eine andere
  Domain als das SMTP-Konto selbst, warnt der Test jetzt davor -
  solche Mails landen zuverlässig im Spam (SPF/DKIM passen nicht)
  und sollten mit einer Adresse des SMTP-Kontos versendet werden.

### Behoben

- Webhook-Handler: ungültiges JSON im Payload wird jetzt mit 400
  beantwortet UND mit einer Warnung geloggt (inkl. Client-IP) -
  vorher scheiterte die Anfrage still, was Webhook-Probleme
  praktisch nicht auffindbar machte.

## [0.0.8] - 2026-12-20

### Hinzugefügt

- Changelog: deutsche Übersetzung `CHANGELOG_DE.md` (die englische
  `CHANGELOG.md` bleibt maßgeblich). Die Einrichtungsseite zeigt die
  letzten Änderungen jetzt direkt nach der Update-Prüfung an - in der
  auf der Seite gewählten Sprache, ohne eine Datei auf GitHub öffnen zu
  müssen - und auch der Changelog-Auszug im Update-Dialog folgt der
  Seitensprache.
- Einrichtungsseite: der Dialog „Zur letzten Main-Version wechseln" bereitet
  das Downgrade nicht mehr nur vor - nach der Pflicht-Bestätigung startet er
  das Update jetzt direkt und verfolgt es im selben Fortschritts-Dialog
  (Kanalwechsel + einmalige Downgrade-Freigabe, danach der Update-Lauf).
  Der update-Befehl verbraucht die Freigabe und entfernt sie nach dem
  Lauf, wie bisher.
- Community-Dateien: `CODE_OF_CONDUCT.md` (Contributor Covenant 2.1),
  `CONTRIBUTING.md` (Branch-Modell, Code-Regeln, PR-Checkliste),
  `SECURITY.md` (unterstützte Versionen, private Meldung von
  Sicherheitslücken, Trust-Modell) sowie Issue-Vorlagen (Formulare für
  Fehlerberichte und Feature-Wünsche, Link zu GitHub Discussions).
  Die Community-Standards-Checkliste von GitHub ist damit vollständig.
- Einrichtungsseite: Updates lassen sich jetzt direkt aus der Seite
  starten. „Nach Updates suchen" zeigt bei einer neueren Version den
  Button „Update durchführen"; ein Dialog zeigt das Changelog der neuen
  Abschnitte und verlangt auf dem Nightly-Kanal ein Pflicht-Häkchen.
  Das Update läuft als transiente systemd-Unit (paperledger-update,
  gestartet über systemd-run) und übersteht so die Dienst-Neustarts,
  die es selbst durchführt; die Seite verfolgt seine Journal-Ausgabe
  und lädt am Ende neu (eine erneute Anmeldung kann nötig sein, da
  der Neustart die Sessions verwirft). /api/updatestatus ist dafür
  bewusst öffentlich und liefert nur Update-Protokollzeilen, den
  Laufzustand und die installierte Version. Der Konsolen-Befehl
  `update` funktioniert weiterhin als Alternative.
- Changelog: diese deutsche Übersetzung (`CHANGELOG_DE.md`). Die
  Einrichtungsseite zeigt die letzten Änderungen direkt an - in der
  Sprachauswahl der Seite (Englisch oder Deutsch), ohne die Datei auf
  GitHub öffnen zu müssen.

### Geändert

- Der Seiten-Reload nach automatischen Updates ist jetzt quasi
  unmittelbar: Ein offener Tab prueft die installierte Version alle
  15 s und, waehrend der Server im Update neu startet, alle 3 s -
  Reload und PopUp erscheinen Sekunden nachdem der Dienst wieder da
  ist (zuvor bis zu 60 s).
- Einrichtungsseite / Optionen: der Update-Abschnitt nutzt jetzt ein
  zweispaltiges Layout - die Aktions-Buttons (Nach Updates suchen, zum
  Main-Wechsel, Update durchführen) links, die Box „Letzte Änderungen"
  rechts daneben. Versions-Badge und Prüfungsergebnis stehen darunter.
  Unter etwa 500 Pixeln Panel-Breite brechen die Spalten um, nichts
  läuft aus dem Rahmen.
- Einrichtungsseite: die Kategorie-Dropdowns pro Absender zeigen jetzt die
  Top 5 der namensbasierten Vorschläge in einer eigenen Gruppe
  „Vorschläge" am Anfang (der beste Treffer bleibt vorausgewählt),
  gefolgt von allen Kategorien. Die Vorschlags-Heuristik bewertet jetzt
  Substring-Treffer, Wortüberlappungen und Präfix-Treffer, statt nur zu
  prüfen, ob der Kategoriename im Absendernamen enthalten ist. Kein LLM
  beteiligt - reine Namensähnlichkeit. Gespeicherte CATEGORY_MAP-Regeln
  haben weiterhin Vorrang.

### Behoben

- Einrichtungsseite: die Changelog-Auszüge (Update-Dialog und „Letzte
  Änderungen") enthalten nicht mehr den Datei-Vortext (Titel und
  Einleitungsabsätze). Der Auszug beginnt jetzt bei der ersten
  Abschnitts-Überschrift („## [Unreleased]") und endet im Update-Dialog
  vor dem Abschnitt der installierten Version - gezeigt werden nur die
  konkreten Änderungen, die das Update mitbringt. Der Text des
  Update-Dialogs nennt die Zielversion außerdem eindeutig
  („Aktualisiert auf Version X" statt des missverständlichen
  „Installiert Version X").
- Einrichtungsseite: die Eingabetaste sendet das Login- und das
  Konto-Erstellungsformular jetzt wirklich ab. Der frühere Fix hatte die
  Felder in ein echtes Formular gepackt, die Buttons aber als
  type="button" belassen - und das implizite Absenden (Enter) feuert bei
  Formularen OHNE Submit-Button nur bei genau einem Feld; ab zwei Feldern
  passiert nichts. Die Buttons sind jetzt echte Submit-Buttons, die
  Logik läuft im Submit-Handler, und der Button sperrt sich für die
  Dauer der Anfrage, um Doppel-Submits zu verhindern.
- Einrichtungsseite: der Button „Absender aus Paperless-ngx laden"
  funktioniert jetzt auch, bevor die Konfiguration gespeichert und der
  Brückendienst gestartet wurde. `/api/correspondents` las URL und Token
  ausschließlich aus der gespeicherten .env (die vor der ersten
  Speicherung nicht existiert), der Button meldete also immer „not
  configured yet". Der Endpunkt nimmt URL und Token jetzt aus dem
  Request (die Werte aus dem Formular) und greift nur noch darauf
  zurück, wenn sie fehlen - dasselbe Muster wie bei den
  Verbindungsprüfungen.
- Installer: die Autologin-Overrides für die Konsole wurden nie
  hochgeladen. Der Autologin-Block läuft direkt nach der
  Container-Erstellung (vor dem Schritt „Staging files") und schrieb
  nach `$TMP/stage/`, bevor dieses Verzeichnis existierte - das Heredoc
  scheiterte, die Datei fehlte und die drei `pct push`-Uploads schlugen
  fehl (im Proxmox-Task-Log sichtbar). Das Stage-Verzeichnis wird jetzt
  zusammen mit dem Temp-Verzeichnis angelegt, und eine Prüfung der
  gestaggten Datei lässt den Installer laut abbrechen, falls das Schreiben
  eines Overrides je wieder fehlschlägt (`pct push` gibt auch bei
  fehlgeschlagenem Upload 0 zurück). Nur Installationen ohne
  Root-Passwort sind betroffen.

### Geändert

- README (EN/DE): der Installationsabschnitt führt jetzt den
  kopierfertigen Einzeiler mit Prozess-Substitution vor
  (`bash <(curl ...)`, mit der konkreten URL). Die klassische Form
  `bash -c "$(curl ...)"` wird mit Begründung als nicht funktionierend
  erklärt (128-KB-Grenze für ein einzelnes Argument); der PAT-Hinweis
  für private Kopien ist ein eigener Absatz.
- Zuschreibung in README (EN/DE), NOTICE und dem GitHub-Release
  geschärft: der gesamte Code und die gesamte Dokumentation wurden von
  Mistral Vibe (einem KI-Coding-Agenten von Mistral AI) geschrieben;
  der Repository-Inhaber hat die Ideen, Anforderungen und die Tests in
  der echten Umgebung beigetragen - keinen Code.

## [0.0.7] - 2026-12-20

### Geändert

- Projektstatus von **Alpha** auf **Beta** angehoben: das Installer-Banner,
  die Einrichtungsseite und die READMEs nennen jetzt „BETA (v0.0.7)" und
  beschreiben den Prüf-Workflow (Buchungen mit dem Tag „Paperless"
  kontrollieren, bevor der Monat abgeschlossen wird) statt eines
  pauschalen „nicht verwenden".
- README (EN/DE) auf den aktuellen Funktionsumfang gebracht:
  Kategorie-Zuordnung pro Absender (statt das CATEGORY_MAP-JSON von Hand
  zu schreiben), das eigene Journal der Brücke als Aktivitätsprotokoll,
  Update-Kanäle (Main/Nightly) inklusive des Dialogs „Zur letzten
  Main-Version wechseln", die Download-Daueranzeige des update-Befehls
  und Downloads über die Contents-API, `UPDATE_CHANNEL` in der
  Konfigurationstabelle sowie der korrigierte Paperless-ngx-Token-Hinweis
  (das Profil-Token bleibt dauerhaft sichtbar; Neuerstellen macht das
  alte ungültig).

## [0.0.6] - 2026-12-19

### Hinzugefügt

- Einrichtungsseite / Optionen: während der Nightly-Kanal ausgewählt ist,
  erscheint neben der Update-Prüfung ein Button „Zur letzten Main-Version
  wechseln". Er öffnet einen Dialog, der die Folgen des Downgrades
  erklärt (fehlende/geänderte Nightly-Funktionen, automatisches Backup
  und Rollback, Buchungen unberührt). Der Wechsel muss mit einem Häkchen
  bestätigt werden. Bei Bestätigung wird der Kanal auf Main gestellt und
  eine einmalige Downgrade-Freigabe (UPDATE_ALLOW_DOWNGRADE) in der .env
  gespeichert - der nächste 'update'-Lauf installiert die ältere stabile
  Version ohne erneute Rückfrage und entfernt die Freigabe danach.
- Einrichtungsseite / Optionen: die installierte Version wird angezeigt,
  und ein Button „Nach Updates suchen" vergleicht sie mit dem
  konfigurierten Update-Kanal (nur lesend, es wird nichts installiert).
  Auf dem Nightly-Kanal wird zusätzlich main geprüft, die neuere Version
  gewinnt - exakt wie der update-Befehl. Die Prüfung nutzt das optionale
  read-only GitHub-Token aus /root/.paperledger_github_token, solange
  das Repository privat ist.

### Geändert

- update-Befehl: jeder Download zeigt jetzt seine Dauer („VERSION ok
  (3.2s)"). Langsame DNS-Auflösung, filternde Proxys oder nicht
  erreichbare IPv6-Routen werden so in der Ausgabe sichtbar, statt sich
  als stille Pausen zu verstecken - der erste Schritt zu ihrer
  Diagnose.
- Einrichtungsseite: das CATEGORY_MAP-JSON-Textfeld ist verschwunden.
  Stattdessen lädt die Seite alle Absender aus Paperless-ngx (neuer
  Endpunkt /api/correspondents), listet sie in einer Tabelle und bietet
  pro Absender ein Kategorie-Dropdown. Kategorien werden automatisch
  vorgeschlagen, indem der Kategoriename im Absendernamen gesucht wird;
  bestehende manuelle Regeln aus der gespeicherten Map werden beim Laden
  automatisch angewendet. Die CATEGORY_MAP wird beim Speichern aus der
  Auswahl erzeugt - Absender ohne Auswahl erhalten die
  Standardkategorie. Wer die Tabelle nie lädt, behält seine gespeicherte
  Map unverändert.
- Einrichtungsseite / Aktivitätsprotokoll: das Protokoll listet keine
  Buchungen mehr, die aus ezBookkeeping gelesen wurden (getaggte
  Transaktionen). Es zeigt jetzt das eigene Journal des
  Brückendienstes (journalctl -u paperledger): empfangene Webhooks,
  verarbeitete oder übersprungene Dokumente, Buchungen bzw.
  Dry-Run-Notizen, Fehler - neueste zuerst, bis 200 Einträge,
  farbcodiert nach Schweregrad. Für das Protokoll werden keine Daten
  aus Paperless-ngx oder ezBookkeeping gelesen.

### Behoben

- Einrichtungsseite: die Eingabetaste nach der Passworteingabe sendet
  den Login (und die Konto-Erstellung beim Erstaufruf) jetzt direkt -
  die Felder waren kein echtes Formular, die Taste tat nichts. Die
  Buttons wurden type="button", um Doppel-Submits zu vermeiden.
- update-Befehl / Update-Prüfung: Downloads laufen nicht mehr über
  raw.githubusercontent.com, das DNS-basierte Adblock- und
  Privacy-Filter häufig drosseln oder blocken (hier gemessen: 80
  Sekunden gegenüber 0,3 Sekunden für github.com). Beide nutzen jetzt
  die GitHub-Contents-API (api.github.com, „Accept:
  application/vnd.github.raw") mit demselben Fine-grained-Token -
  derselbe Weg, den andere Container-Update-Tools verwenden.
- update-Befehl / Update-Prüfung: DNS- oder Proxy-Caches zwischen
  Container und GitHub konnten eine veraltete VERSION-Datei
  ausliefern, sodass ein Update auf dem Nightly-Kanal „Already up to
  date" meldete, obwohl ein neuerer Nightly-Build existierte. Alle
  Downloads und die Versionsprüfung tragen jetzt einen
  Cache-Busting-Parameter, den keine Cache-Schicht ignoriert.
- Das Banner der Einrichtungsseite zeigte auf Nightly-Builds „0.0.0":
  die Versionsprüfung lehnte den Buchstaben-Suffix ab (0.0.5a,
  0.0.5b, ...) und fiel auf den Platzhalter zurück. Buchstaben-Versionen
  werden jetzt überall korrekt angezeigt.
- update-Befehl / Kanal nightly: nightly bietet oder installiert nie
  mehr eine ältere Version an. Ist der main-Branch neuer als nightly
  (z. B. weil ein Release nur nach main gepusht wurde), folgt der
  Nightly-Kanal jetzt main und installiert diese Version („nightly is
  behind main - using main"). Ein Downgrade ist nur auf dem Kanal
  'Main' möglich - der bewusste Wechsel zur stabilen Version - und nur
  nach ausdrücklicher Bestätigung.

## [0.0.5] - 2026-12-19

### Geändert

- Versionsanpassung: Nightly-Builds zählen jetzt vom aktuellen
  main-Release hoch - main liefert zuerst 0.0.5, die folgenden
  Nightly-Builds heißen 0.0.5a, 0.0.5b, ... Der Buchstaben-Suffix zeigt
  jederzeit, dass ein Container einen Nightly-Build ausführt. Keine
  funktionalen Änderungen in diesem Release.

## [0.0.4] - 2026-12-19

### Hinzugefügt

- Update-Kanal-Einstellung auf der Einrichtungsseite (Optionen-Karte):
  Main (stabile Releases) oder Nightly (Test-Builds). Gespeichert als
  `UPDATE_CHANNEL` in der .env, zusammen mit der Hauptkonfiguration
  geschrieben und jederzeit über das Dropdown umstellbar. Er bestimmt
  den Branch, aus dem der `update`-Befehl im Container lädt - ein
  Nightly-Container bleibt also auf nightly.
- Nightly-Versionierung: Nightly-Builds tragen einen
  Buchstaben-Suffix (0.0.4a, 0.0.4b, ...), ein Buchstabe pro Push auf
  nightly. Ein Release lässt den Buchstaben fallen (0.0.4). Das
  Versions-Banner, die Einrichtungsseite und die Versionsprüfung des
  `update`-Befehls verstehen beide Formate.
- `update` aktualisiert jetzt sich selbst: es lädt zuerst das
  aktuelle `update`-Skript aus dem Repository, prüft die Syntax und
  installiert es erst, nachdem das Update selbst erfolgreich lief
  (einschließlich Health-Check). Vorher erreichte ein aktualisiertes
  `update`-Skript den Container nur über eine komplette
  Neuinstallation.

### Behoben

- Der `update`-Befehl konnte über eine Minute lang ohne jede Ausgabe
  hängen: GitHub wurde zuerst über IPv6 aufgelöst und kontaktiert, was
  in manchen LXC-Netzwerken still ins Leere läuft. Downloads bevorzugen
  jetzt IPv4-Adressen und nutzen 15-Sekunden-Timeouts; jeder Download
  druckt eine Fortschrittszeile statt einer stillen Pause.
- `update` auf einem Nightly-Container bot das alte main-Release als
  „Upgrade" an (0.0.4 -> 0.0.3), weil die Versionsprüfung immer gegen
  den main-Branch verglich. Die Prüfung liest jetzt den konfigurierten
  Update-Kanal, und eine ältere Version als die installierte wird nur
  nach ausdrücklicher Bestätigung in der Container-Konsole installiert
  (oder ohne Terminal verweigert).
- Die in den Container gestaggte `VERSION`-Datei enthielt ein
  literales `\n` (das printf beim Staging maskierte den Zeilenumbruch
  doppelt). Der zusätzliche Backslash war in der Konsole unsichtbar,
  brach aber jeden Versionsvergleich - `update` erkannte die
  installierte Version nie als aktuell. Die Datei enthält jetzt die
  schlichte Version und einen echten Zeilenumbruch.
- Buchungen ohne CATEGORY_MAP-Treffer scheiterten mit 422: die
  Einrichtungsseite speicherte den vollen Pfad der Kategorie
  („Verschiedenes > Andere Ausgaben") als Standardkategorie, aber die
  Brücke vergleicht schlichte Unterkategorienamen („Andere
  Ausgaben"). Die Seite speichert jetzt den schlichten Namen (das
  Dropdown zeigt weiterhin den vollen Pfad, um Dubletten zu
  unterscheiden).
- Konsolen-Logins im LXC brauchten ~20-25 Sekunden, bevor die Shell
  nutzbar war: pam_systemd wartet auf eine systemd-logind-Session, was
  in unprivilegierten Containern fehlschlägt. Der Installer deaktiviert
  pam_systemd jetzt in /etc/pam.d/common-session (mit erklärendem
  Kommentar) - der Bridge-Container nutzt keine systemd-Sessions.
- Installer: ein leeres Root-Passwort sperrte das Root-Konto (pct
  create ohne --password behält das gesperrte Template-Konto), der
  versprochene Konsolen-Login funktionierte also gar nicht. Ohne
  Passwort öffnet die Konsole jetzt direkt eine Root-Shell - kein
  Nutzername, kein Passwort. (systemd-getty-Autologin für getty@tty1,
  console-getty und serial-getty@; ein im Wizard gesetztes Root-Passwort
  fragt auf der Konsole weiterhin wie gewohnt ab.)
- Einrichtungsseite / Speichern: die Zertifikat-/URL-Normalisierung
  läuft jetzt auch beim Speichern, nicht nur beim Verbindungstest. Eine
  gespeicherte Adresse, die das Zertifikat nicht abdeckt (z. B. eine IP
  mit Hostnamen-Zertifikat), wird auf den Namen des Zertifikats
  umgeschrieben, bevor die .env geschrieben wird - die Brücke kann
  also nicht mehr mit einer URL enden, deren TLS-Verifikation
  fehlschlägt. Die gespeicherten (ggf. umgeschriebenen) URLs werden
  nach dem Speichern im Formular angezeigt.
- Einrichtungsseite / Verbindungstest: wenn die eingegebene Adresse
  (z. B. eine IP) nicht vom Serverzertifikat abgedeckt war, wurde die
  URL still auf den DNS-Namen des Zertifikats umgeschrieben. Löst dieser
  Name im Container bereits zu einer anderen Adresse auf (mehrere
  Instanzen teilen sich ein Zertifikat), konnte die Einrichtung still
  mit der falschen Instanz sprechen. Die Umschreibung passiert jetzt
  nur, wenn der Name tatsächlich zur eingegebenen Adresse zurücklöst;
  andernfalls wird die Adresse exakt wie eingegeben verwendet und eine
  ausdrückliche Warnung mit Abhilfe angezeigt.

### Geändert

- Einrichtungsseite: ein Seiten-Reload leert das Formular nicht mehr.
  Die gespeicherte Konfiguration (URLs, Konto, Standardkategorie,
  Kategorie-Zuordnung, Tag, Dokumenttyp, Zeitzone, Dry-Run, Amount
  Strict) wird zurückgelesen und das Formular vorausgefüllt; Konto- und
  Kategorie-Dropdowns werden still aus ezBookkeeping neu befüllt.
  Token-Felder bleiben bewusst leer - ihr Platzhalter weist darauf hin,
  dass Leerlassen den gespeicherten Wert behält.
- Einrichtungsseite: das Konto-Dropdown wählt jetzt das
  Standardkonto aus dem ezBookkeeping-Nutzerprofil vor, und die
  Standardkategorie wählt „Verschiedenes > Andere Ausgaben" vor, wenn
  es diesen Knoten im Kategorienbaum gibt.
- Installer-Wizard: der Root-Passwort-Dialog folgt der
  Community-Script-Formulierung („Set Root Password (needed for
  console login) / Leave blank for automatic login (no password)").
- Die Zertifikat-/URL-Umschreibung wird im Ergebnis des
  Verbindungstests ausführlich erklärt, und Test-Hinweise werden auch
  bei fehlgeschlagenem Test angezeigt (vorher nur bei Erfolg sichtbar).
- Die Einrichtungsseite zeigt keine hartkodierte Version mehr: sie
  wird zur Anfragezeit aus der `VERSION`-Datei gelesen und in die Seite
  injiziert und stimmt so immer mit der installierten Version überein
  (der `update`-Befehl aktualisiert beide zusammen).

## [0.0.3] - 2026-12-19

### Geändert

- Ja/Nein-Fragen im Installer-Wizard (Containertyp, Verbose-Modus) sind
  jetzt Radiolisten mit **Next**- und **Back**-Buttons, passend zu den
  übrigen Wizard-Schritten. Ein schlichter Whiptail-Yes/No-Dialog bietet
  nur feste Ja/Nein-Buttons, diese beiden Schritte waren also nicht
  rückwärts navigierbar.

## [0.0.2] - 2026-12-19

### Hinzugefügt

- `update`-Befehl im LXC (`/usr/local/bin/update`): lädt die aktuelle
  `paperledger.py`, `setup_server.py` und `VERSION` von GitHub, prüft
  deren Syntax, sichert die vorherige Version nach
  `/opt/paperledger/backup/`, startet die Dienste neu und rollt bei einem
  Fehlschlag des Health-Checks automatisch zurück. Solange das Repository
  privat ist, kann ein optionales read-only Fine-grained-Token
  („Contents: Read") unter `/root/.paperledger_github_token` im
  Container abgelegt werden.
- `VERSION`-Datei im Repository; der Installer leitet seine
  Banner-Version daraus ab, und der Build verweigert den Fortlauf,
  wenn beide auseinanderdriften.
- Verbose-Modus als Wizard-Schritt im Installer: zeigt die volle
  Ausgabe der Container-Erstellung und Paket-Installation (Warnungen
  und Fehler erscheinen immer, einschließlich der `pct create`-Task-
  Warnungen).
- Webeinrichtung: Gültigkeit des ezBookkeeping-Tokens als Tage-Eingabe
  (1-365, derselbe Wert wie in ezBookkeeping) mit Live-Vorschau des
  berechneten Ablaufdatums.

### Geändert

- Die Webhook-Anleitungen verwenden jetzt durchgängig die
  Paperless-ngx-3.x-Platzhalter `{{ doc_id }}` und `{{ doc_title }}`
  (Einrichtungsseite, README EN/DE, Installer-Zusammenfassung). Unbekannte
  Platzhalter wie `{{ id }}` lassen Paperless die gesamte
  Webhook-Payload verwerfen.
- Der Netzwerk-Scan erkennt Paperless-ngx über `/api/schema/` und
  `/api/` (funktioniert mit 3.6.2, wo `/api/documents/` ohne
  `WWW-Authenticate`-Header mit 401 antwortet). TCP-Vorprüfung pro Port:
  grob 10 Sekunden für ein /24 statt etlicher Minuten, und keine
  Fehlalarme mehr durch Basic-Auth-Dienste.
- Kürzere Beschriftungen im TLS-Menü des Installers, damit nichts
  abgeschnitten wird.
- Token-Hinweise korrigiert: das Paperless-ngx-Profil-Token bleibt
  dauerhaft sichtbar und kann jederzeit kopiert werden; Neuerstellen
  macht das alte Token ungültig. Separate Tokens gibt es nicht mehr.
- Das Paperless-URL-Feld zeigt neben der IP-Form ein Beispiel mit
  Hostnamen.

### Behoben

- Die Zusammenfassung des Headless-Modus (`--env-file`) im Installer
  druckte die falschen Webhook-Platzhalter (`{{ id }}`/`{{ title }}`).
- Die Einrichtungsseite zeigte „kein Ablaufdatum hinterlegt", obwohl ein
  Datum eingegeben war, weil die Vorschau nur den gespeicherten Zustand
  reflektierte.

## [0.0.1] - 2026-12-19

### Hinzugefügt

- Erstes Alpha-Release.
- Brückendienst `paperledger.py` (nur Python-Standardbibliothek, keine
  Abhängigkeiten): verarbeitet Paperless-ngx-Webhooks, extrahiert Datum
  und Betrag aus dem Dokument, erzeugt Ausgaben-Buchungen in
  ezBookkeeping, idempotent über `state.db`, Dry-Run-Modus, Selbsttest.
- End-to-End-Tests `test_paperledger.py` gegen simulierte APIs (offline).
- Proxmox-VE-LXC-Installer im Community-Script-Stil: Einstiegsmenü
  (Default / Advanced / User Defaults), 14-Schritte-Wizard mit
  Next/Back, Storage- und Bridge-Erkennung über `pvesh`, IPv4 (DHCP/
  statisch, freie-IP-Suche) und IPv6, optionales Root-Passwort,
  TLS-Optionen für die Einrichtungsseite (selbstsigniert, Proxmox-Host-
  Zertifikat, plain HTTP).
- Webbasierte Einrichtungsseite mit Login (PBKDF2-Hash, Session-Cookie,
  Sperre nach 5 fehlgeschlagenen Versuchen), Konto-Erstellung beim
  Erstaufruf, Netzwerk-Scan, Verbindungstest inklusive 0,01-EUR-
  Testbuchung, Aktivitätsprotokoll der verarbeiteten Buchungen,
  EN/DE mit automatischer Browser-Spracherkennung, Design
  hell/dunkel/System.
- README (EN/DE), `env.example`, LICENSE, NOTICE, Alpha-Disclaimer.

[Unreleased]: https://github.com/Athanasie/paperledger/compare/v0.1.1...HEAD
[0.1.1]: https://github.com/Athanasie/paperledger/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/Athanasie/paperledger/compare/v0.0.9...v0.1.0
[0.0.9]: https://github.com/Athanasie/paperledger/compare/v0.0.8...v0.0.9
[0.0.8]: https://github.com/Athanasie/paperledger/compare/v0.0.7...v0.0.8
[0.0.7]: https://github.com/Athanasie/paperledger/compare/v0.0.6...v0.0.7
[0.0.6]: https://github.com/Athanasie/paperledger/compare/v0.0.5...v0.0.6
[0.0.5]: https://github.com/Athanasie/paperledger/compare/v0.0.4...v0.0.5
[0.0.4]: https://github.com/Athanasie/paperledger/compare/v0.0.3...v0.0.4
[0.0.3]: https://github.com/Athanasie/paperledger/compare/v0.0.2...v0.0.3
[0.0.2]: https://github.com/Athanasie/paperledger/compare/v0.0.1...v0.0.2
[0.0.1]: https://github.com/Athanasie/paperledger/releases/tag/v0.0.1
