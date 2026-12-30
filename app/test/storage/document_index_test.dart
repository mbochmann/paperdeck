import 'package:flutter_test/flutter_test.dart';
import 'package:paperdeck/core/api/document_query.dart';
import 'package:paperdeck/core/api/models.dart';
import 'package:paperdeck/core/storage/cache_db.dart';
import 'package:paperdeck/core/storage/document_index.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  late CacheDb db;
  const names = DocumentNames(
    tags: {1: 'Eingang', 2: 'Steuer 2025', 12: 'Auto'},
    correspondents: {5: 'Stadtwerke Müller', 6: 'Autohaus'},
    documentTypes: {8: 'Rechnung', 9: 'Vertrag'},
    inboxTagIds: {1},
  );

  Document doc(int id, String title, {List<int> tags = const [], int? by, int? type, String? date, int? asn}) =>
      Document(
        id: id,
        title: title,
        tags: tags,
        correspondent: by,
        documentType: type,
        created: date == null ? null : DateTime.parse(date),
        archiveSerialNumber: asn,
      );

  setUp(() async {
    db = await CacheDb.open(inMemoryDatabasePath, factory: databaseFactoryFfi);
    await db.documents.put('a', [
      doc(1, 'Strom Januar', tags: [2], by: 5, type: 8, date: '2026-01-15', asn: 7),
      doc(2, 'ÜBERGABE 100%', tags: [1, 12], by: 6, type: 9, date: '2025-03-02'),
      doc(3, 'Notiz', date: '2025-03-20'),
    ]);
    await db.documents.put('b', [doc(1, 'Fremdes Konto', asn: 7)]);
  });
  tearDown(() => db.close());

  Future<List<int>> ids(DocumentQuery query) async =>
      (await db.documents.query('a', query, names))!.results.map((d) => d.id).toList();

  test('finds words in title, names, tags, date and archive number, never in another account', () async {
    for (final (text, expected) in [
      ('strom', [1]),
      ('übergabe', [2]),
      ('100%', [2]),
      ('0%', [2]),
      ('_', <int>[]),
      ('müller', [1]),
      ('vertrag', [2]),
      ('steuer rechnung', [1]),
      ('auto', [2]),
      ('2025-03', [3, 2]),
      ('03.2025', [3, 2]),
      ('2.3.2025', [2]),
      ('7', [1]),
      ('asn7', [1]),
      ('fremdes', <int>[]),
      ("'; DROP TABLE documents", <int>[]),
    ]) {
      expect(await ids(DocumentQuery(text: text, sortReverse: true)), expected, reason: text);
    }
  });

  test('filters like the server', () async {
    expect(await ids(const DocumentQuery(tagIds: {1, 2}, tagMatch: TagMatch.any)), unorderedEquals([1, 2]));
    expect(await ids(const DocumentQuery(tagIds: {1, 2}, tagMatch: TagMatch.all)), isEmpty);
    expect(await ids(const DocumentQuery(tagIds: {2})), [1], reason: 'tag 12 is not tag 2');
    expect(await ids(const DocumentQuery(excludedTagIds: {2})), unorderedEquals([2, 3]));
    expect(await ids(const DocumentQuery(withoutTags: true)), [3]);
    expect(await ids(const DocumentQuery(withoutCorrespondent: true)), [3]);
    expect(await ids(const DocumentQuery(correspondentIds: {5, 6})), unorderedEquals([1, 2]));
    expect(await ids(const DocumentQuery(inInbox: true)), [2]);
    expect(await ids(const DocumentQuery(inInbox: false)), unorderedEquals([1, 3]));
    expect(await ids(DocumentQuery(createdFrom: DateTime(2025, 3, 20), createdTo: DateTime(2026))), [3]);
    expect(await db.documents.query('a', const DocumentQuery(moreLikeId: 1), names), isNull);
  });

  test('sorts by date, by name and pages', () async {
    expect(await ids(const DocumentQuery(sortField: SortField.created, sortReverse: true)), [1, 3, 2]);
    expect(await ids(const DocumentQuery(sortField: SortField.correspondent, sortReverse: false)), [2, 1, 3]);
    const query = DocumentQuery(sortField: SortField.created, sortReverse: true);
    final first = (await db.documents.query('a', query, names, limit: 2))!;
    expect((first.count, first.hasMore), (3, true));
    final second = (await db.documents.query('a', query, names, limit: 2, offset: 2))!;
    expect(second.results.single.id, 2);
    expect(second.hasMore, isFalse);
  });

  test('removed documents also leave stored result pages', () async {
    await db.put('a', 'docs.x', {
      'count': 2,
      'results': [
        {'id': 1, 'title': 'Strom Januar'},
        {'id': 3, 'title': 'Notiz'},
      ],
    });
    await db.put('a', 'doc.1.notes', []);
    await db.put('a', 'doc.13.notes', []);
    await db.documents.remove('a', {1});
    final page = (await db.get('a', 'docs.x'))!.value as Map;
    expect(page['count'], 1);
    expect((page['results'] as List).single['id'], 3);
    expect(await db.get('a', 'doc.1.notes'), isNull);
    expect(await db.get('a', 'doc.13.notes'), isNotNull);
    expect(await db.documents.versions('b'), hasLength(1));
  });
}
