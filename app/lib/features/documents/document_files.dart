import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/accounts/session.dart';
import '../../core/api/models.dart';
import '../../core/api/paperless_client.dart';
import '../../core/storage/local_storage.dart';
import '../sync/offline_storage.dart';

/// Capture the account and client together, before any file or network awaits.
class DocumentFiles {
  DocumentFiles(WidgetRef ref)
    : client = ref.read(clientProvider),
      account = ref.read(activeAccountProvider).id,
      store = ref.read(documentStoreProvider),
      limit = ref.read(documentCacheLimitProvider);
  final PaperlessClient client;
  final String account;
  final DocumentStore store;
  final int limit;

  /// The file content, from the stored copy if there is a current one. Kept in memory: no readable copy is written.
  /// [fresh] replaces a stored copy that turned out to be unusable.
  Future<Uint8List> bytes(
    Document doc, {
    bool original = false,
    bool fresh = false,
    ProgressCallback? progress,
    CancelToken? token,
  }) => original && doc.hasArchive
      ? client.documentBytes(doc.id, original: true, onProgress: progress, cancelToken: token)
      : store.open(client, account, doc, limit: limit, fresh: fresh, onProgress: progress, token: token);

  static String fileName(Document doc, {required bool original}) {
    final name = original ? doc.originalFileName : doc.archivedFileName ?? doc.originalFileName;
    final safe = p.basename(name ?? '').replaceAll(RegExp(r'[\x00-\x1f\\/:*?"<>|]'), '_').trim();
    final pdf = original ? doc.mimeType == 'application/pdf' : doc.isPdf;
    final fallback = '${doc.id}.${pdf ? 'pdf' : 'bin'}';
    return safe.isEmpty || safe == '.' || safe == '..' ? fallback : safe;
  }

  Future<void> save(Document doc, {required bool original}) async {
    await FilePicker.saveFile(
      fileName: fileName(doc, original: original),
      bytes: await bytes(doc, original: original),
      mimeType: original ? doc.mimeType ?? 'application/octet-stream' : 'application/pdf',
    );
  }

  /// Other apps need readable files: they are written to the app's private cache and removed afterwards.
  Future<void> share(BuildContext context, List<Document> docs, {required bool original}) async {
    final dir = await (await getApplicationCacheDirectory()).createTemp('paperdeck-');
    try {
      final files = <XFile>[];
      for (final doc in docs) {
        // share_plus copies all attachments into one folder on Android.
        final name = '${docs.length > 1 ? '${doc.id}-' : ''}${fileName(doc, original: original)}';
        final output = File(p.join(dir.path, name));
        await output.writeAsBytes(await bytes(doc, original: original));
        if (!context.mounted) return;
        files.add(XFile(output.path, mimeType: original ? doc.mimeType : 'application/pdf'));
      }
      if (!context.mounted) return;
      final box = context.findRenderObject()! as RenderBox;
      await SharePlus.instance.share(
        ShareParams(files: files, sharePositionOrigin: box.localToGlobal(Offset.zero) & box.size),
      );
    } finally {
      await dir.delete(recursive: true);
      sweepSharedFilesLater().ignore();
    }
  }
}
