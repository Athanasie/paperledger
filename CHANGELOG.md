# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed
- **Security fixes from the Sunfire depth scan - RELEASED UNTESTED, needs a
  manual pass over the login/reset/accounts pages and the sender
  assignment before the next main release**:
  - **Three XSS holes closed.** The page's esc() helper now also
    escapes quotes (stored payloads in HTML attributes no longer break
    out); the account buttons call their handlers by index instead of
    embedding the e-mail in an onclick attribute (entity escaping does
    not protect JS-in-attribute); the password-reset token is embedded
    unicode-escaped, so a crafted reset link can no longer break out of
    the page's script block.
  - **Missing permission gate:** /api/check/firefly now requires the
    "services" permission like its Paperless/ezBookkeeping/Sparky
    siblings - any logged-in account could previously probe arbitrary
    URLs through it.
  - **Sessions after a password reset:** the reset now also clears the
    persisted sessions file, so a service restart no longer revives
    the old tokens (CWE-613).
  - **Update notice dismissal** now requires the "updates" permission.
  - **Multipart upload hardening:** control characters and quotes are
    stripped from attachment filenames before they enter the upload
    part header (CRLF injection, CWE-113).
  - **Bounded HTML parsing:** mail HTML is capped at 1 MB before the
    script/style stripping regex runs (ReDoS-shaped quadratic
    worst case on crafted giant mails, CWE-1333).
- **Security hardening (from the security review)**: configuration
  values containing line breaks are now rejected on every write path
  (.env full save, surgical single-key writes and the setup.ini mail
  section) - a line break in a value could inject an additional key
  into the line-based KEY=VALUE formats the bridge loads as
  environment. The 2FA verify endpoint (enable/disable) now has the
  same brute-force brake as the login: 5 wrong codes lock the
  endpoint for that account for 15 minutes.
- **Mail-Import: the analysis on the setup page ("Letzte Mails
  analysieren") ignored the saved rules.** The setup process never
  loads the .env into its environment (`load_env_file` runs only in
  the bridge's `main()`), so the analysis filtered with the default
  subject keywords instead of the saved ones - manually entered
  subject keywords and the sender blacklist were not applied.
  `MailImportConfig` now accepts a config reader and `mail_run_once`
  a ready-made rule config; the setup page passes a reader that
  queries the .env directly. Fixed along the way: the category
  heuristic crashed the analysis run with an `AttributeError` whenever
  an intent was detected (backends=None).
- **Mail-Import: PayPal mails are now categorized by the actual
  recipient instead of the sender address.** For payment providers
  (paypal.de/paypal.com) the sender hints (REWE, LIDL, ...) are
  additionally matched against the mail text - the recognized
  merchant is used as payee (Sparky/Firefly) and noted in the booking
  comment ("Empfänger: ..."). Unknown recipients are still not
  guessed; explicit CATEGORY_MAP rules keep their precedence.
- **Mail-Import: "bestellt" is now a default subject keyword.**
  Amazon order confirmations ("Bestellt: ...") matched none of the
  default keywords ("bestellung" is not a substring of "bestellt")
  and were ignored. "versendet" (shipping notices) is deliberately
  NOT added - booking both would risk duplicates. Note: custom
  keyword lists replace the defaults, so existing custom lists need
  "bestellt" added by hand.
- **Mail-Import: payment providers no longer get a guessed category in
  the setup page, and merchant detection now covers Klarna and Wero.**
  The per-sender table used to pre-select a name-similarity suggestion
  ("service@paypal.de" -> "Servicegebühr"), which became an explicit
  CATEGORY_MAP rule on save and overrode everything. Provider senders
  (domain contains paypal/klarna/wero, incl. subdomains) now get no
  suggestion; instead the category dropdowns offer "Detect merchant
  automatically" (pre-selected for providers), stored as the sentinel
  category `@auto-merchant`. The bridge treats that sentinel as "no
  fixed category - the heuristic decides": for provider mails the
  merchant is read from the mail text (category + payee). Explicitly
  chosen categories keep their precedence. Existing wrong rules
  (e.g. paypal -> Servicegebühr) must be switched to the new option
  once by hand.

## [0.1.1] - 2026-12-23

### Added
- **Firefly III is live in the UI**: the booking target list gains the
  unlocked option "Firefly III (API token)" and "all three (book in
  parallel)". The Firefly section (URL, Personal Access Token, live
  connection test) appears in the first-run setup and under Settings ->
  Booking; the test loads the asset accounts and categories into the
  pickers (account for expenses, default category). The per-sender
  table gains "Firefly III" and "all three" in the target column.
  Everything persists in the .env (FIREFLY_URL, FIREFLY_TOKEN,
  FIREFLY_ACCOUNT_ID, FIREFLY_DEFAULT_CATEGORY). Actual Budget remains
  locked as "coming soon".
- Fixed along the way: the Sparky account selection was not restored
  on page reload (sparky_account_id was missing in the state config).
- Info button at the bottom of the main page: opens an "About
  Paperledger" modal with the version and channel (dynamic), links to
  the repository and the Discord community, the privacy statement
  (everything stays local, no tracking), the beta status disclaimer
  and the licenses (MIT for Paperledger, PSF for the Python standard
  library, GPL-2.0 for poppler-utils, independence notice for the
  connected services, AI-creation note). Bilingual (DE/EN).
- Mail bookings no longer land on 00:00: when the mail text contains
  no time (like PayPal receipts), the arrival time from the mail's
  Date header is used instead. A time found in the invoice text still
  wins; the date logic is unchanged (invoice date first, mail date as
  fallback).
- Wording: the sender button says "Detect senders" now, and the hint
  explains that senders come from all sources (Paperless-ngx
  correspondents and the senders of already processed mails) - the
  endpoint had already been doing exactly that, the label just
  claimed Paperless only.
- The sender table (category, account and target per sender) moved from
  the Paperless-ngx settings page to the Booking settings page - after
  the initial setup it was effectively hidden (only visible inside the
  Paperless tab AND only with Paperless switched on). Re-assigning
  senders is now done where it belongs: Settings -> Booking, button
  "Load correspondents from Paperless-ngx". The load call falls back to
  the stored Paperless credentials when the URL/token fields are not
  on the current page.
- **Category heuristics**: when no sender rule applies, the category is
  now inferred from the context - known senders (supermarkets and
  discounters like Lidl, REWE, Netto, Aldi, Edeka, Penny, Kaufland ->
  groceries; Flaschenpost -> drinks; drugstores, gas stations, telecom
  providers, clothing shops, pharmacies, tech retailers, bookstores)
  and, as a fallback, content keywords in the subject and text (shirt,
  jeans, jacket -> clothing; bread, milk, vegetables -> groceries;
  beer, cola -> drinks; filling up -> fuel ...). The intent is resolved
  against the actual category names of the respective target
  (ezBookkeeping, SparkyBudget, Firefly III) - if nothing matches, the
  default category is used as before. Explicit sender rules always win;
  every inference is logged; switch it off with CATEGORY_HINTS=false.
  Works for documents and mails, in dry runs and real bookings.
- Fixed: syntax error in the settings page (since 0.1.0i) - the
  SparkyBudget hint texts (DE and EN) contained unescaped double
  quotes inside double-quoted JavaScript strings; the browser aborted
  parsing the whole script ("missing } after property list"), leaving
  the page blank with an empty banner. The quotes are now plain
  single quotes. Plus: the release pipeline now scans every
  translation value for unescaped inner quotes before shipping.
- Mail import: subjects with MIME encoded-words (=?UTF-8?B?...?=,
  base64 - e.g. PayPal receipts) are decoded BEFORE the subject-keyword
  check. Previously the raw encoded subject was checked, so the keywords
  could not match and the mail was skipped with "does not match the
  rules"; the log and the analysis table showed the encoded blocks.
  Q-encoded subjects (where the keywords stayed readable ASCII) worked
  by accident - both encodings are now decoded, and log/UI show the
  readable subject.
- Log view: journald's own meta noise is filtered out - querying the
  transient update unit (paperledger-update exists only WHILE a
  web-triggered update runs) made journald log 'Failed to open
  /run/systemd/transient/...' into the journal on every page load on
  instances that never ran a web update. Cosmetic only, but confusing.
- UI (WIP, locked): the Mail-Import settings page shows 'Direct import
  (PDF/photo)' and 'Nextcloud import' with disabled fields (coming
  soon); the booking target list gains a locked 'Actual Budget' option
  next to Firefly III.
- Direct import (skeleton): the bridge accepts POST /import/doc
  (X-Webhook-Token like the webhook, raw body up to 10 MB, filename via
  X-Filename) and logs SHA256 and receipt - the processing pipeline
  follows when the feature is unlocked.
- Security: the update command enables unattended-upgrades in the
  container (OS security updates only) - previously only the service
  itself was updated, the OS stayed at the level of the container
  creation.
- UI: the booking target list on the Booking settings page shows
  'Firefly III' as a locked option marked 'Coming soon (work in
  progress)'; a hint lists the features in the works (Firefly III,
  Actual Budget, Nextcloud, direct PDF/photo import). The fields
  cannot be selected while the integrations are WIP.
- Firefly III as a booking target (backend): BOOKING_TARGET gains the
  values 'firefly' and 'all' (ezBookkeeping + SparkyBudget + Firefly in
  parallel; 'both' stays EBK + Sparky). Expenses are booked via the
  Firefly REST API v1 with a Personal Access Token - as withdrawals
  with the account FIREFLY_ACCOUNT_ID as source, the payee as expense
  account (created by Firefly if missing), the category by name and
  the usual tag. Works for documents and mail import; per-sender rules
  support firefly_category / firefly_account_id / target 'firefly' and
  'all' already. Configuration via .env (see env.example:
  FIREFLY_URL, FIREFLY_TOKEN, FIREFLY_ACCOUNT_ID,
  FIREFLY_DEFAULT_CATEGORY) or the headless installer (--env-file) -
  the settings UI for Firefly follows in the next nightly.

- FAQ: three new entries in the README (EN + DE) - parallel booking
  into ezBookkeeping and SparkyBudget ("both", partial success is
  kept, retries never duplicate), the per-sender booking target, and
  how the SparkyBudget login without API token works.

### Changed
- **Two tags per booking**: every booking now carries the base tag
  `paperledger` (default of `EBK_TAG_NAME`) plus a source tag -
  `paperless` for webhook documents or `mail` for mail imports.
  Previously every booking got the single tag "Paperless", regardless
  of its source. The old default is migrated automatically (a stored
  `Paperless` becomes `paperledger`); existing bookings keep their
  old tags. Firefly III bookings receive both tags as well;
  SparkyBudget has no tags.
### Added
- **Info mail (report)**: under Settings -> Mail you can now have
  Paperledger send a periodic info mail to the "error mail to"
  address - never / daily / weekly / monthly. Four checkboxes pick
  the content: log of booked invoices since the last mail,
  statistics, performed and pending updates (version, channel, last
  update, update journal) and important log entries (warnings and
  errors). A nightly-only test button sends the mail immediately
  without touching the schedule.
### Fixed
- **Ignored mails stay unread**: the mail import fetched mails with
  an RFC822 IMAP fetch, which most servers mark as read implicitly -
  every mail in the inbox ended up read, even non-invoices that were
  correctly discarded. The import now reads with BODY.PEEK; only
  mails that were actually booked or uploaded are marked read,
  ignored and skipped ones keep their unread state.
### Fixed
- **Crash loop after a quick setup**: the bridge refused to start with
  "neither EBK_DEFAULT_CATEGORY nor CATEGORY_MAP configured" - even
  when ezBookkeeping was not part of the booking target at all. The
  category requirement now only applies when ezBookkeeping is an
  active target (ebk/both/all); SparkyBudget and Firefly III start
  without it. The setup server rejects a save that would create this
  broken state for an ezBookkeeping target, with a message pointing
  to the category picker.
- **Updates rolling back forever on a pre-existing failure**: if the
  bridge was already unhealthy before the update (e.g. a config
  error), the post-update health check failed and every new version
  was rolled back endlessly. The update now records the health state
  beforehand: a failure that already existed is logged clearly
  ("not caused by the new version") and the update is kept instead of
  rolling back.
### Fixed
- Update channel survives a reset: switching the channel on the setup
  page now also works without a completed configuration (after
  "Reset to factory settings" the selection silently kept "main").
  Without a .env the server stores the channel in the file
  `update-channel`, which the reset spares - the version check, the
  update from the setup page and the console command all fall back to
  it. A console update in the unconfigured state no longer downgrades
  to main and rolls back: it skips the bridge restart and health-checks
  the setup server instead.
### Changed
- **Selection page reworked**: it is now split into "Sources"
  (Paperless-ngx, Mail-Import) and "Targets" (ezBookkeeping,
  SparkyBudget, Firefly III). The booking targets are checkboxes
  instead of radio buttons - checking several books in parallel
  automatically. A new hint above the save button explains: the
  booking targets receive the detected bookings from the selected
  sources; switching keeps the credentials of all services. The
  wizard uses the same structure.
- **Service tabs react instantly**: ticking a source or target in the
  Selection shows its sub page immediately (before saving), so a
  newly enabled service can be configured right away - previously a
  freshly ticked Paperless-ngx could not be configured anywhere and
  saving failed with "Missing value: paperless_url".
- "Assignment" moved to the front of the sub menu, right behind
  "Selection". The grayed "coming soon" tabs for Actual Budget,
  Nextcloud and the direct PDF/photo import are gone - work in
  progress is only mentioned on the Selection page.
- Saving without any booking target is rejected with a clear message
  before it reaches the server.
### Changed
- **Settings menu restructured**: the settings tabs are now General -
  Account - Mail - Services - Backups - Updates. Everything service
  related lives under "Services" with a sub menu: "Selection" (service
  on/off switches and the booking target in one place), one sub page
  per active service (Mail-Import, Paperless-ngx, ezBookkeeping,
  SparkyBudget, Firefly III) plus a "Assignment" page for the
  per-sender categories/targets table. Inactive services keep their
  credentials and disappear from the sub menu until re-activated;
  work-in-progress services (Actual Budget, Nextcloud, direct PDF/photo
  import) show as grayed "coming soon" entries with locked fields.
  The reset button moved to the Backups page, the booking behaviour
  (timezone, max amount, dry-run, strict amounts, receipt attachments)
  moved to General.
- Saving from a settings page now only sends the fields that exist on
  that page - the server keeps the stored value for everything else
  (previously saving the Paperless page silently reset e.g. the
  dry-run flag and the max amount to their defaults).
### Fixed
- Booking target "Firefly III" and "all three" could not be saved:
  the setup server rejected them with "booking_target must be 'ebk',
  'sparky' or 'both'" although the UI offers them. Both targets are
  now valid, the required credentials are checked per active target
  and the Firefly URL gets the same TLS fixups as the others.
- The Firefly III section was rendered twice on the booking page.
### Fixed
- The booking backends are now built from the stored credentials
  instead of only from the global booking target. Previously a
  per-sender rule could select a target whose backend was not
  constructed (e.g. global 'ebk' with a sender rule on 'sparky') -
  that booking then hit an unconstructed backend.
- Sparky Budget: account per sender. The sender table on the 'Booking'
  settings page gains an "Account (SparkyBudget)" column (shown whenever
  SparkyBudget is active as a booking target). The selection is stored
  per rule as sparky_account_id and the bridge books that sender into
  the selected Sparky account instead of the global one
  (SPARKY_ACCOUNT_ID). Rules stored earlier keep their values;
  correspondents without a selection continue to book to the default
  account.
- Nightly-only test button on the mail import page: "Process ALL
  mails" re-processes every mail in the mailbox - deliberately WITHOUT
  the duplicate protection (message-ID lock and unseen filter are
  skipped), with real bookings. For testing (e.g. the receipts); a
  confirmation dialog warns about the duplicate bookings. Only visible
  on the nightly channel; protected like the webhook (token), the run
  happens in the bridge service itself.

- Receipts on ezBookkeeping bookings: the invoice PDF (documents and
  mail attachments, up to 3 pages) or a rendering of the mail
  (subject, sender, date, text) is uploaded as a picture and attached
  to the booking (EBK accepts images only - PDFs are rendered to PNG
  in the container via poppler-utils/pdftoppm; the installer and the
  update command install it). Switch on the 'Booking' settings page;
  requires an https ezBookkeeping address - receipts are never sent
  unencrypted. Best effort: on any error the booking goes through
  without a receipt.

### Changed
- Wording generalized: texts that spoke only of Paperless-ngx and
  ezBookkeeping now cover SparkyBudget as an equal booking target -
  the activity log hint and the history/log docstrings ("no data from
  the connected services"), the mail import hint (books into the
  booking target; the English text still described the phase-1
  whitelist), the target switch note ("credentials of all services"),
  the mail connection test and the downgrade dialog. The systemd unit
  describes itself as "automatic bookings (documents and mails)" and
  the installer header/summary mention both booking targets.

### Fixed
### Fixed
- Mail import ignored the Paperless-ngx on/off switch: in "Auto" and
  "PDF" mode every PDF attachment was uploaded to Paperless-ngx even
  with PAPERLESS_ENABLED=false. With Paperless-ngx disabled the bridge
  now processes the PDF itself: the amount and date are read from the
  PDF text (pdftotext, part of poppler-utils) and the attachment is
  attached to the booking as a receipt - exactly one path per mail.
  Without text in the PDF (scans), "Auto" falls back to the mail text
  and "PDF" skips the mail (reason: no_pdf_text); the mode tooltips
  describe the behavior. The analysis button reflects the switch as
  well.

- Receipt upload: the ezBookkeeping endpoint is /api/v1/transaction/
  pictures/upload.json (SINGULAR 'transaction', per the ezBookkeeping
  source) - the first implementation used 'transactions' and got a
  404 on every upload. A 404 warning now also names the other cause:
  transaction pictures must be enabled in ezbookkeeping.ini ([features]
  enable_transaction_picture = true - default is off).

- Receipt uploads failed on proxies with a small request body limit:
  scanned pages rendered as 120 DPI PNGs are easily larger than 1 MB
  (the nginx default client_max_body_size) - the proxy then drops the
  connection mid-upload, which shows up client-side as a misleading
  SSL EOF error. Receipts are now rendered as JPEGs (quality 85,
  110 DPI), typically 5-10x smaller; the warning logs the picture
  size and the HTTP status code (a 413 is named explicitly with the
  client_max_body_size hint).

### Fixed
- Receipt bootstrap: the update command installs poppler-utils on EVERY
  run now - including 'Already up to date'. The installation shipped
  with 0.1.0c only ran when a new version was applied, but the update
  command itself is replaced at the END of an update - so the first
  update to 0.1.0c still ran the old command without the block and
  the container stayed without pdftoppm.

- Backups: the "created" column showed the container time (UTC) -
  the timestamps are now formatted in the configured timezone
  (EBK_TIMEZONE, like the auto-update timer) and match the local time.
- Docs: the Firefly III token instructions (hint on the settings page
  and in both READMEs) pointed to a menu path that does not exist in
  current Firefly III versions ("Profile -> OAuth -> Personal Access
  Tokens"). The correct path is: user menu top right -> "Remote access
  and tokens" -> "Create new token" in the "Personal Access Tokens"
  section (the token is shown only once).
- **Sender assignment with Firefly III**: the "Load senders" button
  refused to work unless the ezBookkeeping connection had been tested -
  even when ezBookkeeping was not part of the booking target at all
  ("Test both connections first"). The gate now checks the category
  lists of the ACTIVE targets only (ezBookkeeping, SparkyBudget,
  Firefly III - whichever is checked). The sender table also gains
  "Category (Firefly III)" and "Account (Firefly III)" columns
  whenever Firefly III is an active target - with the same suggestion
  ranking as the other targets, restoring values from saved rules and
  writing firefly_category / firefly_account_id into the per-sender
  rules (the bridge had already understood both).
- **Localized server error messages**: known backend errors (e.g. the
  ezBookkeeping "No expense sub-category found ..." message from the
  connection test, SparkyBudget login/account errors, test booking
  failures) were displayed in English regardless of the UI language.
  The frontend now translates the known messages centrally in the API
  layer; unknown messages pass through unchanged.
- **Connection test books to the active target(s)**: the "Run connection
  test (0.01 EUR test booking)" button always booked against
  ezBookkeeping, no matter which booking target was configured - a
  Firefly-only setup failed with an ezBookkeeping sub-category error.
  The test now follows BOOKING_TARGET: 'firefly' books a 0.01 EUR
  withdrawal to FIREFLY_ACCOUNT_ID (deleted again unless "keep" is
  checked, via the Firefly III delete endpoint), 'all' tests ezBookkeeping,
  SparkyBudget and Firefly III one after the other and stops at the
  first failure naming the affected target.
- **Paperless connection test after a page reload**: the token field
  shows a placeholder after saving ("stored - leave empty to keep"),
  and the connection test sent the empty field - so a simple reload
  (F5) turned a working setup into "Token rejected (HTTP 401)". The
  server-side check now falls back to the stored .env values when the
  request comes without URL/token, like the ezBookkeeping, SparkyBudget,
  Firefly III and correspondents checks already did.
- **Connection test can no longer hang silently**: the test now aborts
  with a clear message after 120 seconds without a response, and
  network/JS errors are shown in the status line as well - previously
  the status stayed at "Running connection test ..." forever.
- **"Dry-run" renamed to "demo mode"**: the mode's display name is
  "Demo-Modus" (German) / "demo mode" (English) everywhere in the UI
  and READMEs; the checkbox under Settings -> General -> booking
  behaviour now reads "Demo mode (DRY_RUN=true): log only, no real
  bookings" - making it clear it can also be switched off OUTSIDE the
  first-run wizard. The .env variable stays DRY_RUN.
- **Special character in the save button**: the button on the general
  settings page showed the raw text "Speichern &amp; Dienst neu starten"
  - the label was set via textContent, which does not decode HTML
  entities. The label (and the wizard step title plus the related
  hint) now use a plain "&".
- **Crash in the connection test (browser: "NetworkError")**: an
  unconfigured ezBookkeeping crashed the test handler - the HTTP
  request object was built OUTSIDE the try block of the API helper,
  so an empty EBK_URL raised an unhandled ValueError, the handler
  thread died and the browser saw a broken connection. The request
  construction is inside the try now and the test reports
  "ezBookkeeping is not configured (EBK_URL)" instead.
- **Parallel targets without ezBookkeeping**: the checkbox
  combinations SparkyBudget + Firefly III and ezBookkeeping + Firefly
  III had no BOOKING_TARGET value - the UI silently saved "sparky"
  or "ebk", dropping all Firefly bookings. New values: ebk_firefly
  and sparky_firefly (bridge validation, per-sender target resolution,
  connection test routing, save validation and UI mapping all
  understand them).
- **Dropdowns no longer lose their selection**: re-running a
  connection test refilled the account/category dropdowns without
  preserving the chosen value - "Account for expenses" and
  "Default category" appeared empty afterwards. fillSelect keeps the
  previous selection now if the option still exists.
- **Firefly III booking crash (the real "NetworkError")**: current
  Firefly III versions (v6.x) answer POST /api/v1/transactions with
  the created transaction as an OBJECT in "data" - the parser expected
  a list, crashed with KeyError: 0 and killed the request handler
  (browser: "NetworkError when attempting to fetch resource"), and the
  same parsing sat in the bridge, breaking EVERY real Firefly booking.
  Both parsers accept either shape now, verified live against a
  Firefly III v6.7.20 test instance (test booking created + deleted).
- **Setup server safety net**: unhandled exceptions in a POST endpoint
  killed the handler thread and closed the connection silently - the
  browser saw only "NetworkError" and the cause was invisible. Every
  POST endpoint now returns a JSON error with the traceback instead
  (and logs it), making such failures diagnosable from the UI.
- **Sender table: multi-select target**: the per-sender "Target" column
  was a single dropdown listing every service plus the legacy combos
  "both" and "all three" - including inactive, unconfigured targets.
  It is now a checkbox multi-select over the ACTIVE booking targets
  only; a selection of several targets is stored as the combined
  target value (ebk+sparky = "both", sparky+firefly =
  "sparky_firefly", ...). Category and account fields appear per
  sender depending on the selection - unselected targets show a
  placeholder. A selection equal to the global default is saved as
  "like default"; saved rules with now-inactive targets fall back to
  the default when the table is re-saved.
- **Sender table: one line per target instead of column pairs**: with
  several active targets the category/account columns squeezed the
  table (six narrow columns at three targets). The third column now
  stacks one line per selected target - target name, then category
  and account dropdowns next to each other. Labels shortened:
  "wie Standard"/"(Standardkategorie)"/"(Standardkonto)" are all
  "Standard"/"(Standard)" now.
- **Primary target (Hauptziel)**: with several active targets the
  selection tab requires a primary target (radio group below the
  target checkboxes) - the default for senders without their own
  assignment. BOOKING_TARGET stores the primary, the new
  ACTIVE_TARGETS env variable holds the comma-separated active set;
  every active target must be fully configured (it is selectable in
  the assignment). The assignment shows the primary's fields for
  "Standard" senders now instead of every active target's; parallel
  booking remains a per-sender multi-select. Old combination values
  migrate automatically: split into the active set, the primary is
  the first entry (ebk before sparky before firefly).
- **Assignment filters**: above the sender table sit two filters - a
  text input for senders (case-insensitive substring) and a
  multi-select dropdown over the active targets (OR logic: a sender
  shows if ANY selected target is part of its effective set). Filters
  only show/hide the existing rows, so unsaved assignments stay
  untouched; both filters combine with AND. The filter controls sit
  as the table's first row - the sender input directly over the
  sender column, the target multi-select over the target column -
  and share a uniform 34 px height with the dropdown buttons.
- **Digest and error mails: SMTP login fixed**: when the dedicated
  smtp_user/smtp_pass fields were left empty (the common case - the
  same login serves IMAP and SMTP), the digest and error-notify mails
  silently skipped the SMTP login and the server rejected the mail
  with "530 Authentication required". The mail bridge now falls back
  to the shared mailbox login (mail_user/mail_pass) exactly like the
  setup page's test mail and the IMAP import already do; explicit
  smtp_* fields still take precedence.
- **Digest test button honors the checkboxes**: the "send info mail now
  (test)" button sent the mail with "(no building block activated)"
  regardless of the checked boxes - the setup server process only
  sees the saved DIGEST_* values after a service restart. The test
  request now carries the current checkbox state and the mail is
  built from exactly those selections; the scheduled (real) mails
  continue to use the saved configuration.
- **Digest test button: fallback to the saved configuration**: if the
  test request carries no checkbox state (an outdated, still-open
  browser page after an update sends no flags), the test now falls
  back to the SAVED section configuration instead of mailing "(no
  building block activated)". The on-screen checkboxes still win
  when present.
- **Internal sender database**: every mail the import looks at now
  records its sender in a new `mail_senders` table in the state
  database - including ignored mails and mails without an invoice.
  "Detect senders" reads it, so senders can be assigned to
  categories/targets before anything has ever been booked and
  without Paperless-ngx.
- **Assigned senders stay visible**: senders with a stored assignment
  (category map) remain in the per-sender table even when their
  source disappears - Paperless-ngx deactivated, the correspondent
  deleted, or the list rebuilt from the mailbox only.
- **Analysis button fixed (regression from 0.1.0at)**: "Analyse last
  mails (without booking)" crashed with "'NoneType' object has no
  attribute 'remember_sender'" - the analysis deliberately runs
  without the state database and stays truly read-only; the sender
  database is only filled by real import runs.
- **ezBookkeeping tags showed "# <ID>" instead of the name**: the tag
  ID from the create response could not be resolved by the backend
  when booking (the web UI then displays the raw ID). After creating
  a tag, the bridge now verifies the ID against the tag LIST - the
  same authoritative source the web UI reads - and uses that ID;
  deviations are logged. The tag list parsing also understands
  nested shapes (tag groups). Existing bookings keep their broken
  tag references; new bookings get correct ones.

## [0.1.0] - 2026-12-20

### Added
- Nightly banner: instances on the nightly channel show a distinct
  NIGHTLY banner at the top of the page instead of the beta banner -
  it is visible immediately, even on the login page, because the
  server injects the channel on every page load. Switching the channel
  in the settings updates the banner without a reload.

- Reset button on the general settings page (signal red, like the
  confirm button in the dialog): deletes the complete
  service configuration (.env: Paperless-ngx, ezBookkeeping,
  SparkyBudget, mail import, booking target, sender rules, webhook
  token), stops the bridge and returns to the first-run setup.
  Deliberately kept BY DEFAULT: accounts (always), the mail account,
  backups, the booking history (state.db) and the auto-update timer -
  each of those four is additionally deletable via opt-in checkboxes in
  the reset dialog (with warnings: the booking history protects
  against duplicate bookings, backups are the only way back). The
  button needs the 'services' right and a confirmation checkbox; it
  only shows on configured instances.

- Sessions survive update restarts: the setup server now persists its
  login sessions to `sessions.json` in the container (0600, included in
  backups). An automatic update used to kill every session with the
  server restart - the open tab was thrown to the login page and never
  reloaded itself. Sessions now survive, and the page's background check
  notices the version change and reloads once, directly after the
  update - while staying logged in, so the update popup with the
  changelog appears without any interaction.

- Blind-tab fix for the version check: the background poll now also
  asks the public update status when the session is gone (expired or
  killed by an update restart). An open tab therefore always notices a
  new version and reloads exactly once - even from the login view.

- Update popup hardened: the modal opens first and the text is
  assigned afterwards (with a plain-text fallback), so no formatting
  or translation error can suppress the popup anymore.

- The activity log now also shows automatic update runs: the auto
  update timer runs under its own unit (`paperledger-autoupdate`),
  which was missing from the journal filter - automatic updates were
  therefore invisible in the activity log and the log export.

- Parallel booking into BOTH services: the booking target is now
  ezBookkeeping, SparkyBudget or both. The wizard and the 'Booking'
  tab ask for the account and default category of each active target;
  per correspondent you pick where the booking goes (like default /
  ezBookkeeping / SparkyBudget / both) alongside the per-target
  category. The correspondent list grows by itself - besides the
  Paperless correspondents it includes every sender already processed
  by the mail import (works without Paperless too). If one service
  fails mid-booking, the other booking is kept and a retry only books
  the missing target - no duplicates from retries.

- SparkyBudget as an alternative booking target: the booking target
  (ezBookkeeping or SparkyBudget) is selectable in the first-run wizard
  and on the new "Booking" settings tab - switching keeps the
  credentials of both services. SparkyBudget has no API tokens: the
  bridge logs in with the web login (SPARKY_USER/SPARKY_PASS) and books
  via /addTransaction, setting the sub-category directly (the payee is
  the correspondent); expenses are booked negative like a bank account.
  Accounts and sub-categories load via the web UI's JSON endpoints.
  Connection test with 0.01 EUR test booking (SparkyBudget has no
  delete endpoint - the test booking stays visible and is labelled).

- Reliable update popup: the update command only started writing its
  notice marker in 0.0.9o, so the first update after that feature ran
  with the old command and showed no popup. The server now tracks the
  last version the page has seen (`last-seen-version`) and shows the
  update popup itself whenever the installed version changes -
  regardless of which update-script version ran. Dismissing the popup
  acknowledges both sources.

- Automatic page reload after backup restore and updates: a restore
  replaces .env, accounts and history, so the page reloads itself
  afterwards (all forms show the restored state instead of stale
  values). Page-driven updates already reloaded on completion; an
  open tab now also notices automatic updates - a slow background
  check (every 60 s) shows the update popup and reloads the page when
  the installed version changes.

- Time input without fiddling: the auto-update time accepts 1500,
  15.00 and 9,30 as well and normalizes them to HH:MM itself -
  invalid values (24:00 and the like) are still rejected.

- Dates are shown in the locally usual format everywhere on the page
  (German: 21.12.2026, 14:35): the scheduled auto-update run, the
  update popup, the history card, the backup list, the token expiry
  and the "last booking" statistic. The log export file keeps ISO
  dates on purpose (technical artifact).

- Update notice popup: every completed update (manual or automatic)
  now writes a marker; on the next page load a prominent popup shows
  the version jump (from -> to, date, channel) and the changelog.
  Dismissing it removes the marker, so automatic nightly installs are
  no longer silent.

- Backups: new settings sub-page. "Create backup" writes a compressed
  archive of the application data (.env, setup.ini, setup.auth,
  state.db) into the container (backups/, file mode 0600 - it
  contains secrets). "Restore last backup" plus a list of the 10 most
  recent backups with icons for restore, rename and delete. A restore
  stops the bridge service while state.db is replaced and creates a
  safety backup of the current state automatically - so a restore can
  itself be undone.

- Paperless-ngx as a loss-free on/off switch: on the settings
  sub-page the switch, the status hint and the save button now sit
  ABOVE the collapsible configuration. Unchecking only sets
  PAPERLESS_ENABLED=false (webhook inactive) - URL, token, tag,
  document type, webhook token and category assignments stay stored
  and re-enabling needs no re-entry. The hint states this explicitly.

- The first-run mail import checkbox now persists: checking "Set up
  mail import" enables the import (MAILIMPORT_ENABLED=true) with the
  first save; mailbox and rules are configured afterwards under
  Settings, as the hint explains. The mail import switch on its
  settings page was already loss-free.

- Log export: the activity log can be downloaded from the protocol card
  as a text file ("Export (anonymized)"). IP addresses, hostnames/domains
  and e-mail addresses are masked automatically before the download -
  each distinct value gets a stable pseudonym ([IP-1], [Host-1],
  [E-Mail-1], ...), so relations in the log stay readable. Timestamps,
  versions, file paths, systemd units and the public GitHub update host
  remain visible; the file header records version, channel and
  dry-run state for bug reports.

- First-run service selection: the setup wizard now asks which
  services PaperLedger should use - Paperless-ngx and/or mail import
  (ezBookkeeping is always required as the booking target). The wizard
  only shows the dialogs for the selected services, and Paperless-ngx
  is optional overall: without it the bridge runs as a pure mail
  import (PAPERLESS_ENABLED=false), the webhook stays inactive and
  no Paperless URL/token is required.

- Operations view after setup: once configured, the main page shows
  only test functions, history, statistics and the activity log. The
  service configuration moved to the new settings sub-pages
  "Paperless-ngx" and "ezBookkeeping" (navigation order: General,
  Account, Mail, Mail import, Paperless-ngx, ezBookkeeping, Updates).

- History: the last bookings made by PaperLedger (documents and
  mails, from state.db via /api/history) as their own card on the
  main page - only PaperLedger's own data, nothing read back from
  ezBookkeeping.

- Auto-update is configurable: frequency (daily, weekly on Mondays,
  monthly on the 1st) and time (HH:MM) can be set on the Updates
  page; the systemd timer is rewritten accordingly. A separate
  warning-guarded switch enables auto-updates on the nightly channel
  (AUTO_UPDATE_NIGHTLY) - without it, auto-update stays main-only.

- Mail import, phase 1 (mail text): the bridge service can now watch
  the mailbox (IMAP from setup.ini) in a configurable interval and
  book amount and date from the mail text directly into ezBookkeeping
  - with the usual per-sender category and account, the booking time
  from the mail, the Paperless tag and dry-run support. Safety rules:
  nothing is booked without a sender whitelist, mails are never
  deleted, only marked as read, every mail is deduplicated by its
  Message-ID (state.db) and skipped mails are logged. PDF attachments
  are not evaluated yet (phase 2: upload to Paperless-ngx).

- New "Mail import" sub-page in the settings: enable/interval/sender
  whitelist/subject keywords/unread-only/first-fetch window, plus an
  analysis button that examines the last ~10 mails without booking
  anything and without setting any flags (readonly, dry-run, works
  without an ezBookkeeping connection). Saving restarts the bridge.

- New fine-grained permission "Mail import"; existing accounts receive
  it together with the mail permission (whoever may configure the
  mailbox may configure the mail import), explicit assignments stay
  untouched.

- Booking safety net: a configurable maximum amount per booking
  (MAX_BOOKING_EUR, field on the booking page, 0 = off). Amounts
  above it are deliberately NOT booked and only logged.

- Duplicate hint: if an identical amount was already booked within
  the last 3 days, a warning goes into the log and a note into the
  booking comment - catches invoices that arrive twice (paper and
  mail, or a resent mail).

- Invoice numbers are extracted from the document/mail text and
  appended to the booking comment ("| Nr: ...").

- Statistics on the activity log card: total bookings (documents +
  mails), their sum, the last booking - and a warning when the
  container's free disk space drops below 500 MB.

- Mail import, phase 2 (PDF attachments): in mode "Auto" a PDF
  attachment from a whitelisted mail is uploaded to Paperless-ngx via
  its API - OCR and the existing workflow take over the booking, so
  scanned invoices land in ezBookkeeping with the full pipeline
  (correspondent detection, category, account). Mails without a PDF
  keep being booked from the mail text; exactly one path per message.
  The mode is selectable on the "Mail import" sub-page (Auto / mail
  text only), the analysis button reports what would be uploaded.

- Error notifications by mail: a new "Notifications to" field on the
  "Mail" sub-page (setup.ini, [mail] notify_to). When a booking or
  the mail import fails, the bridge sends a short error mail via the
  configured SMTP account - throttled to at most one mail every 30
  minutes; empty field = off.

- Prometheus endpoint: the bridge serves /metrics on port 8080
  (bookings_total by source, errors_total, dry_run, up) - usable
  with Prometheus or Home Assistant RESTful sensors. Like /healthz
  it answers without a token (LAN only, no amounts or secrets in it).

- Auto-update (main channel): a daily systemd timer in the container
  (04:30, Persistent) runs "update --auto". A switch on the "Updates"
  sub-page controls it (AUTO_UPDATE in the .env); the timer itself
  double-checks channel and switch and does nothing on the nightly
  channel or when disabled. Updates run with backup and rollback like
  a manual update. The timer ships with fresh installs and installs
  itself on existing containers with the next update run.

- Mail import, reworked rules: the sender filter is now a blacklist
  (empty = all senders allowed; addresses or domains) - with many
  potential invoice senders a whitelist was too much effort. Subject
  keywords now ALWAYS apply, with sensible default terms preselected
  (invoice, Rechnung, payment, order, ...). The mode dropdown now has
  three short options - Auto / mail text only / PDF attachments only -
  with the details as tooltips, and Auto/PDF show a warning about
  possible duplicate bookings when Paperless-ngx is configured
  (same invoice via document AND mailbox).

### Changed
- Version numbering: the beta continues with 0.1.0; the following
  main releases count 0.1.1, 0.1.2, ... and significant new features
  (further services like Nextcloud) bump the minor version (0.2.0).
  Nightly builds keep the letter suffix of their main release
  (0.1.0a, 0.1.0b, ..., 0.1.0z, 0.1.0aa, ...); the first stable
  release will be 1.0.0.

- The page header is just "Paperledger" now - the suffix "setup
  (Paperless-ngx -> ezBookkeeping)" is gone.

- The account and default-category fields now follow the booking
  target: with only SparkyBudget selected, the ezBookkeeping fields
  ("account for expenses", "default category") are hidden (and vice
  versa) - in the wizard and in the settings. The stored values are
  kept: hiding only affects the form, and saving an empty field
  keeps the stored value as before.

- Version scheme: after `0.0.9z` the letter suffix continues with two
  letters (`0.0.9aa`, `0.0.9ab`, ...), spreadsheet-style. The version
  comparison in the setup page and the update command handles
  multi-letter suffixes correctly (GNU `sort -V` would sort `aa`
  before `z` and is no longer used for that).

### Fixed
- Page error after login with SparkyBudget as the only booking
  target: the stored ezBookkeeping URL is kept when switching targets
  (deliberately - no data loss), but the form pre-fill still wrote it
  into the ezBookkeeping URL field - which is not rendered for a
  Sparky-only target. The pre-fill now writes every field null-safe
  and simply skips fields that are not in the page; the stored values
  stay untouched. Also fixed the statistics card calling its endpoint
  with POST instead of GET (404 in the network tab).

- 0.0.9ac shipped a broken page: the new error-page strings were
  inserted into the translation dictionaries without the separating
  comma after the previous entry, making the whole page script
  unparseable ("Uncaught SyntaxError"). The page then showed only the
  unlabelled beta banner and no logic at all. Fixed; the release
  procedure now includes a full-page JavaScript syntax check in a
  real JS engine (the previous bracket-balance check cannot catch
  missing commas).

- Login with an account WITHOUT the "services" permission stayed on
  the login page: the server delivers the service configuration only
  to accounts with that right, and the form pre-fill crashed on the
  null config - the error handler then showed the login page again,
  disguising a rendering bug as a login problem. The pre-fill now
  handles a missing config and skips the form fields entirely without
  the permission (they are not in the page anyway). And rendering
  errors now show a clear error page with the details instead of the
  login mask, so this class of bug can never masquerade again.
  Reproduced and verified against the real page code in a JS engine.

- Plain-text mails that put label and value on separate lines
  ("Rechnungsbetrag:" then "24,90 EUR" - typical for the text/plain
  part that many HTML mails carry, e.g. o2) were skipped with "no
  amount found": the amount search required keyword and amount in
  the SAME line. A second pass now reads the amount from the next
  non-empty line below a keyword line. Discount labels on their own
  line stay ignored; same-line matches keep priority. Self-tested
  with a quoted-printable/Windows-1252 o2 mail as received in the
  wild.

- The update popup never showed: the notice modal was accidentally
  nested INSIDE the update modal in the page markup. It opened as
  designed, but stayed invisible inside its hidden parent element -
  no JavaScript error, which is why every previous check passed (the
  server delivered the notice, the logic opened the modal). The modal
  is now a sibling. A new structure check (modals must never nest)
  runs against the page source and the served page, so this class of
  bug cannot slip through again.

- HTML mails whose invoice amount only appears in a table card (label
  and value in separate cells, e.g. "Rechnungsbetrag" | "24,90 EUR")
  were skipped with "no amount found in the mail text": the HTML-to-
  text conversion replaced every tag with a space, collapsing the
  whole mail into one giant line - one discount word ("Rabatt") in
  any footer then suppressed every keyword match, and CSS numbers
  could match as amounts. The conversion now keeps line structure
  (block ends become line breaks, table cells join into one line,
  script/style blocks are removed, HTML entities are decoded).
  Covered by self-tests with an O2-style card mail.

- Update to a version with the mail section failed and rolled back when
  the mail password in `setup.ini` contains a `%` character: the
  configparser interpolation choked on it with an
  `InterpolationSyntaxError`, the bridge could not start and the
  update's health check rolled the installation back. All ini reads
  (bridge and setup page) now run without interpolation, so `%` in
  passwords and hosts is passed through unchanged. Covered by a
  self-test and a smoke test.

- Fixed a crash in the mail import loop ("type object
  'datetime.time' has no attribute 'sleep'") - the datetime import
  shadowed the time module.

- Switching the booking target no longer clears other services'
  credentials: empty service fields now always mean "keep the stored
  value" (previously an empty Paperless URL could wipe the stored URL
  when saving from another tab), and the page re-fills all fields
  after switching the target instead of showing them blank.

- Update popup after all: the version-tracker fallback had a second
  bootstrap gap - if the version change happened before the page ever
  saw a version (auto-update ran with a pre-0.0.9o update command that
  writes no marker), the silent first-visit initialization swallowed
  exactly that change. The server now reads the previous version from
  the newest update backup (the update command always backs up the old
  version) and shows the popup for it; rollbacks stay silent.

- Auto-update times are now completely local: the entered time applies
  in your timezone and the conversion stays invisible. The scheduled
  next run is computed by the app itself and displayed in your
  timezone (e.g. "2026-12-21 14:35 Europe/Berlin") - previously
  systemd formatted it in the container's zone (UTC), which looked
  like a one-hour error although the timer actually fired correctly.
  The update popup's date is written in your timezone as well, and
  the status line after saving shows just the confirmation and the
  next run - no timezone hints, no mental math anywhere.

- The setup page is now served with Cache-Control: no-store - the
  browser can no longer keep a stale page after an update. That
  stale page was why the top banner showed an old version (e.g.
  v0.0.9i) while the version badge was already current, and why
  long-fixed texts (umlauts) kept showing. On top of that the page
  now self-heals: it knows the version it was served with and
  reloads itself exactly once if the installed version differs -
  even an already-cached old page disappears automatically after
  the next update.

- Mail analysis test crashed with "'Config' object has no attribute
  'max_booking_cents'": the test-only Config shim did not carry the
  booking limit attributes. The shim is now built in one place and
  the smoke test runs process_mail against it, so the analysis path
  cannot drift from the real Config again.

- German UI (continued): the mail settings hint still contained
  double-escaped quotes (the \u201eGesendet\u201c rendered literally);
  all double-escaped Unicode sequences are gone and a check forbids
  them from now on.

- Auto-update timer timezone: systemd evaluates OnCalendar in the
  container's own timezone - Debian LXC containers run on UTC by
  default, so a configured "14:10" fired at 14:10 UTC (15:10 German
  local time) and looked like "no reaction". The timer calendar now
  carries the configured booking timezone as an explicit suffix
  (OnCalendar=... Europe/Berlin), so the time is your local time
  regardless of the container clock. The update command rewrites the
  timer with the .env values on every run, every services save aligns
  it as well, and the Updates page now shows the container time and
  the scheduled next run after saving.

- German UI: 14 texts added in recent nightly builds showed literal
  sequences like "\u00e4" instead of umlauts (double-escaped Unicode
  escapes in the embedded page) - e.g. in the auto-update frequency
  ("T\u00e4glich") and the log export hint. All normalized.

- Data loss: saving the services configuration (Paperless-ngx /
  ezBookkeeping settings pages or the wizard) rewrote the whole .env
  and thereby DROPPED all mail import rules (MAILIMPORT_*). env_write
  now regenerates the mail import keys as well - a services save
  keeps the enabled flag, interval, blacklist, keywords, unseen-only,
  mode and since-days; the smoke test covers the round trip.

- Mail import: order confirmation mails were skipped with "no amount
  recognized" although the total was right there (e.g.
  "Gesamtbestellwert: 13.44 €") - the amount extraction only knew
  invoice-typical keywords. Added shop-typical total keywords (order
  total, total amount, Gesamtbestellwert, Bestellwert, Gesamt,
  Betrag, Amount) plus a guard that ignores discount/voucher/coupon
  lines, so a rebate never gets booked instead of the total. The
  selftest now covers a shop confirmation (dot decimals, € symbol,
  several item prices, discount line) and HTML-only mails.

- The bridge service crashed at startup when the mail import was
  enabled: the startup log line still referenced the sender whitelist
  attribute removed with the blacklist rework (mc.senders), so every
  update failed its health check and rolled back. The line now logs
  the folder and the import mode instead.

- Mail import thread can no longer die silently: unexpected crashes
  (like the former `time.sleep` AttributeError) are caught, logged AND
  trigger the throttled error mail (notify_to) - the loop keeps
  running instead of stopping without any message.

- The logout button in setup step 4 now actually works (it shared
  its element id with the top bar button, so clicks did nothing); the
  top bar logout is wired explicitly as well.

- 2FA: the disable button now sits left-aligned next to the activate
  button instead of floating in a right-hand column.

- Update page: "Latest changes" was empty after a release - the box
  showed only the empty `[Unreleased]` heading. It now shows the
  newest changelog section that has content (the current release
  right after a release, the unreleased entries once nightly work
  accumulates). The changelog excerpt in the update dialog skips
  empty sections as well, so no bare `[Unreleased]` heading shows
  up there either.
## [0.0.9] - 2026-12-20

### Added

- Pull request template (`.github/PULL_REQUEST_TEMPLATE.md`): what
  changed and why, linked issue, and a checklist (nightly branch,
  both changelogs, syntax checks, no secrets, project scope,
  end-to-end install).
- README (EN/DE): troubleshooting/FAQ section with the stumbling
  blocks observed so far - webhook "Send payload as JSON" toggle off
  (silent 400), Paperless-ngx 3.x placeholder names, bridge vs setup
  page URL, "Document added" only firing for new documents, the
  128 KB installer argument limit, slow downloads through DNS
  filters, the ezBookkeeping API token button (config restart and
  per-origin PWA cache), sub-category-only bookings (422) and
  telling test/productive instances apart.
- README (EN/DE): screenshots section with the setup page (live
  validation), the options/update section and the activity log (EN)
  and the per-correspondent category assignment, the Paperless-ngx
  workflow instructions and the activity log (DE).
- Activity log: the journal of the transient update unit
  (paperledger-update) is merged into the bridge service log, so
  update runs (downloads, health check, "Update complete") show up
  in the activity log as well - previously only the service
  restarts caused by an update were visible.
- Password reset, groundwork (part 1 of 3): settings file
  `setup.ini` (hand-editable, chmod 600). `[server]`: listen
  address and TLS certificate of the setup page (empty values keep
  the installer's settings). `[mail]`: SMTP account for sending
  (password reset mails later) plus IMAP fields - reserved for the
  later option to fetch invoices directly from the mailbox,
  nothing reads them yet. Shared mailbox login with optional
  per-protocol overrides; the installer stages the file. Console
  fallback for the password reset: `--reset-login` removes the
  login account so the setup page offers the account creation
  again on the next visit (the e-mail address is printed).
- Password reset, part 2 of 3: the options page has a new "Mail
  account" section (open/close) - SMTP fields for sending (server,
  port, encryption, optional per-protocol login) and IMAP fields,
  reserved for the later option to fetch invoices directly from
  the mailbox. Shared mailbox login with optional per-protocol
  overrides, sender address, and a combined test button: a test
  mail to the login address plus an IMAP login/folder check (if
  configured). Passwords are never returned to the page; empty
  password fields keep the stored ones. Saving preserves comments
  and the [server] section of setup.ini.
- Password reset, part 3 of 3: "Forgot password?" on the login page
  sends a reset link by mail (uses the mail account from part 2).
  Single-use token, valid for 30 minutes, per-IP request throttle;
  the endpoint always answers ok (no account enumeration). The
  reset page sets the new password and invalidates every existing
  session. Without a configured mail account the console fallback
  stays: --reset-login.
- Settings page: the options are now a real page with its own
  navigation ("General" / "Mail account") and a close button - the
  mail account is a full sub-page now instead of a collapsible
  section (fields and test button unchanged).
- Login: optional two-factor authentication (TOTP, RFC 6238,
  stdlib only). Activate it in the settings ("General" page): the
  page shows the secret for the authenticator app (Google
  Authenticator, Aegis, 2FAS, ...) and activates 2FA after a
  verified code; disabling requires a valid current code. The
  login form asks for the one-time code while 2FA is active.
  Console fallback for a lost authenticator: --disable-2fa
  (removes only the 2FA secret; a password reset keeps 2FA).
- 2FA activation: the setup page now shows the otpauth URI as a QR
  code next to the secret - scan it directly into the authenticator
  app. The QR encoder is part of the project (pure standard library,
  byte mode, ECC level M, versions 1-10) and was verified
  module-by-module against a reference implementation; no
  third-party code ships in the product.
- Settings page: the update channel, version display and the
  changelog/update actions moved to their own "Updates" sub-page -
  "General" now holds appearance, language and 2FA only.
- Account management: multiple accounts with fine-grained
  permissions. New "Account" sub-page in the settings: change your
  own e-mail and/or password (requires the current password; an
  e-mail change moves the existing sessions along), and with the
  'Accounts' permission: create accounts, edit the five permissions
  per account (services, mail, updates, accounts, log) and delete
  accounts (never your own, never the last one). Every endpoint
  enforces the permissions (403); the page hides the areas an
  account has no right for. setup.auth now stores an account list -
  the old single-account format is migrated with all permissions.
  --reset-login removes all accounts; --disable-2fa picks the
  account via SETUP_EMAIL (or the single account with 2FA).
- Bookings: the booking time is now taken from the invoice (a
  time on the date line, ISO timestamps) - previously every
  booking landed at 00:00. Documents without a time fall back to
  the Paperless ingestion timestamp (created/added, converted to
  the configured timezone); dry-run and results include the time.
- Bookings: account per correspondent. The correspondent table
  on the setup page has a third column for an ezBookkeeping
  account per correspondent; correspondents without a selection
  are booked to the default account (EBK_ACCOUNT_ID). The
  CATEGORY_MAP entries carry an optional "account_id"; dry-run
  and result messages include the account used.
- Settings page, restructured: the sub-pages are now "General" -
  "Account" - "Mail" - "Updates" (in this order) with the buttons
  in one row. Two-factor authentication (2FA) moved from "General"
  to the "Account" sub-page (it belongs to the login account, not
  to the page appearance). The navigation labels are shorter
  ("Account", "Mail"), and the permission checkboxes (account
  management) are laid out compactly in one line instead of the
  previous wide three-column grid.
- 2FA backup codes: activating two-factor authentication now
  generates 10 one-time backup codes (format XXXXX-XXXXX, shown
  exactly once, stored only as SHA-256 hashes). A backup code can
  be entered in place of the authenticator code at login and also
  disables 2FA (single use each) - so a lost phone neither locks
  you out nor requires the console. The login field accepts both,
  the 2FA state shows the remaining codes, a login via backup code
  shows a warning with instructions (disable + re-enable 2FA on the
  new device generates fresh codes). The console fallback
  (--disable-2fa) and the account list tag stay unchanged.
- Mail test: test mails now carry the required Date and Message-ID
  headers (RFC 5322) - without them many providers silently moved
  the mail into the spam folder. If an IMAP mailbox is configured,
  the test now also searches the mailbox (including Junk/Spam) for
  the test mail after sending, so it verifies the actual delivery -
  and the result text explains that SMTP deliberately puts no copy
  into the Sent folder (a mail client feature, not an error).
- A "Log out" button next to the settings button in the page header
  - previously logging out was only possible at the end of the
  setup steps.
- Mail test: if the configured sender address uses a different
  domain than the SMTP account itself, the test result now warns
  about it - such mails reliably end up in the spam folder
  (SPF/DKIM do not match) and should be sent with an address of
  the SMTP account instead.

### Fixed

- Webhook handler: invalid JSON in the payload is now answered
  with 400 AND logged as a warning (including the client IP) -
  previously the request failed silently, which made webhook
  debugging impossible.

## [0.0.8] - 2026-12-20

### Added

- Changelog: German translation `CHANGELOG_DE.md` (the English
  `CHANGELOG.md` stays canonical). The setup page now shows the latest
  changes directly after the update check - in the language selected
  on the page, without opening a file on GitHub - and the update
  dialog's changelog excerpt uses the page language as well.
- Setup page: the "Switch to the latest Main release" dialog no longer
  just prepares the downgrade - after the mandatory confirmation it now
  starts the update directly and follows it in the same progress dialog
  (channel switch + one-time downgrade permission, then the update run).
  The update command consumes the permission and removes it after the
  run, as before.

- Community files: `CODE_OF_CONDUCT.md` (Contributor Covenant 2.1),
  `CONTRIBUTING.md` (branch model, code rules, PR checklist),
  `SECURITY.md` (supported versions, private vulnerability reporting,
  trust model) and issue templates (bug report and feature request forms,
  GitHub Discussions link). GitHub's community standards checklist is
  now complete.

- Setup page: updates can now be started directly from the page. "Check
  for updates" shows a "Perform update" button when a newer version
  exists; a dialog shows the changelog of the new sections and - on the
  nightly channel - requires a mandatory confirmation checkbox. The
  update runs as a transient systemd unit (paperledger-update, started
  via systemd-run) so it survives the service restarts it performs;
  the page follows its journal output and reloads when done (a new
  login may be required, because the restart discards sessions).
  /api/updatestatus is public by design for that reason and returns
  only update log lines, running state and the installed version.
  The console command `update` keeps working as an alternative.

### Changed

- Page reload after automatic updates is now near-immediate: an open
  tab polls the installed version every 15 s and, while the server is
  restarting mid-update, every 3 s - reload and popup appear within
  seconds of the service coming back (previously up to 60 s).
- Setup page / options: the update section follows a two-column layout -
  the action buttons (check for updates, switch to Main, perform update)
  on the left, the "Latest changes" box on the right. The version badge
  and the check result sit below. Columns wrap below ~500 px panel
  width, so nothing overflows on small screens.
- Setup page: the per-correspondent category dropdowns now show the top 5
  name-based suggestions in a separate "Suggestions" group at the top
  (the best match stays preselected), followed by all categories. The
  suggestion heuristic now scores substring matches, word overlaps and
  prefix matches instead of only checking whether the category name is
  contained in the correspondent name. No LLM involved - pure name
  similarity. Saved CATEGORY_MAP rules still take precedence.

### Fixed

- Setup page: the changelog excerpts (update dialog and "Latest
  changes") no longer include the file preamble (title and intro
  paragraphs). The excerpt now starts at the first section heading
  ("## [Unreleased]") and, in the update dialog, ends before the
  section of the installed version - only the concrete changes the
  update brings are shown. The update dialog text also states the
  target version clearly ("Updates to version X" instead of the
  ambiguous "Installs version X").
- Setup page: pressing Enter in the login and the first-visit account
  creation form actually submits now. The earlier fix wrapped the fields
  in a real form but kept the buttons as type="button" - and implicit
  submission (Enter) only fires for forms WITHOUT a submit button when
  they have exactly one field; with two or more fields it does nothing.
  The buttons are real submit buttons now, the logic runs in the submit
  handler, and the button disables itself for the duration of the
  request to prevent double submits.
- Setup page: the "Load correspondents from Paperless-ngx" button now
  works before the configuration has been saved and the bridge service
  has been started. `/api/correspondents` previously read URL and token
  exclusively from the stored .env (which does not exist before the
  first save), so the button always returned "not configured yet". It
  now takes the Paperless URL and token from the request (the values
  in the form) and falls back to the stored .env only when they are
  omitted - the same pattern as the connection tests.
- Installer: the console autologin overrides were never uploaded. The
  autologin block runs right after container creation (before the
  "Staging files" step) and wrote to `$TMP/stage/` before that directory
  existed - the heredoc failed, the staged file was missing and the three
  `pct push` uploads failed (logged in the Proxmox task log). The stage
  directory is now created together with the temp directory, and a staged
  file check makes the installer fail loudly if writing an override ever
  fails again (`pct push` returns 0 even when the upload fails). Only
  installs without a root password are affected.

### Changed

- README (EN/DE): the installation section now leads with a ready-to-copy
  one-line install command using process substitution (`bash <(curl ...)`,
  with the concrete URL). The classic `bash -c "$(curl ...)"` form is
  explained as non-working for this installer (128 KB single-argument
  limit); the private-copy PAT note moved to a separate paragraph.
- Attribution sharpened in README (EN/DE), NOTICE and the GitHub release:
  the entire code and documentation were written by Mistral Vibe (an AI
  coding agent by Mistral AI); the repository owner contributed the ideas,
  requirements and real-world testing, not code.

## [0.0.7] - 2026-12-20

### Changed

- Project status raised from **Alpha** to **Beta**: the installer banner,
  the setup page and the READMEs now state "BETA (v0.0.7)" and describe
  the review workflow (check the bookings with the tag "Paperless"
  before closing the month) instead of a blanket "do not use".
- README (EN/DE) brought up to date with the current feature set:
  per-correspondent category assignment (instead of writing the
  CATEGORY_MAP JSON by hand), the bridge's own journal as activity log,
  update channels (Main/Nightly) including the "Switch to the latest
  Main release" dialog, the update command's download timing and
  contents-API downloads, `UPDATE_CHANNEL` in the configuration table,
  and the corrected Paperless-ngx token hint (the profile token remains
  permanently visible; regenerating invalidates the old one).

## [0.0.6] - 2026-12-19

### Added

- Setup page / options: while the nightly channel is selected, a button
  "Switch to the latest Main release" appears next to the update check.
  It opens a dialog explaining the consequences of the downgrade
  (missing/changed nightly features, automatic backup and rollback,
  bookings untouched) plus the note that the update must be started
  manually in the container console. The switch must be confirmed with
  a checkbox. On confirmation the channel is set to Main and a
  one-time downgrade permission (UPDATE_ALLOW_DOWNGRADE) is stored in
  the .env - the next 'update' run installs the older stable release
  without asking again and removes the permission afterwards.
- Setup page / options: the installed version is shown and a "check for
  updates" button compares it against the configured update channel
  (read-only, nothing is installed). On the nightly channel main is
  checked as well and the newer one wins - exactly like the update
  command. The check uses the optional read-only GitHub token from
  /root/.paperledger_github_token when the repository is private.

### Changed

- Update command: each download now prints its duration ("VERSION ok
  (3.2s)"). Slow DNS resolution, filtered proxies or unreachable IPv6
  routes become visible in the output instead of showing up as silent
  pauses - the first step towards diagnosing them.
- Setup page: the CATEGORY_MAP JSON textarea is gone. Instead the page
  loads all correspondents from Paperless-ngx (new endpoint
  /api/correspondents), lists them in a table and offers a category
  dropdown per correspondent. Categories are auto-suggested by matching
  the category name inside the correspondent name; existing manual rules
  from the stored map are applied automatically when loading. The
  CATEGORY_MAP is generated from the selection on save - correspondents
  without a selection fall back to the default category. Users who
  never load the table keep their stored map unchanged.
- Setup page / activity log: the log no longer lists bookings read from
  ezBookkeeping (tagged transactions). It now shows the bridge service's
  own journal (journalctl -u paperledger): webhooks received, documents
  processed or skipped, bookings or dry-run notes, errors - newest first,
  up to 200 entries, colour-coded by severity. No data is read from
  Paperless-ngx or ezBookkeeping for the log.

### Fixed

- Setup page: pressing Enter after typing the password now submits the
  login (and the first-visit account creation) directly - the fields
  were not part of a real form, so the key did nothing. The submit
  buttons became type="button" to avoid double submits.
- Update command / update check: downloads no longer go through
  raw.githubusercontent.com, which DNS-based ad and privacy filters
  commonly throttle or block (measured here: 80 seconds versus 0.3
  seconds for github.com). Both now use the GitHub contents API
  (api.github.com, "Accept: application/vnd.github.raw") with the same
  fine-grained token - the same route other container update tools use.
- Update command / update check: DNS or proxy caches between the
  container and GitHub could serve an outdated VERSION file, so an
  update on the nightly channel reported "Already up to date" although
  a newer nightly build existed. All downloads and the version check
  now carry a cache-busting query parameter that no caching layer
  ignores.
- The setup page banner showed "0.0.0" on nightly builds: the version
  check rejected the letter suffix (0.0.5a, 0.0.5b, ...) and fell back
  to the placeholder. Letter versions now display correctly everywhere.

- Update command / channel nightly: nightly never offers or installs an
  older version anymore. If the main branch is newer than nightly (e.g. a
  release was pushed to main only), the nightly channel now follows main
  and installs that version instead ("nightly is behind main - using
  main"). A downgrade is only possible on the 'Main' channel - the
  deliberate switch to the stable release - and only after an explicit
  confirmation.

## [0.0.5] - 2026-12-19

### Changed

- Versionsanpassung / version scheme: nightly builds now count from the
  current main release - main ships 0.0.5 first, the following nightly
  builds are 0.0.5a, 0.0.5b, ... The letter suffix always shows that a
  container runs a nightly build. No functional changes in this release.

## [0.0.4] - 2026-12-19

### Added

- Update channel setting on the setup page (Options card): Main
  (stable releases) or Nightly (test builds). Stored as
  `UPDATE_CHANNEL` in the .env, written together with the main
  configuration and also changeable at any time via the dropdown.
  It selects the branch the in-container `update` command downloads
  from, so a nightly container stays on nightly.
- Nightly versioning: nightly builds carry a letter suffix
  (0.0.4a, 0.0.4b, ...), one letter per push to nightly. A release
  drops the letter (0.0.4). The version banner, the setup page and
  the `update` version check understand both formats.
- `update` now updates itself: it downloads the current `update`
  script from the repository first, syntax-checks it and installs it
  only after the update itself ran successfully (including the
  health check). Previously a refreshed `update` script reached the
  container only through a full reinstall.

### Fixed

- The `update` command could stall for well over a minute without any
  output: GitHub was resolved and contacted over IPv6 first, which
  silently black-holes in some LXC networks. Downloads now prefer
  IPv4 addresses and use 15-second timeouts; each download prints a
  progress line instead of a silent pause.
- Running `update` on a nightly container offered the old main
  release as an "upgrade" (0.0.4 -> 0.0.3) because the version check
  always compared against the main branch. The check now reads the
  configured update channel, and a version older than the installed
  one is only installed after explicit confirmation in the container
  console (or refused when not interactive).
- The `VERSION` file staged into the container contained a literal
  `\n` (the staging printf escaped the newline twice). The extra
  backslash was invisible in the console but broke every version
  comparison, so `update` never recognized the installed version as
  up to date. The file now contains the plain version and a real
  newline.

### Fixed

- Bookings without a CATEGORY_MAP match failed with 422: the setup page
  saved the category's full path ("Verschiedenes > Andere Ausgaben") as
  the default category, but the bridge matches plain sub-category names
  ("Andere Ausgaben"). The page now saves the plain name (the dropdown
  still shows the full path to keep duplicates apart).
- Console logins in the LXC took ~20-25 seconds before the shell became
  usable: pam_systemd waits for a systemd-logind session, which fails in
  unprivileged containers. The installer now disables pam_systemd in
  /etc/pam.d/common-session (with an explanatory comment) - the bridge
  container does not use systemd sessions.
- Installer: leaving the root password blank locked the root account
  (pct create without --password keeps the template's locked account), so
  the promised console login did not work at all. Without a password the
  console now opens a root shell directly - no username, no password.
  (systemd getty autologin for getty@tty1, console-getty and
  serial-getty@; a root password set during the wizard still asks for
  login on the console as usual.)
- Setup page / saving: the certificate/URL normalization now also runs
  when saving, not only during the connection test. A saved address that
  the certificate does not cover (e.g. an IP with a hostname certificate)
  is rewritten to the certificate's name before the .env is written, so
  the bridge can no longer end up with a URL whose TLS verification
  fails. The saved (possibly rewritten) URLs are shown in the form after
  saving.
- Setup page / connection test: when the entered address (e.g. an IP) is
  not covered by the server certificate, the URL was silently rewritten to
  the certificate's DNS name. If that name already resolved to a
  different address inside the container (several instances sharing one
  certificate), the setup could silently talk to the wrong instance.
  The rewrite now only happens if the name actually resolves back to the
  entered address; otherwise the address is used exactly as entered and
  an explicit warning with the remedy is shown.

### Changed

- Setup page: a page reload no longer clears the form. The stored
  configuration (URLs, account, default category, category map, tag,
  document type, timezone, dry-run, amount strict) is read back and the
  form is pre-filled; account and category dropdowns are re-populated
  silently from ezBookkeeping. Token fields deliberately stay empty -
  their placeholder notes that leaving them empty keeps the stored value.
- Setup page: the account dropdown now preselects the default account set
  in the ezBookkeeping user profile, and the default category preselects
  "Verschiedenes > Andere Ausgaben" when it exists in the category tree.
- Installer wizard: the root password dialog follows the community-script
  wording ("Set Root Password (needed for console login) / Leave blank
  for automatic login (no password)").
- The certificate/URL rewrite is now explained in detail in the result
  of the connection test, and test notes are also shown when the test
  fails (they were previously only visible on success).
- The setup page no longer shows a hardcoded version: it is read from
  the `VERSION` file at request time and injected into the page, so it
  always matches the installed version (the `update` command refreshes
  both together).

## [0.0.3] - 2026-12-19

### Changed

- Yes/no questions in the installer wizard (container type, verbose mode)
  are now radio lists with **Next** and **Back** buttons, matching the other
  wizard steps. A plain whiptail yes/no dialog only offers fixed Yes/No
  buttons, so these two steps could not be navigated backwards.

## [0.0.2] - 2026-12-19

### Added

- `update` command inside the LXC (`/usr/local/bin/update`): downloads the
  latest `paperledger.py`, `setup_server.py` and `VERSION` from GitHub,
  verifies their syntax, backs up the previous version to
  `/opt/paperledger/backup/`, restarts the services and rolls back
  automatically if the health check fails. While the repository is private,
  an optional read-only fine-grained token ("Contents: Read") can be stored
  in `/root/.paperledger_github_token` inside the container.
- `VERSION` file in the repository; the installer derives its banner version
  from it and the build refuses to proceed if both drift apart.
- Verbose mode as a wizard step in the installer: shows the full output of
  container creation and package installation (warnings and errors are always
  shown, including the `pct create` task warnings).
- Web setup: ezBookkeeping token validity as a days input (1-365, same value
  as in ezBookkeeping) with a live preview of the calculated expiry date.

### Changed

- Webhook instructions now use the Paperless-ngx 3.x placeholders
  `{{ doc_id }}` and `{{ doc_title }}` everywhere (setup page, README EN/DE,
  installer summary). Unknown placeholders such as `{{ id }}` make Paperless
  discard the whole webhook payload.
- Network scan detects Paperless-ngx via `/api/schema/` and `/api/` (works
  with 3.6.2, where `/api/documents/` answers 401 without a
  `WWW-Authenticate` header). TCP pre-check per port: roughly 10 seconds for
  a /24 instead of several minutes, and no more false positives from
  basic-auth services.
- Shorter labels in the installer's TLS menu so nothing is cut off.
- Token hints corrected: the Paperless-ngx profile token is permanently
  visible and can be copied at any time; regenerating invalidates the old
  token. There are no separate tokens anymore.
- The Paperless URL field shows an example with a hostname in addition to
  the IP form.

### Fixed

- The headless mode (`--env-file`) summary of the installer printed the
  wrong webhook placeholders (`{{ id }}`/`{{ title }}`).
- The setup page showed "no expiry date stored" even after entering a date,
  because the preview only reflected the saved state.

## [0.0.1] - 2026-12-19

### Added

- Initial alpha release.
- Bridge service `paperledger.py` (Python standard library only, no
  dependencies): consumes Paperless-ngx webhooks, extracts date and amount
  from the document, creates expense bookings in ezBookkeeping, idempotent
  via `state.db`, dry-run mode, self-test.
- End-to-end tests `test_paperledger.py` against simulated APIs (offline).
- Proxmox VE LXC installer in community-script style: entry menu
  (Default / Advanced / User Defaults), 14-step wizard with Next/Back,
  storage and bridge detection via `pvesh`, IPv4 (DHCP/static, free-IP scan)
  and IPv6, optional root password, TLS options for the setup page
  (self-signed, Proxmox host certificate, plain HTTP).
- Web-based setup page with login (PBKDF2 hash, session cookie, lockout
  after 5 failed attempts), first-visit account creation, network scan,
  connection test including a 0.01 EUR test booking, activity log of
  processed bookings, EN/DE with automatic browser language detection,
  light/dark/system theme.
- README (EN/DE), `env.example`, LICENSE, NOTICE, alpha disclaimer.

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
