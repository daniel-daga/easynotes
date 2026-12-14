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
use easynotes_core::crdt::account::RepeatRule;
use easynotes_core::crdt::{Colour, DefaultNoteDoc};
use easynotes_core::ids::NoteId;
use easynotes_core::invite::InviteSecret;
use easynotes_core::note::{NoteCore, NoteKind, NoteSummary};
use easynotes_core::store::{MemoryKeyring, MemoryStore};
use easynotes_core::sync::invite::{self, Answer};
use easynotes_core::sync::{RelayEndpoint, SyncEngine, SyncHandle, SyncState};
use easynotes_relay::{MemoryStore as RelayLog, Relay};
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
