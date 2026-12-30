import 'dart:convert';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../api/document_query.dart';
import '../api/models.dart';

/// Local metadata of every document the user may see. Lists it can answer show at once and work without a
/// connection. The full text stays on the server.
class DocumentIndex {
  DocumentIndex(this._db);
  final Database _db;

  static const _table = 'documents';
  static const _scope = 'account_id = ?';

  static Future<void> createTable(Database db) async {
    await db.execute('''
      CREATE TABLE $_table(
        account_id TEXT NOT NULL,
        doc_id INTEGER NOT NULL,
        modified TEXT,
        json TEXT NOT NULL,
        title TEXT NOT NULL,
        correspondent INTEGER,
        document_type INTEGER,
        storage_path INTEGER,
        tags TEXT NOT NULL,
        created TEXT,
        added TEXT,
        asn INTEGER,
        page_count INTEGER,
        PRIMARY KEY(account_id, doc_id))''');
    await db.execute('CREATE INDEX documents_created ON $_table(account_id, created)');
    await db.execute('CREATE INDEX documents_added ON $_table(account_id, added)');
  }

  // ----------------------------------------------------------- contents

  /// Stores full metadata as sent by `PaperlessClient.offlineMetadata`/`documentsById` (without the text content).
  Future<void> put(String account, Iterable<Document> docs) async {
    final batch = _db.batch();
    for (final doc in docs) {
      batch.insert(_table, _row(account, doc), conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  static Map<String, Object?> _row(String account, Document doc) => {
    'account_id': account,
    'doc_id': doc.id,
    'modified': doc.version,
    'json': jsonEncode(doc.toJson()..remove('content')),
    'title': doc.title.toLowerCase(),
    'correspondent': doc.correspondent,
    'document_type': doc.documentType,
    'storage_path': doc.storagePath,
    'tags': ',${doc.tags.join(',')},',
    'created': doc.created == null ? null : ymd(doc.created!),
    'added': doc.added == null ? null : _localTime(doc.added!),
    'asn': doc.archiveSerialNumber,
    'page_count': doc.pageCount,
  };

  static String _localTime(DateTime time) => time.toLocal().toIso8601String();

  Future<Map<int, String?>> versions(String account) async {
    final rows = await _db.query(_table, columns: ['doc_id', 'modified'], where: _scope, whereArgs: [account]);
    return {for (final r in rows) r['doc_id'] as int: r['modified'] as String?};
  }

  Future<List<Document>> get(String account, Iterable<int> ids) async {
    if (ids.isEmpty) return const [];
    final rows = await _db.query(
      _table,
      columns: ['json'],
      where: '$_scope AND doc_id IN (${ids.join(',')})',
      whereArgs: [account],
    );
    return rows.map(_document).toList();
  }

  static Document _document(Map<String, Object?> row) =>
      Document.fromJson(jsonDecode(row['json'] as String) as Map<String, dynamic>);

  /// Documents added or dated on or after [since], newest first.
  Future<List<Document>> recent(String account, DateTime since) async {
    final day = ymd(since);
    final rows = await _db.query(
      _table,
      columns: ['json'],
      where: '$_scope AND (added >= ? OR created >= ?)',
      whereArgs: [account, day, day],
      orderBy: 'MAX(COALESCE(added, created), COALESCE(created, added)) DESC, doc_id DESC',
    );
    return rows.map(_document).toList();
  }

  /// Forgets [ids] and drops them from every stored result page.
  Future<void> remove(String account, Set<int> ids) async {
    if (ids.isEmpty) return;
    final batch = _db.batch();
    for (final id in ids) {
      batch
        ..delete(_table, where: '$_scope AND doc_id = ?', whereArgs: [account, id])
        ..delete('kv_cache', where: "$_scope AND key LIKE 'doc.$id.%'", whereArgs: [account])
        ..delete('kv_cache', where: '$_scope AND key = ?', whereArgs: [account, 'offline.$id']);
    }
    final pages = await _db.query(
      'kv_cache',
      where: "$_scope AND (key LIKE 'docs.%' OR key IN ('inbox.page1', 'widget.inbox'))",
      whereArgs: [account],
    );
    for (final page in pages) {
      final value = jsonDecode(page['json'] as String);
      final list = value is Map ? value['results'] : value;
      if (list is! List) continue;
      final before = list.length;
      list.removeWhere((d) => d is Map && ids.contains(d['id']));
      if (list.length == before) continue;
      if (value is Map && value['count'] is int) value['count'] = (value['count'] as int) - (before - list.length);
      batch.update(
        'kv_cache',
        {'json': jsonEncode(value)},
        where: '$_scope AND key = ?',
        whereArgs: [account, page['key']],
      );
    }
    await batch.commit(noResult: true);
  }

  Future<void> clear(String account) => _db.delete(_table, where: _scope, whereArgs: [account]);

  // ----------------------------------------------------------- queries

  /// Documents matching [query]. A text is looked up word by word in title, correspondent, type, tags, date and
  /// archive serial number, whatever kind of search the query asks the server for.
  /// Null when the filter needs the server.
  Future<Paginated<Document>?> query(
    String account,
    DocumentQuery query,
    DocumentNames names, {
    int offset = 0,
    int limit = 25,
  }) async {
    if (query.moreLikeId != null || query.customFieldQuery != null) return null;
    final where = <String>[_scope];
    final args = <Object?>[account];
    void add(String condition, [List<Object?> values = const []]) {
      where.add('($condition)');
      args.addAll(values);
    }

    String anyTag(Iterable<int> ids) => ids.isEmpty ? '0' : ids.map((id) => "tags LIKE '%,$id,%'").join(' OR ');
    String anyOf(String column, Iterable<int> ids) => '$column IN (${ids.join(',')})';

    if (query.tagIds.isNotEmpty) {
      if (query.tagMatch == TagMatch.any) {
        add(anyTag(query.tagIds));
      } else {
        for (final id in query.tagIds) {
          add(anyTag([id]));
        }
      }
    }
    if (query.excludedTagIds.isNotEmpty) add('NOT (${anyTag(query.excludedTagIds)})');
    if (query.withoutTags) add("tags = ',,'");
    if (query.withoutCorrespondent) {
      add('correspondent IS NULL');
    } else if (query.correspondentIds.isNotEmpty) {
      add(anyOf('correspondent', query.correspondentIds));
    }
    if (query.withoutDocumentType) {
      add('document_type IS NULL');
    } else if (query.documentTypeIds.isNotEmpty) {
      add(anyOf('document_type', query.documentTypeIds));
    }
    if (query.storagePathIds.isNotEmpty) add(anyOf('storage_path', query.storagePathIds));
    if (query.inInbox != null) add('${query.inInbox! ? '' : 'NOT '}(${anyTag(names.inboxTagIds)})');
    if (query.createdFrom != null) add('created >= ?', [ymd(query.createdFrom!)]);
    if (query.createdTo != null) add('created <= ?', [ymd(query.createdTo!)]);
    if (query.addedFrom != null) add('added >= ?', [ymd(query.addedFrom!)]);
    if (query.addedTo != null) add('substr(added, 1, 10) <= ?', [ymd(query.addedTo!)]);
    if (query.asn != null) add('asn = ?', [query.asn]);

    for (final word in query.text.toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty)) {
      final any = <String>["title LIKE ? ESCAPE '\\'"];
      final values = <Object?>['%${word.replaceAllMapped(RegExp(r'[\\%_]'), (m) => '\\${m[0]}')}%'];
      Iterable<int> named(Map<int, String> map) =>
          map.entries.where((e) => e.value.toLowerCase().contains(word)).map((e) => e.key);
      any
        ..add(anyOf('correspondent', named(names.correspondents)))
        ..add(anyOf('document_type', named(names.documentTypes)))
        ..add(anyTag(named(names.tags)));
      final number = int.tryParse(RegExp(r'^(?:asn)?#?(\d+)$').firstMatch(word)?[1] ?? '');
      if (number != null) {
        any.add('asn = ?');
        values.add(number);
      }
      final date = datePrefix(word);
      if (date != null) {
        any.add('created LIKE ?');
        values.add('$date%');
      }
      add(any.join(' OR '), values);
    }

    final condition = where.join(' AND ');
    final count = (await _db.rawQuery('SELECT COUNT(*) AS n FROM $_table WHERE $condition', args)).first['n'] as int;
    final rows = await _sorted(query, names, condition, args, offset, limit);
    return Paginated(
      count: count,
      results: rows.map(_document).toList(),
      next: offset + rows.length < count ? 'local' : null,
    );
  }

  Future<List<Map<String, Object?>>> _sorted(
    DocumentQuery query,
    DocumentNames names,
    String condition,
    List<Object?> args,
    int offset,
    int limit,
  ) async {
    // Relevance only exists on the server: newest first instead.
    final direction = query.sortReverse || query.sortField == SortField.score ? 'DESC' : 'ASC';
    // PostgreSQL puts missing values last in ascending and first in descending order.
    String order(String column) => '($column IS NULL) $direction, $column $direction, doc_id $direction';
    final byName = switch (query.sortField) {
      SortField.correspondent => ('correspondent', names.correspondents),
      SortField.documentType => ('document_type', names.documentTypes),
      _ => null,
    };
    if (byName == null) {
      final column = switch (query.sortField) {
        SortField.added => 'added',
        SortField.modified => 'modified',
        SortField.title => 'title',
        SortField.asn => 'asn',
        SortField.pageCount => 'page_count',
        _ => 'created',
      };
      return _db.query(
        _table,
        columns: ['json'],
        where: condition,
        whereArgs: args,
        orderBy: order(column),
        limit: limit,
        offset: offset,
      );
    }
    // Names live in the label lists: rank them here and let SQLite sort by the rank.
    final (column, map) = byName;
    final ranked = map.entries.toList()..sort((a, b) => a.value.toLowerCase().compareTo(b.value.toLowerCase()));
    final rank = ranked.isEmpty
        ? column
        : 'CASE $column ${[for (final (i, e) in ranked.indexed) 'WHEN ${e.key} THEN $i'].join(' ')} END';
    return _db.rawQuery(
      'SELECT json, $rank AS name_rank FROM $_table WHERE $condition ORDER BY ${order('name_rank')} LIMIT ? OFFSET ?',
      [...args, limit, offset],
    );
  }

  /// The `YYYY-MM-DD` prefix meant by a typed date: `2026`, `2026-03`, `03.2026`, `3/2026`, `15.3.2026`.
  static String? datePrefix(String word) {
    if (RegExp(r'^(19|20)\d\d(-(\d\d)(-\d\d)?)?$').hasMatch(word)) return word;
    final match = RegExp(r'^(?:(\d{1,2})[./])?(\d{1,2})[./]((?:19|20)\d\d)$').firstMatch(word);
    if (match == null) return null;
    String two(String v) => v.padLeft(2, '0');
    return [match[3]!, two(match[2]!), if (match[1] != null) two(match[1]!)].join('-');
  }
}

/// Names behind the ids in [DocumentIndex], from the cached label lists.
class DocumentNames {
  const DocumentNames({
    this.tags = const {},
    this.correspondents = const {},
    this.documentTypes = const {},
    this.inboxTagIds = const {},
  });

  final Map<int, String> tags;
  final Map<int, String> correspondents;
  final Map<int, String> documentTypes;
  final Set<int> inboxTagIds;
}
