# Changelog

All notable changes to **Echoes Calendar** (formerly *Astraea*) are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Planned

- Final Android application ID and production signing setup.
- Dedicated production hardening for additional platforms.

## [1.3.0] - 2026-12-22

### Added

- **Event attendee invitations with automatic Nostr network search**:
  - Invite Nostr contacts directly while creating or editing an event, and view invited attendees on the event details screen.
  - Supports looking up people by **`npub` / hex public key** (instant local decoding with `kind: 0` profile enrichment), **NIP-05 identifier** (`name@domain`, SSRF-hardened HTTPS `.well-known/nostr.json` lookup with explicit recipient key confirmation), and **username / handle** (automatic debounced search across your NIP-02 contact list `kind: 3` and NIP-50 search relays, ranked with contacts and exact matches first).
  - Publishes end-to-end NIP-44 encrypted invitations (`kind: 30078`, `astraea-invite:v1:<eventId>`) to your configured relays across local key, Amber (NIP-55), and remote signer (NIP-46) sessions, and includes attendee `p` tags inside encrypted Formstr private events (`kind: 32678`).

### Fixed

- **Android home-screen month widget header desync**: Navigating between months on the monthly home-screen widget could scroll the day grid while leaving the month title stuck on the previous month. On Android 12+ (API 31+), the header and month grid are now delivered atomically in a single `RemoteViews` via `RemoteCollectionItems`; on older Android versions, delayed header refreshes use `partiallyUpdateAppWidget` with per-widget debouncing and synchronous offset persistence.
- **Formstr metadata preservation on edit**: Editing an existing Formstr-linked event now preserves its `formstrViewKey`, `formstrEventId`, and `formstrCalendarId` metadata.

## [1.2.1] - 2026-12-13

### Added

- **Bidirectional encrypted sync with Calendar by Formstr (`calendar.formstr.app`)**:
  - Reads and decrypts Formstr private calendar lists (`kind: 32123`, NIP-44 self-encrypted) and private calendar events (`kind: 32678`, per-event NIP-44 `viewKey`), plus read-only pull of public NIP-52 calendar events (`kind: 31922` / `31923`).
  - Mirrors Echoes Calendar events (including backfilling existing synced events) as end-to-end encrypted Formstr `kind: 32678` events and updates `kind: 32123` calendar lists in batches, preserving existing Formstr calendars and metadata.
  - Propagates deletions in both directions (`kind: 32123` removal + NIP-09 `kind: 5`).
  - Added `wss://relay.formstr.app` to the opt-in suggested relays list in Settings.

### Changed

- **Android-only focus**: Removed the Linux desktop client, Rust background service, GNOME Shell extension, COSMIC applet, Linux packaging, and Web shell so Echoes Calendar stays lean and focused on Android.

## [1.2.0] - 2026-12-13

### Changed

- **Unified Echoes Suite identity**: Renamed the app from **Astraea** to **Echoes Calendar** (launcher label: **Calendar**) to unify the productivity suite alongside **Echoes Notes** and **Echoes Tasks**.
- **New suite-aligned app icon & splash screen**: Redesigned the icon in the Echoes visual style (layered colored sheets, pearlescent squircle, Echoes rainbow ripple motif, top calendar binding rings, and minimal date grid) with matching adaptive foreground and Android 12 splash screen assets.
- Updated app titles, launcher labels, widget labels, desktop entries, GNOME extension strings, COSMIC applet header, login bridge page, packaging metadata, onboarding copy, and documentation across all 27 languages.
- Preserved all Android package identifiers, home-screen widget classes, local storage keys, D-Bus service names, and Nostr/ICS wire formats for seamless in-place upgrades.

### Added

- A location can be resolved to an OpenStreetMap place when the event is
  saved. Only that location text is sent to the geocoder. The coordinates
  stay inside the encrypted event, and on Android Navigate opens Roadstr
  when that app is installed.
- Import from another calendar (Settings, and offered once on a fresh install
  with an empty calendar). On Android it reads the calendars already on the
  phone, which needs the read-only `READ_CALENDAR` permission, asked only when
  you choose that import; on every platform it also reads a `.ics` file. The
  result says what was added, what was already here and which repeat rules had
  to be simplified.
- On the Linux service, event invites are accepted only from senders in your
  web of trust: you, the pubkeys you follow and the pubkeys they follow, from
  NIP-02 contact lists. Everyone else is discarded silently before decryption.
  See docs/nostr-sync.md, "Who may invite you".

### Fixed

- Importing an `.ics` file ignored `TZID`, so events from Google Calendar,
  Thunderbird, Apple Calendar and similar apps arrived shifted by their UTC
  offset. Time zones are now honoured, including Windows zone names and
  path-prefixed identifiers, and a floating time means your own zone.
- Importing the same calendar from another app twice created every event
  twice. Imported events now keep a stable identity, and a re-import leaves
  alone what you edited and does not bring back what you deleted.
- Restoring an old Echoes Calendar / Astraea backup could overwrite events you had edited since,
  because the importer stamped every restored event as changed "now". The
  backup's own timestamps are now used, so the newest version wins.

## [1.1.0] - 2026-09-29

### Changed

- The interface now follows the same desk as Echoes. Iris and coral replace
  the teal pairing. An aurora sits behind frosted search and navigation
  (the view bar, the week strip, the desktop sidebar, and timezone search).
  Event cards use a gloss gradient, and opening an event paints that same
  gradient instead of a flat fill. The accent chosen in Settings still
  drives buttons and the current day.
- Dark theme text stays on the night ink. Weekday names and days from
  the neighbouring month no longer sit in dark grey on the aurora, and an
  event colour that would have put black type on a bright blue field is
  deepened so the type stays light.
- The month title, the weekday names and the days from the neighbouring
  month use the full night ink, so they stay readable on the navy aurora.
  An event's description uses that same ink against the event colour.
- The default accent is Bitcoin orange. Navy and Nostr stay available in
  Settings. An accent already saved on the device is left as it is. A
  freshly placed Android widget starts on the same orange.

## [1.0.0] - 2026-08-10

First stable release.

Astraea has carried a `0.x` number since the first commit while the storage
format, the Nostr wire contract and the D-Bus API settled. They have now been
stable across several releases, the Linux service and the mobile app agree on
one contract, and the interface has been rebuilt to match. `1.0.0` says that
out loud: from here, breaking any of those is a major-version decision, not a
patch note.

### Added

- Rebuilt interface across every screen, on a shared design system
  (`lib/widgets/astraea_ui.dart`): one set of colour, spacing, radius and
  motion tokens, a single themed surface treatment, and a theme builder that
  both the light and dark palettes are derived from.
- A week view with a real timeline, instead of the month grid reused at a
  different range.
- A bottom navigation bar for switching between month, week, day and list,
  replacing the segmented control at the top of the screen.

### Changed

- Calendar, event details, event editor, onboarding and settings all follow
  the new layout language: grouped translucent surfaces, consistent section
  headers, larger touch targets and a calmer type scale.
- The accent colour chosen in Settings and the light/dark preference continue
  to drive the whole theme; the revamp changes how they are applied, not
  whether they are respected.
- Animations honour the platform's "reduce motion" accessibility setting:
  every transition in the new design system collapses to zero duration when
  the user has asked for that.

## [0.4.1] - 2026-08-10

### Fixed

- The Android widget picker now shows what each widget actually looks like.
  The three providers declared no preview at all, so the picker fell back to
  inflating the live layout — whose list/grid has no data source outside the
  app — and drew an empty box that launchers covered with their own
  cell-footprint grid. Each widget now ships a `previewLayout` (API 31+) with
  static sample content and a rendered `previewImage` for API 24–30, both
  built from the same colours and sample month so they agree.

## [0.4.0] - 2026-08-02

### Added

- NIP-46 remote signer ("bunker") login on **both Android and Linux**. Paste a
  `bunker://` connection string and the account private key never reaches the
  device: Astraea stores only a throwaway client key that the signer
  authorizes by public key and can revoke at any time.
- On Linux the same flow doubles as a login *and* as unattended background
  signing (`astraea-service auth connect-bunker`, or Settings → Account), with
  no key material on the machine — the previously documented alternative to
  provisioning a local delegated key.
- `ConnectRemoteSigner` on the `com.lwb89dev.NostrAccount1` D-Bus interface.
- Forced sync when the app opens, on mobile and on the Linux service alike, so
  the calendar is reconciled with the relays before the user touches anything.
  Amber sessions stay manual on purpose: NIP-55 signing is an intent into
  another app, so an automatic cycle would open Amber on every launch.

### Changed

- Signing and NIP-44 crypto now route through one exhaustive switch over the
  login method, so a new identity mode cannot silently fall through to a
  wrong branch.
- Signed events returned by *any* external signer (Amber or NIP-46) are
  verified field by field against the request, not just checked for a valid
  signature. Previously this held for Amber only.
- The NIP-01 authenticity check (event id **and** Schnorr signature) lives in
  one shared helper used by every code path that reads from a relay.

### Security

- Relay responses now have a **total** memory budget, not only per-event and
  per-count caps: the two multiplied out to hundreds of megabytes a hostile
  relay could make the app hold. This matches the budget the Linux service's
  transport already enforced.
- The local Kairos Unix socket bounds its read buffer *while reading* instead
  of after the fact — a peer that never sent a newline could previously be
  buffered without limit — and adds a concurrent-connection cap plus
  per-connection backpressure so a flood of valid lines cannot spawn unbounded
  concurrent writes.
- The configured relay list is capped (16) on both the service and the mobile
  store, on read as well as write: every relay is an open socket, a publish
  fan-out target, and another operator learning the account pubkey and IP.
- Signing out now also clears the cached profile and the on-disk avatar, drops
  the live remote-signer connection, and (on Linux) closes the bunker sockets.
- Diagnostic logs no longer record the account public key, deep-link targets,
  or full avatar URLs — all of which tie a device log to a specific identity.

### Fixed

- Overlapping sync cycles are prevented: the start-up sync racing a manual tap
  could run two full pull-merge-push passes at once over the same store.
- The automatic sync is now a start-up action rather than a "calendar screen
  mounted" action, so returning to the calendar no longer re-triggers it.
- Version numbers agree again across `pubspec.yaml`, both Rust crates,
  AppStream and the RPM/Arch packaging (0.3.1 had bumped `pubspec.yaml` only).

### Removed

- The placeholder `RemoteSigner` backend that reported "not configured in this
  build" for every operation, superseded by the real implementation.

## [0.3.1] - 2026-07-28

### Added

- Local Kairos → Astraea task bridge on Android and Linux, alongside the
  existing encrypted Nostr mirror.
- Versioned Kairos hand-off contract with idempotent upserts, deletions and
  notification preferences.
- Linux per-user Unix-socket integration for task delivery, with deep-link
  fallback for desktop integrations.
- Linux service-owned reminder scheduler with freedesktop notifications.

### Fixed

- Android day, week and month widgets now refresh their cached data reliably
  and include overlapping and zero-duration events such as Kairos tasks.
- Calendar day boundaries now remain correct across daylight-saving changes.
- Kairos tasks are shown on the correct day and receive a due notification by
  default when no reminder is supplied.
- NIP-07 login on Linux no longer reports a false missing-extension error when
  nos2x injects `window.nostr` late or through its browser-extension origin.
- NIP-07 login discovery remains retryable instead of locking the page after
  a short startup timeout.

### Security

- Local Kairos payloads are size-limited, version-checked and validated before
  persistence; the Linux transport is restricted to the per-user runtime
  socket.
- NIP-07 continues to sign the one-time challenge in the browser; Astraea
  never receives or requests the private key.

## [0.1.1] - 2026-07-19

### Fixed

- Crash on launch in release builds: R8 code shrinking broke WorkManager's
  reflective startup database lookup (a transitive dependency pulled in by
  the home-screen widgets), causing every release install to crash before
  the app UI could load.

## [0.1.0] - 2026-07-19

### Added

- Offline-first month, week, day and list calendar views.
- Event creation, editing, deletion, recurrence, reminders and timezones.
- Optional NIP-44 encrypted Nostr synchronization.
- Local-key, generated-key and Amber authentication.
- Three-step onboarding with explicit relay selection.
- Suggested `nos.lol` and `relay.damus.io` relays plus custom relay support.
- Android daily, weekly and monthly home-screen widgets.
- Plain iCalendar and password-encrypted export/import.
- Profile metadata and avatar display.
- Light and dark themes.

### Security

- Authenticated NIP-01 event verification before decrypting relay data.
- Private keys stored in the platform secure store or retained by Amber.
- Secure `wss://` relay validation and explicit publication targets.
- Android backup and cleartext network traffic disabled.
- Release builds prevented from using the debug signing key.
