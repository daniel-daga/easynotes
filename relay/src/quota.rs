//! How much one note may keep, and who may shrink it.
//!
//! [ADR 0024](../../docs/decisions.md#adr-0024). The relay's log for a
//! note used to only grow. Now a member that is caught up can hand the relay a
//! **base** — one sealed update holding the whole document — with a promise
//! that it covers everything up to a sequence number. The relay drops what that
//! makes redundant, and caps what remains.
//!
//! Everything here is a pure function of a topic's bookkeeping and the bytes
//! in front of it, so that the memory store and Postgres cannot disagree about
//! any of it: each reads the topic, asks here, and writes what it is told.
//!
//! What the relay reads to do this, in full:
//!   * an envelope's kind, author and signature — only for access packages,
//!     whose signed prefix names who may compact;
//!   * a compaction request's signature, under the key that prefix names.
//!
//! It still decrypts nothing, and still learns nothing about who anybody is:
//! the owner key and the compaction key are random per note, and it saw the
//! owner key already as the author of every package.

use easynotes_core::access::{Digest, Package};
use easynotes_core::compaction::Request;
use easynotes_core::crypto::{AuthorKey, Envelope, EnvelopeKind, SIG_LEN};
use easynotes_core::ids::{MediaObjectId, NoteId};
use easynotes_core::purge;

/// What a deployment allows. The defaults are ADR 0024's starting values.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Limits {
    /// A note whose live log holds more than this many bytes refuses appends
    /// with `note_full`. Set far above what compaction leaves, so only a broken
    /// client or abuse reaches it.
    pub note_bytes: u64,
    /// Past this many compactable envelopes, an appender is asked to compact.
    pub crowded_envelopes: u64,
    /// Or past this many compactable bytes.
    pub crowded_bytes: u64,
    /// Once every note together holds this much, the relay refuses to start
    /// new notes (`relay_full`). Appends to notes it already has still go:
    /// a flood harms people creating notes, not people using them.
    pub ceiling: Option<u64>,
    /// How many tombstones the relay keeps for topics that had no owner and
    /// no registered compaction key when they were purged
    /// ([ADR 0026](../../docs/decisions.md#adr-0026)). Past it, such a purge
    /// is refused rather than written: a tombstone holds no bytes, so no
    /// ceiling above would ever stop them. `None` keeps every one.
    pub orphan_tombstones: Option<u64>,
}

/// [`Limits::orphan_tombstones`] unless a deployment says otherwise. A
/// tombstone row is a few hundred bytes with its index, so this is a few
/// hundred MiB at most, and far more than the notes of every account a
/// household relay will ever delete.
pub const DEFAULT_ORPHAN_TOMBSTONES: u64 = 1_000_000;

impl Default for Limits {
    fn default() -> Self {
        Self {
            note_bytes: 32 << 20,
            crowded_envelopes: 1024,
            crowded_bytes: 4 << 20,
            ceiling: None,
            orphan_tombstones: Some(DEFAULT_ORPHAN_TOMBSTONES),
        }
    }
}

/// The current access package, as far as the relay needs one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Current {
    pub revision: u64,
    pub digest: Digest,
    /// The compaction key the package names.
    pub compaction: [u8; 32],
}

/// One topic's bookkeeping. What both stores keep beside the log.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Topic {
    pub head: i64,
    /// Every envelope stored, and their bytes: what the cap applies to.
    pub live_envelopes: u64,
    pub live_bytes: u64,
    /// The envelopes a compaction could drop, and their bytes: what "crowded"
    /// is judged on. Kept packages are live and not loose.
    pub loose_envelopes: u64,
    pub loose_bytes: u64,
    /// The note's owner key, pinned by the first package that verifies.
    pub owner: Option<[u8; 32]>,
    pub current: Option<Current>,
    /// The compaction key the first compaction brought, for a topic with no
    /// package: a note never shared, or the account document.
    pub registered: Option<[u8; 32]>,
    /// How far the newest base reaches; 0 before the first.
    pub covers: i64,
    /// Purged ([ADR 0026](../../docs/decisions.md#adr-0026)): nothing
    /// is stored and nothing will be. Kept so a device still holding the topic
    /// cannot bring it back.
    pub gone: bool,
}

impl Topic {
    /// Whether an appender should be asked to compact.
    pub fn crowded(&self, limits: &Limits) -> bool {
        self.loose_envelopes > limits.crowded_envelopes || self.loose_bytes > limits.crowded_bytes
    }

    /// Who may compact now.
    pub fn authority(&self) -> Option<[u8; 32]> {
        self.current.map(|c| c.compaction).or(self.registered)
    }

    /// Whether purging this topic would leave an orphan tombstone: one for a
    /// topic with no owner and no registered key, which only a caller the
    /// relay lets write may ask for, and which [`Limits::orphan_tombstones`]
    /// caps. A topic the relay has never stored is one.
    pub fn orphan(&self) -> bool {
        !self.gone && self.owner.is_none() && self.registered.is_none()
    }
}

/// What to do with an append.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Classified {
    /// Whether compaction must leave it: an access package signed by the
    /// owner. Every device needs the whole chain of those to know who has
    /// access, so they are never compacted away.
    pub keep: bool,
    /// The owner key to pin, if this is the first package.
    pub owner: Option<[u8; 32]>,
    /// The package that is current once this is stored, if it changes.
    pub current: Option<Current>,
}

/// Classify an append. Anything that is not an owner-signed package is loose;
/// that includes bytes that are not an envelope at all, which only a test hands
/// the store directly.
pub fn classify(topic: &Topic, note: &str, raw: &[u8]) -> Classified {
    let loose = Classified {
        keep: false,
        owner: None,
        current: None,
    };
    let Ok(note_id) = NoteId::decode(note) else {
        return loose;
    };
    let Ok(envelope) = Envelope::decode(raw) else {
        return loose;
    };
    if envelope.kind != EnvelopeKind::Access {
        return loose;
    }
    // The first package pins the owner. A package is published only by an
    // owner device, and only once the note is shared, before anyone else has
    // its ID; a stranger cannot get in first on a topic nobody has told them.
    let owner = topic.owner.unwrap_or(envelope.author.0);
    let Ok(package) = Package::parse(raw, note_id, AuthorKey(owner)) else {
        return loose;
    };
    let newer = topic.current.is_none_or(|current| {
        package.revision > current.revision
            || (package.revision == current.revision && package.digest < current.digest)
    });
    Classified {
        keep: true,
        owner: topic.owner.is_none().then_some(owner),
        current: newer.then_some(Current {
            revision: package.revision,
            digest: package.digest,
            compaction: package.compaction.0,
        }),
    }
}

/// Recover what a log written before ADR 0024 did not record: which rows are
/// access packages, and the owner and current package they name.
///
/// Such a topic has `keep = false` on every row and no owner. Compacting it
/// would delete the package chain, and purging it would fall back to "anyone
/// with the note key". Replaying the log through [`classify`] before either
/// decision restores both, without a migration pass.
///
/// Returns the owner, the current package, and the sequence numbers to keep.
pub fn recover<'a>(
    known: &Topic,
    note: &str,
    rows: impl IntoIterator<Item = (i64, &'a [u8])>,
) -> (Option<[u8; 32]>, Option<Current>, Vec<i64>) {
    // Start from what the topic already knows, so an owner pinned by an
    // earlier append is not replaced by whichever package happens to be first.
    let mut topic = Topic {
        owner: known.owner,
        current: known.current,
        ..Topic::default()
    };
    let mut keep = Vec::new();
    for (seq, raw) in rows {
        let class = classify(&topic, note, raw);
        if class.keep {
            keep.push(seq);
        }
        if let Some(owner) = class.owner {
            topic.owner = Some(owner);
        }
        if let Some(current) = class.current {
            topic.current = Some(current);
        }
    }
    (topic.owner, topic.current, keep)
}

/// A compaction as it comes off the wire, before anything is checked.
pub struct Proposal<'a> {
    pub covers: i64,
    pub base: &'a [u8],
    /// The objects the base names: what the topic keeps of its media, the
    /// rest being doomed (ADR 0027). `None` keeps everything.
    pub media: Option<&'a [MediaObjectId]>,
    pub key: [u8; 32],
    pub signature: [u8; SIG_LEN],
}

/// Why a compaction was refused. Each is said to the device that asked, which
/// stops asking until it reconnects.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// Not this topic's compaction key.
    Unauthorised,
    /// The signature does not verify.
    BadSignature,
    /// Reaches no further than the base the relay already has, or past the head.
    Stale,
    /// Not a sealed update for this note.
    NotABase,
    /// The topic was purged.
    Gone,
    /// A purge of a topic with no owner and no registered key, from a caller
    /// with no device token, on a relay that gates writes.
    TokenRequired,
    /// A purge that would leave an orphan tombstone past
    /// [`Limits::orphan_tombstones`].
    TooManyTombstones,
}

impl Refusal {
    pub fn as_str(self) -> &'static str {
        match self {
            Refusal::Unauthorised => "not this note's compaction key",
            Refusal::BadSignature => "the signature does not verify",
            Refusal::Stale => "stale",
            Refusal::NotABase => "not a base for this note",
            Refusal::Gone => crate::protocol::GONE,
            Refusal::TokenRequired => {
                "this topic has no owner on the relay; purging it needs a device token"
            }
            Refusal::TooManyTombstones => "the relay holds as many deleted topics as it may",
        }
    }
}

/// Check a compaction. `Ok(register)` says whether to register its key, which
/// happens for the first compaction of a topic with no package.
pub fn authorise(topic: &Topic, note: &str, proposal: &Proposal<'_>) -> Result<bool, Refusal> {
    if topic.gone {
        return Err(Refusal::Gone);
    }
    let note_id = NoteId::decode(note).map_err(|_| Refusal::NotABase)?;
    let register = match topic.authority() {
        Some(key) if key == proposal.key => false,
        Some(_) => return Err(Refusal::Unauthorised),
        None => true,
    };
    let request = Request {
        covers: proposal.covers,
        base: proposal.base.to_vec(),
        media: proposal.media.map(<[MediaObjectId]>::to_vec),
        key: AuthorKey(proposal.key),
        signature: proposal.signature,
    };
    if !request.verifies(note_id) {
        return Err(Refusal::BadSignature);
    }
    if proposal.covers <= topic.covers || proposal.covers > topic.head {
        return Err(Refusal::Stale);
    }
    // An update is the only thing a base can be. A device refuses a snapshot
    // kind from the relay, and a package is not the relay's to make.
    let envelope = Envelope::decode(proposal.base).map_err(|_| Refusal::NotABase)?;
    if envelope.kind != EnvelopeKind::Update || envelope.note_id != note_id {
        return Err(Refusal::NotABase);
    }
    Ok(register)
}

/// Check a purge ([ADR 0026](../../docs/decisions.md#adr-0026)).
///
/// The authority is the one compaction already has, except that a shared
/// note's owner key outranks the compaction key its package names: every guest
/// holds the note key and so the compaction key, and a guest must not be able
/// to delete the owner's list for everyone. A topic with neither, which
/// includes one the relay has never stored, is trusted on first use, as an
/// unshared topic's compaction is, but only by a caller that may write here
/// (`may_write`: one holding a device token, or anyone on an open relay): its
/// tombstone is permanent and nobody's key is checked for it. Purging what is
/// already gone is not checked at all: it succeeds, so an interrupted deletion
/// can be run again.
pub fn authorise_purge(
    topic: &Topic,
    note: &str,
    key: [u8; 32],
    signature: [u8; SIG_LEN],
    may_write: bool,
) -> Result<(), Refusal> {
    if topic.gone {
        return Ok(());
    }
    let note_id = NoteId::decode(note).map_err(|_| Refusal::Unauthorised)?;
    let allowed = match (topic.owner, topic.registered) {
        (Some(owner), _) => key == owner,
        (None, Some(registered)) => key == registered,
        (None, None) if may_write => true,
        (None, None) => return Err(Refusal::TokenRequired),
    };
    if !allowed {
        return Err(Refusal::Unauthorised);
    }
    let request = purge::Request {
        key: AuthorKey(key),
        signature,
    };
    if !request.verifies(note_id) {
        return Err(Refusal::BadSignature);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use easynotes_core::access::{self, Body, Member, OWNER_INVITE};
    use easynotes_core::account::RecoveryPhrase;
    use easynotes_core::crypto::{DeviceIdentity, NoteKey};

    fn make_package(owner: &DeviceIdentity, note: NoteId, key: &NoteKey) -> Vec<u8> {
        let member = RecoveryPhrase::generate().root().member();
        let body = Body {
            list: vec![Member {
                member: member.id(),
                box_key: member.box_public(),
                owner: true,
                invite: OWNER_INVITE,
                name: "Owner".into(),
            }],
            ..Body::default()
        };
        access::build(owner, note, 1, None, key, &body).unwrap()
    }

    #[test]
    fn a_legacy_log_recovers_its_owner_and_packages() {
        let note = NoteId::random();
        let key = NoteKey::random();
        let owner = DeviceIdentity::generate();
        let package = make_package(&owner, note, &key);
        let rows = [
            (1_i64, package.as_slice()),
            (2_i64, b"not an envelope".as_slice()),
        ];

        let (recovered, current, keep) = recover(&Topic::default(), &note.encode(), rows);
        assert_eq!(recovered, Some(owner.public_key().0));
        assert!(current.is_some());
        assert_eq!(keep, vec![1]);

        // An owner pinned by a later append must not hide an older package
        // the legacy database recorded as loose: replaying with the known
        // owner still marks it kept.
        let known = Topic {
            owner: recovered,
            ..Topic::default()
        };
        let (recovered, _, keep) = recover(&known, &note.encode(), rows);
        assert_eq!(recovered, known.owner);
        assert_eq!(keep, vec![1]);

        let topic = Topic {
            owner: recovered,
            current,
            ..Topic::default()
        };
        let guest = purge::Request::sign(note, &easynotes_core::compaction::identity(note, &key));
        assert_eq!(
            authorise_purge(&topic, &note.encode(), guest.key.0, guest.signature, true),
            Err(Refusal::Unauthorised)
        );
        let owner = purge::Request::sign(note, &owner);
        assert_eq!(
            authorise_purge(&topic, &note.encode(), owner.key.0, owner.signature, false),
            Ok(())
        );
    }
}
