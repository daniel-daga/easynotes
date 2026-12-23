//! What a released app does to a note that this tree's app has written
//! something new into.
//!
//! `relay/tests/compat.rs` proves that this build reads what every release
//! wrote. This is the other direction, which no fixture can show: somebody who
//! has not updated opens the note, types in it, compacts it, and must neither
//! fail nor lose what their app does not know about. So both cores are here as
//! they were built, and hand each other envelopes and stored rows, which is all
//! two devices ever exchange.
#![cfg(test)]

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

/// A browser's object store: what a device still has when the app is closed.
#[derive(Clone, Default)]
struct Rows(Arc<Mutex<BTreeMap<String, Vec<u8>>>>);

impl Rows {
    fn all(&self) -> BTreeMap<String, Vec<u8>> {
        self.0.lock().unwrap().clone()
    }
}

/// One version of the core as a device on one note, or on none yet.
///
/// A macro because the two versions share no types, only names.
macro_rules! device {
    ($module:ident, $core:ident) => {
        mod $module {
            use super::Rows;
            use $core::crdt::DefaultNoteDoc;
            use $core::crypto::MasterKey;
            use $core::ids::NoteId;
            use $core::note::NoteCore;
            use $core::store::{Change, ChangeSink, WebKeyring, WebStore};

            pub type Core = NoteCore<DefaultNoteDoc, WebStore, WebKeyring>;

            pub use $core::note::NoteKind;

            pub struct Device {
                pub core: Core,
                pub id: NoteId,
                notes: Rows,
                keys: Rows,
                /// How far its log has been handed out.
                sent: Option<u64>,
                /// What the list said of the note when the app was started,
                /// before anybody opened it.
                pub card: Vec<String>,
            }

            impl ChangeSink for Rows {
                fn changed(&self, changes: &[Change]) {
                    let mut rows = self.0.lock().unwrap();
                    for change in changes {
                        match change {
                            Change::Put { key, value } => {
                                rows.insert(key.clone(), value.clone());
                            }
                            Change::Delete { key } => {
                                rows.remove(key);
                            }
                            Change::DeletePrefix { prefix } => {
                                rows.retain(|key, _| !key.starts_with(prefix.as_str()));
                            }
                        }
                    }
                }
            }

            /// Every device here has the same key to its own rows, so that one
            /// version can open what the other left.
            fn master() -> MasterKey {
                MasterKey([7; 32])
            }

            fn fresh() -> (Core, Rows, Rows) {
                let (notes, keys) = (Rows::default(), Rows::default());
                let core = NoteCore::open(
                    WebStore::new(master(), Box::new(notes.clone())),
                    WebKeyring::new(master(), Box::new(keys.clone())),
                )
                .unwrap();
                (core, notes, keys)
            }

            #[allow(dead_code)]
            impl Device {
                /// A new text note that says `body`.
                pub fn with_note(body: &str) -> Self {
                    let (mut core, notes, keys) = fresh();
                    let id = core.create_note(NoteKind::Text).unwrap();
                    core.set_body(id, body).unwrap();
                    Self {
                        core,
                        id,
                        notes,
                        keys,
                        sent: None,
                        card: Vec::new(),
                    }
                }

                /// Somebody let into a note, who has read none of it.
                pub fn joining(blob: &str) -> Self {
                    let (mut core, notes, keys) = fresh();
                    let id = core.import_share_blob(blob).unwrap();
                    Self {
                        core,
                        id,
                        notes,
                        keys,
                        sent: None,
                        card: Vec::new(),
                    }
                }

                pub fn blob(&self) -> String {
                    self.core.export_share_blob(self.id).unwrap()
                }

                /// The app is started on what another run of it left, whichever
                /// version that was.
                pub fn started_on(
                    (notes, keys): (Rows, Rows),
                    id: &str,
                    sent: Option<u64>,
                ) -> Self {
                    let mut core: Core = NoteCore::open(
                        WebStore::from_rows(master(), Box::new(notes.clone()), notes.all())
                            .unwrap(),
                        WebKeyring::from_rows(master(), Box::new(keys.clone()), keys.all())
                            .unwrap(),
                    )
                    .unwrap();
                    let id = NoteId::decode(id).unwrap();
                    // The list first, as the app does. Opening a note writes
                    // its card again, and would hide one that was out of date.
                    let card = core.notes().unwrap().remove(0).preview;
                    core.open_note(id).unwrap();
                    Self {
                        core,
                        id,
                        notes,
                        keys,
                        sent,
                        card,
                    }
                }

                /// The app is closed. What is left: its rows, the note, and how
                /// much of it had been sent.
                pub fn closed(self) -> ((Rows, Rows), String, Option<u64>) {
                    ((self.notes, self.keys), self.id.encode(), self.sent)
                }

                /// What it has written since the last time it was asked.
                pub fn news(&mut self) -> Vec<Vec<u8>> {
                    let news = self.core.unsent(self.id, self.sent).unwrap();
                    self.sent = news.last().map(|(at, _)| *at).or(self.sent);
                    news.into_iter().map(|(_, envelope)| envelope).collect()
                }

                pub fn hears(&mut self, news: &[Vec<u8>]) {
                    for envelope in news {
                        self.core.apply_remote(self.id, envelope).unwrap();
                    }
                }

                /// The base it would give the relay in place of the note's log.
                pub fn base(&mut self) -> Vec<u8> {
                    self.core
                        .compaction(self.id, 1)
                        .unwrap()
                        .expect("a base")
                        .base
                }

                /// The attachments it can draw, and how many it cannot.
                pub fn attachments(&self) -> (Vec<String>, usize) {
                    let view = self.core.view(self.id).unwrap();
                    let drawn = view.attachments.into_iter().map(|a| a.media.name);
                    (drawn.collect(), view.retired_attachments.len())
                }

                /// The objects it tells the relay to keep.
                pub fn keeps(&mut self) -> Vec<String> {
                    let request = self.core.compaction(self.id, 1).unwrap();
                    let listed = request.expect("a base").media.expect("a list");
                    listed.into_iter().map(|object| object.encode()).collect()
                }

                pub fn body(&self) -> String {
                    self.core.view(self.id).unwrap().body
                }

                pub fn items(&self) -> Vec<String> {
                    let view = self.core.view(self.id).unwrap();
                    view.items.into_iter().map(|item| item.text).collect()
                }

                /// Type as a text field does: the whole text before and after.
                pub fn types(&mut self, to: &str) {
                    let from = self.body();
                    self.core.edit_body(self.id, &from, to).unwrap();
                }

                pub fn switches_to(&mut self, kind: NoteKind) {
                    self.core.set_kind(self.id, kind).unwrap();
                }
            }
        }
    };
}

device!(new, current);
device!(old, before_tables);

mod pdfs;
mod tables;
