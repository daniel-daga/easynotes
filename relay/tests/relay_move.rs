//! Moving an account to another relay from what a device holds
//! ([ADR 0040](../../docs/decisions.md#adr-0040)).
//!
//! Every test here uses two real relays. The first is shut down before anyone
//! moves, because that is the case the move exists for: the old relay is gone,
//! and the devices are all that is left. Each device then calls
//! [`NoteCore::reseed`] and connects to the second relay with the engine the
//! app runs, and a device adopted from the twelve words on the second relay
//! sees what the moved ones had.
//!
//! The notes are compacted before the move. Without that this would prove
//! nothing: an uncompacted log still holds every envelope, and resending it
//! needs no reseed.

mod support;

use easynotes_core::account::RecoveryPhrase;
use easynotes_core::attachment::store::{ImportHints, MediaStore};
use easynotes_core::crdt::account::RepeatRule;
use easynotes_core::crdt::{Colour, DefaultNoteDoc};
use easynotes_core::crypto::MasterKey;
use easynotes_core::ids::NoteId;
use easynotes_core::invite::InviteSecret;
use easynotes_core::note::{NoteCore, NoteKind, NoteSummary};
use easynotes_core::store::{MemoryKeyring, MemoryStore};
use easynotes_core::sync::invite::{self, Answer};
use easynotes_core::sync::media::Side;
use easynotes_core::sync::{
    authenticate, RelayEndpoint, SyncEngine, SyncHandle, SyncState, GONE_ACCOUNT, GONE_NOTE,
};
use easynotes_relay::{
    MediaConfig, MediaLimits, MemoryBlobs, MemoryStore as RelayLog, Relay, RelayConfig,
};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::task::JoinHandle;

type Core = NoteCore<DefaultNoteDoc, MemoryStore, MemoryKeyring>;

const PATIENCE: Duration = Duration::from_secs(15);

/// One device: a core, an engine per document, and the relay it talks to now.
struct Device {
    name: &'static str,
    core: Arc<Mutex<Core>>,
    engines: Arc<Mutex<HashMap<NoteId, SyncHandle>>>,
    /// The engines' tasks, so a disconnect can wait for them to finish: an
    /// engine still running would write its cursor over the rewound one.
    tasks: Mutex<Vec<JoinHandle<()>>>,
    endpoint: Mutex<Option<RelayEndpoint>>,
}

impl Device {
    fn blank(name: &'static str) -> Self {
        let mut core: Core = NoteCore::open(MemoryStore::new(), MemoryKeyring::new()).unwrap();
        let engines: Arc<Mutex<HashMap<NoteId, SyncHandle>>> = Arc::default();
        let sink = engines.clone();
        core.on_account_envelope(Box::new(move |id, envelope| {
            if let Some(handle) = sink.lock().unwrap().get(&id) {
                handle.publish(envelope.to_vec());
            }
        }));
        Self {
            name,
            core: Arc::new(Mutex::new(core)),
            engines,
            tasks: Mutex::default(),
            endpoint: Mutex::new(None),
        }
    }

    /// A first device, with a new account, on `relay`.
    fn first(name: &'static str, relay: &RelayEndpoint) -> (Self, RecoveryPhrase) {
        let device = Self::blank(name);
        let phrase = device.core.lock().unwrap().create_account().unwrap();
        device.core.lock().unwrap().set_profile_name(name).unwrap();
        device.connect(relay);
        (device, phrase)
    }

    /// Another device of the same person, from the twelve words, on `relay`.
    fn adopted(name: &'static str, phrase: &RecoveryPhrase, relay: &RelayEndpoint) -> Self {
        let device = Self::blank(name);
        device.core.lock().unwrap().adopt_account(phrase).unwrap();
        device.connect(relay);
        device
    }

    fn connect(&self, relay: &RelayEndpoint) {
        *self.endpoint.lock().unwrap() = Some(relay.clone());
        self.connect_everything();
    }

    /// What the app does whenever the account settles: connect what can be
    /// synced, and let go of what cannot.
    fn connect_everything(&self) {
        let Some(endpoint) = self.endpoint.lock().unwrap().clone() else {
            return;
        };
        let (mut ids, account) = {
            let core = self.core.lock().unwrap();
            (core.syncable().unwrap(), core.account_id())
        };
        ids.extend(account);
        let mut engines = self.engines.lock().unwrap();
        engines.retain(|id, handle| {
            let keep = ids.contains(id);
            if !keep {
                handle.shutdown();
            }
            keep
        });
        for id in ids {
            if engines.contains_key(&id) {
                continue;
            }
            let (engine, handle) = SyncEngine::start(self.core.clone(), id, endpoint.clone());
            self.tasks.lock().unwrap().push(tokio::spawn(engine.run()));
            engines.insert(id, handle);
        }
    }

    /// No relay any more: every engine stopped, and finished. What the device
    /// sees when its relay dies, as far as the device is concerned.
    async fn disconnect(&self) {
        *self.endpoint.lock().unwrap() = None;
        for (_, handle) in self.engines.lock().unwrap().drain() {
            handle.shutdown();
        }
        let tasks: Vec<_> = self.tasks.lock().unwrap().drain(..).collect();
        for task in tasks {
            tokio::time::timeout(PATIENCE, task)
                .await
                .expect("an engine finishes once it is shut down")
                .unwrap();
        }
    }

    /// The move: let go of the old relay, reseed, and connect to the new one.
    async fn move_to(&self, relay: &RelayEndpoint) {
        self.disconnect().await;
        let report = self.core.lock().unwrap().reseed().unwrap();
        assert!(report.account, "{} has an account to move", self.name);
        assert!(report.too_large.is_empty());
        self.connect(relay);
    }

    fn create_note(&self, kind: NoteKind) -> NoteId {
        let id = self.core.lock().unwrap().create_note(kind).unwrap();
        self.connect_everything();
        id
    }

    fn add_item(&self, note: NoteId, text: &str) {
        let (_, envelope) = self.core.lock().unwrap().add_item(note, text).unwrap();
        self.publish(note, envelope);
    }

    fn set_title(&self, note: NoteId, title: &str) {
        let envelope = self.core.lock().unwrap().set_title(note, title).unwrap();
        self.publish(note, envelope);
    }

    /// Offline, there is no engine, and the envelope waits in the log as
    /// every unsent edit does.
    fn publish(&self, note: NoteId, envelope: Vec<u8>) {
        if let Some(handle) = self.engines.lock().unwrap().get(&note) {
            handle.publish(envelope);
        }
    }

    fn settle(&self, note: NoteId) {
        if let Some(handle) = self.engines.lock().unwrap().get(&note) {
            handle.settle();
        }
    }

    /// Drop every envelope the relay acknowledged, as a device that has synced
    /// for a while has. Returns how many went.
    fn compact(&self, note: NoteId) -> usize {
        self.core.lock().unwrap().compact(note).unwrap()
    }

    fn summary(&self, note: NoteId) -> Option<NoteSummary> {
        self.core
            .lock()
            .unwrap()
            .notes()
            .unwrap()
            .into_iter()
            .find(|s| s.id == note)
    }

    /// What the app shows when the note is opened. `open_note` rather than
    /// `view`: a note whose envelopes arrived before its key is not open yet,
    /// and opening it is what reads them.
    fn texts(&self, note: NoteId) -> Vec<String> {
        match self.core.lock().unwrap().open_note(note) {
            Ok(view) => view.items.iter().map(|i| i.text.clone()).collect(),
            Err(_) => Vec::new(),
        }
    }

    fn sorted_texts(&self, note: NoteId) -> Vec<String> {
        let mut texts = self.texts(note);
        texts.sort();
        texts
    }

    fn title(&self, note: NoteId) -> Option<String> {
        self.core
            .lock()
            .unwrap()
            .open_note(note)
            .ok()
            .map(|v| v.title)
    }

    fn deleted(&self, note: NoteId) -> bool {
        self.core.lock().unwrap().is_deleted_note(note)
    }

    async fn wait_until_synced(&self) {
        self.wait_until("every document synced", || {
            let engines = self.engines.lock().unwrap();
            !engines.is_empty()
                && engines.values().all(|handle| {
                    let status = handle.status();
                    status.state == SyncState::Synced && status.pending == 0
                })
        })
        .await;
    }

    /// The reason the engine for `id` gave for stopping, if it has.
    fn last_error(&self, id: NoteId) -> Option<String> {
        self.engines
            .lock()
            .unwrap()
            .get(&id)
            .and_then(|handle| handle.status().last_error)
    }

    fn account(&self) -> NoteId {
        self.core.lock().unwrap().account_id().unwrap()
    }

    /// Delete the copy on the relay this device left, as the app does
    /// (ADR 0040 §6), with `store` as its media store.
    async fn clear_old_relay(
        &self,
        old: &RelayEndpoint,
        store: &MediaStore,
    ) -> easynotes_core::Result<u32> {
        let new = self.endpoint.lock().unwrap().clone().unwrap();
        let plan = self.core.lock().unwrap().old_relay_plan().unwrap();
        let old_token = authenticate(&old.http_base, None, &self.core).await?;
        let new_token = authenticate(&new.http_base, None, &self.core).await?;
        easynotes_core::sync::purge::clear_old_relay(
            Side {
                http_base: &old.http_base,
                token: &old_token,
            },
            Side {
                http_base: &new.http_base,
                token: &new_token,
            },
            store,
            &plan,
        )
        .await
    }

    async fn wait_until(&self, what: &str, mut ready: impl FnMut() -> bool) {
        let deadline = tokio::time::Instant::now() + PATIENCE;
        while tokio::time::Instant::now() < deadline {
            self.connect_everything();
            if ready() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        panic!("{} never reached {what}", self.name);
    }
}

async fn relay() -> (Relay, RelayEndpoint) {
    let relay = Relay::serve(Arc::new(RelayLog::new()), "127.0.0.1:0".parse().unwrap())
        .await
        .unwrap();
    let endpoint = RelayEndpoint::parse(&relay.http_base()).unwrap();
    (relay, endpoint)
}

/// A relay that keeps attachments, in `blobs`.
async fn media_relay(blobs: &Arc<MemoryBlobs>) -> (Relay, RelayEndpoint) {
    let relay = Relay::serve_with(
        Arc::new(RelayLog::new()),
        "127.0.0.1:0".parse().unwrap(),
        RelayConfig {
            media: MediaConfig {
                blobs: Some(blobs.clone() as Arc<dyn easynotes_relay::Blobs>),
                limits: MediaLimits::default(),
            },
            ..RelayConfig::default()
        },
    )
    .await
    .unwrap();
    let endpoint = RelayEndpoint::parse(&relay.http_base()).unwrap();
    (relay, endpoint)
}

fn media_store() -> (MediaStore, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let store = MediaStore::open(dir.path(), MasterKey::random()).unwrap();
    (store, dir)
}

/// The relay is gone; take it down so nothing can quietly still reach it.
async fn gone(relay: Relay) {
    relay.shutdown(Duration::from_millis(200)).await;
}

/// The whole account, from one device, after the old relay is gone: notes,
/// their contents, and everything this person did to them.
#[tokio::test]
async fn one_device_brings_the_whole_account_to_an_empty_relay() {
    let (old, a_relay) = relay().await;
    let (_new, b_relay) = relay().await;

    let (a, phrase) = Device::first("A", &a_relay);
    let list = a.create_note(NoteKind::Checklist);
    a.set_title(list, "Groceries");
    a.add_item(list, "milk");
    a.add_item(list, "bread");
    let text = a.create_note(NoteKind::Text);
    a.set_title(text, "Ideas");
    let binned = a.create_note(NoteKind::Checklist);
    a.set_title(binned, "Old");
    {
        let mut core = a.core.lock().unwrap();
        core.set_colour(list, Some(Colour::Teal)).unwrap();
        core.set_pinned(list, true).unwrap();
        core.add_tag(list, "shopping").unwrap();
        core.set_trashed(binned, true).unwrap();
        core.create_reminder(
            list,
            1_800_000_000_000,
            RepeatRule::Weekly,
            "Europe/Vienna".into(),
        )
        .unwrap();
    }
    a.wait_until_synced().await;
    assert!(
        a.compact(list) > 0,
        "the list's acknowledged log was dropped"
    );
    gone(old).await;

    a.move_to(&b_relay).await;
    a.wait_until_synced().await;

    let b = Device::adopted("B", &phrase, &b_relay);
    b.wait_until("the account as A left it", || {
        let Some(summary) = b.summary(list) else {
            return false;
        };
        b.texts(list) == ["milk", "bread"]
            && b.title(list).as_deref() == Some("Groceries")
            && b.title(text).as_deref() == Some("Ideas")
            && b.summary(binned).is_some_and(|s| s.placement.trashed)
            && summary.placement.colour == Some(Colour::Teal)
            && summary.placement.pinned
            && summary.labels.iter().any(|(_, name)| name == "shopping")
            && b.core.lock().unwrap().reminders_on(list).len() == 1
    })
    .await;
}

/// A move that is interrupted is finished by doing it again. Nothing appears
/// twice.
#[tokio::test]
async fn reseeding_twice_changes_nothing() {
    let (old, a_relay) = relay().await;
    let (_new, b_relay) = relay().await;

    let (a, phrase) = Device::first("A", &a_relay);
    let list = a.create_note(NoteKind::Checklist);
    a.add_item(list, "milk");
    a.wait_until_synced().await;
    a.compact(list);
    gone(old).await;

    a.move_to(&b_relay).await;
    a.move_to(&b_relay).await;
    a.wait_until_synced().await;

    let b = Device::adopted("B", &phrase, &b_relay);
    b.wait_until("one milk", || b.texts(list) == ["milk"]).await;
    b.wait_until_synced().await;
    assert_eq!(b.texts(list), ["milk"]);
    assert_eq!(a.texts(list), ["milk"]);
}

/// Two devices that each hold an edit the other never saw move one after the
/// other. Both edits arrive; neither note nor item appears twice.
#[tokio::test]
async fn two_devices_move_independently_and_converge() {
    let (old, a_relay) = relay().await;
    let (_new, b_relay) = relay().await;

    let (a, phrase) = Device::first("A", &a_relay);
    let list = a.create_note(NoteKind::Checklist);
    a.add_item(list, "milk");
    a.wait_until_synced().await;
    let b = Device::adopted("B", &phrase, &a_relay);
    b.wait_until("A's list", || b.texts(list) == ["milk"]).await;
    b.wait_until_synced().await;
    a.compact(list);
    b.compact(list);

    // The relay dies, and each phone carries on alone.
    gone(old).await;
    a.disconnect().await;
    b.disconnect().await;
    a.add_item(list, "eggs");
    b.add_item(list, "flour");
    let only_on_b = b.create_note(NoteKind::Text);
    b.set_title(only_on_b, "Made offline on B");

    a.move_to(&b_relay).await;
    a.wait_until_synced().await;
    b.move_to(&b_relay).await;

    let all = ["eggs", "flour", "milk"];
    for device in [&a, &b] {
        device
            .wait_until("both phones' edits, each once", || {
                device.sorted_texts(list) == all
                    && device.title(only_on_b).as_deref() == Some("Made offline on B")
            })
            .await;
    }

    let c = Device::adopted("C", &phrase, &b_relay);
    c.wait_until("the merged account", || {
        c.sorted_texts(list) == all && c.title(only_on_b).as_deref() == Some("Made offline on B")
    })
    .await;
}

/// Three phones, one of them offline for "days". Each moves when it gets to
/// it. Every edit survives, a deletion on the new relay holds against a phone
/// that still had the note, and a deletion made offline arrives with the
/// phone that made it.
#[tokio::test]
async fn three_devices_move_one_after_another() {
    let (old, a_relay) = relay().await;
    let (_new, b_relay) = relay().await;

    let (x, phrase) = Device::first("X", &a_relay);
    let kept = x.create_note(NoteKind::Checklist);
    x.add_item(kept, "milk");
    let deleted_on_new = x.create_note(NoteKind::Checklist);
    x.add_item(deleted_on_new, "old plan");
    let deleted_offline = x.create_note(NoteKind::Checklist);
    x.add_item(deleted_offline, "scrap");
    x.wait_until_synced().await;

    let y = Device::adopted("Y", &phrase, &a_relay);
    let z = Device::adopted("Z", &phrase, &a_relay);
    for device in [&y, &z] {
        device
            .wait_until("X's notes", || {
                device.texts(kept) == ["milk"]
                    && device.texts(deleted_on_new) == ["old plan"]
                    && device.texts(deleted_offline) == ["scrap"]
            })
            .await;
        device.wait_until_synced().await;
    }
    for device in [&x, &y, &z] {
        device.compact(kept);
    }

    gone(old).await;
    for device in [&x, &y, &z] {
        device.disconnect().await;
    }

    // X moves first and deletes a note on the new relay.
    x.move_to(&b_relay).await;
    x.wait_until_synced().await;
    x.core.lock().unwrap().forget_note(deleted_on_new).unwrap();
    x.connect_everything();
    x.wait_until_synced().await;

    // Z is offline the whole time: it edits a list, edits the note X has
    // since deleted, and deletes one of its own.
    z.add_item(kept, "eggs");
    z.add_item(deleted_on_new, "revived?");
    z.core.lock().unwrap().forget_note(deleted_offline).unwrap();

    // Y moves next, then Z, last.
    y.move_to(&b_relay).await;
    y.wait_until_synced().await;
    z.move_to(&b_relay).await;

    for device in [&x, &y, &z] {
        device
            .wait_until("every edit, and both deletions", || {
                device.sorted_texts(kept) == ["eggs", "milk"]
                    && device.deleted(deleted_on_new)
                    && device.deleted(deleted_offline)
            })
            .await;
    }
    let late = Device::adopted("late", &phrase, &b_relay);
    late.wait_until("the account as the three left it", || {
        late.sorted_texts(kept) == ["eggs", "milk"]
            && late.deleted(deleted_on_new)
            && late.deleted(deleted_offline)
    })
    .await;
    assert!(late.summary(deleted_on_new).is_none());
}

/// A shared note keeps its ID, key and members (ADR 0040 §3). The guest's
/// second phone, restored from the words on the new relay, can open the note
/// the guest joined: its key comes in the owner's package, which the guest's
/// moved phone sent again.
#[tokio::test]
async fn a_shared_note_moves_and_stays_shared() {
    let (old, a_relay) = relay().await;
    let (_new, b_relay) = relay().await;

    let (owner, _) = Device::first("owner", &a_relay);
    let (guest, guest_phrase) = Device::first("guest", &a_relay);
    let note = owner.create_note(NoteKind::Checklist);
    owner.set_title(note, "Shared");
    owner.add_item(note, "milk");
    owner.wait_until_synced().await;
    let_in(&owner, &guest, note, &a_relay).await;
    guest
        .wait_until("the shared list", || guest.texts(note) == ["milk"])
        .await;
    guest.wait_until_synced().await;
    owner.wait_until_synced().await;
    guest.compact(note);
    owner.compact(note);
    gone(old).await;

    // The guest moves first: the owner's topic starts with what the guest
    // sends.
    guest.move_to(&b_relay).await;
    guest.wait_until_synced().await;
    guest.add_item(note, "from the guest");
    guest.wait_until_synced().await;

    let second = Device::adopted("guest's second phone", &guest_phrase, &b_relay);
    second
        .wait_until("the joined note, opened with the resent package", || {
            second.sorted_texts(note) == ["from the guest", "milk"]
        })
        .await;

    // Then the owner, who finds the guest's edit and is still the owner.
    owner.move_to(&b_relay).await;
    owner
        .wait_until("the guest's edit, on the same shared note", || {
            owner.sorted_texts(note) == ["from the guest", "milk"]
        })
        .await;
    owner.add_item(note, "from the owner");
    owner.settle(note);
    for device in [&guest, &second] {
        device
            .wait_until("the owner's edit after both moved", || {
                device.sorted_texts(note) == ["from the guest", "from the owner", "milk"]
            })
            .await;
    }
    assert!(owner
        .summary(note)
        .is_some_and(|s| s.collaborators.iter().any(|c| c.name == "guest")));
}

/// Deleting the copy on the old relay (ADR 0040 §6) takes what this person
/// alone had there and nothing else. The new relay and the device are as they
/// were; a phone that has not moved keeps its notes and is told, in words
/// that do not send it to delete them; and a list shared with someone who has
/// not moved stays where that person reads it.
#[tokio::test]
async fn the_old_relay_forgets_only_what_this_person_alone_had() {
    let (_old, a_relay) = relay().await;
    let (_new, b_relay) = relay().await;

    let (x, phrase) = Device::first("X", &a_relay);
    let private = x.create_note(NoteKind::Checklist);
    x.add_item(private, "milk");
    let shared = x.create_note(NoteKind::Checklist);
    x.add_item(shared, "for both");
    x.wait_until_synced().await;
    let (guest, guest_phrase) = Device::first("guest", &a_relay);
    let_in(&x, &guest, shared, &a_relay).await;
    guest
        .wait_until("the shared list", || guest.texts(shared) == ["for both"])
        .await;
    let y = Device::adopted("Y", &phrase, &a_relay);
    y.wait_until("both lists", || {
        y.texts(private) == ["milk"] && y.texts(shared) == ["for both"]
    })
    .await;
    y.wait_until_synced().await;
    x.wait_until_synced().await;
    x.compact(private);

    // X moves while the old relay is still up, and deletes what it had there.
    x.move_to(&b_relay).await;
    x.wait_until_synced().await;
    let plan = x.core.lock().unwrap().old_relay_plan().unwrap();
    assert!(plan.waiting.is_empty());
    assert_eq!(plan.shared, [shared]);
    let purged: Vec<_> = plan.purge.iter().map(|t| t.note).collect();
    assert_eq!(
        purged,
        [private, x.account()],
        "the account document goes last"
    );
    let (store, _dir) = media_store();
    assert_eq!(x.clear_old_relay(&a_relay, &store).await.unwrap(), 0);
    // Again, as after an interruption: purging is idempotent.
    x.clear_old_relay(&a_relay, &store).await.unwrap();

    // Y, still on the old relay, is told and keeps what it has.
    let account = y.account();
    y.wait_until("the old relay to say both are gone", || {
        y.last_error(account).as_deref() == Some(GONE_ACCOUNT)
            && y.last_error(private).as_deref() == Some(GONE_NOTE)
    })
    .await;
    assert!(
        GONE_ACCOUNT.contains("moved"),
        "a moved account is not called deleted"
    );
    assert_eq!(y.texts(private), ["milk"]);
    assert_eq!(y.last_error(shared), None, "the shared list is still there");

    // The guest, who has not moved, still reads and writes the shared list
    // there, and a phone of theirs restored there finds it.
    guest.add_item(shared, "from the guest");
    guest.wait_until_synced().await;
    let guest_second = Device::adopted("guest's second phone", &guest_phrase, &a_relay);
    guest_second
        .wait_until("the shared list on the old relay", || {
            guest_second.sorted_texts(shared) == ["for both", "from the guest"]
        })
        .await;

    // Nothing changed on X or on the new relay.
    assert_eq!(x.texts(private), ["milk"]);
    let w = Device::adopted("W", &phrase, &b_relay);
    w.wait_until("the account on the new relay", || {
        w.texts(private) == ["milk"] && w.texts(shared) == ["for both"]
    })
    .await;

    // Y moves after all, and loses nothing.
    y.move_to(&b_relay).await;
    y.add_item(private, "from Y");
    y.wait_until_synced().await;
    x.wait_until("Y's edit on the new relay", || {
        x.sorted_texts(private) == ["from Y", "milk"]
    })
    .await;
}

/// While the new relay has not acknowledged everything, nothing is deleted
/// from the old one.
#[tokio::test]
async fn nothing_goes_from_the_old_relay_before_the_new_one_has_it() {
    let (_old, a_relay) = relay().await;
    let (_new, b_relay) = relay().await;

    let (x, phrase) = Device::first("X", &a_relay);
    let list = x.create_note(NoteKind::Checklist);
    x.add_item(list, "milk");
    x.wait_until_synced().await;
    let y = Device::adopted("Y", &phrase, &a_relay);
    y.wait_until("the list", || y.texts(list) == ["milk"]).await;
    y.wait_until_synced().await;

    // Reseeded for the new relay, which has not been reached yet.
    x.disconnect().await;
    x.core.lock().unwrap().reseed().unwrap();
    *x.endpoint.lock().unwrap() = Some(b_relay.clone());
    let plan = x.core.lock().unwrap().old_relay_plan().unwrap();
    assert!(plan.waiting.contains(&list) && plan.waiting.contains(&x.account()));
    let (store, _dir) = media_store();
    assert!(x.clear_old_relay(&a_relay, &store).await.is_err());

    // The old relay still has it all.
    let z = Device::adopted("Z", &phrase, &a_relay);
    z.wait_until("the list on the old relay", || z.texts(list) == ["milk"])
        .await;
    y.add_item(list, "eggs");
    y.wait_until_synced().await;
    assert_eq!(y.last_error(list), None);
}

/// An attachment the new relay does not have, and this device never
/// downloaded, is copied across through this device before the old relay
/// forgets it.
#[tokio::test]
async fn an_attachment_only_the_old_relay_has_is_copied_before_it_goes() {
    let old_blobs = Arc::new(MemoryBlobs::default());
    let new_blobs = Arc::new(MemoryBlobs::default());
    let (_old, a_relay) = media_relay(&old_blobs).await;
    let (_new, b_relay) = media_relay(&new_blobs).await;

    let (x, phrase) = Device::first("X", &a_relay);
    let note = x.create_note(NoteKind::Text);
    x.wait_until_synced().await;
    let (x_store, _x_dir) = media_store();
    // A PNG header that says 400 × 300, and enough after it to need chunks.
    let mut photo = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
    photo.extend_from_slice(&400u32.to_be_bytes());
    photo.extend_from_slice(&300u32.to_be_bytes());
    photo.extend((0..300_000u32).map(|i| (i * 13 % 251) as u8));
    let staged = x_store
        .import(
            note,
            "market.png",
            &photo[..],
            photo.len() as u64,
            None,
            ImportHints::default(),
        )
        .unwrap();
    let token = authenticate(&a_relay.http_base, None, &x.core)
        .await
        .unwrap();
    easynotes_core::sync::media::upload_media(
        &a_relay.http_base,
        &token,
        &x_store,
        note,
        &staged.media,
    )
    .await
    .unwrap();
    let envelope = x
        .core
        .lock()
        .unwrap()
        .add_attachment(note, staged.id, staged.media.clone())
        .unwrap();
    x.publish(note, envelope);
    x.wait_until_synced().await;
    assert_eq!(old_blobs.all_bytes().len(), 1);

    // Y has the descriptor and not the bytes, and moves.
    let y = Device::adopted("Y", &phrase, &a_relay);
    y.wait_until("the attachment's descriptor", || {
        y.core
            .lock()
            .unwrap()
            .open_note(note)
            .is_ok_and(|v| v.attachments.len() == 1)
    })
    .await;
    y.wait_until_synced().await;
    y.move_to(&b_relay).await;
    y.wait_until_synced().await;
    assert!(new_blobs.all_bytes().is_empty());

    let (y_store, _y_dir) = media_store();
    assert_eq!(y.clear_old_relay(&a_relay, &y_store).await.unwrap(), 1);
    assert!(old_blobs.all_bytes().is_empty(), "the old relay forgot it");
    assert_eq!(new_blobs.all_bytes().len(), 1, "the new relay has it");

    // And a phone restored on the new relay can read it.
    let w = Device::adopted("W", &phrase, &b_relay);
    w.wait_until_synced().await;
    let (w_store, _w_dir) = media_store();
    let token = authenticate(&b_relay.http_base, None, &w.core)
        .await
        .unwrap();
    easynotes_core::sync::media::download_into(
        &b_relay.http_base,
        &token,
        &w_store,
        note,
        &staged.media.original,
    )
    .await
    .unwrap();
    assert_eq!(
        w_store
            .read(
                note,
                staged.id,
                &staged.media,
                easynotes_core::attachment::Variant::Original
            )
            .unwrap(),
        photo
    );
}

/// The owner moves and a guest stays (ADR 0040 §3): the guest keeps syncing
/// with the old relay as before, and the two copies go their own ways from
/// the move on. Nothing written on one relay reaches the other.
#[tokio::test]
async fn a_member_who_stays_on_the_old_relay_is_unaffected() {
    let (_old, a_relay) = relay().await;
    let (_new, b_relay) = relay().await;

    let (owner, _) = Device::first("owner", &a_relay);
    let (guest, guest_phrase) = Device::first("guest", &a_relay);
    let note = owner.create_note(NoteKind::Checklist);
    owner.add_item(note, "milk");
    owner.wait_until_synced().await;
    let_in(&owner, &guest, note, &a_relay).await;
    guest
        .wait_until("the shared list", || guest.texts(note) == ["milk"])
        .await;
    owner.wait_until_synced().await;
    owner.compact(note);

    owner.move_to(&b_relay).await;
    owner.wait_until_synced().await;
    owner.add_item(note, "on the new relay");
    owner.wait_until_synced().await;

    guest.add_item(note, "on the old relay");
    guest.wait_until_synced().await;
    assert_eq!(guest.last_error(note), None);
    // A second phone of the guest's on the old relay reads it there, as
    // before the owner left.
    let guest_phone = Device::adopted("guest's other phone", &guest_phrase, &a_relay);
    guest_phone
        .wait_until("the guest's edit on the old relay", || {
            guest_phone.sorted_texts(note) == ["milk", "on the old relay"]
        })
        .await;
    guest_phone.wait_until_synced().await;

    assert_eq!(owner.sorted_texts(note), ["milk", "on the new relay"]);
    assert_eq!(guest.sorted_texts(note), ["milk", "on the old relay"]);
    assert_eq!(guest_phone.sorted_texts(note), ["milk", "on the old relay"]);
}

/// Removing someone on the new relay works as it did on the old one
/// (ADR 0040 §3): the key rotates, the removed person loses the note, and
/// whoever stays reads what follows.
#[tokio::test]
async fn a_removal_on_the_new_relay_rotates_the_key() {
    let (old, a_relay) = relay().await;
    let (_new, b_relay) = relay().await;

    let (owner, _) = Device::first("owner", &a_relay);
    let (anna, _) = Device::first("anna", &a_relay);
    let (ben, _) = Device::first("ben", &a_relay);
    let note = owner.create_note(NoteKind::Checklist);
    owner.set_title(note, "Groceries");
    owner.wait_until_synced().await;
    let_in(&owner, &anna, note, &a_relay).await;
    let_in(&owner, &ben, note, &a_relay).await;
    for device in [&owner, &anna, &ben] {
        device
            .wait_until("the title", || {
                device.title(note).as_deref() == Some("Groceries")
            })
            .await;
        device.wait_until_synced().await;
    }
    gone(old).await;

    for device in [&owner, &anna, &ben] {
        device.move_to(&b_relay).await;
        device.wait_until_synced().await;
    }

    let anna_member = anna.core.lock().unwrap().member().unwrap().id().encode();
    {
        let mut core = owner.core.lock().unwrap();
        let people = core.people(note).unwrap();
        let row = people
            .people
            .iter()
            .find(|p| p.member == anna_member)
            .expect("anna is still a member on the new relay");
        let (member, invite) = (row.member.clone(), row.invite.clone());
        core.remove_person(note, &member, &invite).unwrap();
    }
    owner.settle(note);
    owner
        .wait_until("the removal made", || {
            !owner.core.lock().unwrap().holds_back(note).unwrap()
        })
        .await;
    owner.set_title(note, "Groceries, just us");

    anna.wait_until("the note gone", || {
        !anna
            .core
            .lock()
            .unwrap()
            .syncable()
            .unwrap()
            .contains(&note)
    })
    .await;
    assert_eq!(
        anna.core.lock().unwrap().take_removals(),
        vec![(note, "Groceries".to_string())]
    );
    ben.wait_until("the new title", || {
        ben.title(note).as_deref() == Some("Groceries, just us")
    })
    .await;
}

/// A shared note's attachments are the same objects on the new relay
/// (ADR 0040 §3, §4): their chunks are bound to the note's ID, which does not
/// change, so the owner's bytes go up as they are and a guest who moved reads
/// them there.
#[tokio::test]
async fn the_attachments_of_a_shared_note_move_unchanged() {
    let old_blobs = Arc::new(MemoryBlobs::default());
    let new_blobs = Arc::new(MemoryBlobs::default());
    let (old, a_relay) = media_relay(&old_blobs).await;
    let (_new, b_relay) = media_relay(&new_blobs).await;

    let (owner, _) = Device::first("owner", &a_relay);
    let (guest, _) = Device::first("guest", &a_relay);
    let note = owner.create_note(NoteKind::Text);
    owner.wait_until_synced().await;
    let_in(&owner, &guest, note, &a_relay).await;
    let (owner_store, _owner_dir) = media_store();
    let photo = png(400, 300, 200_000);
    let staged = owner_store
        .import(
            note,
            "market.png",
            &photo[..],
            photo.len() as u64,
            None,
            ImportHints::default(),
        )
        .unwrap();
    upload(&owner, &a_relay, &owner_store, note, &staged.media).await;
    let envelope = owner
        .core
        .lock()
        .unwrap()
        .add_attachment(note, staged.id, staged.media.clone())
        .unwrap();
    owner.publish(note, envelope);
    owner.wait_until_synced().await;
    guest
        .wait_until("the attachment's descriptor", || {
            attachments(&guest, note) == [staged.media.clone()]
        })
        .await;
    guest.wait_until_synced().await;
    gone(old).await;

    // The owner moves, and its transfer queue sends the bytes it holds up
    // again, as they are.
    owner.move_to(&b_relay).await;
    owner.wait_until_synced().await;
    upload(&owner, &b_relay, &owner_store, note, &staged.media).await;
    assert_eq!(new_blobs.all_bytes(), old_blobs.all_bytes());

    // The guest moves, finds the same descriptor, and reads the bytes on the
    // new relay.
    guest.move_to(&b_relay).await;
    guest.wait_until_synced().await;
    assert_eq!(
        attachments(&guest, note),
        std::slice::from_ref(&staged.media)
    );
    let (guest_store, _guest_dir) = media_store();
    let token = authenticate(&b_relay.http_base, None, &guest.core)
        .await
        .unwrap();
    easynotes_core::sync::media::download_into(
        &b_relay.http_base,
        &token,
        &guest_store,
        note,
        &staged.media.original,
    )
    .await
    .unwrap();
    assert_eq!(
        guest_store
            .read(
                note,
                staged.id,
                &staged.media,
                easynotes_core::attachment::Variant::Original
            )
            .unwrap(),
        photo
    );
}

/// A guest's backup file brings back a note someone else shared with them
/// (ADR 0041 §3), after the relay is gone: the package in the file carries
/// the key, sealed to the guest's box key, so a new phone restored from the
/// guest's twelve words opens it with no relay. On the relay the owner moved
/// to, it is a member: what it writes reaches the owner.
#[tokio::test]
async fn a_guests_backup_restores_the_joined_note_with_its_key() {
    let (old, a_relay) = relay().await;
    let (_new, b_relay) = relay().await;

    let (owner, _) = Device::first("owner", &a_relay);
    let (guest, phrase) = Device::first("guest", &a_relay);
    let note = owner.create_note(NoteKind::Checklist);
    owner.set_title(note, "Shared");
    owner.add_item(note, "milk");
    owner.wait_until_synced().await;
    let_in(&owner, &guest, note, &a_relay).await;
    guest
        .wait_until("the shared list", || guest.texts(note) == ["milk"])
        .await;
    guest.wait_until_synced().await;
    owner.wait_until_synced().await;
    guest.compact(note);
    owner.compact(note);

    let (file, report) = guest
        .core
        .lock()
        .unwrap()
        .write_backup(Vec::new(), &mut |_, _| Ok(None))
        .unwrap();
    assert_eq!(report.notes, 1);
    gone(old).await;

    let phone = Device::blank("guest's new phone");
    phone.core.lock().unwrap().adopt_account(&phrase).unwrap();
    let restored = phone
        .core
        .lock()
        .unwrap()
        .restore_backup(std::io::Cursor::new(&file), &mut |_, _, _| Ok(()))
        .unwrap();
    assert_eq!(restored.notes, 1);
    assert!(phone.core.lock().unwrap().can_open(note));
    assert_eq!(phone.texts(note), ["milk"]);
    assert_eq!(phone.title(note).as_deref(), Some("Shared"));

    owner.move_to(&b_relay).await;
    owner.wait_until_synced().await;
    phone.connect(&b_relay);
    phone.wait_until_synced().await;
    phone.add_item(note, "from the restored phone");
    phone.settle(note);
    owner
        .wait_until("the restored phone's edit", || {
            owner.sorted_texts(note) == ["from the restored phone", "milk"]
        })
        .await;
    owner.add_item(note, "from the owner");
    owner.settle(note);
    phone
        .wait_until("the owner's edit", || {
            phone.sorted_texts(note) == ["from the owner", "from the restored phone", "milk"]
        })
        .await;
}

/// A PNG header that says `width` × `height`, and `len` bytes after it.
fn png(width: u32, height: u32, len: u32) -> Vec<u8> {
    let mut photo = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
    photo.extend_from_slice(&width.to_be_bytes());
    photo.extend_from_slice(&height.to_be_bytes());
    photo.extend((0..len).map(|i| (i * 13 % 251) as u8));
    photo
}

/// The attachments `device` sees on `note`.
fn attachments(device: &Device, note: NoteId) -> Vec<easynotes_core::attachment::Media> {
    device
        .core
        .lock()
        .unwrap()
        .open_note(note)
        .map(|v| v.attachments.into_iter().map(|a| a.media).collect())
        .unwrap_or_default()
}

/// Send one variant `device` holds in `store` to `relay`, as its transfer
/// queue does.
async fn upload(
    device: &Device,
    relay: &RelayEndpoint,
    store: &MediaStore,
    note: NoteId,
    media: &easynotes_core::attachment::Media,
) {
    let token = authenticate(&relay.http_base, None, &device.core)
        .await
        .unwrap();
    easynotes_core::sync::media::upload_media(&relay.http_base, &token, store, note, media)
        .await
        .unwrap();
}

/// The invite, as the app runs it — the same steps as `sharing.rs`.
async fn let_in(owner: &Device, guest: &Device, note: NoteId, relay: &RelayEndpoint) {
    let http = relay.http_base.clone();
    let outgoing = owner.core.lock().unwrap().new_invite(note).unwrap();
    invite::open(&http, None, &outgoing.secret, &outgoing.owner, 3600)
        .await
        .unwrap();
    owner
        .core
        .lock()
        .unwrap()
        .remember_invite(&outgoing)
        .unwrap();

    let secret = InviteSecret::from_link(&outgoing.secret.link()).unwrap();
    let (sealed, member) = {
        let core = guest.core.lock().unwrap();
        (
            core.seal_join_request(&secret).unwrap(),
            core.member().unwrap().id(),
        )
    };
    let (request, _) = invite::request(&http, None, &secret, &member, &sealed)
        .await
        .unwrap();

    let listing = invite::list(&http, None, &outgoing.secret, &outgoing.owner)
        .await
        .unwrap();
    let join = listing.requests[0].join.clone().unwrap();
    owner
        .core
        .lock()
        .unwrap()
        .approve(outgoing.secret.id(), &request, &join)
        .unwrap();
    owner.settle(note);
    let mut answer = None;
    owner
        .wait_until("the package on the relay", || {
            answer = owner
                .core
                .lock()
                .unwrap()
                .approval_answer(outgoing.secret.id())
                .unwrap();
            answer.is_some()
        })
        .await;
    invite::approve(
        &http,
        None,
        &outgoing.secret,
        &outgoing.owner,
        &request,
        &answer.unwrap(),
    )
    .await
    .unwrap();
    owner
        .core
        .lock()
        .unwrap()
        .forget_invite(outgoing.secret.id())
        .unwrap();

    let member = guest.core.lock().unwrap().member().unwrap();
    let Answer::Approved {
        note: got,
        owner: key,
    } = invite::poll(&http, None, &secret, &member, &request)
        .await
        .unwrap()
    else {
        panic!("not approved");
    };
    guest
        .core
        .lock()
        .unwrap()
        .accept_answer(secret.id(), got, key)
        .unwrap();
    guest
        .wait_until("the shared note open", || {
            guest.core.lock().unwrap().can_open(note)
        })
        .await;
}
