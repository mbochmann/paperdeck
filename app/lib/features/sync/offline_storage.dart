import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/accounts/session.dart';
import '../../core/storage/app_settings.dart';
import '../../core/storage/cache_db.dart';
import '../../core/storage/document_store.dart';
import '../../core/storage/file_vault.dart';
import '../../core/storage/thumbnail_cache.dart';

export '../../core/storage/document_store.dart';

final offlineRootProvider = Provider((ref) => getApplicationSupportDirectory);

final documentStoreProvider = Provider(
  (ref) => DocumentStore(ref.watch(cacheDbProvider), ref.watch(offlineRootProvider)),
);

/// Space used by the parts of the cache that can be cleared: cached documents of all accounts (the size limit applies
/// to all of them together) and the thumbnails.
final cacheUsageProvider = FutureProvider.autoDispose<int>(
  (ref) async => await ref.watch(documentStoreProvider).cachedBytes() + await ThumbnailCache.sizeBytes(),
);

final documentCacheLimitProvider = Provider<int>(
  (ref) => ref.watch(appSettingsProvider.select((s) => s.documentCacheMb)) * 1024 * 1024,
);

final storageUsageProvider = FutureProvider.autoDispose<int>((ref) async {
  final id = ref.watch(activeAccountProvider).id;
  final db = ref.watch(cacheDbProvider);
  final dir = offlineDirectory(await ref.watch(offlineRootProvider)(), id);
  var total = await db.cacheSizeBytes(accountId: id) + await ThumbnailCache.sizeBytes(accountId: id);
  if (await dir.exists()) {
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File) {
        final stat = await entity.stat();
        if (stat.type == FileSystemEntityType.file) total += stat.size;
      }
    }
  }
  return total;
});

Future<void> clearLocalData(DocumentStore store, String id) async {
  await store.clearFiles(id);
  await store.db.clearAccount(id, keepUploads: true);
}

class MissingOfflineFile implements Exception {}

String offlineKey(int id) => 'offline.$id';

/// Export without contacting the server. Keep file contents off the UI isolate.
/// Older, manually saved files may have only the local index metadata.
Future<int> writeOfflineZip(CacheDb db, String accountId, File target) async {
  if (await db.accessDenied(accountId)) return 0;
  final entries = <({String path, int id, String json})>[];
  for (final doc in await db.offlineDocs(accountId, cached: false)) {
    final file = File(doc.path);
    if (!await file.exists() || await file.length() != doc.size) {
      throw MissingOfflineFile();
    }
    final metadata = (await db.get(accountId, offlineKey(doc.docId)))?.value;
    entries.add((
      path: file.path,
      id: doc.docId,
      json: jsonEncode({
        if (metadata is Map<String, dynamic>) ...metadata,
        'id': doc.docId,
        'modified': doc.modified,
        'size': doc.size,
        'downloaded_at': doc.downloadedAt.toUtc().toIso8601String(),
      }),
    ));
  }
  if (entries.isEmpty) return 0;
  final cipher = db.files.cipher;
  await Isolate.run(() async {
    final files = FileVault(cipher);
    final zip = ZipFileEncoder()..create(target.path, level: ZipFileEncoder.store);
    try {
      for (final item in entries) {
        final content = await files.read(File(item.path));
        zip.addArchiveFile(ArchiveFile.bytes('documents/${item.id}${p.extension(item.path)}', content));
        zip.addArchiveFile(ArchiveFile.string('metadata/${item.id}.json', item.json));
      }
    } finally {
      zip.closeSync();
    }
  });
  return entries.length;
}
