import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';

import '../../core/api/models.dart';
import '../../core/api/paperless_client.dart';

/// The pages of one PDF, as shown by the page editor.
abstract interface class PdfPageSource {
  int get pageCount;

  /// Renders the 1-based page [number] with its own orientation, fitted into the available space.
  Widget page(BuildContext context, int number);

  Future<void> dispose();
}

typedef PdfPageSourceLoader = Future<PdfPageSource> Function(
  PaperlessClient client,
  Document doc,
  CancelToken cancelToken,
);

/// Overridden in tests, which run without PDFium.
final pdfPageSourceProvider = Provider<PdfPageSourceLoader>((ref) => loadPdfrxPageSource);

/// Downloads the current original (the file the server edits; never a possibly stale offline copy).
Future<PdfPageSource> loadPdfrxPageSource(PaperlessClient client, Document doc, CancelToken cancelToken) async {
  final content = await client.documentBytes(doc.id, original: true, cancelToken: cancelToken);
  pdfrxFlutterInitialize();
  return _PdfrxPageSource(await PdfDocument.openData(content, sourceName: 'pages-${doc.id}'));
}

class _PdfrxPageSource implements PdfPageSource {
  _PdfrxPageSource(this.document);
  final PdfDocument document;

  @override
  int get pageCount => document.pages.length;

  @override
  Widget page(BuildContext context, int number) => PdfPageView(document: document, pageNumber: number);

  @override
  Future<void> dispose() => document.dispose();
}
