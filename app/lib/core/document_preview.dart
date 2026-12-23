/// What a PDF's row shows, read on the device that adds it: a picture of the
/// first page and how many pages there are. The core has no PDF reader, and
/// the other devices take these from the note
/// ([ADR 0027](../../../docs/decisions.md#adr-0027)).
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:pdfrx/pdfrx.dart';

import 'attachment_files.dart';

/// Both null for a PDF that could not be read here.
@immutable
class DocumentPreview {
  const DocumentPreview({this.thumbnail, this.pages});

  final Uint8List? thumbnail;
  final int? pages;
}

/// How long a PDF may take. It is attached either way, so one that is slow to
/// draw must not hold up the person adding it.
const _patience = Duration(seconds: 20);

/// Read the PDF in [bytes], or at [path] on this device.
///
/// Never throws: a PDF with a password, or a damaged one, is attached without
/// a preview, and the viewer says what is wrong with it.
Future<DocumentPreview> readDocument({Uint8List? bytes, String? path}) async {
  try {
    return await _read(bytes, path).timeout(_patience);
  } on Object {
    return const DocumentPreview();
  }
}

Future<DocumentPreview> _read(Uint8List? bytes, String? path) async {
  await pdfrxFlutterInitialize();
  final document = bytes == null
      ? await PdfDocument.openFile(path!, useProgressiveLoading: true)
      : await PdfDocument.openData(bytes, useProgressiveLoading: true);
  try {
    final pages = document.pages;
    if (pages.isEmpty) return const DocumentPreview();
    Uint8List? thumbnail;
    try {
      thumbnail = await _picture(pages.first);
    } on Object {
      // The page count is still worth having.
    }
    return DocumentPreview(thumbnail: thumbnail, pages: pages.length);
  } finally {
    await document.dispose();
  }
}

Future<Uint8List?> _picture(PdfPage page) async {
  final scale = thumbnailEdge / math.max(page.width, page.height);
  // A page can be any shape, and a strip must still be a pixel wide.
  int edge(double points) =>
      (points * scale).round().clamp(1, thumbnailEdge).toInt();
  final width = edge(page.width);
  final height = edge(page.height);
  final drawn = await page.render(
    width: width,
    height: height,
    fullWidth: width.toDouble(),
    fullHeight: height.toDouble(),
  );
  if (drawn == null) return null;
  try {
    return await compute(_encode, (
      drawn.width,
      drawn.height,
      Uint8List.fromList(drawn.pixels),
    ));
  } finally {
    drawn.dispose();
  }
}

Uint8List? _encode((int, int, Uint8List) drawn) {
  final (width, height, pixels) = drawn;
  return encodeThumbnail(
    img.Image.fromBytes(
      width: width,
      height: height,
      bytes: pixels.buffer,
      numChannels: 4,
      order: img.ChannelOrder.bgra,
    ),
  );
}
