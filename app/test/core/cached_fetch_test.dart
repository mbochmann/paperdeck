import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperdeck/core/accounts/session.dart';
import 'package:paperdeck/core/api/api_exception.dart';
import 'package:paperdeck/core/api/models.dart';
import 'package:paperdeck/core/api/paperless_client.dart';
import 'package:paperdeck/core/api/server_account.dart';
import 'package:paperdeck/core/data/repository.dart';
import 'package:paperdeck/core/storage/cache_db.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/fake_adapter.dart';

class _Session extends SessionNotifier {
  _Session(this.client);
  final PaperlessClient client;
  static const accounts = [
    ServerAccount(id: 'a', baseUrl: 'https://a.example', username: 'a'),
    ServerAccount(id: 'b', baseUrl: 'https://b.example', username: 'b'),
  ];

  @override
  Future<Session> build() async => Session(accounts: accounts, active: accounts.first, client: client);

  @override
  Future<void> switchTo(String id) async =>
      state = AsyncData(Session(accounts: accounts, active: accounts.firstWhere((a) => a.id == id), client: client));
}

void main() {
  sqfliteFfiInit();
  late CacheDb db;
  late FakeAdapter adapter;
  late ProviderContainer container;
  late List<(int?, bool)> seen;

  FakeResponse total(int n) => FakeResponse(200, json: {'documents_total': n});
  void answer(FakeResponse Function() response) => adapter.on('GET', '/api/statistics/', (_) => response());

  Future<void> start() async {
    container = ProviderContainer(
      overrides: [
        cacheDbProvider.overrideWithValue(db),
        sessionProvider.overrideWith(() => _Session(PaperlessClient(baseUrl: '', token: '', dio: fakeDio(adapter)))),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    await container.read(sessionProvider.future);
  }

  /// Listens like a screen does and records every state on show.
  void show() {
    seen = [];
    container.listen(statisticsProvider, (_, next) {
      if (next.isLoading) return;
      seen.add((next.hasError ? null : next.value!.data.documentsTotal, next.value?.fromCache ?? false));
    }, fireImmediately: true);
  }

  Future<Cached<Statistics>> last() => settled(() => container.read(statisticsProvider.future));
  Future<void> idle() => Future<void>.delayed(const Duration(milliseconds: 50));

  setUp(() async {
    db = await CacheDb.open(inMemoryDatabasePath, factory: databaseFactoryFfi);
    adapter = FakeAdapter();
    await db.put('a', 'statistics', {'documents_total': 1});
  });
  tearDown(() => db.close());

  test('stored data first, then the answer of the server', () async {
    answer(() => total(2));
    await start();
    show();
    expect((await last()).data.documentsTotal, 2);
    await idle();
    expect(seen, [(1, false), (2, false)]);
    expect(adapter.requests, hasLength(1), reason: 'one request, not one per state');
    expect((await db.get('a', 'statistics'))!.value, containsPair('documents_total', 2));
  });

  test('a refresh of data on show waits for the server', () async {
    answer(() => total(2));
    await start();
    show();
    await last();
    await idle();
    answer(() => total(3));
    container.invalidate(statisticsProvider);
    expect((await container.read(statisticsProvider.future)).data.documentsTotal, 3);
    expect(seen.last, (3, false));
  });

  test('a 403 of a proxy hides stored data without deleting it', () async {
    answer(() => FakeResponse(403, bytes: utf8.encode('<html>blocked</html>')));
    await start();
    show();
    await idle();
    expect(seen.last.$1, isNull);
    expect(await db.get('a', 'statistics'), isNotNull);
  });

  test('stored data that cannot be read any more counts as missing', () async {
    await db.put('a', 'statistics', 'nonsense');
    answer(() => total(2));
    await start();
    show();
    expect((await last()).data.documentsTotal, 2);
  });

  for (final (name, response) in <(String, FakeResponse Function())>[
    ('down behind its proxy', () => FakeResponse(404, bytes: utf8.encode('404 page not found'))),
    ('refusing its host name', () => FakeResponse(400, bytes: utf8.encode('<h1>Bad Request (400)</h1>'))),
    ('unreachable', () => throw const SocketException('offline')),
    ('failing', () => FakeResponse(502)),
  ]) {
    test('$name server: stored data stays and is marked', () async {
      answer(response);
      await start();
      show();
      expect((await last()).fromCache, isTrue);
      await idle();
      expect(seen, [(1, false), (1, true)]);
    });
  }

  test('403 removes stored data from show and from the device', () async {
    answer(() => FakeResponse(403, json: {'detail': 'No permission'}));
    await start();
    show();
    await expectLater(last(), throwsA(isA<ApiException>()));
    await idle();
    expect(seen.last.$1, isNull);
    expect(await db.get('a', 'statistics'), isNull);
  });

  test('401 hides stored data, also later without a connection, until access is back', () async {
    answer(() => FakeResponse(401, json: {'detail': 'Invalid token'}));
    await start();
    show();
    await idle();
    expect(seen.last.$1, isNull);
    container.dispose();

    answer(() => throw const SocketException('offline'));
    await start();
    show();
    await idle();
    expect(seen, [(null, false)], reason: 'nothing stored is shown after a restart either');

    answer(() => total(5));
    container.invalidate(statisticsProvider);
    await idle();
    expect(seen.last, (5, false));
    answer(() => throw const SocketException('offline'));
    container.invalidate(statisticsProvider);
    await idle();
    expect(seen.last, (5, true));
  });

  test('another account never sees the stored data of the first', () async {
    answer(() => total(2));
    await start();
    show();
    await last();
    await idle();
    answer(() => throw const SocketException('offline'));
    await container.read(sessionProvider.notifier).switchTo('b');
    await idle();
    expect(seen.last.$1, isNull);
    expect(await db.get('b', 'statistics'), isNull);
  });
}
