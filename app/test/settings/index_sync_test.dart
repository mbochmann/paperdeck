import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperdeck/core/api/api_exception.dart';
import 'package:paperdeck/core/api/paperless_client.dart';
import 'package:paperdeck/core/storage/cache_db.dart';
import 'package:paperdeck/core/storage/document_store.dart';
import 'package:paperdeck/features/sync/index_sync.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/fake_adapter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Directory root;
  late CacheDb db;
  late DocumentStore store;
  late FakeAdapter adapter;
  late PaperlessClient client;
  late Map<int, String> server; // id -> modified
  late Set<int> hiddenFromList;
  FakeResponse? listAnswer;
  void Function()? whileListing;

  Map<String, Object> json(int id) => {
    'id': id,
    'title': 'Doc $id',
    'modified': server[id]!,
    'archived_file_name': 'x.pdf',
  };
  Future<IndexChanges> sync() => syncIndex(client, 'a', store, CancelToken());
  Future<Set<int>> known() async => (await db.documents.versions('a')).keys.toSet();
  Future<void> keep(int id) async {
    final doc = (await db.documents.get('a', [id])).single;
    await store.download(client, 'a', doc);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('index');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => '${root.path}/cache',
    );
    db = await CacheDb.open(inMemoryDatabasePath, factory: databaseFactoryFfi);
    store = DocumentStore(db, () async => root);
    server = {1: '2026-01-01T00:00:00Z', 2: '2026-01-01T00:00:00Z'};
    hiddenFromList = {};
    listAnswer = null;
    whileListing = null;
    adapter = FakeAdapter()
      ..on('GET', '/api/documents/', (r) {
        final wanted = r.query['id__in']?.split(',').map(int.parse).toSet();
        if (wanted == null && listAnswer != null) return listAnswer!;
        final ids = [
          for (final id in server.keys)
            if (wanted?.contains(id) ?? !hiddenFromList.contains(id)) id,
        ];
        final answer = FakeResponse(200, json: {'count': ids.length, 'results': ids.map(json).toList()});
        if (wanted == null) whileListing?.call();
        return answer;
      });
    for (final id in [1, 2, 3]) {
      adapter.on('GET', '/api/documents/$id/download/', (_) => FakeResponse(200, bytes: utf8.encode('%PDF $id')));
    }
    client = PaperlessClient(baseUrl: '', token: '', dio: fakeDio(adapter));
  });
  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });

  test('loads only what changed and removes what is gone, with its file', () async {
    await sync();
    await keep(1);
    adapter.requests.clear();
    expect((await sync()).changed, isEmpty);
    expect(adapter.requests, hasLength(1));

    server = {2: '2026-02-01T00:00:00Z', 3: '2026-02-01T00:00:00Z'};
    final changes = await sync();
    expect(changes.changed, {2, 3});
    expect(changes.gone, {1});
    expect(await known(), {2, 3});
    expect(await db.offline('a', 1), isNull);
    expect(Directory('${root.path}/offline/a').listSync(), isEmpty);
  });

  test('a document the list skipped while it changed is asked for again and stays', () async {
    await sync();
    await keep(2);
    hiddenFromList = {2};
    final changes = await sync();
    expect(changes.gone, isEmpty);
    expect(changes.current, {1, 2});
    expect((await db.offline('a', 2))!.cached, isFalse);
  });

  test('a document uploaded and kept during the sync is left alone', () async {
    await sync();
    whileListing = () => server[3] = '2026-03-01T00:00:00Z';
    server[2] = '2026-02-01T00:00:00Z';
    late IndexChanges changes;
    await Future.wait([
      sync().then((c) => changes = c),
      db.putOffline('a', 3, '${root.path}/offline/a/3.pdf', 5, null),
    ]);
    expect(changes.gone, isNot(contains(1)));
    expect(await db.offline('a', 3), isNotNull);
  });

  test('withdrawn access empties the account, a refusing proxy or a broken server does not', () async {
    await sync();
    await keep(1);
    for (final answer in [
      FakeResponse(403, bytes: utf8.encode('<html>blocked</html>')),
      FakeResponse(502),
      FakeResponse(200, json: {'count': 5, 'results': <Object>[]}),
    ]) {
      listAnswer = answer;
      await expectLater(sync(), throwsA(isA<ApiException>()));
      await purgeIfRefused(client, 'a', store);
      expect(await known(), {1, 2});
      expect(await store.find('a', 1), isNotNull);
    }
    listAnswer = FakeResponse(403, json: {'detail': 'No permission'});
    await purgeIfRefused(client, 'a', store);
    expect(await known(), isEmpty);
    expect(await db.offlineDocs('a'), isEmpty);
  });
}
