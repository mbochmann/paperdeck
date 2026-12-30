import 'package:dio/dio.dart';

import '../../core/api/api_exception.dart';
import '../../core/api/models.dart';
import '../../core/api/paperless_client.dart';
import '../../core/data/local_documents.dart';
import '../../core/storage/document_store.dart';
import '../../core/storage/thumbnail_cache.dart';

/// What a sync of the local index found.
typedef IndexChanges = ({Set<int> current, Set<int> changed, Set<int> gone});

/// Brings the local metadata in line with the server: asks for every id with its modification time, loads what changed
/// and removes everything stored about documents the server does not list any more.
///
/// The list may change while it is read page by page, so documents missing in it are asked for once more by their id
/// before anything is removed.
Future<IndexChanges> syncIndex(PaperlessClient client, String account, DocumentStore store, CancelToken token) async {
  final index = store.db.documents;
  // Read first: whatever is stored while this runs is newer than the list below and none of its business.
  final known = await index.versions(account);
  final stored = {...known.keys, for (final copy in await store.db.offlineDocs(account)) copy.docId};
  final Map<int, String?> remote;
  try {
    remote = await _versions(client, token);
  } on ApiException catch (e) {
    // Access to documents was withdrawn as a whole.
    if (e.kind == ApiErrorKind.forbidden && e.fromPaperless) await store.purgeAll(account);
    rethrow;
  }
  final changed = {
    for (final e in remote.entries)
      if (!known.containsKey(e.key) || known[e.key] != e.value) e.key,
  };
  // Newest first, so that the documents most likely to be looked for are there early.
  final wanted = changed.toList()..sort((a, b) => b.compareTo(a));
  final missing = <int>{};
  for (var i = 0; i < wanted.length; i += 100) {
    final batch = wanted.skip(i).take(100).toList();
    final docs = await client.documentsById(batch, cancelToken: token);
    _stopIfCancelled(token);
    await index.put(account, docs);
    missing.addAll(batch.toSet().difference({for (final d in docs) d.id}));
  }
  final current = remote.keys.toSet().difference(missing);
  final gone = stored.difference(current);
  final doubtful = gone.toList();
  for (var i = 0; i < doubtful.length; i += 100) {
    final docs = await client.documentsById(doubtful.skip(i).take(100).toList(), cancelToken: token);
    _stopIfCancelled(token);
    await index.put(account, docs);
    final there = {for (final d in docs) d.id};
    current.addAll(there);
    gone.removeAll(there);
  }
  _stopIfCancelled(token);
  await store.purge(account, gone);
  if (changed.isNotEmpty) {
    final versions = await index.versions(account);
    await ThumbnailCache.prune(account, {for (final e in versions.entries) e.key: e.value ?? ''});
  }
  await store.db.put(account, indexSyncedKey, true);
  return (current: current, changed: changed, gone: gone);
}

/// After one document list was refused: asks for all documents without any filter, and removes everything stored about
/// documents only if Paperless refuses that as well.
Future<void> purgeIfRefused(PaperlessClient client, String account, DocumentStore store) async {
  try {
    await client.documentVersions(page: 1);
  } on ApiException catch (e) {
    if (e.kind == ApiErrorKind.forbidden && e.fromPaperless) await store.purgeAll(account);
  }
}

/// Never answers with a partial or changing listing: documents missing in it would be removed.
Future<Map<int, String?>> _versions(PaperlessClient client, CancelToken token) async {
  final versions = <int, String?>{};
  int? expected;
  for (var page = 1; ; page++) {
    final result = await client.documentVersions(page: page, cancelToken: token);
    _stopIfCancelled(token);
    expected ??= result.count;
    if (result.count != expected) throw ApiException(ApiErrorKind.server);
    for (final Document doc in result.results) {
      if (doc.id <= 0 || versions.containsKey(doc.id)) throw ApiException(ApiErrorKind.server);
      versions[doc.id] = doc.version;
    }
    if (result.hasMore && result.results.isNotEmpty) continue;
    if (result.hasMore || versions.length != expected) throw ApiException(ApiErrorKind.server);
    return versions;
  }
}

void _stopIfCancelled(CancelToken token) {
  if (token.isCancelled) throw ApiException(ApiErrorKind.cancelled);
}
