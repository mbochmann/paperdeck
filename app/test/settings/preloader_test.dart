import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperdeck/core/accounts/session.dart';
import 'package:paperdeck/core/api/models.dart';
import 'package:paperdeck/core/api/paperless_client.dart';
import 'package:paperdeck/core/api/server_account.dart';
import 'package:paperdeck/core/storage/app_settings.dart';
import 'package:paperdeck/core/storage/cache_db.dart';
import 'package:paperdeck/core/storage/thumbnail_cache.dart';
import 'package:paperdeck/features/sync/offline_storage.dart';
import 'package:paperdeck/features/sync/preloader.dart';
import 'package:paperdeck/features/sync/sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/fake_adapter.dart';

class _Session extends SessionNotifier {
  _Session(this.client);
  final PaperlessClient client;

  @override
  Future<Session> build() async {
    const account = ServerAccount(id: 'a', baseUrl: 'https://example.com', username: 'test');
    return Session(accounts: const [account], active: account, client: client);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Directory root;
  late CacheDb db;
  late FakeAdapter adapter;
  late ProviderContainer container;
  late bool allowed;
  late int limit;
  final now = DateTime.now();

  Document doc(int id, int daysAgo) => Document(
    id: id,
    title: 'Doc $id',
    created: now.subtract(Duration(days: daysAgo)),
    added: now.subtract(Duration(days: daysAgo)),
    modified: DateTime.utc(2026),
    archivedFileName: '$id.pdf',
  );
  int count(String suffix) => adapter.requests.where((r) => r.path.endsWith(suffix)).length;
  Future<Set<int>> files() async => {for (final d in await db.offlineDocs('a')) d.docId};
  Future<void> run() => container.read(preloaderProvider).start();

  setUp(() async {
    allowed = true;
    limit = 1 << 20;
    root = await Directory.systemTemp.createTemp('preload');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => root.path,
    );
    db = await CacheDb.open(inMemoryDatabasePath, factory: databaseFactoryFfi);
    await db.documents.put('a', [doc(1, 5), doc(2, 20), doc(3, 400)]);
    await db.put('a', 'index.synced', true);
    adapter = FakeAdapter();
    for (final id in [1, 2, 3]) {
      adapter.on('GET', '/api/documents/$id/thumb/', (_) => FakeResponse(200, bytes: [id]));
      adapter.on('GET', '/api/documents/$id/download/', (_) => FakeResponse(200, bytes: List.filled(100, id)));
    }
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final client = PaperlessClient(baseUrl: '', token: '', dio: fakeDio(adapter));
    container = ProviderContainer(
      overrides: [
        sessionProvider.overrideWith(() => _Session(client)),
        cacheDbProvider.overrideWithValue(db),
        sharedPreferencesProvider.overrideWithValue(prefs),
        offlineRootProvider.overrideWithValue(() async => root),
        wifiChangesProvider.overrideWithValue(const Stream.empty()),
        preloadAllowedProvider.overrideWithValue(() async => allowed),
        preloadPausesProvider.overrideWithValue(const [Duration.zero, Duration.zero]),
        documentCacheLimitProvider.overrideWith((ref) => limit),
      ],
    );
    await container.read(sessionProvider.future);
  });
  tearDown(() async {
    container.dispose();
    await db.close();
    await root.delete(recursive: true);
  });

  test('stores all thumbnails and recent files once', () async {
    await run();
    expect(await ThumbnailCache.names('a'), hasLength(3));
    expect(await files(), {1, 2});
    expect((await db.offlineDocs('a')).every((d) => d.cached), isTrue);
    final requests = adapter.requests.length;
    await run();
    expect(adapter.requests, hasLength(requests));
  });

  test('cards find the thumbnails fetched ahead', () async {
    await run();
    const answer = {'id': 1, 'title': 'Doc 1', 'modified': '2026-01-01T01:00:00+01:00'};
    expect(await ThumbnailCache.names('a'), contains(ThumbnailCache.fileName(1, Document.fromJson(answer).version!)));
    expect(count('/thumb/'), 3);
  });

  test('does nothing on metered connections or when turned off', () async {
    allowed = false;
    await run();
    allowed = true;
    await container.read(appSettingsProvider.notifier).update((s) => s.copyWith(preload: false));
    await run();
    expect(adapter.requests, isEmpty);
  });

  test('stops after repeated failures and continues where it was', () async {
    adapter.on('GET', '/api/documents/2/thumb/', (_) => FakeResponse(503));
    await run();
    expect(count('/2/thumb/'), 3);
    expect(count('/download/'), 0, reason: 'a struggling server is left alone');
    adapter.on('GET', '/api/documents/2/thumb/', (_) => FakeResponse(200, bytes: [2]));
    await run();
    expect(await files(), {1, 2});
    expect(count('/3/thumb/'), 1);
  });

  test('a proxy without its server is left alone, a single missing document skipped', () async {
    adapter.on('GET', '/api/documents/3/thumb/', (_) => FakeResponse(404, bytes: [1]));
    await run();
    expect(count('/3/thumb/'), 3);
    expect(count('/download/'), 0);
    adapter.on(
      'GET',
      '/api/documents/3/thumb/',
      (_) => FakeResponse(404, bytes: [1], headers: {'x-api-version': ['10']}),
    );
    await run();
    expect(await files(), {1, 2});
  });

  test('a start that is still waiting is cancelled as well', () async {
    final preloader = container.read(preloaderProvider);
    final first = preloader.start();
    preloader.stop().ignore();
    final second = preloader.start();
    await preloader.stop();
    await (first, second).wait;
    expect(await files(), isEmpty);
  });

  test('turning it off ends a run', () async {
    adapter.on('GET', '/api/documents/3/thumb/', (_) {
      container.read(appSettingsProvider.notifier).update((s) => s.copyWith(preload: false)).ignore();
      return FakeResponse(200, bytes: [3]);
    });
    await run();
    expect(await files(), isEmpty);
  });

  test('leaving Wi-Fi ends a run', () async {
    adapter.on('GET', '/api/documents/3/thumb/', (_) {
      allowed = false;
      return FakeResponse(200, bytes: [3]);
    });
    await run();
    expect(count('/download/'), 0);
  });

  test('never pushes out newer or used documents, and does not try over and over', () async {
    limit = 150;
    await run();
    expect(await files(), {1});
    final requests = adapter.requests.length;
    await run();
    expect(adapter.requests, hasLength(requests));
  });
}
