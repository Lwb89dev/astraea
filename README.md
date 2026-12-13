<p align="center">
  <img src="assets/icon/icon.png" width="128" alt="Echoes Calendar logo">
</p>

<h1 align="center">Echoes Calendar</h1>

<p align="center">
  A private, offline-first calendar with optional end-to-end encrypted sync over Nostr — part of the <strong>Echoes</strong> suite.
</p>

<p align="center">
  <img alt="Flutter" src="https://img.shields.io/badge/Flutter-stable-02569B?logo=flutter&logoColor=white">
  <img alt="Nostr" src="https://img.shields.io/badge/Nostr-NIP--44%20%C2%B7%20NIP--46-8A2BE2">
  <img alt="License" src="https://img.shields.io/badge/license-GPL--3.0--or--later-blue">
</p>

## About

Echoes Calendar (formerly *Astraea*) keeps the network optional. Events, recurrences, reminders, calendar
views, widgets, imports and exports work locally without an account. Users who
want multi-device synchronization can connect a Nostr identity and explicitly
choose the relays that will store their encrypted calendar.

Calendar contents are NIP-44 self-encrypted before publication. Relay operators
can observe protocol metadata such as the public key, IP address, timestamps and
event sizes, but cannot read event titles, descriptions, locations or reminder
details.

## The Echoes Suite

| App | Role | Repository |
| --- | --- | --- |
| **Echoes Notes** | Encrypted notes, checklists, diary & voice memos | [`Lwb89dev/echoes`](https://github.com/Lwb89dev/echoes) |
| **Echoes Calendar** | Offline-first private calendar (Formstr & NIP-52 sync) | [`Lwb89dev/astraea`](https://github.com/Lwb89dev/astraea) |
| **Echoes Tasks** | Focused task manager with calendar integration | [`Lwb89dev/kairos`](https://github.com/Lwb89dev/kairos) |
| **Echoes Gallery** | Private, offline-first photo & video gallery | [`Lwb89dev/eikon-gallery`](https://github.com/Lwb89dev/eikon-gallery) |

## Features

- **Offline-first calendar** with month, week, day and upcoming-list views.
- **Recurring events** with daily, weekly, monthly and yearly presets.
- **Local reminders** scheduled by the operating system, including recurring
  occurrences and reboot restoration on Android.
- **Optional Nostr sync** using encrypted kind `30078` parameterized-replaceable
  events and NIP-09 deletion requests, plus **bidirectional encrypted sync with
  [Calendar by Formstr](https://calendar.formstr.app/)** (`kind: 32123` private
  calendar lists, `kind: 32678` per-event encrypted events, and read-only pull
  of public NIP-52 `31922`/`31923` events).
- **Flexible identity** through an imported key, a locally generated account,
  the Amber NIP-55 external signer on Android, or a **NIP-46 remote signer
  ("bunker")** — the account private key never reaches the device at all.
- **Sync on launch**: every start reconciles with the relays before you touch
  anything.
- **Explicit relay choice** during onboarding and in Settings. `nos.lol`,
  `relay.damus.io`, and `relay.formstr.app` are suggestions, not mandatory
  infrastructure.
- **Personal relay support** as an additional backup destination.
- **Encrypted exports** using PBKDF2-HMAC-SHA256 and AES-256-GCM, alongside
  standard unencrypted iCalendar (`.ics`) import/export.
- **Import from another calendar**, like a new browser asking to bring over your
  bookmarks: copy the events from the calendars on your Android phone, or from
  any `.ics` file your old calendar app exports. Times land at the right
  instant (including `TZID` and Windows zone names), importing twice never
  duplicates, and what you edited or deleted here is never overwritten. Repeat
  rules Echoes Calendar cannot show yet are imported as a single event and reported.
- **Android home-screen widgets** for daily, weekly and monthly agendas.
- **Timezone-aware storage**: instants are stored in UTC and rendered in the
  selected or device timezone.
- **Light and dark themes**, with dark mode as the privacy-oriented default.

## How synchronization works

1. Every mutation is written to the local Hive store first.
2. When sync is enabled, the event JSON is encrypted to the user's own Nostr
   identity with NIP-44.
3. Echoes Calendar signs and publishes a kind `30078` event under a stable `d` tag.
4. Each configured relay must acknowledge the publication before the local
   version is marked as synchronized.
5. Pulls verify the NIP-01 event ID and Schnorr signature, decrypt valid events,
   then merge them using the latest `updatedAt` timestamp.
6. Deletions publish both an encrypted tombstone and a NIP-09 request so other
   devices can learn the deletion even when a relay ignores retractions.

No Echoes Calendar server, account service or analytics backend sits in this path.

## Signing without holding a key (NIP-46)

A remote signer keeps the account private key on hardware you control and
answers signing requests over a relay. Echoes Calendar stores only a throwaway client
key, which the signer authorizes by public key and can revoke at any time.

In Settings, use the "Sign in with a remote signer" field with a `bunker://`
connection string. Every reply from the signer is checked before it is trusted:
kind, author, NIP-01 event id and Schnorr signature, and — for a signed event —
that every field still matches what Echoes Calendar asked to have signed.

## Platform status

| Platform | Status | Notes |
| --- | --- | --- |
| Android | Supported | Primary audited target; Amber (NIP-55), NIP-46 bunker login, Formstr Calendar sync, and home-screen widgets available. |

## Getting started

### Requirements

- Flutter stable with Dart `3.12.2` or newer
- JDK 17
- Android SDK 36 for Android builds
- A configured device or emulator

Check the local toolchain, install locked dependencies and run Echoes Calendar:

```bash
flutter doctor
flutter pub get --enforce-lockfile
flutter run
```

### Quality checks

```bash
dart format --output=none --set-exit-if-changed lib test
bash tool/check_repository_hygiene.sh
flutter analyze
flutter test
flutter build apk --debug
```

The test suite covers NIP-44 official vectors, NIP-46 connection-string and
stored-session validation, Formstr Calendar / NIP-52 bidirectional sync,
iCalendar round trips, recurrence expansion, relay settings and the first-launch
onboarding flow.

## Project structure

```text
lib/
  models/       Calendar, account, profile and settings data
  providers/    Riverpod state and application orchestration
  screens/      Calendar, editor, onboarding and settings UI
  services/     Storage, Nostr, sync, notifications, widgets and exports
  utils/        NIP-44, Formstr/NIP-52 codec, recurrence, iCalendar and validation
android/        Android host app and native home-screen widgets
test/           Unit, crypto-vector, Formstr sync, wire-compat and widget tests
docs/           Architecture, wire contract, security audit, releases
```

## Release builds

Release builds intentionally fail unless a dedicated keystore is configured;
the project never falls back to Android's debug signing identity. See
[Releasing](docs/RELEASING.md) for the complete checklist.

Never commit `android/key.properties`, a keystore, private Nostr keys, service
credentials or local environment files. The repository ignore rules cover the
common variants, but release operators remain responsible for reviewing every
staged change.

## Documentation

- [Architecture](docs/ARCHITECTURE.md)
- [Nostr wire contract](docs/nostr-sync.md)
- [Place integration](docs/PLACE_INTEGRATION.md)
- [Echoes Tasks local handoff](docs/kairos-local.md)
- [Releasing](docs/RELEASING.md)
- [Privacy policy](PRIVACY.md)
- [Security policy](SECURITY.md)
- [Security audit](docs/SECURITY_AUDIT.md)
- [Contributing](CONTRIBUTING.md)
- [Changelog](CHANGELOG.md)

## Contributing

Bug reports and focused pull requests are welcome. Please read
[CONTRIBUTING.md](CONTRIBUTING.md) and run the full quality checks before
opening a pull request. Security vulnerabilities must follow the private
process in [SECURITY.md](SECURITY.md), not a public issue.

## Acknowledgements

Echoes Calendar is part of the Echoes suite (alongside Echoes Notes and Echoes Tasks) and is built on open protocols and
open-source projects including Flutter, Nostr, Riverpod, Hive, Amber and
`dart_nostr`.

## License

Copyright holders license Echoes Calendar under the
[GNU General Public License v3.0 or later](LICENSE).
