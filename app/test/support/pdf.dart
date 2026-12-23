import 'dart:convert';
import 'dart:typed_data';

/// A real PDF of [pages] portrait pages, each with a black square on it.
Uint8List pdf({int pages = 2}) {
  final out = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  void object(String body) {
    offsets.add(out.length);
    out.write('${offsets.length} 0 obj\n$body\nendobj\n');
  }

  object('<< /Type /Catalog /Pages 2 0 R >>');
  final kids = [for (var i = 0; i < pages; i++) '${4 + i} 0 R'].join(' ');
  object('<< /Type /Pages /Kids [$kids] /Count $pages >>');
  const square = '20 20 100 100 re f';
  object('<< /Length ${square.length} >>\nstream\n$square\nendstream');
  for (var i = 0; i < pages; i++) {
    object(
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 300] '
      '/Resources << >> /Contents 3 0 R >>',
    );
  }
  final xref = out.length;
  out.write('xref\n0 ${offsets.length + 1}\n0000000000 65535 f \n');
  for (final at in offsets) {
    out.write('${'$at'.padLeft(10, '0')} 00000 n \n');
  }
  out.write(
    'trailer\n<< /Size ${offsets.length + 1} /Root 1 0 R >>\n'
    'startxref\n$xref\n%%EOF\n',
  );
  return ascii.encode(out.toString());
}

/// One empty page that takes the password "geheim" to open.
final Uint8List lockedPdf = base64Decode(
  'JVBERi0xLjYKJb/3ov4KMSAwIG9iago8PCAvUGFnZXMgMiAwIFIgL1R5cGUgL0NhdGFsb2cgPj4K'
  'ZW5kb2JqCjIgMCBvYmoKPDwgL0NvdW50IDEgL0tpZHMgWyAzIDAgUiBdIC9UeXBlIC9QYWdlcyA+'
  'PgplbmRvYmoKMyAwIG9iago8PCAvQ29udGVudHMgNCAwIFIgL01lZGlhQm94IFsgMCAwIDIwMCAz'
  'MDAgXSAvUGFyZW50IDIgMCBSIC9SZXNvdXJjZXMgPDwgPj4gL1R5cGUgL1BhZ2UgPj4KZW5kb2Jq'
  'CjQgMCBvYmoKPDwgL0xlbmd0aCAzMiAvRmlsdGVyIC9GbGF0ZURlY29kZSA+PgpzdHJlYW0KQMe7'
  'd3vwm7BXWdS/Z4pkal7l2wlW8GFSSI/uMfWaoSAKZW5kc3RyZWFtCmVuZG9iago1IDAgb2JqCjw8'
  'IC9DRiA8PCAvU3RkQ0YgPDwgL0F1dGhFdmVudCAvRG9jT3BlbiAvQ0ZNIC9BRVNWMiAvTGVuZ3Ro'
  'IDE2ID4+ID4+IC9GaWx0ZXIgL1N0YW5kYXJkIC9MZW5ndGggMTI4IC9PIDxhOTNlZWYwOWEwMzhh'
  'ZWYxZjlmMmU0Yzg5MDEwZTFiMGZhNmIyNTdhNmYxOGQ3ZjlkNDQxNGNkMWIyY2FiZjM0PiAvT0Ug'
  'PD4gL1AgLTEwMjggL1IgNCAvU3RtRiAvU3RkQ0YgL1N0ckYgL1N0ZENGIC9VIDw3NWFlMTJjYmVi'
  'N2MzZTcyNWYyNDUxZDkzNWIwNDJmOTAwMjE0NDY5OTBiOWU0MTE0MDcxYTRkOTEwNDk4NGMxPiAv'
  'VUUgPD4gL1YgNCA+PgplbmRvYmoKeHJlZgowIDYKMDAwMDAwMDAwMCA2NTUzNSBmIAowMDAwMDAw'
  'MDE1IDAwMDAwIG4gCjAwMDAwMDAwNjQgMDAwMDAgbiAKMDAwMDAwMDEyMyAwMDAwMCBuIAowMDAw'
  'MDAwMjI5IDAwMDAwIG4gCjAwMDAwMDAzMzIgMDAwMDAgbiAKdHJhaWxlciA8PCAvUm9vdCAxIDAg'
  'UiAvU2l6ZSA2IC9JRCBbPDEzODg1OGUyNGZlODhhYjA3Mjc3M2ZkODBlMmFkMzgyPjwxMzg4NThl'
  'MjRmZTg4YWIwNzI3NzNmZDgwZTJhZDM4Mj5dIC9FbmNyeXB0IDUgMCBSID4+CnN0YXJ0eHJlZgo2'
  'NDgKJSVFT0YK',
);
