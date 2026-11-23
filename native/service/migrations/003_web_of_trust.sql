-- Web of trust for incoming attendee invites (docs/nostr-sync.md, "Who may
-- invite you").
--
-- Invites are kind-30078 events anyone can `p`-tag at any pubkey, so they are
-- only processed when the sender is inside the account's web of trust: the
-- account itself (hop 0), the pubkeys it follows (hop 1) and the pubkeys
-- those follow (hop 2), taken from NIP-02 contact lists (kind 3).
--
-- The graph is cached here so the first invite pull after a restart does not
-- have to wait for the network, and so a relay outage never silently widens
-- (or empties) who is trusted. Rows are scoped by `owner` because the
-- service supports several accounts and one account's follows must never
-- decide what another account accepts. When the graph was last rebuilt is
-- an app_settings row (key 'wot.refreshed_s.<owner>'), no schema needed.
--
-- Pure metadata derived from public events: never a secret.
CREATE TABLE wot_members (
    owner  TEXT NOT NULL,
    pubkey TEXT NOT NULL,
    hop    INTEGER NOT NULL,
    PRIMARY KEY (owner, pubkey)
) WITHOUT ROWID;
