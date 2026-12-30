import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperdeck/core/api/api_exception.dart';
import 'package:paperdeck/core/api/models.dart';
import 'package:paperdeck/core/api/paperless_client.dart';
import 'package:paperdeck/core/storage/cache_cipher.dart';
import 'package:paperdeck/core/storage/cache_db.dart';
import 'package:paperdeck/core/storage/document_store.dart';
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
  const limit = 1 << 20;

  Document doc(int id, [int day = 1]) =>
      Document(id: id, title: 'Doc $id', modified: DateTime.utc(2026, 1, day), archivedFileName: '$id.pdf');

  int downloads(int id) => adapter.requests.where((r) => r.path == '/api/documents/$id/download/').length;
  void serve(int id, FakeResponse Function() response) =>
      adapter.on('GET', '/api/documents/$id/download/', (_) => response());
  Future<String> open(Document d, {String account = 'a', int limit = limit}) async =>
      utf8.decode(await store.open(client, account, d, limit: limit));

  setUp(() async {
    root = await Directory.systemTemp.createTemp('store');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => '${root.path}/cache',
    );
    db = await CacheDb.open(
      '${root.path}/cache.db',
      factory: databaseFactoryFfi,
      cipher: CacheCipher(await CacheCipher.newKey()),
    );
    store = DocumentStore(db, () async => root);
    adapter = FakeAdapter();
    client = PaperlessClient(baseUrl: '', token: '', dio: fakeDio(adapter));
    for (final id in [1, 2, 3]) {
      serve(id, () => FakeResponse(200, bytes: utf8.encode('%PDF $id')));
    }
  });
  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });

  test('a document is downloaded once, also for offline use, and again when it changed', () async {
    expect(await open(doc(1)), '%PDF 1');
    serve(1, () => throw const SocketException('offline'));
    expect(await open(doc(1)), '%PDF 1');
    expect(downloads(1), 1);
    expect(await open(doc(1, 2)), '%PDF 1', reason: 'outdated, but the best there is without a connection');
    serve(1, () => FakeResponse(200, bytes: utf8.encode('%PDF new')));
    expect(await open(doc(1, 2)), '%PDF new');
    expect(await open(doc(1, 2)), '%PDF new');
    expect(downloads(1), 3);
  });

  test('withdrawn access is not covered up by an outdated copy', () async {
    await open(doc(1));
    serve(1, () => FakeResponse(403, json: {'detail': 'No permission'}));
    await expectLater(open(doc(1, 2)), throwsA(isA<ApiException>()));
  });

  test('while the account is refused no stored copy is handed out', () async {
    await open(doc(1));
    await db.setAccessDenied('a', denied: true);
    serve(1, () => throw const SocketException('offline'));
    await expectLater(open(doc(1)), throwsA(isA<ApiException>()));
    await db.setAccessDenied('a', denied: false);
    expect(await open(doc(1)), '%PDF 1');
  });

  test('a download that ends after its document was removed leaves nothing', () async {
    adapter.on('GET', '/api/documents/1/download/', (_) {
      store.purge('a', {1}).ignore();
      return FakeResponse(200, bytes: utf8.encode('%PDF 1'));
    });
    expect(await store.download(client, 'a', doc(1)), isNull);
    expect(await db.offline('a', 1), isNull);
    expect(Directory('${root.path}/offline/a').listSync(), isEmpty);
  });

  test('removing another document does not disturb a download', () async {
    adapter.on('GET', '/api/documents/1/download/', (_) {
      store.purge('a', {2}).ignore();
      return FakeResponse(200, bytes: utf8.encode('%PDF 1'));
    });
    expect(await store.download(client, 'a', doc(1)), isNotNull);
    expect(await store.find('a', 1), isNotNull);
  });

  test('withdrawn access during the very first download leaves nothing', () async {
    adapter.on('GET', '/api/documents/1/download/', (_) {
      store.purgeAll('a').ignore();
      return FakeResponse(200, bytes: utf8.encode('%PDF 1'));
    });
    expect(await store.download(client, 'a', doc(1)), isNull);
    expect(await store.find('a', 1), isNull);
  });

  test('a copy the viewer refuses is replaced, and stays while there is no connection', () async {
    await store.download(client, 'a', doc(1));
    serve(1, () => throw const SocketException('offline'));
    await expectLater(store.open(client, 'a', doc(1), limit: limit, fresh: true), throwsA(isA<ApiException>()));
    expect(await open(doc(1)), '%PDF 1');
    serve(1, () => FakeResponse(200, bytes: utf8.encode('%PDF again')));
    expect(utf8.decode(await store.open(client, 'a', doc(1), limit: limit, fresh: true)), '%PDF again');
    expect((await store.find('a', 1))!.cached, isFalse);
  });

  test('a copy kept at the last moment is not evicted', () async {
    await open(doc(1));
    expect(await db.keepOffline('a', 1), isTrue);
    expect(await db.removeCached('a', 1), isFalse);
    await store.clearCached();
    expect(await db.keepOffline('a', 2), isFalse);
    expect(await store.find('a', 1), isNotNull);
  });

  test('tidying removes accounts that are gone and old partial downloads', () async {
    await open(doc(1));
    await open(doc(2), account: 'gone');
    await db.put('gone', 'labels.tags', []);
    final partial = File('${root.path}/offline/a/.9-1.part')..writeAsBytesSync([1]);
    partial.setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 2)));
    await store.tidy({'a'});
    expect(partial.existsSync(), isFalse);
    expect(Directory('${root.path}/offline/gone').existsSync(), isFalse);
    expect(await db.offlineDocs('gone'), isEmpty);
    expect(await db.get('gone', 'labels.tags'), isNull);
    expect(await store.find('a', 1), isNotNull);
  });

  test('a damaged copy is noticed and downloaded again', () async {
    await open(doc(1));
    final file = File((await db.offline('a', 1))!.path);
    final bytes = await file.readAsBytes();
    await file.writeAsBytes(bytes..[bytes.length - 3] ^= 1);
    expect(await open(doc(1)), '%PDF 1');
    expect(downloads(1), 2);
    await file.writeAsBytes([1, 2]);
    expect(await open(doc(1)), '%PDF 1');
    expect(downloads(1), 3);
  });

  test('an incomplete download is never stored', () async {
    serve(
      1,
      () => FakeResponse(
        200,
        bytes: utf8.encode('%PDF'),
        headers: {
          'content-length': ['100'],
        },
      ),
    );
    await expectLater(open(doc(1)), throwsA(isA<ApiException>()));
    expect(await db.offline('a', 1), isNull);
    expect(Directory('${root.path}/offline/a').listSync(), isEmpty);
  });

  test('the least recently used document gives way, kept ones never do', () async {
    await store.download(client, 'a', doc(1));
    final size = (await db.offline('a', 1))!.size;
    await open(doc(2), limit: 2 * size);
    await open(doc(3), limit: 2 * size);
    await open(doc(2), limit: 2 * size);
    serve(4, () => FakeResponse(200, bytes: utf8.encode('%PDF 4')));
    await open(doc(4), limit: 2 * size);
    expect((await db.offlineDocs('a')).map((d) => d.docId), unorderedEquals([1, 2, 4]));
    expect(File('${root.path}/offline/a/3.pdf').existsSync(), isFalse);
    await store.clearCached();
    expect((await db.offlineDocs('a')).map((d) => d.docId), [1]);
  });

  test('without space for documents nothing is written', () async {
    expect(await open(doc(1), limit: 0), '%PDF 1');
    expect(await db.offline('a', 1), isNull);
    expect(Directory('${root.path}/offline').existsSync(), isFalse);
  });

  test('a refreshed kept document stays kept', () async {
    await store.download(client, 'a', doc(1));
    await open(doc(1, 2));
    expect((await db.offline('a', 1))!.cached, isFalse);
  });

  test('copies belong to one account', () async {
    await open(doc(1));
    serve(1, () => throw const SocketException('offline'));
    await expectLater(open(doc(1), account: 'b'), throwsA(isA<ApiException>()));
    await store.purgeAll('b');
    expect(await open(doc(1)), '%PDF 1');
  });

  test('purging leaves nothing of a document', () async {
    await db.documents.put('a', [doc(1), doc(2)]);
    await db.put('a', 'doc.1.detail', {'id': 1});
    await open(doc(1));
    await open(doc(2));
    await store.purge('a', {1});
    expect((await db.documents.versions('a')).keys, [2]);
    expect(await db.offline('a', 1), isNull);
    expect(await db.get('a', 'doc.1.detail'), isNull);
    expect(File('${root.path}/offline/a/1.pdf').existsSync(), isFalse);
    await store.purgeAll('a');
    expect(await db.offlineDocs('a'), isEmpty);
    expect(await db.documents.versions('a'), isEmpty);
  });
}
