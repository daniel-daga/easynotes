//! Automerge backend.
//!
//! Document shape (shared with the Yrs backend, so the two are compared on the
//! same workload):
//!
//! ```text
//! root map
//!   "title"  -> string
//!   <item id> -> map { "text": text, "checked": bool, "order": string, "dropped": bool? }
//! ```
//!
//! Items hang off the root directly rather than off a nested `items` container.
//! That is not cosmetic: neither Automerge nor Yrs can create a *container* object
//! deterministically across replicas, so two devices that each bootstrapped their
//! own `items` map would produce two conflicting objects and silently lose one
//! side's items on merge. Root keys, by contrast, are just names both sides agree
//! on. `"title"`, `"kind"` and `"body"` are the reserved keys; every other key
//! is an item ID.
//!
//! `"body"` is the one place that rule has to bend, because a body is a text
//! *object* and there is no root-level text type to name the way Yrs has one.
//! It is created lazily, by the first edit that needs it, and a text note makes
//! that edit when it is created — so the body exists in the note's first change
//! and every peer that joins receives it rather than making its own. What is
//! left is the note written before bodies existed that two devices both start
//! typing into offline: each creates a body, Automerge keeps one, and the other
//! device's text is lost. That is a real difference from Yrs, and one more reason
//! Yrs is the default ([ADR 0001](../../../docs/decisions.md#adr-0001)).
//!
//! An item's `"text"` is a text object for the same reason the body is: two
//! people typing into one line at once must both keep their words. What that
//! costs on a real collision is that the two insertions sit next to each other —
//! `"cheesewhiskey"` — rather than one replacing the other.
//!
//! A table's cell is a text object at the root that nobody creates in advance
//! (see [`super::table`]), so two devices can each make one under the same key.
//! Unlike the body, both are kept: Automerge still holds the one that lost, so a
//! cell is every text object under its key, one after the other, and an edit
//! goes to whichever of them it falls in.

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
use automerge::marks::{ExpandMark, Mark};
use automerge::transaction::Transactable;
use automerge::transaction::Transaction;
use automerge::{Automerge, AutomergeError, ObjId, ObjType, ReadDoc, ScalarValue, Value, ROOT};

const TITLE: &str = "title";
const KIND: &str = "kind";
const BODY: &str = "body";
const COLOUR: &str = "colour";
const TEXT: &str = "text";
const CHECKED: &str = "checked";
const ORDER: &str = "order";
/// Written only when a row is a heading; an absent field is an ordinary item.
const HEADING: &str = "heading";
const DROPPED: &str = "dropped";

pub struct AutomergeNote {
    doc: Automerge,
}

fn map_err(e: AutomergeError) -> CoreError {
    CoreError::Crdt(e.to_string())
}

impl AutomergeNote {
    fn item_obj(doc: &Automerge, id: ItemId) -> Option<ObjId> {
        match doc.get(ROOT, id.encode()) {
            Ok(Some((Value::Object(ObjType::Map), obj))) => Some(obj),
            _ => None,
        }
    }

    fn str_at(doc: &Automerge, obj: &ObjId, prop: &str) -> String {
        match doc.get(obj, prop) {
            Ok(Some((Value::Scalar(s), _))) => match s.as_ref() {
                ScalarValue::Str(s) => s.to_string(),
                _ => String::new(),
            },
            _ => String::new(),
        }
    }

    fn body_obj(doc: &impl ReadDoc) -> Option<ObjId> {
        match doc.get(ROOT, BODY) {
            Ok(Some((Value::Object(ObjType::Text), obj))) => Some(obj),
            _ => None,
        }
    }

    /// Set the body's text, creating the text object first if this is the first
    /// edit to need one. `update_text` does the diffing, and counts in whatever
    /// unit this build of Automerge counts in, so nothing here has to.
    fn set_body(tx: &mut Transaction, text: &str) -> std::result::Result<(), AutomergeError> {
        let obj = match Self::body_obj(tx) {
            Some(obj) => obj,
            None if text.is_empty() => return Ok(()),
            None => tx.put_object(ROOT, BODY, ObjType::Text)?,
        };
        tx.update_text(&obj, text)
    }

    /// An item's text, which is a text object of its own.
    fn item_text(doc: &Automerge, obj: &ObjId) -> String {
        match doc.get(obj, TEXT) {
            Ok(Some((Value::Object(ObjType::Text), text))) => doc.text(&text).unwrap_or_default(),
            _ => String::new(),
        }
    }

    /// Splice an item's text towards `text`. `update_text` does the diffing, so
    /// a peer's word elsewhere on the line survives.
    fn set_item_text(
        tx: &mut Transaction,
        obj: &ObjId,
        text: &str,
    ) -> std::result::Result<(), AutomergeError> {
        let text_obj = match tx.get(obj, TEXT)? {
            Some((Value::Object(ObjType::Text), t)) => t,
            _ => tx.put_object(obj, TEXT, ObjType::Text)?,
        };
        tx.update_text(&text_obj, text)
    }

    fn table_obj(doc: &impl ReadDoc, id: TableId) -> Option<ObjId> {
        match doc.get(ROOT, table::table_key(id)) {
            Ok(Some((Value::Object(ObjType::Map), obj))) => Some(obj),
            _ => None,
        }
    }

    fn line_ids(doc: &impl ReadDoc, obj: &ObjId, axis: Axis) -> Vec<LineId> {
        doc.keys(obj)
            .filter_map(|key| table::parse_line_key(&key))
            .filter_map(|(a, id)| (a == axis).then_some(id))
            .collect()
    }

    fn add_line(
        tx: &mut Transaction,
        obj: &ObjId,
        axis: Axis,
        id: LineId,
        order: &str,
    ) -> std::result::Result<(), AutomergeError> {
        let line = tx.put_object(obj, table::line_key(axis, id), ObjType::Map)?;
        tx.put(&line, table::field::ORDER, order)
    }

    /// The text objects a cell is made of: none, one, or one for each device
    /// that started it at the same moment. In the order of the operations that
    /// made them, which is the same on every device.
    fn cell_objs(doc: &impl ReadDoc, key: &str) -> Vec<ObjId> {
        doc.get_all(ROOT, key)
            .unwrap_or_default()
            .into_iter()
            .filter_map(|(value, obj)| matches!(value, Value::Object(ObjType::Text)).then_some(obj))
            .collect()
    }

    fn cell_text(doc: &impl ReadDoc, key: &str) -> String {
        Self::cell_objs(doc, key)
            .iter()
            .map(|obj| doc.text(obj).unwrap_or_default())
            .collect()
    }

    fn set_cell(
        tx: &mut Transaction,
        key: &str,
        text: &str,
    ) -> std::result::Result<(), AutomergeError> {
        let mut objs = Self::cell_objs(tx, key);
        if objs.is_empty() {
            if text.is_empty() {
                return Ok(());
            }
            objs.push(tx.put_object(ROOT, key, ObjType::Text)?);
        }
        let old = Self::cell_text(tx, key);
        let Some((at, deleted, inserted)) = splice(&old, text) else {
            return Ok(());
        };
        let end = old[..at + deleted].chars().count();
        let at = old[..at].chars().count();
        let mut inserted = Some(inserted);
        let mut start = 0;
        for obj in &objs {
            let stop = start + tx.text(obj)?.chars().count();
            let from = at.clamp(start, stop);
            let to = end.clamp(start, stop);
            let text = if at <= stop { inserted.take() } else { None };
            tx.splice_text(
                obj,
                from - start,
                (to - from) as isize,
                text.unwrap_or_default(),
            )?;
            start = stop;
        }
        Ok(())
    }

    /// Every anchor in the body.
    fn anchors(doc: &impl ReadDoc) -> Vec<(TableId, usize)> {
        let Some(body) = Self::body_obj(doc) else {
            return Vec::new();
        };
        let text: Vec<char> = doc.text(&body).unwrap_or_default().chars().collect();
        let mut found = Vec::new();
        for mark in doc.marks(&body).unwrap_or_default() {
            let ScalarValue::Str(id) = mark.value() else {
                continue;
            };
            if mark.name() != table::ANCHOR_ATTR {
                continue;
            }
            let run: String = text[mark.start..mark.end].iter().collect();
            found.extend(
                table::anchors([(run.as_str(), Some(id.as_str()))])
                    .into_iter()
                    .map(|(table, at)| (table, mark.start + at)),
            );
        }
        found.sort_by_key(|(_, at)| *at);
        found
    }

    fn add_table(tx: &mut Transaction, new: &NewTable) -> std::result::Result<(), AutomergeError> {
        let body = match Self::body_obj(tx) {
            Some(obj) => obj,
            None => tx.put_object(ROOT, BODY, ObjType::Text)?,
        };
        let line = format!(
            "{}{}{}",
            if new.break_before { "\n" } else { "" },
            table::ANCHOR,
            if new.break_after { "\n" } else { "" },
        );
        tx.splice_text(&body, new.at, new.replaces as isize, &line)?;
        let at = new.at + usize::from(new.break_before);
        tx.mark(
            &body,
            Mark::new(table::ANCHOR_ATTR.into(), new.id.encode(), at, at + 1),
            ExpandMark::None,
        )?;

        let obj = tx.put_object(ROOT, table::table_key(new.id), ObjType::Map)?;
        tx.put(&obj, table::field::ORDER, new.order.as_str())?;
        for (axis, lines) in [(Axis::Row, &new.rows), (Axis::Column, &new.columns)] {
            for line in lines {
                Self::add_line(tx, &obj, axis, line.id, &line.order)?;
            }
        }
        for (row, cells) in new.rows.iter().zip(&new.cells) {
            for (column, text) in new.columns.iter().zip(cells) {
                Self::set_cell(tx, &table::cell_key(new.id, row.id, column.id), text)?;
            }
        }
        Ok(())
    }

    fn remove_table(
        tx: &mut Transaction,
        id: TableId,
        text: Option<&str>,
    ) -> std::result::Result<(), AutomergeError> {
        if let Some(text) = text {
            let body = match Self::body_obj(tx) {
                Some(obj) => obj,
                None => tx.put_object(ROOT, BODY, ObjType::Text)?,
            };
            match Self::anchors(tx).into_iter().find(|(t, _)| *t == id) {
                Some((_, at)) => tx.splice_text(&body, at, 1, text)?,
                None => {
                    let before = tx.text(&body)?;
                    let text = table::on_a_new_line(&before, text);
                    tx.splice_text(&body, before.chars().count(), 0, &text)?;
                }
            }
        }
        while let (Some(body), Some((_, at))) = (
            Self::body_obj(tx),
            Self::anchors(tx).into_iter().find(|(t, _)| *t == id),
        ) {
            let (start, len) = table::anchor_cut(&tx.text(&body)?, at);
            tx.splice_text(&body, start, len as isize, "")?;
        }
        let Some(obj) = Self::table_obj(tx, id) else {
            return Ok(());
        };
        tx.put(&obj, table::field::REMOVED, true)?;
        for axis in [Axis::Row, Axis::Column] {
            for line in Self::line_ids(tx, &obj, axis) {
                Self::remove_line(tx, id, axis, line)?;
            }
        }
        Ok(())
    }

    fn remove_line(
        tx: &mut Transaction,
        id: TableId,
        axis: Axis,
        line: LineId,
    ) -> std::result::Result<(), AutomergeError> {
        let Some(obj) = Self::table_obj(tx, id) else {
            return Ok(());
        };
        for other in Self::line_ids(tx, &obj, axis.other()) {
            Self::set_cell(tx, &table::crossing_key(id, axis, line, other), "")?;
        }
        tx.delete(&obj, table::line_key(axis, line))
    }

    fn raw_table(doc: &Automerge, obj: &ObjId) -> RawTable {
        let lines = doc
            .keys(obj)
            .filter_map(|key| {
                let (axis, id) = table::parse_line_key(&key)?;
                match doc.get(obj, &key) {
                    Ok(Some((Value::Object(ObjType::Map), line))) => {
                        let order = Self::str_at(doc, &line, table::field::ORDER);
                        Some((axis, TableLine { id, order }))
                    }
                    _ => None,
                }
            })
            .collect();
        RawTable {
            order: Self::str_at(doc, obj, table::field::ORDER),
            removed: Self::bool_at(doc, obj, table::field::REMOVED),
            lines,
        }
    }

    fn bool_at(doc: &Automerge, obj: &ObjId, prop: &str) -> bool {
        match doc.get(obj, prop) {
            Ok(Some((Value::Scalar(s), _))) => matches!(s.as_ref(), ScalarValue::Boolean(true)),
            _ => false,
        }
    }
}

impl NoteDoc for AutomergeNote {
    type Account = super::AutomergeAccount;

    fn create(actor: &[u8; 16]) -> Self {
        // No bootstrap transaction: an empty document has no changes, so two
        // devices that create a note from the same share blob start identical.
        Self {
            doc: Automerge::new().with_actor(actor.to_vec().into()),
        }
    }

    fn load(actor: &[u8; 16], snapshot: &[u8]) -> Result<Self> {
        let doc = Automerge::load(snapshot)
            .map_err(|e| CoreError::Crdt(format!("loading snapshot: {e}")))?
            .with_actor(actor.to_vec().into());
        Ok(Self { doc })
    }

    fn apply_local(&mut self, edit: &Edit) -> Result<Vec<u8>> {
        let heads = self.doc.get_heads();
        self.doc
            .transact::<_, _, AutomergeError>(|tx| {
                match edit {
                    Edit::SetTitle(t) => {
                        tx.put(ROOT, TITLE, t.as_str())?;
                    }
                    Edit::AddItem {
                        id,
                        text,
                        order,
                        heading,
                    } => {
                        let obj = tx.put_object(ROOT, id.encode(), ObjType::Map)?;
                        Self::set_item_text(tx, &obj, text)?;
                        tx.put(&obj, CHECKED, false)?;
                        tx.put(&obj, ORDER, order.as_str())?;
                        if *heading {
                            tx.put(&obj, HEADING, true)?;
                        }
                    }
                    Edit::SetItemText { id, text } => {
                        if let Some((Value::Object(_), obj)) = tx.get(ROOT, id.encode())? {
                            Self::set_item_text(tx, &obj, text)?;
                        }
                    }
                    Edit::SetChecked { id, checked } => {
                        if let Some((Value::Object(_), obj)) = tx.get(ROOT, id.encode())? {
                            tx.put(&obj, CHECKED, *checked)?;
                        }
                    }
                    Edit::SetHeading { id, heading } => {
                        if let Some((Value::Object(_), obj)) = tx.get(ROOT, id.encode())? {
                            tx.put(&obj, HEADING, *heading)?;
                        }
                    }
                    Edit::MoveItem { id, order } => {
                        if let Some((Value::Object(_), obj)) = tx.get(ROOT, id.encode())? {
                            tx.put(&obj, ORDER, order.as_str())?;
                        }
                    }
                    Edit::RemoveItem { id } => {
                        tx.delete(ROOT, id.encode())?;
                    }
                    Edit::DropIfBlank { id } => {
                        if let Some((Value::Object(_), obj)) = tx.get(ROOT, id.encode())? {
                            tx.put(&obj, DROPPED, true)?;
                        }
                    }
                    Edit::SetKind(kind) => {
                        tx.put(ROOT, KIND, kind.as_str())?;
                        // A text note's body exists from its first change, for
                        // the reason the module docs give.
                        if *kind == NoteKind::Text && Self::body_obj(tx).is_none() {
                            tx.put_object(ROOT, BODY, ObjType::Text)?;
                        }
                    }
                    Edit::SetBody(text) => {
                        Self::set_body(tx, text)?;
                    }
                    Edit::SetColour(colour) => {
                        // A name, not a number: the palette is fixed so a
                        // device that does not know one shows a plain card
                        // rather than the wrong shade. An empty name is a
                        // colour cleared for everyone, which is why the key is
                        // written rather than deleted.
                        tx.put(
                            ROOT,
                            COLOUR,
                            colour.as_ref().map(Colour::name).unwrap_or(""),
                        )?;
                    }
                    Edit::ToChecklist { items } => {
                        tx.put(ROOT, KIND, NoteKind::Checklist.as_str())?;
                        Self::set_body(tx, "")?;
                        for item in items {
                            let obj = tx.put_object(ROOT, item.id.encode(), ObjType::Map)?;
                            Self::set_item_text(tx, &obj, &item.text)?;
                            tx.put(&obj, CHECKED, item.checked)?;
                            tx.put(&obj, ORDER, item.order.as_str())?;
                            if item.heading {
                                tx.put(&obj, HEADING, true)?;
                            }
                        }
                    }
                    Edit::ToText { body, remove } => {
                        tx.put(ROOT, KIND, NoteKind::Text.as_str())?;
                        Self::set_body(tx, body)?;
                        for id in remove {
                            tx.delete(ROOT, id.encode())?;
                        }
                    }
                    Edit::AddAttachment { id, media, order } => {
                        let obj = tx.put_object(ROOT, attachment_key(*id), ObjType::Map)?;
                        tx.put(&obj, field::MEDIA, media.encode())?;
                        tx.put(&obj, field::ORDER, order.as_str())?;
                        tx.put(&obj, field::DESCRIPTION, "")?;
                    }
                    Edit::MoveAttachment { id, order } => {
                        if let Some((Value::Object(_), obj)) = tx.get(ROOT, attachment_key(*id))? {
                            tx.put(&obj, field::ORDER, order.as_str())?;
                        }
                    }
                    Edit::SetAttachmentDescription { id, description } => {
                        if let Some((Value::Object(_), obj)) = tx.get(ROOT, attachment_key(*id))? {
                            tx.put(&obj, field::DESCRIPTION, description.as_str())?;
                        }
                    }
                    Edit::RemoveAttachment { id } => {
                        if let Some((Value::Object(_), obj)) = tx.get(ROOT, attachment_key(*id))? {
                            tx.put(&obj, field::REMOVED, true)?;
                            let raw = match tx.get(&obj, field::MEDIA)? {
                                Some((Value::Scalar(s), _)) => match s.as_ref() {
                                    ScalarValue::Str(s) => s.to_string(),
                                    _ => String::new(),
                                },
                                _ => String::new(),
                            };
                            if let Ok(media) = serde_json::from_str::<Media>(&raw) {
                                tx.put(&obj, field::MEDIA, media.tombstone().encode())?;
                            }
                        }
                    }
                    Edit::AddTable(new) => Self::add_table(tx, new)?,
                    Edit::RemoveTable { id, text } => Self::remove_table(tx, *id, text.as_deref())?,
                    Edit::AddTableLine {
                        table,
                        axis,
                        id,
                        order,
                    } => {
                        if let Some(obj) = Self::table_obj(tx, *table) {
                            Self::add_line(tx, &obj, *axis, *id, order)?;
                        }
                    }
                    Edit::MoveTableLine {
                        table,
                        axis,
                        id,
                        order,
                    } => {
                        if let Some(obj) = Self::table_obj(tx, *table) {
                            if let Some((Value::Object(_), line)) =
                                tx.get(&obj, table::line_key(*axis, *id))?
                            {
                                tx.put(&line, table::field::ORDER, order.as_str())?;
                            }
                        }
                    }
                    Edit::RemoveTableLine { table, axis, id } => {
                        Self::remove_line(tx, *table, *axis, *id)?;
                    }
                    Edit::SetCell {
                        table,
                        row,
                        column,
                        text,
                    } => {
                        Self::set_cell(tx, &table::cell_key(*table, *row, *column), text)?;
                    }
                    Edit::SetMemberName { member, record } => {
                        tx.put(ROOT, name_key(*member), record.as_str())?;
                    }
                    Edit::SetMemberLeft { member, record } => {
                        tx.put(ROOT, left_key(*member), record.as_str())?;
                    }
                }
                Ok(())
            })
            .map_err(|e| map_err(e.error))?;

        Ok(self.doc.save_after(&heads))
    }

    fn apply_remote(&mut self, update: &[u8]) -> Result<()> {
        // Automerge identifies changes by hash, so re-applying one is a no-op.
        self.doc.load_incremental(update).map_err(map_err)?;
        Ok(())
    }

    fn merge_updates(updates: &[Vec<u8>]) -> Result<Vec<u8>> {
        // An update here is a run of change chunks, and `load_incremental` reads
        // any number of them back to back — so the chunks laid end to end *are*
        // the merge. No compression, which is Automerge's loss and not a reason
        // to decode and re-encode what it already accepts.
        Ok(updates.concat())
    }

    fn view(&self) -> NoteView {
        let title = match self.doc.get(ROOT, TITLE) {
            Ok(Some((Value::Scalar(s), _))) => match s.as_ref() {
                ScalarValue::Str(s) => s.to_string(),
                _ => String::new(),
            },
            _ => String::new(),
        };

        let kind = NoteKind::parse(&Self::str_at(&self.doc, &ROOT, KIND));
        let body = Self::body_obj(&self.doc)
            .and_then(|obj| self.doc.text(&obj).ok())
            .unwrap_or_default();

        let mut items = Vec::new();
        let mut dropped_items = Vec::new();
        let mut attachments = Vec::new();
        let mut retired_attachments = Vec::new();
        let mut raw_tables = Vec::new();
        for key in self.doc.keys(ROOT) {
            if key == TITLE || key == KIND || key == BODY || key == COLOUR {
                continue;
            }
            if let Some(id) = parse_attachment_key(&key) {
                if let Ok(Some((Value::Object(ObjType::Map), obj))) = self.doc.get(ROOT, &key) {
                    match attachment_view(
                        id,
                        &Self::str_at(&self.doc, &obj, field::MEDIA),
                        Self::str_at(&self.doc, &obj, field::ORDER),
                        Self::str_at(&self.doc, &obj, field::DESCRIPTION),
                        Self::bool_at(&self.doc, &obj, field::REMOVED),
                    ) {
                        Some(view) => attachments.push(view),
                        None => retired_attachments.push(id),
                    }
                }
                continue;
            }
            if let Some(id) = table::parse_table_key(&key) {
                if let Some(obj) = Self::table_obj(&self.doc, id) {
                    raw_tables.push((id, Self::raw_table(&self.doc, &obj)));
                }
                continue;
            }
            // Anything that is not a well-formed item ID is a key from a future
            // version of the app; ignore it rather than crash on it.
            let Ok(id) = ItemId::decode(&key) else {
                continue;
            };
            let Some(obj) = Self::item_obj(&self.doc, id) else {
                continue;
            };
            let text = Self::item_text(&self.doc, &obj);
            // Dropped and still blank is a row a screen tidied away. Dropped
            // with words in it is a peer who typed into it meanwhile: the words
            // win, and it is drawn again.
            if Self::bool_at(&self.doc, &obj, DROPPED) && text.trim().is_empty() {
                dropped_items.push(id);
                continue;
            }
            items.push(ItemView {
                id,
                text,
                checked: Self::bool_at(&self.doc, &obj, CHECKED),
                order: Self::str_at(&self.doc, &obj, ORDER),
                heading: Self::bool_at(&self.doc, &obj, HEADING),
            });
        }
        let mut tables = Vec::new();
        if !raw_tables.is_empty() {
            table::hide_stray_anchors(&mut items, &mut dropped_items);
            let anchors = Self::anchors(&self.doc);
            tables.extend(raw_tables.into_iter().filter_map(|(id, raw)| {
                table::table_view(id, raw, &anchors, |key| Self::cell_text(&self.doc, key))
            }));
            table::sort_tables(&mut tables);
        }
        sort_items(&mut items);
        sort_attachments(&mut attachments);
        retired_attachments.sort();
        dropped_items.sort();
        let colour_name = Self::str_at(&self.doc, &ROOT, COLOUR);
        // The key being there at all is the note having a colour of its own;
        // an empty name is a colour cleared for everyone.
        let colour_set = self.doc.get(ROOT, COLOUR).ok().flatten().is_some();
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
        self.doc
            .keys(ROOT)
            .filter_map(|key| {
                let member = parse_name_key(&key)?;
                Some((member, Self::str_at(&self.doc, &ROOT, &key)))
            })
            .collect()
    }

    fn member_leaves(&self) -> Vec<(crate::crypto::AuthorKey, String)> {
        self.doc
            .keys(ROOT)
            .filter_map(|key| {
                let member = parse_left_key(&key)?;
                Some((member, Self::str_at(&self.doc, &ROOT, &key)))
            })
            .collect()
    }

    fn live_media(&self) -> Option<Vec<crate::ids::MediaObjectId>> {
        let maps: Vec<(String, bool)> = self
            .doc
            .keys(ROOT)
            .filter(|key| parse_attachment_key(key).is_some())
            .filter_map(|key| match self.doc.get(ROOT, &key) {
                Ok(Some((Value::Object(ObjType::Map), obj))) => Some((
                    Self::str_at(&self.doc, &obj, field::MEDIA),
                    Self::bool_at(&self.doc, &obj, field::REMOVED),
                )),
                _ => None,
            })
            .collect();
        live_objects(maps)
    }

    fn snapshot(&self) -> Vec<u8> {
        self.doc.save()
    }

    fn merge_snapshot(&mut self, snapshot: &[u8]) -> Result<()> {
        // `load_incremental` reads a saved document as readily as a run of
        // changes, and skips every change it already has.
        self.apply_remote(snapshot)
    }

    fn missing_from(&self, base: &[u8]) -> Result<Option<Vec<u8>>> {
        let heads = Automerge::load(base)
            .map_err(|e| CoreError::Crdt(format!("loading snapshot: {e}")))?
            .get_heads();
        // Changes are identified by hash, so what the base lacks is exactly
        // the changes that are not among its heads' ancestors. This document
        // has merged the base, so every one of those heads is known here.
        if self.doc.get_changes(&heads).is_empty() {
            return Ok(None);
        }
        Ok(Some(self.doc.save_after(&heads)))
    }

    fn backend_name() -> &'static str {
        "automerge"
    }
}
