/// A PDF from a note, whole, drawn by PDFium inside the app
/// ([ADR 0027](../../../docs/decisions.md#adr-0027)).
///
/// It never leaves the app to be looked at: the bytes are handed over in
/// memory, no other app is asked and no file is written. What a PDF asks for
/// is not done either: its links do nothing, and PDFium here runs no scripts.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';

import '../core/attachments.dart';
import 'attachments.dart';

/// One PDF, page under page. It follows [documents] rather than keeping a
/// copy, and closes when the PDF is removed, here or by someone else.
class DocumentViewer extends StatefulWidget {
  const DocumentViewer({
    super.key,
    required this.documents,
    required this.initial,
    required this.read,
    required this.transfers,
    required this.onAction,
    required this.onRetry,
  });

  final Stream<List<AttachmentView>> documents;
  final AttachmentView initial;
  final AttachmentReader read;

  /// What the transfer queue says, now and at every change: the PDF may still
  /// have to be downloaded. Null for a note in no library.
  final Stream<List<AttachmentTransfer>>? transfers;

  /// Carried out by the screen that opened this.
  final Future<void> Function(AttachmentView, AttachmentAction) onAction;
  final VoidCallback onRetry;

  @override
  State<DocumentViewer> createState() => _DocumentViewerState();
}

class _DocumentViewerState extends State<DocumentViewer> {
  late AttachmentView _document = widget.initial;
  StreamSubscription<List<AttachmentView>>? _documentWatch;
  StreamSubscription<List<AttachmentTransfer>>? _transferWatch;
  List<AttachmentTransfer> _transfers = const [];
  Uint8List? _bytes;
  bool _failed = false;
  bool _gone = false;
  int _asked = 0;

  @override
  void initState() {
    super.initState();
    _documentWatch = widget.documents.listen(_follow);
    _transferWatch = widget.transfers?.listen((transfers) {
      if (!mounted) return;
      setState(() => _transfers = transfers);
      // A transfer moved, so the file may have arrived.
      if (_bytes == null) unawaited(_load());
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    unawaited(_documentWatch?.cancel());
    unawaited(_transferWatch?.cancel());
    super.dispose();
  }

  void _follow(List<AttachmentView> documents) {
    if (!mounted || _gone) return;
    final now = documents.where((d) => d.id == _document.id).firstOrNull;
    if (now != null) {
      setState(() => _document = now);
      return;
    }
    _gone = true;
    // This route and not the top one, which may be a dialog over it.
    if (ModalRoute.of(context) case final route? when route.isActive) {
      Navigator.of(context).removeRoute(route);
    }
  }

  Future<void> _load() async {
    final asked = ++_asked;
    try {
      final bytes = await widget.read(_document.id);
      if (!mounted || asked != _asked || _bytes != null) return;
      setState(() {
        _bytes = bytes;
        _failed = false;
      });
    } on Object {
      if (!mounted || asked != _asked) return;
      setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(_document.name, overflow: TextOverflow.ellipsis),
      actions: [
        IconButton(
          key: const Key('attachment-save'),
          tooltip: 'Save a copy',
          icon: const Icon(Icons.download_outlined),
          onPressed: () =>
              widget.onAction(_document, AttachmentAction.saveCopy),
        ),
        AttachmentMenu(
          pending: _document.pending,
          describe: false,
          onAction: (action) => widget.onAction(_document, action),
        ),
      ],
    ),
    body: _body(context),
  );

  Widget _body(BuildContext context) {
    final bytes = _bytes;
    if (bytes != null) {
      return PdfViewer.data(
        bytes,
        // What the renderer tells documents apart by. The ID, not the name:
        // two files can share a name.
        sourceName: _document.id,
        params: PdfViewerParams(
          backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
          errorBannerBuilder: (_, error, _, _) => _Message(
            error is PdfPasswordException
                ? 'This PDF has a password, so it can\'t be shown here. '
                      'You can save a copy and open it in another app.'
                : 'This PDF can\'t be shown here. '
                      'You can still save a copy.',
          ),
        ),
      );
    }
    if (_failed) return const _Message('Couldn\'t read this PDF.');
    final status = attachmentStatus(_document, _transfers);
    if (status == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return _Message(
      status.text,
      progress: status.progress,
      onRetry: status.retry ? widget.onRetry : null,
    );
  }
}

class _Message extends StatelessWidget {
  const _Message(this.text, {this.progress, this.onRetry});

  final String text;
  final double? progress;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (progress case final progress?) ...[
            CircularProgressIndicator(value: progress),
            const SizedBox(height: 16),
          ],
          Text(text, textAlign: TextAlign.center),
          if (onRetry case final retry?)
            TextButton(onPressed: retry, child: const Text('Retry')),
        ],
      ),
    ),
  );
}
