import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/accounts/session.dart';
import '../../core/api/api_exception.dart';
import '../../core/api/models.dart';
import '../../core/data/local_documents.dart';
import '../../core/storage/app_settings.dart';
import '../../core/storage/thumbnail_cache.dart';
import 'offline_storage.dart';
import 'sync_service.dart';

/// Whether large downloads are welcome now: Wi-Fi that is not metered, and no battery saver.
final preloadAllowedProvider = Provider<Future<bool> Function()>((ref) {
  final wifi = ref.watch(wifiProvider);
  return () async {
    if (!await wifi()) return false;
    if (!Platform.isAndroid) return true;
    return await const MethodChannel('paperdeck/device').invokeMethod<bool>('unmetered') ?? false;
  };
});

/// Waits between failed requests; giving up after the last one until the next sync.
final preloadPausesProvider = Provider<List<Duration>>(
  (ref) => const [Duration(seconds: 5), Duration(seconds: 20), Duration(seconds: 60)],
);

final preloaderProvider = Provider<Preloader>((ref) {
  final preloader = Preloader(ref);
  ref.watch(sessionProvider.select((s) => s.value?.client));
  final wifi = ref.watch(wifiChangesProvider).listen((connected) {
    connected ? unawaited(preloader.start()) : unawaited(preloader.stop());
  }, onError: (Object _) => unawaited(preloader.stop()));
  ref.listen(appSettingsProvider.select((s) => (s.preload, s.preloadMonths, s.documentCacheMb)), (_, next) {
    unawaited(preloader.stop());
    if (next.$1) unawaited(preloader.start());
  });
  ref.onDispose(() {
    unawaited(preloader.stop());
    wifi.cancel();
  });
  return preloader;
});

/// Fetches thumbnails and recent documents ahead of time, while the app is open. What is already stored is skipped, so
/// an interrupted run simply continues with the next one.
class Preloader {
  Preloader(this._ref);
  final Ref _ref;
  CancelToken? _run;
  int _stops = 0;
  Future<void> _running = Future.value();

  static const _parallel = 2;
  static const _fullKey = 'preload.full';

  /// Completes when nothing is written any more.
  Future<void> stop() {
    _stops++;
    _run?.cancel();
    _run = null;
    return _running;
  }

  Future<void> start() async {
    if (_run != null || !_ref.mounted) return;
    final before = _running;
    final stops = _stops;
    final done = Completer<void>();
    _running = done.future;
    try {
      await before;
      if (stops == _stops) await _start();
    } finally {
      done.complete();
    }
  }

  Future<void> _start() async {
    if (_run != null || !_ref.mounted) return;
    final session = _ref.read(sessionProvider).value;
    final settings = _ref.read(appSettingsProvider);
    if (!settings.preload || session == null || !session.isLoggedIn) return;
    final token = _run = CancelToken();
    try {
      final account = session.active!.id;
      final store = _ref.read(documentStoreProvider);
      final limit = _ref.read(documentCacheLimitProvider);
      final welcome = _ref.read(preloadAllowedProvider);
      // Read each time: listeners may be paused while the settings cover the rest of the app.
      Future<bool> allowed() async => _ref.mounted && _ref.read(appSettingsProvider).preload && await welcome();
      final pauses = _ref.read(preloadPausesProvider);
      if (await store.db.get(account, indexSyncedKey) == null || !await allowed()) return;
      final client = session.client!;

      final stored = await ThumbnailCache.names(account);
      final versions = await store.db.documents.versions(account);
      final ids = versions.keys.toList()..sort((a, b) => b.compareTo(a));
      final thumbnails = [
        for (final id in ids)
          if (!stored.contains(ThumbnailCache.fileName(id, versions[id] ?? ''))) id,
      ];
      final complete = await _each(thumbnails, token, allowed, pauses, (id) async {
        final version = versions[id] ?? '';
        await ThumbnailCache.load(store.db.files, account, id, version, () => client.thumbnail(id, cancelToken: token));
        return true;
      });
      if (!complete || limit == 0 || settings.preloadMonths == 0) return;

      final now = DateTime.now();
      final since = DateTime(now.year, now.month - settings.preloadMonths, now.day);
      final recent = await store.db.documents.recent(account, since);
      // How far the space reached last time, so that a file that did not fit is not fetched again with every sync.
      final full = (await store.db.get(account, _fullKey))?.value;
      final reached = full is Map && full['limit'] == limit ? DateTime.tryParse('${full['from']}') : null;
      // One at a time: every file may change what still fits.
      await _each(recent, token, allowed, pauses, parallel: 1, (doc) async {
        final copy = await store.find(account, doc.id);
        if (copy != null && copy.modified == doc.version) return true;
        final rank = copy?.lastUsed ?? _date(doc);
        final cached = await store.db.cachedDocs();
        final used = cached.fold<int>(0, (sum, d) => sum + d.size);
        // Only documents that matter less give way.
        if (used > limit * 0.9 && !cached.first.lastUsed.isBefore(rank)) return false;
        if (used > limit * 0.5 && reached != null && !rank.isAfter(reached)) return false;
        final stored = await store.download(client, account, doc, cached: true, lastUsed: rank, token: token);
        if (stored == null) return true; // Removed or cancelled meanwhile.
        await store.trim(limit);
        if (await store.find(account, doc.id) != null) return true;
        await store.db.put(account, _fullKey, {'limit': limit, 'from': rank.toIso8601String()});
        return false;
      });
    } catch (_) {
      return; // Only a head start: whatever is missing is loaded when it is needed.
    } finally {
      if (identical(_run, token)) _run = null;
      if (_ref.mounted) _ref.invalidate(cacheUsageProvider);
    }
  }

  static DateTime _date(Document doc) => doc.added ?? doc.created ?? DateTime.fromMillisecondsSinceEpoch(0);

  /// Runs [load] for every item until it answers false. True when all items were handled.
  Future<bool> _each<T>(
    List<T> items,
    CancelToken token,
    Future<bool> Function() allowed,
    List<Duration> pauses,
    Future<bool> Function(T) load, {
    int parallel = _parallel,
  }) async {
    var next = 0;
    var failures = 0;
    var stopped = false;
    Future<void> worker() async {
      while (!stopped && !token.isCancelled && next < items.length) {
        final item = items[next++];
        for (;;) {
          if (stopped || token.isCancelled || !await allowed()) {
            stopped = true;
            return;
          }
          try {
            if (!await load(item)) stopped = true;
            failures = 0;
            break;
          } on ApiException catch (e) {
            // One document that cannot be loaded does not hold up the others.
            if (e.fromPaperless && (e.kind == ApiErrorKind.notFound || e.kind == ApiErrorKind.forbidden)) break;
            if (!e.isUnavailable || failures >= pauses.length) {
              stopped = true;
              return;
            }
            await Future.any([Future<void>.delayed(pauses[failures++]), token.whenCancel]);
          }
        }
      }
    }

    await Future.wait([for (var i = 0; i < parallel; i++) worker()]);
    return !stopped && !token.isCancelled;
  }
}
