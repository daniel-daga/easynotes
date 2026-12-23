//! Yrs (Rust Yjs) backend.
//!
//! Same document shape as the Automerge backend — a root map holding `"title"`
//! plus one nested map per item ID — so the two are compared on the same workload
//! and not on two different data models. See `automerge_doc` for why items hang
//! off the root rather than off a nested container.
//!
//! The body is the exception to "same shape": it is a *root-level* `Y.Text`
//! named `"body"`, beside the root map rather than inside it. A root type is
//! addressed by name, so every replica resolves it to the same object and two
//! devices that both start typing into a note that has never had a body merge
//! their text instead of each creating one and losing the other's. Automerge has
//! no such thing; see `automerge_doc` for what it does instead.

use super::attachment_fields as field;
use super::table::{self, Axis, NewTable, RawTable, TableLine};
use super::{
    attachment_key, attachment_view, left_key, live_objects, name_key, parse_attachment_key,
    parse_left_key, parse_name_key, sort_attachments, sort_items, splice, Colour, Edit, ItemView,
    NoteDoc, NoteKind, NoteView,
};
use crate::attachment::Media;
use crate::error::{CoreError, Result};
use crate::ids::{ItemId, LineId, TableId};
use std::sync::{Arc, Mutex};
use yrs::types::text::YChange;
use yrs::types::Attrs;
use yrs::updates::decoder::Decode;
use yrs::{
    Any, Doc, GetString, Map, MapPrelim, MapRef, Out, ReadTxn, StateVector, Text, TextPrelim,
    TextRef, Transact, TransactionMut, Update, WriteTxn,
};

const ROOT: &str = "note";
const BODY: &str = "body";
const TITLE: &str = "title";
const KIND: &str = "kind";
const COLOUR: &str = "colour";
const TEXT: &str = "text";
const CHECKED: &str = "checked";
const ORDER: &str = "order";
/// Written only when a row is a heading: an absent field is an ordinary item,
/// which is what every item written before sections existed says.
const HEADING: &str = "heading";
const DROPPED: &str = "dropped";

pub struct YrsNote {
    doc: Doc,
    root: MapRef,
    body: TextRef,
    /// The update produced by the most recent transaction, captured by the
    /// observer below.
    ///
    /// The obvious alternative — snapshot the state vector, edit, then call
    /// `encode_diff_v1` — is wrong for an incremental update: that encoding
    /// carries the document's *entire* delete set, which grows with every
    /// overwritten map value. Measured on the D1 workload it turned a 35-byte
    /// toggle into a 3 KB one. The observer emits only the transaction's own ops.
    /// `Arc<Mutex<_>>` rather than `Rc<RefCell<_>>`, and a *keyed* subscription
    /// rather than a `Subscription` handle, so that a `YrsNote` is `Send`.
    /// `yrs::Subscription` wraps a `Box<dyn Drop>` that is neither `Send` nor
    /// `Sync`, so holding one would pin the document to a single thread — which
    /// flutter_rust_bridge, running Rust on a worker pool, will not accept.
    pending: Arc<Mutex<Option<Vec<u8>>>>,
}

/// Yrs identifies a replica by a client ID that must fit in **53 bits** — a
/// constraint inherited from Yjs, where the ID has to survive a round trip
/// through a JavaScript number. Automerge takes an arbitrary-length actor ID,
/// so this is a real difference between the two backends and is recorded in
/// ADR 0001.
///
/// 53 random bits puts a 1% collision chance at roughly 13 million devices
/// sharing a single note, which no household will reach. Yrs documents that a
/// collision corrupts the store, so if a future slice needs stronger identity
/// it has to allocate client IDs rather than hash them.
///
/// Shared with the account document, which is the same replica on the same
/// device and has no reason to call itself anything else.
pub(crate) fn client_id(actor: &[u8; 16]) -> u64 {
    const FIFTY_THREE_BITS: u64 = (1 << 53) - 1;
    u64::from_be_bytes(actor[..8].try_into().unwrap()) & FIFTY_THREE_BITS
}

impl YrsNote {
    /// A root type is addressed by name, so every replica resolves `ROOT` to the
    /// same object without anyone having to create it in a bootstrap transaction.
    fn open(doc: Doc) -> Self {
        let root = doc.get_or_insert_map(ROOT);
        let body = doc.get_or_insert_text(BODY);
        let pending: Arc<Mutex<Option<Vec<u8>>>> = Arc::new(Mutex::new(None));
        let sink = pending.clone();
        doc.observe_update_v1_with("easynotes", move |_txn, event| {
            *sink.lock().expect("the update sink is never poisoned") = Some(event.update.clone());
        })
        .expect("a freshly created document has no open transaction");
        Self {
            doc,
            root,
            body,
            pending,
        }
    }

    fn take_pending(&self) -> Option<Vec<u8>> {
        self.pending
            .lock()
            .expect("the update sink is never poisoned")
            .take()
    }

    /// Splice the body towards `text`. Nothing is written when it already says
    /// that, so a conversion that leaves the body alone costs no ops for it.
    fn set_body(&self, txn: &mut TransactionMut, text: &str) {
        let old = self.body.get_string(txn);
        // Between the anchors rather than across them. One splice covering a
        // change on either side of a table would take its anchor out and put a
        // bare character back, and the table would lose its place.
        let (from, to): (Vec<&str>, Vec<&str>) = (
            old.split(table::ANCHOR).collect(),
            text.split(table::ANCHOR).collect(),
        );
        if from.len() != to.len() {
            return Self::splice_text(txn, &self.body, 0, &old, text);
        }
        // From the end, so that what is still to do has not moved.
        let mut end = old.len();
        for (from, to) in from.into_iter().zip(to).rev() {
            let start = end - from.len();
            Self::splice_text(txn, &self.body, start, from, to);
            end = start.saturating_sub(table::ANCHOR.len_utf8());
        }
    }

    fn set_text(txn: &mut TransactionMut, target: &TextRef, text: &str) {
        let old = target.get_string(txn);
        Self::splice_text(txn, target, 0, &old, text);
    }

    /// Turn `old`, which `target` holds from byte `start` on, into `new`.
    fn splice_text(txn: &mut TransactionMut, target: &TextRef, start: usize, old: &str, new: &str) {
        if let Some((at, deleted, inserted)) = splice(old, new) {
            let at = (start + at) as u32;
            if deleted > 0 {
                target.remove_range(txn, at, deleted as u32);
            }
            if !inserted.is_empty() {
                target.insert(txn, at, inserted);
            }
        }
    }

    /// An item's text, which is a `Y.Text` of its own.
    fn item_text(txn: &impl ReadTxn, obj: &MapRef) -> String {
        match obj.get(txn, TEXT) {
            Some(Out::YText(t)) => t.get_string(txn),
            _ => String::new(),
        }
    }

    /// Splice an item's text towards `text`, so a peer's word elsewhere on the
    /// line survives.
    fn set_item_text(txn: &mut TransactionMut, obj: &MapRef, text: &str) {
        let Some(Out::YText(t)) = obj.get(txn, TEXT) else {
            obj.insert(txn, TEXT, TextPrelim::new(text));
            return;
        };
        Self::set_text(txn, &t, text);
    }

    fn table(&self, txn: &impl ReadTxn, id: TableId) -> Option<MapRef> {
        match self.root.get(txn, &table::table_key(id)) {
            Some(Out::YMap(m)) => Some(m),
            _ => None,
        }
    }

    fn line_ids(txn: &impl ReadTxn, obj: &MapRef, axis: Axis) -> Vec<LineId> {
        obj.keys(txn)
            .filter_map(table::parse_line_key)
            .filter_map(|(a, id)| (a == axis).then_some(id))
            .collect()
    }

    fn add_line(txn: &mut TransactionMut, obj: &MapRef, axis: Axis, id: LineId, order: &str) {
        let line = obj.insert(txn, table::line_key(axis, id), MapPrelim::default());
        line.insert(txn, table::field::ORDER, order);
    }

    /// Set a cell, which is a root-level text like the body: naming it is
    /// what makes two devices that both start one end up with the same one.
    fn set_cell(txn: &mut TransactionMut, key: &str, text: &str) {
        // Not made only to be left blank.
        if text.is_empty() && txn.get_text(key).is_none() {
            return;
        }
        let cell = txn.get_or_insert_text(key);
        Self::set_text(txn, &cell, text);
    }

    /// Every anchor in the body.
    fn anchors(&self, txn: &impl ReadTxn) -> Vec<(TableId, usize)> {
        let runs = self.body.diff(txn, YChange::identity);
        table::anchors(runs.iter().filter_map(|run| {
            let Out::Any(Any::String(text)) = &run.insert else {
                return None;
            };
            let mark =
                run.attributes
                    .as_ref()
                    .and_then(|attrs| match attrs.get(table::ANCHOR_ATTR) {
                        Some(Any::String(id)) => Some(id.as_ref()),
                        _ => None,
                    });
            Some((text.as_ref(), mark))
        }))
    }

    fn add_table(&self, txn: &mut TransactionMut, new: &NewTable) {
        let body = self.body.get_string(txn);
        let bytes =
            |chars: usize| -> u32 { body.chars().take(chars).map(|c| c.len_utf8() as u32).sum() };
        let mut at = bytes(new.at);
        if new.replaces > 0 {
            let end = bytes(new.at + new.replaces);
            self.body.remove_range(txn, at, end - at);
        }
        // The breaks first and the anchor between them, so that they do not
        // take its attribute on.
        if new.break_after {
            self.body.insert(txn, at, "\n");
        }
        if new.break_before {
            self.body.insert(txn, at, "\n");
            at += 1;
        }
        self.body.insert_with_attributes(
            txn,
            at,
            &table::ANCHOR.to_string(),
            Attrs::from([(table::ANCHOR_ATTR.into(), Any::from(new.id.encode()))]),
        );

        let obj = self
            .root
            .insert(txn, table::table_key(new.id), MapPrelim::default());
        obj.insert(txn, table::field::ORDER, new.order.as_str());
        for (axis, lines) in [(Axis::Row, &new.rows), (Axis::Column, &new.columns)] {
            for line in lines {
                Self::add_line(txn, &obj, axis, line.id, &line.order);
            }
        }
        for (row, cells) in new.rows.iter().zip(&new.cells) {
            for (column, text) in new.columns.iter().zip(cells) {
                Self::set_cell(txn, &table::cell_key(new.id, row.id, column.id), text);
            }
        }
    }

    fn remove_table(&self, txn: &mut TransactionMut, id: TableId, text: Option<&str>) {
        if let Some(text) = text {
            let body = self.body.get_string(txn);
            match self.anchors(txn).into_iter().find(|(t, _)| *t == id) {
                Some((_, at)) => {
                    let at = body.chars().take(at).map(|c| c.len_utf8() as u32).sum();
                    self.body.insert(txn, at, text);
                    self.body.remove_range(
                        txn,
                        at + text.len() as u32,
                        table::ANCHOR.len_utf8() as u32,
                    );
                }
                None => {
                    self.body
                        .insert(txn, body.len() as u32, &table::on_a_new_line(&body, text))
                }
            }
        }
        while let Some((_, at)) = self.anchors(txn).into_iter().find(|(t, _)| *t == id) {
            let body = self.body.get_string(txn);
            let (start, len) = table::anchor_cut(&body, at);
            let bytes = |chars: usize| -> u32 {
                body.chars().take(chars).map(|c| c.len_utf8() as u32).sum()
            };
            let from = bytes(start);
            self.body.remove_range(txn, from, bytes(start + len) - from);
        }
        let Some(obj) = self.table(txn, id) else {
            return;
        };
        obj.insert(txn, table::field::REMOVED, true);
        for row in Self::line_ids(txn, &obj, Axis::Row) {
            self.remove_line(txn, id, Axis::Row, row);
        }
        for column in Self::line_ids(txn, &obj, Axis::Column) {
            self.remove_line(txn, id, Axis::Column, column);
        }
    }

    fn remove_line(&self, txn: &mut TransactionMut, id: TableId, axis: Axis, line: LineId) {
        let Some(obj) = self.table(txn, id) else {
            return;
        };
        for other in Self::line_ids(txn, &obj, axis.other()) {
            Self::set_cell(txn, &table::crossing_key(id, axis, line, other), "");
        }
        obj.remove(txn, &table::line_key(axis, line));
    }

    fn raw_table(txn: &impl ReadTxn, obj: &MapRef) -> RawTable {
        let lines = obj
            .iter(txn)
            .filter_map(|(key, value)| {
                let (axis, id) = table::parse_line_key(key)?;
                let Out::YMap(line) = value else { return None };
                let order = any_str(line.get(txn, table::field::ORDER));
                Some((axis, TableLine { id, order }))
            })
            .collect();
        RawTable {
            order: any_str(obj.get(txn, table::field::ORDER)),
            removed: any_bool(obj.get(txn, table::field::REMOVED)),
            lines,
        }
    }

    fn item(&self, txn: &impl ReadTxn, id: ItemId) -> Option<MapRef> {
        match self.root.get(txn, &id.encode()) {
            Some(Out::YMap(m)) => Some(m),
            _ => None,
        }
    }
}

fn any_str(v: Option<Out>) -> String {
    match v {
        Some(Out::Any(Any::String(s))) => s.to_string(),
        _ => String::new(),
    }
}

fn any_bool(v: Option<Out>) -> bool {
    matches!(v, Some(Out::Any(Any::Bool(true))))
}

impl NoteDoc for YrsNote {
    type Account = super::YrsAccount;

    fn create(actor: &[u8; 16]) -> Self {
        Self::open(Doc::with_client_id(client_id(actor)))
    }

    fn load(actor: &[u8; 16], snapshot: &[u8]) -> Result<Self> {
        let doc = Doc::with_client_id(client_id(actor));
        let update = Update::decode_v1(snapshot)
            .map_err(|e| CoreError::Crdt(format!("decoding snapshot: {e}")))?;
        doc.transact_mut()
            .apply_update(update)
            .map_err(|e| CoreError::Crdt(format!("applying snapshot: {e}")))?;
        Ok(Self::open(doc))
    }

    fn apply_local(&mut self, edit: &Edit) -> Result<Vec<u8>> {
        self.take_pending();
        {
            let mut txn = self.doc.transact_mut();
            let items = &self.root;
            match edit {
                Edit::SetTitle(t) => {
                    self.root.insert(&mut txn, TITLE, t.as_str());
                }
                Edit::AddItem {
                    id,
                    text,
                    order,
                    heading,
                } => {
                    let obj = items.insert(&mut txn, id.encode(), MapPrelim::default());
                    Self::set_item_text(&mut txn, &obj, text);
                    obj.insert(&mut txn, CHECKED, false);
                    obj.insert(&mut txn, ORDER, order.as_str());
                    if *heading {
                        obj.insert(&mut txn, HEADING, true);
                    }
                }
                Edit::SetItemText { id, text } => {
                    if let Some(Out::YMap(obj)) = items.get(&txn, &id.encode()) {
                        Self::set_item_text(&mut txn, &obj, text);
                    }
                }
                Edit::SetChecked { id, checked } => {
                    if let Some(Out::YMap(obj)) = items.get(&txn, &id.encode()) {
                        obj.insert(&mut txn, CHECKED, *checked);
                    }
                }
                Edit::SetHeading { id, heading } => {
                    if let Some(Out::YMap(obj)) = items.get(&txn, &id.encode()) {
                        obj.insert(&mut txn, HEADING, *heading);
                    }
                }
                Edit::MoveItem { id, order } => {
                    if let Some(Out::YMap(obj)) = items.get(&txn, &id.encode()) {
                        obj.insert(&mut txn, ORDER, order.as_str());
                    }
                }
                Edit::RemoveItem { id } => {
                    items.remove(&mut txn, &id.encode());
                }
                Edit::DropIfBlank { id } => {
                    if let Some(Out::YMap(obj)) = items.get(&txn, &id.encode()) {
                        obj.insert(&mut txn, DROPPED, true);
                    }
                }
                Edit::SetKind(kind) => {
                    self.root.insert(&mut txn, KIND, kind.as_str());
                }
                Edit::SetBody(text) => {
                    self.set_body(&mut txn, text);
                }
                Edit::SetColour(colour) => {
                    // A name rather than a value, so a device that does not
                    // know it can show a plain card. An empty name means the
                    // colour was cleared for everyone, which is why the key is
                    // written rather than removed.
                    self.root.insert(
                        &mut txn,
                        COLOUR,
                        colour.as_ref().map(Colour::name).unwrap_or(""),
                    );
                }
                Edit::ToChecklist { items: new } => {
                    self.root
                        .insert(&mut txn, KIND, NoteKind::Checklist.as_str());
                    self.set_body(&mut txn, "");
                    for item in new {
                        let obj = items.insert(&mut txn, item.id.encode(), MapPrelim::default());
                        Self::set_item_text(&mut txn, &obj, &item.text);
                        obj.insert(&mut txn, CHECKED, item.checked);
                        obj.insert(&mut txn, ORDER, item.order.as_str());
                        if item.heading {
                            obj.insert(&mut txn, HEADING, true);
                        }
                    }
                }
                Edit::ToText { body, remove } => {
                    self.root.insert(&mut txn, KIND, NoteKind::Text.as_str());
                    self.set_body(&mut txn, body);
                    for id in remove {
                        items.remove(&mut txn, &id.encode());
                    }
                }
                Edit::AddAttachment { id, media, order } => {
                    let obj = self
                        .root
                        .insert(&mut txn, attachment_key(*id), MapPrelim::default());
                    obj.insert(&mut txn, field::MEDIA, media.encode());
                    obj.insert(&mut txn, field::ORDER, order.as_str());
                    obj.insert(&mut txn, field::DESCRIPTION, "");
                }
                Edit::MoveAttachment { id, order } => {
                    if let Some(Out::YMap(obj)) = self.root.get(&txn, &attachment_key(*id)) {
                        obj.insert(&mut txn, field::ORDER, order.as_str());
                    }
                }
                Edit::SetAttachmentDescription { id, description } => {
                    if let Some(Out::YMap(obj)) = self.root.get(&txn, &attachment_key(*id)) {
                        obj.insert(&mut txn, field::DESCRIPTION, description.as_str());
                    }
                }
                Edit::RemoveAttachment { id } => {
                    if let Some(Out::YMap(obj)) = self.root.get(&txn, &attachment_key(*id)) {
                        obj.insert(&mut txn, field::REMOVED, true);
                        let raw = any_str(obj.get(&txn, field::MEDIA));
                        if let Ok(media) = serde_json::from_str::<Media>(&raw) {
                            obj.insert(&mut txn, field::MEDIA, media.tombstone().encode());
                        }
                    }
                }
                Edit::AddTable(new) => self.add_table(&mut txn, new),
                Edit::RemoveTable { id, text } => self.remove_table(&mut txn, *id, text.as_deref()),
                Edit::AddTableLine {
                    table,
                    axis,
                    id,
                    order,
                } => {
                    if let Some(obj) = self.table(&txn, *table) {
                        Self::add_line(&mut txn, &obj, *axis, *id, order);
                    }
                }
                Edit::MoveTableLine {
                    table,
                    axis,
                    id,
                    order,
                } => {
                    if let Some(obj) = self.table(&txn, *table) {
                        if let Some(Out::YMap(line)) = obj.get(&txn, &table::line_key(*axis, *id)) {
                            line.insert(&mut txn, table::field::ORDER, order.as_str());
                        }
                    }
                }
                Edit::RemoveTableLine { table, axis, id } => {
                    self.remove_line(&mut txn, *table, *axis, *id);
                }
                Edit::SetCell {
                    table,
                    row,
                    column,
                    text,
                } => {
                    Self::set_cell(&mut txn, &table::cell_key(*table, *row, *column), text);
                }
                Edit::SetMemberName { member, record } => {
                    self.root
                        .insert(&mut txn, name_key(*member), record.as_str());
                }
                Edit::SetMemberLeft { member, record } => {
                    self.root
                        .insert(&mut txn, left_key(*member), record.as_str());
                }
            }
        }
        self.take_pending()
            .ok_or_else(|| CoreError::Crdt("the edit produced no update".into()))
    }

    fn apply_remote(&mut self, update: &[u8]) -> Result<()> {
        // Yrs deduplicates by (client, clock), so re-applying an update is a no-op.
        // Clear the observer's buffer so a remote update is never mistaken for a
        // local one and echoed back to the relay.
        self.take_pending();
        let update = Update::decode_v1(update)
            .map_err(|e| CoreError::Crdt(format!("decoding update: {e}")))?;
        self.doc
            .transact_mut()
            .apply_update(update)
            .map_err(|e| CoreError::Crdt(format!("applying update: {e}")))?;
        self.take_pending();
        Ok(())
    }

    fn merge_updates(updates: &[Vec<u8>]) -> Result<Vec<u8>> {
        // Yrs merges on the encoded form, without a document: the result is the
        // union of the inputs' structs and delete sets, compressed, which is
        // what a replica would have assembled applying them one at a time.
        yrs::merge_updates_v1(updates).map_err(|e| CoreError::Crdt(format!("merging updates: {e}")))
    }

    fn view(&self) -> NoteView {
        let txn = self.doc.transact();
        let title = any_str(self.root.get(&txn, TITLE));
        let kind = NoteKind::parse(&any_str(self.root.get(&txn, KIND)));
        let body = self.body.get_string(&txn);
        let mut items = Vec::new();
        let mut dropped_items = Vec::new();
        let mut attachments = Vec::new();
        let mut retired_attachments = Vec::new();
        let mut raw_tables = Vec::new();
        {
            let items_map = &self.root;
            for (key, value) in items_map.iter(&txn) {
                if key == TITLE || key == KIND || key == COLOUR {
                    continue;
                }
                if let Some(id) = parse_attachment_key(key) {
                    if let Out::YMap(obj) = value {
                        match attachment_view(
                            id,
                            &any_str(obj.get(&txn, field::MEDIA)),
                            any_str(obj.get(&txn, field::ORDER)),
                            any_str(obj.get(&txn, field::DESCRIPTION)),
                            any_bool(obj.get(&txn, field::REMOVED)),
                        ) {
                            Some(view) => attachments.push(view),
                            None => retired_attachments.push(id),
                        }
                    }
                    continue;
                }
                if let Some(id) = table::parse_table_key(key) {
                    if let Out::YMap(obj) = value {
                        raw_tables.push((id, Self::raw_table(&txn, &obj)));
                    }
                    continue;
                }
                let Ok(id) = ItemId::decode(key) else {
                    continue;
                };
                let Some(obj) = self.item(&txn, id) else {
                    continue;
                };
                let text = Self::item_text(&txn, &obj);
                // Dropped and still blank is a row a screen tidied away.
                // Dropped with words in it is a peer who typed into it
                // meanwhile: the words win, and it is drawn again.
                if any_bool(obj.get(&txn, DROPPED)) && text.trim().is_empty() {
                    dropped_items.push(id);
                    continue;
                }
                items.push(ItemView {
                    id,
                    text,
                    checked: any_bool(obj.get(&txn, CHECKED)),
                    order: any_str(obj.get(&txn, ORDER)),
                    heading: any_bool(obj.get(&txn, HEADING)),
                });
            }
        }
        let mut tables = Vec::new();
        if !raw_tables.is_empty() {
            table::hide_stray_anchors(&mut items, &mut dropped_items);
            let anchors = self.anchors(&txn);
            tables.extend(raw_tables.into_iter().filter_map(|(id, raw)| {
                table::table_view(id, raw, &anchors, |key| {
                    txn.get_text(key)
                        .map(|cell| cell.get_string(&txn))
                        .unwrap_or_default()
                })
            }));
            table::sort_tables(&mut tables);
        }
        sort_items(&mut items);
        sort_attachments(&mut attachments);
        retired_attachments.sort();
        dropped_items.sort();
        let colour_name = any_str(self.root.get(&txn, COLOUR));
        let colour_set = self.root.get(&txn, COLOUR).is_some();
        NoteView {
            kind,
            title,
            body,
            colour: Colour::from_name(&colour_name),
            colour_set,
            items,
            attachments,
            retired_attachments,
            dropped_items,
            tables,
        }
    }

    fn member_names(&self) -> Vec<(crate::crypto::AuthorKey, String)> {
        let txn = self.doc.transact();
        self.root
            .iter(&txn)
            .filter_map(|(key, value)| {
                let member = parse_name_key(key)?;
                match value {
                    Out::Any(Any::String(record)) => Some((member, record.to_string())),
                    _ => None,
                }
            })
            .collect()
    }

    fn member_leaves(&self) -> Vec<(crate::crypto::AuthorKey, String)> {
        let txn = self.doc.transact();
        self.root
            .iter(&txn)
            .filter_map(|(key, value)| {
                let member = parse_left_key(key)?;
                match value {
                    Out::Any(Any::String(record)) => Some((member, record.to_string())),
                    _ => None,
                }
            })
            .collect()
    }

    fn live_media(&self) -> Option<Vec<crate::ids::MediaObjectId>> {
        let txn = self.doc.transact();
        let maps: Vec<(String, bool)> = self
            .root
            .iter(&txn)
            .filter(|(key, _)| parse_attachment_key(key).is_some())
            .filter_map(|(_, value)| match value {
                Out::YMap(obj) => Some((
                    any_str(obj.get(&txn, field::MEDIA)),
                    any_bool(obj.get(&txn, field::REMOVED)),
                )),
                _ => None,
            })
            .collect();
        live_objects(maps)
    }

    fn snapshot(&self) -> Vec<u8> {
        self.doc
            .transact()
            .encode_state_as_update_v1(&StateVector::default())
    }

    fn merge_snapshot(&mut self, snapshot: &[u8]) -> Result<()> {
        // A Yrs snapshot is an update from the empty state, so merging one is
        // applying it.
        self.apply_remote(snapshot)
    }

    fn missing_from(&self, base: &[u8]) -> Result<Option<Vec<u8>>> {
        let probe = Self::load(&[0u8; 16], base)?;
        let before = probe.snapshot();
        let vector = probe.doc.transact().state_vector();
        let update = self.doc.transact().encode_state_as_update_v1(&vector);
        // An update against a state vector still carries the whole delete set,
        // so it is never empty. It is "nothing more" when applying it leaves
        // the base exactly as it was.
        let mut probe = probe;
        probe.apply_remote(&update)?;
        Ok((probe.snapshot() != before).then_some(update))
    }

    fn backend_name() -> &'static str {
        "yrs"
    }
}
