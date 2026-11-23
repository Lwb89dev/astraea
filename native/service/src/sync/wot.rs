//! Web of trust: who is allowed to invite this account to an event.
//!
//! Attendee invites are kind-30078 events that anyone can `p`-tag at any
//! pubkey, which makes an open inbox a spam vector (and, with a NIP-46
//! bunker, every attempt to decrypt a stranger's message is a round trip to
//! the user's signer). So an invite is only looked at when its sender is
//! inside the account's web of trust:
//!
//! * hop 0 — the account itself,
//! * hop 1 — the pubkeys the account follows,
//! * hop 2 — the pubkeys those follow,
//!
//! read from NIP-02 contact lists (kind 3). Anyone else is discarded
//! silently, before decryption.
//!
//! Relays are untrusted, so a contact list only counts when it is a valid,
//! signed kind-3 event authored by a pubkey we asked about; the newest one
//! per author wins. Both ends of the graph are bounded (see [Limits]) so a
//! followed account that lists a million pubkeys cannot make the trusted set
//! unbounded.

use std::collections::{HashMap, HashSet};
use std::time::Duration;

use futures_util::stream::{self, StreamExt};
use nostr::{Event, Filter, Kind, PublicKey};

use crate::sync::transport::{RelayTransport, TransportError};

/// How long a rebuilt graph is trusted before the next rebuild.
pub const REFRESH_AFTER_SECS: i64 = 6 * 3600;
/// A partial rebuild (some contact-list batches failed) is retried this much
/// later instead of after [REFRESH_AFTER_SECS].
pub const INCOMPLETE_RETRY_SECS: i64 = 30 * 60;

/// Authors asked about per relay request. Relays commonly cap the number of
/// authors in one filter, so the second hop is fetched in batches.
const AUTHORS_PER_REQUEST: usize = 150;
const CONCURRENT_REQUESTS: usize = 4;

/// Size bounds on the graph.
#[derive(Debug, Clone, Copy)]
pub struct Limits {
    /// Most follows read from the account's own contact list.
    pub own_follows: usize,
    /// A followed account that itself follows more than this many pubkeys is
    /// ignored for the second hop: such lists (aggregators, follow-bots) say
    /// nothing about who the account's contacts actually know. Ignored
    /// outright rather than truncated, because a truncation would keep an
    /// arbitrary subset.
    pub hop2_list: usize,
    /// Most pubkeys in the whole graph. Closer hops are added first.
    pub trusted: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            own_follows: 10_000,
            hop2_list: 2_000,
            trusted: 100_000,
        }
    }
}

#[derive(Debug, Clone)]
pub struct Graph {
    /// Every trusted pubkey and the hop it was reached at (0, 1 or 2).
    pub members: HashMap<PublicKey, u8>,
    /// False when some contact-list batch could not be fetched, so the graph
    /// may be narrower than the real one (it is never wider).
    pub complete: bool,
    /// True when [Limits::trusted] stopped the graph from growing.
    pub truncated: bool,
}

impl Graph {
    /// The "last refreshed" timestamp to persist. An incomplete graph is
    /// stamped so that it comes due again after [INCOMPLETE_RETRY_SECS].
    pub fn refreshed_stamp(&self, now_s: i64) -> i64 {
        if self.complete {
            now_s
        } else {
            now_s - REFRESH_AFTER_SECS + INCOMPLETE_RETRY_SECS
        }
    }

    /// `(pubkey hex, hop)` rows in the shape the store persists.
    pub fn rows(&self) -> Vec<(String, u8)> {
        self.members
            .iter()
            .map(|(pubkey, hop)| (pubkey.to_hex(), *hop))
            .collect()
    }
}

/// Builds the web of trust for `me` from the relays. Fails only when the
/// account's own contact list cannot be fetched at all; a failure further out
/// just yields a narrower graph flagged `complete: false`.
pub async fn build(
    transport: &dyn RelayTransport,
    me: PublicKey,
    timeout: Duration,
    limits: Limits,
) -> Result<Graph, TransportError> {
    let mut members: HashMap<PublicKey, u8> = HashMap::new();
    members.insert(me, 0);

    let own = fetch_contact_lists(transport, &[me], timeout).await?;
    let mut hop1: Vec<PublicKey> = own
        .get(&me)
        .map(|event| follows(event, limits.own_follows))
        .unwrap_or_default();
    hop1.truncate(limits.own_follows);
    let mut truncated = false;
    for pubkey in &hop1 {
        if members.len() >= limits.trusted {
            truncated = true;
            break;
        }
        members.entry(*pubkey).or_insert(1);
    }

    let batches: Vec<Vec<PublicKey>> = hop1
        .chunks(AUTHORS_PER_REQUEST)
        .map(<[PublicKey]>::to_vec)
        .collect();
    let results: Vec<Result<HashMap<PublicKey, Event>, TransportError>> = stream::iter(batches)
        .map(|batch| async move { fetch_contact_lists(transport, &batch, timeout).await })
        .buffer_unordered(CONCURRENT_REQUESTS)
        .collect()
        .await;

    let mut complete = true;
    'batches: for result in results {
        let lists = match result {
            Ok(lists) => lists,
            Err(_) => {
                complete = false;
                continue;
            }
        };
        for event in lists.values() {
            let list = follows(event, limits.hop2_list);
            if list.len() > limits.hop2_list {
                continue;
            }
            for pubkey in list {
                if members.contains_key(&pubkey) {
                    continue;
                }
                if members.len() >= limits.trusted {
                    truncated = true;
                    break 'batches;
                }
                members.insert(pubkey, 2);
            }
        }
    }

    Ok(Graph {
        members,
        complete,
        truncated,
    })
}

/// The `p`-tagged pubkeys of a contact list, de-duplicated by the caller's
/// map. Reads at most `cap + 1` so that a caller can tell "over the cap"
/// apart from "exactly at the cap" without walking a huge list.
fn follows(event: &Event, cap: usize) -> Vec<PublicKey> {
    let mut seen = HashSet::new();
    event
        .tags
        .public_keys()
        .copied()
        .filter(|pubkey| seen.insert(*pubkey))
        .take(cap.saturating_add(1))
        .collect()
}

/// Newest valid contact list per requested author. Anything a relay hands
/// back that is not a signed kind-3 event by one of `authors` is dropped.
async fn fetch_contact_lists(
    transport: &dyn RelayTransport,
    authors: &[PublicKey],
    timeout: Duration,
) -> Result<HashMap<PublicKey, Event>, TransportError> {
    let wanted: HashSet<PublicKey> = authors.iter().copied().collect();
    let budget = authors.len().saturating_mul(4).max(4);
    let filter = Filter::new()
        .kind(Kind::ContactList)
        .authors(authors.iter().copied())
        .limit(budget);
    let events = transport.fetch(filter, timeout).await?;

    let mut newest: HashMap<PublicKey, Event> = HashMap::new();
    // The `limit` above is only a hint a relay may ignore; bound the number
    // of signatures we are willing to check no matter what comes back.
    for event in events.into_iter().take(budget) {
        if event.kind != Kind::ContactList || !wanted.contains(&event.pubkey) {
            continue;
        }
        if event.verify().is_err() {
            continue;
        }
        let replace = newest
            .get(&event.pubkey)
            .is_none_or(|current| event.created_at > current.created_at);
        if replace {
            newest.insert(event.pubkey, event);
        }
    }
    Ok(newest)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    use async_trait::async_trait;
    use nostr::{EventBuilder, Keys, Tag, Timestamp};

    use crate::sync::transport::{PublishOutcome, RelayHealth};

    /// Serves a fixed set of events and, like a hostile relay, ignores the
    /// filter entirely — so the validation under test is the module's own.
    struct FakeTransport {
        events: Vec<Event>,
        calls: AtomicUsize,
        /// Calls with index >= this fail (usize::MAX = never fail).
        fail_from: usize,
    }

    impl FakeTransport {
        fn new(events: Vec<Event>) -> Self {
            Self {
                events,
                calls: AtomicUsize::new(0),
                fail_from: usize::MAX,
            }
        }
    }

    #[async_trait]
    impl RelayTransport for FakeTransport {
        async fn configure(&self, _urls: &[String]) -> Result<(), TransportError> {
            Ok(())
        }
        async fn publish(&self, _event: Event) -> Result<PublishOutcome, TransportError> {
            Ok(PublishOutcome::default())
        }
        async fn fetch(
            &self,
            _filter: Filter,
            _timeout: Duration,
        ) -> Result<Vec<Event>, TransportError> {
            let call = self.calls.fetch_add(1, Ordering::SeqCst);
            if call >= self.fail_from {
                return Err(TransportError::Failed("connection refused".into()));
            }
            Ok(self.events.clone())
        }
        async fn health(&self) -> Vec<RelayHealth> {
            Vec::new()
        }
    }

    fn contact_list(keys: &Keys, follows: &[PublicKey], at: u64) -> Event {
        EventBuilder::new(Kind::ContactList, "")
            .tags(follows.iter().map(|pubkey| Tag::public_key(*pubkey)))
            .custom_created_at(Timestamp::from(at))
            .sign_with_keys(keys)
            .expect("sign")
    }

    fn pk() -> PublicKey {
        Keys::generate().public_key()
    }

    async fn build_default(transport: &FakeTransport, me: PublicKey) -> Graph {
        build(transport, me, Duration::from_secs(1), Limits::default())
            .await
            .expect("build")
    }

    #[tokio::test]
    async fn graph_has_exactly_two_hops() {
        let (me, a, b, c) = (Keys::generate(), Keys::generate(), Keys::generate(), pk());
        let transport = FakeTransport::new(vec![
            contact_list(&me, &[a.public_key()], 10),
            contact_list(&a, &[b.public_key()], 10),
            // b follows c, but c is three hops away.
            contact_list(&b, &[c], 10),
        ]);
        let graph = build_default(&transport, me.public_key()).await;

        assert_eq!(graph.members.get(&me.public_key()), Some(&0));
        assert_eq!(graph.members.get(&a.public_key()), Some(&1));
        assert_eq!(graph.members.get(&b.public_key()), Some(&2));
        assert!(!graph.members.contains_key(&c));
        assert!(graph.complete && !graph.truncated);
    }

    #[tokio::test]
    async fn a_closer_hop_is_not_demoted_by_a_farther_one() {
        let (me, a, b) = (Keys::generate(), Keys::generate(), Keys::generate());
        let transport = FakeTransport::new(vec![
            contact_list(&me, &[a.public_key(), b.public_key()], 10),
            contact_list(&a, &[b.public_key(), me.public_key()], 10),
        ]);
        let graph = build_default(&transport, me.public_key()).await;
        assert_eq!(graph.members.get(&b.public_key()), Some(&1));
        assert_eq!(graph.members.get(&me.public_key()), Some(&0));
    }

    #[tokio::test]
    async fn contact_lists_from_unrequested_authors_are_ignored() {
        let (me, a, stranger, victim) =
            (Keys::generate(), Keys::generate(), Keys::generate(), pk());
        // The stranger is not followed by anyone, but a relay serves their
        // list anyway, hoping to get `victim` trusted.
        let transport = FakeTransport::new(vec![
            contact_list(&me, &[a.public_key()], 10),
            contact_list(&stranger, &[victim], 10),
        ]);
        let graph = build_default(&transport, me.public_key()).await;
        assert!(!graph.members.contains_key(&victim));
        assert!(!graph.members.contains_key(&stranger.public_key()));
    }

    #[tokio::test]
    async fn only_the_newest_contact_list_counts() {
        let (me, a, old, new) = (Keys::generate(), Keys::generate(), pk(), pk());
        let transport = FakeTransport::new(vec![
            contact_list(&me, &[a.public_key()], 10),
            contact_list(&a, &[new], 200),
            contact_list(&a, &[old], 100),
        ]);
        let graph = build_default(&transport, me.public_key()).await;
        assert!(graph.members.contains_key(&new));
        assert!(!graph.members.contains_key(&old));
    }

    #[tokio::test]
    async fn a_forged_contact_list_is_rejected() {
        let (me, a, victim) = (Keys::generate(), Keys::generate(), pk());
        // Signed by `a`'s key but claiming to be from `me`: swap the pubkey
        // after signing, so the id/signature no longer match.
        let mut forged = contact_list(&a, &[victim], 10);
        forged.pubkey = me.public_key();
        let transport = FakeTransport::new(vec![forged]);
        let graph = build_default(&transport, me.public_key()).await;
        assert_eq!(graph.members.len(), 1, "only the account itself is trusted");
    }

    #[tokio::test]
    async fn an_account_with_no_contact_list_trusts_only_itself() {
        let me = Keys::generate();
        let transport = FakeTransport::new(Vec::new());
        let graph = build_default(&transport, me.public_key()).await;
        assert_eq!(graph.members.len(), 1);
        assert!(graph.complete);
    }

    #[tokio::test]
    async fn oversized_second_hop_lists_are_ignored_not_truncated() {
        let (me, spammy, tidy) = (Keys::generate(), Keys::generate(), Keys::generate());
        let flood: Vec<PublicKey> = (0..6).map(|_| pk()).collect();
        let friend = pk();
        let transport = FakeTransport::new(vec![
            contact_list(&me, &[spammy.public_key(), tidy.public_key()], 10),
            contact_list(&spammy, &flood, 10),
            contact_list(&tidy, &[friend], 10),
        ]);
        let limits = Limits {
            hop2_list: 5,
            ..Limits::default()
        };
        let graph = build(&transport, me.public_key(), Duration::from_secs(1), limits)
            .await
            .expect("build");
        assert!(graph.members.contains_key(&friend));
        assert!(flood.iter().all(|p| !graph.members.contains_key(p)));
        // 6 follows is over the cap of 5; exactly 5 would still count.
    }

    #[tokio::test]
    async fn the_graph_is_capped_and_closer_hops_win() {
        let (me, a) = (Keys::generate(), Keys::generate());
        let second: Vec<PublicKey> = (0..10).map(|_| pk()).collect();
        let transport = FakeTransport::new(vec![
            contact_list(&me, &[a.public_key()], 10),
            contact_list(&a, &second, 10),
        ]);
        let limits = Limits {
            trusted: 4,
            ..Limits::default()
        };
        let graph = build(&transport, me.public_key(), Duration::from_secs(1), limits)
            .await
            .expect("build");
        assert_eq!(graph.members.len(), 4);
        assert!(graph.truncated);
        assert_eq!(graph.members.get(&a.public_key()), Some(&1));
    }

    #[tokio::test]
    async fn the_second_hop_is_fetched_in_batches() {
        let me = Keys::generate();
        let followed: Vec<PublicKey> = (0..AUTHORS_PER_REQUEST * 2 + 1).map(|_| pk()).collect();
        let transport = FakeTransport::new(vec![contact_list(&me, &followed, 10)]);
        let graph = build_default(&transport, me.public_key()).await;
        assert_eq!(graph.members.len(), followed.len() + 1);
        // one request for my own list + ceil(301 / 150) = 3 for the batches.
        assert_eq!(transport.calls.load(Ordering::SeqCst), 4);
    }

    #[tokio::test]
    async fn a_failed_own_list_fetch_is_an_error() {
        let me = Keys::generate();
        let mut transport = FakeTransport::new(Vec::new());
        transport.fail_from = 0;
        let result = build(
            &transport,
            me.public_key(),
            Duration::from_secs(1),
            Limits::default(),
        )
        .await;
        assert!(result.is_err());
    }

    #[tokio::test]
    async fn a_failed_second_hop_batch_yields_a_narrower_incomplete_graph() {
        let (me, a) = (Keys::generate(), Keys::generate());
        let mut transport = FakeTransport::new(vec![
            contact_list(&me, &[a.public_key()], 10),
            contact_list(&a, &[pk()], 10),
        ]);
        transport.fail_from = 1; // own list succeeds, the batch fails
        let graph = build(
            &transport,
            me.public_key(),
            Duration::from_secs(1),
            Limits::default(),
        )
        .await
        .expect("a hop-2 failure is not fatal");
        assert!(!graph.complete);
        assert_eq!(graph.members.len(), 2, "me + the account I follow");
        assert_eq!(
            graph.refreshed_stamp(1_000_000),
            1_000_000 - REFRESH_AFTER_SECS + INCOMPLETE_RETRY_SECS
        );
    }
}
