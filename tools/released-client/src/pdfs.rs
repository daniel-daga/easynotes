//! A released app on a note with a PDF on it
//! ([ADR 0027](../../../docs/decisions.md#adr-0027)).
//!
//! It cannot show the PDF. What matters is that it leaves it alone, and that
//! the base it makes for the relay still names the PDF's bytes: a relay frees
//! what no base names.

use crate::{new, old};
use current::attachment::seal::seal_whole;
use current::attachment::{ContentKey, Media, MediaFormat, Thumbnail, Variant, MEDIA_VERSION};
use current::ids::AttachmentId;

fn attach(device: &mut new::Device, name: &str, format: MediaFormat) -> Media {
    let (key, id) = (ContentKey::random(), AttachmentId::random());
    let seal = |variant| {
        let sealed = seal_whole(&key, device.id, id, variant, b"bytes", 1 << 20);
        sealed.unwrap().0
    };
    let media = Media {
        v: MEDIA_VERSION,
        format,
        name: name.into(),
        width: None,
        height: None,
        duration_ms: None,
        pages: (format == MediaFormat::Pdf).then_some(2),
        original: seal(Variant::Original),
        thumbnail: Some(Thumbnail {
            media: seal(Variant::Thumbnail),
            format: MediaFormat::Png,
            width: 362,
            height: 512,
        }),
        key: Some(key),
    };
    device
        .core
        .add_attachment(device.id, id, media.clone())
        .unwrap();
    media
}

fn meet(ann: &mut new::Device, ben: &mut old::Device) {
    let (from_ann, from_ben) = (ann.news(), ben.news());
    ben.hears(&from_ann);
    ann.hears(&from_ben);
    assert_eq!(ann.body(), ben.body(), "the versions disagree");
}

/// A picture and a PDF, and somebody who has not updated.
fn a_pdf_between_them() -> (new::Device, old::Device, Vec<Media>) {
    let mut ann = new::Device::with_note("the lease");
    let mut ben = old::Device::joining(&ann.blob());
    let media = vec![
        attach(&mut ann, "door.png", MediaFormat::Png),
        attach(&mut ann, "lease.pdf", MediaFormat::Pdf),
    ];
    meet(&mut ann, &mut ben);
    (ann, ben, media)
}

fn objects(media: &[Media]) -> Vec<String> {
    let mut all = Vec::new();
    for m in media {
        all.push(m.original.object.encode());
        all.extend(m.thumbnail.iter().map(|t| t.media.object.encode()));
    }
    all.sort();
    all
}

/// What the new app sees on the note, descriptors and all.
fn whole(device: &new::Device) -> Vec<Media> {
    let view = device.core.view(device.id).unwrap();
    view.attachments.into_iter().map(|a| a.media).collect()
}

#[test]
fn it_passes_over_the_pdf_and_leaves_it_on_the_note() {
    let (mut ann, mut ben, media) = a_pdf_between_them();
    assert_eq!(ben.attachments(), (vec!["door.png".into()], 1));

    ben.types("the lease, signed");
    ben.switches_to(old::NoteKind::Checklist);
    ben.core.compact(ben.id).unwrap();
    meet(&mut ann, &mut ben);
    assert_eq!(whole(&ann), media);
}

#[test]
fn the_base_it_makes_keeps_the_pdf_and_its_bytes() {
    let (mut ann, mut ben, media) = a_pdf_between_them();
    let mut kept = ben.keeps();
    kept.sort();
    assert_eq!(kept, objects(&media));

    let mut cem = new::Device::joining(&ann.blob());
    cem.hears(&[ben.base()]);
    assert_eq!(whole(&cem), media);
    assert_eq!(ann.keeps().len(), kept.len());
}

#[test]
fn it_has_the_pdf_once_it_is_updated() {
    let (_, mut ben, media) = a_pdf_between_them();
    ben.core.compact(ben.id).unwrap();
    let (rows, id, sent) = ben.closed();
    let ben = old::Device::started_on(rows, &id, sent);
    let (rows, id, sent) = ben.closed();

    let mut ben = new::Device::started_on(rows, &id, sent);
    assert_eq!(whole(&ben), media);
    let card = ben.core.notes().unwrap().remove(0);
    assert_eq!((card.images, card.documents), (1, 1));
}
