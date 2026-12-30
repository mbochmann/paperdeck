import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:path/path.dart' as p;

import '../api/api_exception.dart';
import '../api/models.dart';
import '../api/paperless_client.dart';
import 'cache_cipher.dart';
import 'cache_db.dart';
import 'file_vault.dart';
import 'thumbnail_cache.dart';

Directory offlineDirectory(Directory root, String id) => Directory(p.join(root.path, 'offline', id));

/// Document files on this device: copies the user keeps and copies cached because a document was opened or preloaded.
/// Both live in the same table and folder; only cached ones give way when [trim] needs space.
class DocumentStore {
  DocumentStore(this.db, this.root);
  final CacheDb db;
  final Future<Directory> Function() root;

  /// Counts removals of whole accounts (id null) and of single documents, so that a download that was under way does not
  /// bring anything back.
  final _removals = <(String, int?), int>{};

  void _removed(String account, [int? id]) => _removals.update((account, id), (n) => n + 1, ifAbsent: () => 1);

  (int?, int?) _state(String account, int id) => (_removals[(account, null)], _removals[(account, id)]);

  Future<Directory> _directory(String account) async => offlineDirectory(await root(), account);

  /// The stored copy, if its file is complete.
  Future<OfflineDoc?> find(String account, int id) async {
    final copy = await db.offline(account, id);
    if (copy == null || copy.size <= 0) return null;
    return (await File(copy.path).stat()).size == copy.size ? copy : null;
  }

  /// Content of a stored copy. A damaged file is dropped and answered with null, so that it is downloaded again.
  Future<Uint8List?> read(OfflineDoc copy) async {
    try {
      final bytes = await db.files.read(File(copy.path));
      await db.touchOffline(copy.accountId, copy.docId);
      return bytes;
    } on BrokenCacheFile {
      await discard(copy);
    } on FileSystemException {
      await discard(copy);
    }
    return null;
  }

  /// The archived file of [doc]: the stored copy when it is current, else a download that is stored within [limit]
  /// bytes. An outdated copy is used when the server cannot be reached. With [fresh], a stored copy that turned out to be
  /// unusable is replaced; it stays until the new one is complete.
  Future<Uint8List> open(
    PaperlessClient client,
    String account,
    Document doc, {
    required int limit,
    bool fresh = false,
    void Function(int received, int total)? onProgress,
    CancelToken? token,
  }) async {
    final copy = await find(account, doc.id);
    final denied = await db.accessDenied(account);
    final current = copy != null && !denied && !fresh && !_outdated(copy, doc);
    if (current) {
      final bytes = await read(copy);
      if (bytes != null) return bytes;
    }
    try {
      if (limit > 0 || (copy != null && !copy.cached)) {
        final stored = await _downloadForReading(client, account, doc, onProgress, token);
        if (stored != null) {
          await trim(limit);
          return stored;
        }
      }
      return await client.documentBytes(doc.id, onProgress: onProgress, cancelToken: token);
    } on ApiException catch (e) {
      if (current || denied || fresh || copy == null || !e.isUnavailable || (token?.isCancelled ?? false)) rethrow;
      return await read(copy) ?? (throw e);
    }
  }

  /// Null when the file could not be stored (no space left).
  Future<Uint8List?> _downloadForReading(
    PaperlessClient client,
    String account,
    Document doc,
    void Function(int received, int total)? onProgress,
    CancelToken? token,
  ) async {
    try {
      final stored = await download(client, account, doc, cached: true, onProgress: onProgress, token: token);
      return stored == null ? null : await read(stored);
    } on FileSystemException {
      return null;
    }
  }

  static bool _outdated(OfflineDoc copy, Document doc) {
    final stored = DateTime.tryParse(copy.modified ?? '');
    return stored != null && doc.modified != null && stored.isBefore(doc.modified!);
  }

  /// Marks a damaged copy for the next download. Kept documents stay kept: the entry remains, the file goes.
  Future<void> discard(OfflineDoc copy) async {
    await _deleteFile(copy.path);
    if (copy.cached) await db.removeOffline(copy.accountId, copy.docId);
  }

  /// Downloads the archived version of [doc] into the store. An existing copy is only replaced by a complete one.
  Future<OfflineDoc?> download(
    PaperlessClient client,
    String account,
    Document doc, {
    bool viaView = false,
    bool cached = false,
    DateTime? lastUsed,
    void Function(int received, int total)? onProgress,
    CancelToken? token,
  }) async {
    final before = _state(account, doc.id);
    final dir = await _directory(account);
    await dir.create(recursive: true);
    final old = await db.offline(account, doc.id);
    // The final name depends on the response, so the download first gets a name of its own.
    final incoming = File(p.join(dir.path, '.${doc.id}-${DateTime.now().microsecondsSinceEpoch}.part'));
    FileSystemException? disk;
    var size = 0;
    var received = 0;
    try {
      final String? name;
      try {
        name = await client.readDocument(
          doc.id,
          (content) async {
            try {
              size = await db.files.write(
                incoming,
                content.map((chunk) {
                  received += chunk.length;
                  return chunk;
                }),
              );
            } on FileSystemException catch (e) {
              disk = e;
              rethrow;
            }
          },
          onProgress: onProgress,
          cancelToken: token,
        );
      } on ApiException {
        if (disk != null) throw disk!;
        rethrow;
      }
      if ((token?.isCancelled ?? false) || before != _state(account, doc.id)) return null;
      if (received == 0) throw ApiException(ApiErrorKind.server);
      final ext = p.extension(name ?? doc.archivedFileName ?? doc.originalFileName ?? '').toLowerCase();
      final safe = RegExp(r'^\.[a-z0-9]{1,12}$').hasMatch(ext) ? ext : (doc.isPdf ? '.pdf' : '.bin');
      final path = p.join(dir.path, '${doc.id}$safe');
      // "Keep offline" may have been chosen while a cached copy was on its way.
      final current = await db.offline(account, doc.id);
      final keep = cached && current != null && !current.cached;
      await incoming.rename(path);
      if (before != _state(account, doc.id)) {
        await _deleteFile(path);
        return null;
      }
      await db.putOffline(
        account,
        doc.id,
        path,
        size,
        doc.version,
        viaView: keep ? current.viaView : viaView,
        cached: cached && !keep,
        lastUsed: lastUsed,
      );
      if (old != null && old.path != path) await _deleteFile(old.path);
      return await db.offline(account, doc.id);
    } finally {
      if (await incoming.exists()) await incoming.delete();
    }
  }

  Future<void> remove(String account, int id) async {
    _removed(account, id);
    final old = await db.offline(account, id);
    if (old != null) await _deleteFile(old.path);
    await db.removeOffline(account, id);
    await db.delete(account, 'offline.$id');
  }

  /// Removes everything stored about documents that were deleted or are no longer visible to the user.
  Future<void> purge(String account, Set<int> ids) async {
    if (ids.isEmpty) return;
    for (final id in ids) {
      _removed(account, id);
    }
    await db.documents.remove(account, ids);
    for (final id in ids) {
      await remove(account, id);
    }
    await ThumbnailCache.remove(account, ids);
  }

  /// Everything about documents of an account, after the server refused the whole list.
  Future<void> purgeAll(String account) async {
    _removed(account);
    final ids = {
      ...(await db.documents.versions(account)).keys,
      for (final copy in await db.offlineDocs(account)) copy.docId,
    };
    await purge(account, ids);
    for (final prefix in ['docs.', 'doc.', 'offline.', 'inbox.', 'index.', 'view.', 'widget.']) {
      await db.deletePrefix(account, prefix);
    }
    await ThumbnailCache.clear(accountId: account);
  }

  /// Bytes used by cached (not kept) documents.
  Future<int> cachedBytes() async => (await db.cachedDocs()).fold<int>(0, (sum, d) => sum + d.size);

  /// Removes the least recently used cached documents until they fit into [limit] bytes.
  Future<void> trim(int limit) async {
    final docs = await db.cachedDocs();
    var used = docs.fold<int>(0, (sum, d) => sum + d.size);
    for (final doc in docs) {
      if (used <= limit) return;
      // The entry goes first: a copy the user chose to keep in this moment stays.
      if (await db.removeCached(doc.accountId, doc.docId)) await _deleteFile(doc.path);
      used -= doc.size;
    }
  }

  Future<void> clearCached() => trim(0);

  /// Removes all files of an account.
  Future<void> clearFiles(String account) async {
    _removed(account);
    await _deleteFolder(await _directory(account));
    await ThumbnailCache.clear(accountId: account);
  }

  /// Removes what is left of accounts that do not exist any more, and of downloads that were cut off.
  Future<void> tidy(Set<String> accounts) async {
    await db.keepAccounts(accounts);
    for (final parent in [Directory(p.join((await root()).path, 'offline')), await ThumbnailCache.root()]) {
      if (!await parent.exists()) continue;
      for (final entry in await parent.list(followLinks: false).toList()) {
        if (entry is! Directory) continue;
        if (!accounts.contains(p.basename(entry.path))) {
          await _deleteFolder(entry);
          continue;
        }
        for (final file in await entry.list(followLinks: false).toList()) {
          if (file is! File || !FileVault.isPartial(file.path)) continue;
          final age = DateTime.now().difference((await file.stat()).modified);
          if (age > const Duration(hours: 1)) await file.delete();
        }
      }
    }
  }

  /// A file written at this very moment makes a recursive delete fail: try again.
  static Future<void> _deleteFolder(Directory dir) async {
    for (var attempt = 0; await dir.exists(); attempt++) {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        if (attempt == 2) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  Future<void> _deleteFile(String path) async {
    // Only files of the store itself, whatever the table says.
    final file = File(path);
    if (p.isWithin(p.join((await root()).path, 'offline'), path) && await file.exists()) await file.delete();
  }
}
