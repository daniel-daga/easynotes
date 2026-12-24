/// Where attachments come from and where a copy goes: the platform's own
/// pickers and save dialogs, behind an interface so that a screen test can
/// hand the editor files without a dialog in the way.
///
/// The bytes of an image are always read here, because a thumbnail has to be
/// made from them ([makeThumbnail]). A sound file on a device is handed over
/// by path instead, so a 50 MB recording is read a chunk at a time by the core
/// rather than copied whole across the bridge; a browser has no paths, and
/// hands over bytes. A PDF goes the way of a sound file: what its row shows is
/// read by PDFium from the path ([readDocument]).
library;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;

import 'document_preview.dart';
import 'thumbnail_web_stub.dart'
    if (dart.library.js_interop) 'thumbnail_web.dart'
    as web_thumb;

/// One file a person chose.
@immutable
class PickedFile {
  const PickedFile({required this.name, this.bytes, this.path});

  final String name;

  /// The whole file, when it was read.
  final Uint8List? bytes;

  /// Where it is on this device's disk, when it was not.
  final String? path;
}

/// Where a person chose to save a file, for something that writes it there as
/// it is made rather than handing over its bytes.
sealed class SaveTarget {
  const SaveTarget();
}

/// A path on this device's disk.
class PathTarget extends SaveTarget {
  const PathTarget(this.path);

  final String path;
}

/// An open file, which is what Android's save dialog leads to: it names a
/// document, and the app that keeps it may not have a path for it. Whatever
/// writes to [fd] closes it, so it is good for one write.
class DescriptorTarget extends SaveTarget {
  const DescriptorTarget({required this.fd, required this.uri});

  final int fd;

  /// The document, for [AttachmentFiles.discard].
  final String uri;
}

abstract interface class AttachmentFiles {
  /// Images the person chose, in the order they chose them; empty if they
  /// cancelled.
  Future<List<PickedFile>> pickImages();

  /// Sound files, likewise.
  Future<List<PickedFile>> pickAudio();

  /// PDFs, likewise.
  Future<List<PickedFile>> pickDocuments();

  /// Whether [scanDocument] works here: on a phone whose system has a scanner.
  Future<bool> canScan();

  /// Paper to a PDF with the system's scanner, or null if the person cancelled.
  /// It is a file of the app's own, for [discardScan] once it is attached.
  Future<PickedFile?> scanDocument();

  /// Delete what [scanDocument] made.
  Future<void> discardScan(PickedFile scan);

  /// Offer [bytes] to be saved as [name]. False if the person cancelled.
  Future<bool> save(String name, String mime, Uint8List bytes);

  /// Whether [chooseTarget] works here. A browser has no file to write into,
  /// and iOS only copies out a file that is finished; both take [save].
  bool get savesInPlace;

  /// Ask where to save [name], for a file that is written there as it is made.
  /// Null if the person cancelled. The file is there afterwards, and empty.
  Future<SaveTarget?> chooseTarget(String name, String mime);

  /// Remove the file at [target], which could not be finished.
  Future<void> discard(SaveTarget target);

  /// One file to restore a backup from: where it is on a device, and its bytes
  /// in a browser. Null if the person cancelled.
  Future<PickedFile?> pickBackup();

  /// A preview of [image] for the gallery, or null if it cannot be made:
  /// [makeThumbnail], for anything but a test.
  Future<Uint8List?> thumbnail(Uint8List image);

  /// What a PDF's row shows of it: [readDocument], for anything but a test.
  Future<DocumentPreview> preview(PickedFile document);
}

/// The platform's pickers, through `file_picker`.
class DeviceAttachmentFiles implements AttachmentFiles {
  const DeviceAttachmentFiles();

  @override
  Future<List<PickedFile>> pickImages() async => [
    for (final file in await FilePicker.pickFiles(type: FileType.image))
      // The core refuses an image over 20 MB, so do not read one first.
      if ((file.lengthSync() ?? await file.length() ?? 0) <= _maxImageBytes)
        PickedFile(name: file.name, bytes: await file.readAsBytes()),
  ];

  @override
  Future<List<PickedFile>> pickAudio() async =>
      _byPath(await FilePicker.pickFiles(type: FileType.audio));

  @override
  Future<List<PickedFile>> pickDocuments() async => _byPath(
    await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['pdf'],
    ),
  );

  static const _scanner = MethodChannel('eu.fraisl.easynotes/document_scanner');

  @override
  Future<bool> canScan() async {
    if (kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS) {
      return false;
    }
    try {
      return await _scanner.invokeMethod<bool>('available') ?? false;
    } on Object {
      return false;
    }
  }

  @override
  Future<PickedFile?> scanDocument() async {
    final path = await _scanner.invokeMethod<String>('scan');
    return path == null
        ? null
        : PickedFile(name: scanName(DateTime.now()), path: path);
  }

  @override
  Future<void> discardScan(PickedFile scan) =>
      _scanner.invokeMethod<void>('discard', {'path': scan.path});

  /// Files that nothing here has to read first: by path where there is one.
  static Future<List<PickedFile>> _byPath(List<PlatformFile> files) async => [
    for (final file in files)
      kIsWeb || file.path == null
          ? PickedFile(name: file.name, bytes: await file.readAsBytes())
          : PickedFile(name: file.name, path: file.path),
  ];

  @override
  Future<PickedFile?> pickBackup() async {
    final picked = await FilePicker.pickFiles();
    if (picked.isEmpty) return null;
    final file = picked.first;
    // Android and iOS hand over a copy in the app's cache, so there is a path
    // whichever app the file came from.
    final path = kIsWeb ? null : file.path;
    return path == null
        ? PickedFile(name: file.name, bytes: await file.readAsBytes())
        : PickedFile(name: file.name, path: path);
  }

  @override
  Future<bool> save(String name, String mime, Uint8List bytes) async =>
      await FilePicker.saveFile(fileName: name, bytes: bytes, mimeType: mime) !=
      null;

  static const _saveFile = MethodChannel('eu.fraisl.easynotes/save_file');

  @override
  bool get savesInPlace =>
      !kIsWeb && defaultTargetPlatform != TargetPlatform.iOS;

  @override
  Future<SaveTarget?> chooseTarget(String name, String mime) async {
    if (defaultTargetPlatform == TargetPlatform.android) {
      final made = await _saveFile.invokeMapMethod<String, Object?>('create', {
        'name': name,
        'mime': mime,
      });
      if (made == null) return null;
      return DescriptorTarget(
        fd: made['fd']! as int,
        uri: made['uri']! as String,
      );
    }
    // The desktop pickers write the bytes to the path they were given and
    // then say which it was; with none, that is all they do.
    final uri = await FilePicker.saveFile(
      fileName: name,
      bytes: Uint8List(0),
      mimeType: mime,
    );
    return uri == null ? null : PathTarget(uri.toFilePath());
  }

  @override
  Future<void> discard(SaveTarget target) async {
    switch (target) {
      case PathTarget():
        // The core has removed it.
        break;
      case DescriptorTarget(:final uri):
        await _saveFile.invokeMethod<void>('delete', {'uri': uri});
    }
  }

  @override
  Future<Uint8List?> thumbnail(Uint8List image) => makeThumbnail(image);

  @override
  Future<DocumentPreview> preview(PickedFile document) =>
      readDocument(bytes: document.bytes, path: document.path);
}

/// What a scan made at [time] is called. No colon: it is also the name a copy
/// is saved under.
String scanName(DateTime time) {
  String two(int n) => '$n'.padLeft(2, '0');
  return 'Scan ${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}.${two(time.minute)}.pdf';
}

/// The longest side of a thumbnail, as the core holds it.
const thumbnailEdge = 512;

/// The core refuses an image over this many bytes or pixels
/// (`MAX_IMAGE_BYTES` and `MAX_IMAGE_PIXELS` in `core/src/attachment.rs`).
const _maxImageBytes = 20 << 20;
const _maxImagePixels = 40_000_000;

/// The largest thumbnail the core accepts.
const _thumbnailBytes = 256 << 10;

/// A preview of an image, made here because the core has no decoder: at most
/// [thumbnailEdge] pixels a side, turned the way the camera meant, with the
/// original's metadata — which may say where it was taken — left behind.
///
/// Null for anything this cannot decode. The image is still attached, just
/// without a preview; the gallery then shows the original.
Future<Uint8List?> makeThumbnail(Uint8List image) =>
    kIsWeb ? web_thumb.makeWebThumbnail(image) : compute(_thumbnail, image);

Uint8List? _thumbnail(Uint8List bytes) {
  try {
    // The size is in the header; a decoder would allocate `width * height * 4`
    // bytes, which a small file can make huge.
    final header = img.findDecoderForData(bytes)?.startDecode(bytes);
    if (header == null || header.width * header.height > _maxImagePixels) {
      return null;
    }
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return null;
    final upright = img.bakeOrientation(decoded);
    final longest = upright.width > upright.height
        ? upright.width
        : upright.height;
    final scaled = longest <= thumbnailEdge
        ? upright
        : upright.width >= upright.height
        ? img.copyResize(
            upright,
            width: thumbnailEdge,
            interpolation: img.Interpolation.average,
          )
        : img.copyResize(
            upright,
            height: thumbnailEdge,
            interpolation: img.Interpolation.average,
          );
    scaled.exif = img.ExifData();
    return encodeThumbnail(scaled);
  } on Object {
    return null;
  }
}

/// [picture] as a JPEG the core accepts for a thumbnail, or null if it stays
/// too large. It must be within [thumbnailEdge] already.
Uint8List? encodeThumbnail(img.Image picture) {
  for (final quality in [80, 60, 40]) {
    final jpeg = img.encodeJpg(picture, quality: quality);
    if (jpeg.length <= _thumbnailBytes) return jpeg;
  }
  return null;
}
