import '../api/document_query.dart';
import '../api/models.dart';
import '../storage/cache_db.dart';
import 'repository.dart';

/// Set (with its time) whenever the local index matches the server's list of documents completely.
const indexSyncedKey = 'index.synced';

const documentPageSize = 25;

/// A page of [query] from the local index, or null when the index is not complete yet or cannot answer the filter.
Future<Cached<Paginated<Document>>?> localDocuments(
  CacheDb db,
  String accountId,
  DocumentQuery query, {
  int offset = 0,
}) async {
  if (await db.accessDenied(accountId)) return null;
  final synced = (await db.get(accountId, indexSyncedKey))?.updatedAt;
  if (synced == null) return null;
  final names = await storedNames(db, accountId);
  final page = await db.documents.query(accountId, query, names, offset: offset, limit: documentPageSize);
  return page == null ? null : Cached(page, updatedAt: synced);
}
