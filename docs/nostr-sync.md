# Nostr sync — wire contract

This document describes the Nostr synchronization wire formats used by **Echoes Calendar** (`lib/services/nostr_service.dart`, `lib/services/calendar_sync_service.dart`, and `lib/utils/formstr_calendar_codec.dart`).

**External producers & interoperability:**
- **Echoes Tasks** (sibling task manager, same account-key model) publishes `kind: 30078` `epochs:<uuid>` events in this exact shape to mirror a dated task onto the user's Echoes Calendar — see its `lib/services/astraea_calendar_mirror.dart`. It writes `id`, `title`, `description` (prefixed `"Kairos task"`), `startTimeUtc == endTimeUtc`, `timezone: "UTC"`, `isAllDay: false`, `recurrence: null`, `reminders`, `color`, `createdAt`/`updatedAt`. **Any breaking change to this JSON shape or to the `epochs:` `d`-tag convention breaks Echoes Tasks too.**
- **Calendar by Formstr** (`https://calendar.formstr.app/`) uses private NIP-44 encrypted calendar lists (`kind: 32123`) and per-event `viewKey`-encrypted events (`kind: 32678`), as well as public NIP-52 events (`kind: 31922`, `kind: 31923`). Echoes Calendar supports bidirectional private sync with Formstr (`kind: 32123` + `kind: 32678`) and read-only pull of NIP-52 events.

## Identity and encryption

- Echoes native events (`kind: 30078`) and Formstr private calendar lists (`kind: 32123`) are **self-encrypted** with NIP-44 v2 using the conversation key derived from the user's own keypair (sender = recipient = account key).
- Formstr private calendar events (`kind: 32678`) are encrypted with NIP-44 v2 using a random per-event `viewKey` (stored as an `nsec` in the user's encrypted `kind: 32123` calendar list), self-encrypted to that `viewKey`'s own public key, and signed by the user's account key.
- NIP-44 v2 is implemented in `lib/utils/nip44.dart` and validated against the official spec vectors in `test/nip44_test.dart`.

## Echoes Calendar native event (kind 30078)

| Field | Value |
| --- | --- |
| `kind` | `30078` (NIP-78 application-specific data, parameterized replaceable) |
| `tags` | exactly one `["d", "epochs:<event-uuid>"]` |
| `content` | NIP-44 v2 ciphertext of the payload JSON below |
| `created_at` | the event's `updatedAt`, in Unix seconds |

The `d`-tag prefix is the **legacy** `epochs:` (pre-rename wire compatibility). Relays cannot filter by prefix, so pulls request all of the author's `kind: 30078` events and filter client-side.

`created_at = updatedAt` is load-bearing: relays keep only the newest event per `(pubkey, kind, d)`, so replaceable-event ordering matches the last-write-wins merge key. Writers guarantee strictly increasing `updatedAt` per event id (second resolution — bump by 1 s if needed, see `lib/utils/event_timestamp.dart`).

### Payload JSON (the plaintext inside `content`)

Produced by Dart `Event.toJson()`:

```json
{
  "id": "uuid-v4",
  "title": "string",
  "description": "string",
  "startTimeUtc": "2026-07-19T09:00:00.000Z",
  "endTimeUtc": "2026-07-19T10:00:00.000Z",
  "timezone": "Europe/Rome",
  "isAllDay": false,
  "recurrence": null,
  "recurrenceEnd": null,
  "reminders": [{"minutesBefore": 10}],
  "color": "0xFF2196F3",
  "location": null,
  "synced": true,
  "nostrEventId": "hex or null",
  "syncOwnerPubkey": "hex or null",
  "deleted": false,
  "createdAt": 1752915600000,
  "updatedAt": 1752915600000
}
```

Rules:

- `startTimeUtc`/`endTimeUtc`/`recurrenceEnd`: ISO-8601 strings, UTC.
- `createdAt`/`updatedAt`: **milliseconds** since epoch as integers (readers also tolerate ISO strings — historical).
- `recurrence`: `null` | `"daily"` | `"weekly"` | `"monthly"` | `"yearly"`. Unknown values degrade to `null`, never to an error.
- `color`: Flutter ARGB literal string `0xAARRGGBB`.
- `place` (optional object, schema `lwb.place/1`): resolved coordinates. Stays inside this encrypted payload and is never copied into Nostr tags. See `docs/PLACE_INTEGRATION.md`.
- `formstrViewKey`, `formstrEventId`, `formstrCalendarId` (optional strings, omitted when `null`): linkage metadata for bidirectional Calendar by Formstr sync.
- `deleted: true` payloads are tombstones; readers keep them (LWW applies) and hide them from views.
- Unknown fields are ignored, and readers skip (never fail on) payloads that don't decrypt or parse.

## Calendar by Formstr interoperability

### Private calendar list (kind 32123)

- `tags`: `[["d", "<calendar-id>"]]`
- `content`: NIP-44 self-encrypted JSON array of tag tuples:
  - `["title", "..."]`, `["content", "..."]`, `["color", "#4285f4"]`, `["notifications", "disabled"]`
  - `["a", "32678:<authorPubkey>:<eventDTag>", "<relayUrl>", "<viewKeyNsec>"]` for each private event in the calendar.

### Private calendar event (kind 32678)

- `tags`: `[["d", "<event-d-tag>"]]`
- `content`: NIP-44 self-encrypted with the event's `viewKey` (from the `kind: 32123` list), JSON array of tag tuples:
  - `["title", "..."]`, `["description", "..."]`
  - `["start", "<unix-seconds>"]`, `["end", "<unix-seconds>"]`
  - `["image", ""]`, `["d", "<event-d-tag>"]`
  - Optional `["location", "..."]`, `["L", "rrule"]` + `["l", "<rrule>"]`

### Public NIP-52 events (kind 31922 / 31923)

Echoes Calendar pulls authored NIP-52 date-based (`31922`) and time-based (`31923`) events read-only into the local calendar. Private Echoes events are **never** published in cleartext as NIP-52.

## Merge & deletion

1. Pull `kind: 30078` (`epochs:`), `kind: 32123`, `kind: 32678`, `kind: 31922`/`31923`, and `kind: 5` (NIP-09 deletions) authored by the account key; verify NIP-01 id and Schnorr signature on every event.
2. Merge per event `id` with **last-write-wins on `updatedAt`** (strictly-after wins; ties keep local). When overlaying a newer Formstr edit onto an existing Echoes event, Echoes-only metadata (`reminders`, `timezone`, `place`) is preserved.
3. Deletions publish:
   - A `kind: 30078` tombstone (`deleted: true`) + NIP-09 (`kind: 5`) `e` tag for the previous concrete event id.
   - For Formstr-linked events, removal from the `kind: 32123` calendar list + NIP-09 (`kind: 5`) deletion for the `kind: 32678` event.
4. Push every pending local event to both `kind: 30078` and Formstr (`kind: 32678` + batched `kind: 32123` update), and backfill already-synced Echoes events that have not yet been mirrored to Formstr.

## Publication semantics

- Native `kind: 30078` sync counts an event as synced when **every configured relay** accepts it (`OK` with `true`).
- Formstr sync publishes best-effort to configured relays (including `wss://relay.formstr.app` when configured) and succeeds when at least one relay accepts the event.
- Relay URLs must be `wss://` (recommended) or `ws://`, no userinfo, no fragment, ≤ 2048 chars.
- Bounds while fetching: ignore events with `content` > 90 000 chars; stop collecting past 5 000 events per `REQ`.
