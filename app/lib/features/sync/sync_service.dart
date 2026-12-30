import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/accounts/session.dart';
import '../../core/api/api_exception.dart';
import '../../core/api/document_query.dart';
import '../../core/api/models.dart';
import '../../core/api/paperless_client.dart';
import '../../core/data/repository.dart';
import '../../core/storage/app_settings.dart';
import '../../core/storage/offline_ids.dart';
import '../../core/storage/offline_views.dart';
import '../documents/document_results.dart';
import '../inbox/inbox_providers.dart';
import 'index_sync.dart';
import 'offline_storage.dart';
import 'preloader.dart';

final wifiProvider = Provider<Future<bool> Function()>(
  (ref) =>
      () async => (await Connectivity().checkConnectivity()).contains(ConnectivityResult.wifi),
);

final wifiChangesProvider = Provider<Stream<bool>>(
  (ref) => Connectivity().onConnectivityChanged.map((results) => results.contains(ConnectivityResult.wifi)),
);

final syncServiceProvider = NotifierProvider<SyncService, SyncProgress>(SyncService.new);

enum SyncPhase { idle, running, complete, wifiRequired, failed, maintenance }

class SyncProgress {
  const SyncProgress(this.phase, {this.checked = 0, this.total = 0, this.error});
  final SyncPhase phase;
  final int checked;
  final int total;
  final Object? error;
  bool get busy => phase == SyncPhase.running || phase == SyncPhase.maintenance;
}

class SyncService extends Notifier<SyncProgress> {
  @override
  SyncProgress build() {
    ref.watch(sessionProvider.select((s) => s.value?.client));
    return const SyncProgress(SyncPhase.idle);
  }

  // Serialise exports and purges with scheduled downloads.
  Future<void> maintain(Future<void> Function() task) async {
    if (state.busy) return;
    final run = ref;
    state = const SyncProgress(SyncPhase.maintenance);
    try {
      await task();
    } finally {
      if (run.mounted) {
        state = const SyncProgress(SyncPhase.idle);
        ref.invalidate(storageUsageProvider);
        ref.invalidate(cacheUsageProvider);
        ref.invalidate(offlineIdsProvider);
      }
    }
  }

  Future<void> syncNow({bool repair = false}) async {
    final session = ref.read(sessionProvider).value;
    if (state.busy || session == null || !session.isLoggedIn) return;
    final id = session.active!.id;
    final db = ref.read(cacheDbProvider);
    final run = ref;
    final token = CancelToken();
    final unregister = run.onDispose(token.cancel);
    state = const SyncProgress(SyncPhase.running);
    StreamSubscription<bool>? wifiSubscription;
    var phase = SyncPhase.complete;
    Object? error;
    try {
      await db.log(id, 'info', 'running');
      if (!run.mounted) return;
      await Future.wait([
        _check(statisticsProvider),
        _check(savedViewsProvider, optional: true),
        _check(customFieldsProvider, optional: true),
        for (final kind in LabelKind.values) _check(labelsProvider(kind), optional: true),
      ]);
      if (!run.mounted) return;
      final goneBefore = ref.read(goneDocumentsProvider);
      final store = ref.read(documentStoreProvider);
      final changes = await syncIndex(session.client!, id, store, token);
      if (!run.mounted) return;
      // Deleted from here after the server had listed them.
      final deleted = ref.read(goneDocumentsProvider).difference(goneBefore);
      await store.purge(id, deleted);
      if (!run.mounted) return;
      ref.read(goneDocumentsProvider.notifier)
        ..remove(changes.current.difference(deleted))
        ..add(changes.gone);
      if (changes.changed.isNotEmpty || changes.gone.isNotEmpty) {
        ref.invalidate(documentsPageProvider);
        ref.invalidate(inboxProvider);
      }
      final settings = ref.read(appSettingsProvider);
      if (settings.offlineEnabled) {
        // Stop an in-flight transfer if a device roams from Wi-Fi to cellular.
        // On cellular at startup we can still reconcile metadata and deletions.
        if (settings.offlineWifiOnly) {
          var connected = await ref.read(wifiProvider)();
          if (!run.mounted) return;
          wifiSubscription = ref.read(wifiChangesProvider).listen((wifi) {
            if (connected && !wifi && run.mounted && ref.read(appSettingsProvider).offlineWifiOnly) {
              token.cancel(SyncPhase.wifiRequired);
            }
            connected = wifi;
          }, onError: token.cancel);
        }
        phase = await _syncFiles(session.client!, id, token, repair);
      }
    } catch (e) {
      phase = SyncPhase.failed;
      error = e;
    } finally {
      await wifiSubscription?.cancel();
      if (run.mounted) {
        if (token.cancelError?.error == SyncPhase.wifiRequired) {
          phase = SyncPhase.wifiRequired;
          error = null;
        }
        try {
          // Store only stable event codes. The log viewer localizes them.
          await db.log(id, error == null ? 'info' : 'error', phase.name);
        } catch (e) {
          phase = SyncPhase.failed;
          error ??= e;
        }
        if (run.mounted) {
          unregister();
          state = SyncProgress(phase, checked: state.checked, total: state.total, error: error);
          if (error == null && ref.read(appSettingsProvider).preload) unawaited(ref.read(preloaderProvider).start());
          ref.invalidate(storageUsageProvider);
          ref.invalidate(offlineIdsProvider);
        }
      }
    }
  }

  /// Refreshes a provider unless it is just asking the server anyway, and fails when the server gave no answer.
  Future<void> _check<T>(FutureProvider<Cached<T>> provider, {bool optional = false}) async {
    if (ref.read(provider.exists) && ref.read(provider).value?.refresh == null) ref.invalidate(provider);
    try {
      final result = await settled(() => ref.read(provider.future));
      if (result.fromCache) throw result.error ?? ApiException(ApiErrorKind.network);
    } on ApiException catch (e) {
      if (!optional || e.kind != ApiErrorKind.forbidden) rethrow;
    }
  }

  /// Downloads what is to be kept offline and removes copies no offline view asks for any more. Works from the local
  /// index, which was brought up to date just before.
  Future<SyncPhase> _syncFiles(PaperlessClient client, String id, CancelToken token, bool repair) async {
    final store = ref.read(documentStoreProvider);
    final db = store.db;
    final kept = {for (final item in await db.offlineDocs(id, cached: false)) item.docId};
    final viewIds = ref.read(offlineViewsProvider);
    if (!repair && !ref.read(appSettingsProvider).offlineAutoDownload && kept.isEmpty && viewIds.isEmpty) {
      return SyncPhase.complete;
    }
    // null = the offline views could not be resolved: keep their copies as they are and fetch nothing new for them.
    final inViews = await _viewDocuments(client, viewIds, token);
    final ids = (await db.documents.versions(id)).keys.toList()..sort();
    var checked = 0;
    var wifiRequired = false;
    Object? failure;
    for (var i = 0; i < ids.length; i += 100) {
      for (final doc in await db.documents.get(id, ids.skip(i).take(100))) {
        if (token.isCancelled) return SyncPhase.idle;
        final settings = ref.read(appSettingsProvider);
        if (!settings.offlineEnabled) return SyncPhase.idle;
        // Read now: the user may have kept or removed a copy while this sync was running.
        final stored = await db.offline(id, doc.id);
        final old = stored == null || stored.cached ? null : stored;
        final inView = inViews?.contains(doc.id) ?? old?.viaView ?? false;
        if (old != null && old.viaView && !inView && !repair && !settings.offlineAutoDownload) {
          // A copy that only came from an offline view goes once the document has left every offline view.
          await store.remove(id, doc.id);
        } else if (old != null || repair || settings.offlineAutoDownload || inView) {
          // Pinned copies stay pinned; a new copy is marked as view copy when an offline view asked for it.
          final viaView = inView && (old == null || old.viaView);
          try {
            final copy = await store.find(id, doc.id);
            final intact = copy != null && copy.modified == doc.version;
            if (!intact && settings.offlineWifiOnly && !(await ref.read(wifiProvider)())) {
              wifiRequired = true;
            } else {
              final keeping = intact && (!copy.cached || await db.keepOffline(id, doc.id, viaView: viaView));
              if (!keeping && await store.download(client, id, doc, viaView: viaView, token: token) == null) continue;
              if (token.isCancelled) return SyncPhase.idle;
              await db.put(id, offlineKey(doc.id), doc.toJson()..remove('content'));
            }
          } on ApiException catch (e) {
            if (e.kind == ApiErrorKind.network || e.kind == ApiErrorKind.unauthorized || token.isCancelled) rethrow;
            failure ??= e;
          }
        }
        checked++;
        if (!token.isCancelled) state = SyncProgress(SyncPhase.running, checked: checked, total: ids.length);
      }
    }
    if (failure != null) throw failure;
    return wifiRequired ? SyncPhase.wifiRequired : SyncPhase.complete;
  }

  /// Ids of the documents in the selected offline views, or null when the views are unknown (saved views not
  /// readable or served from cache). Views deleted on the server are skipped.
  Future<Set<int>?> _viewDocuments(PaperlessClient client, Set<int> viewIds, CancelToken token) async {
    if (viewIds.isEmpty) return const {};
    final Cached<List<SavedView>> views;
    try {
      views = await ref.read(savedViewsProvider.future);
    } on ApiException {
      return null;
    }
    if (views.fromCache) return null;
    final ids = <int>{};
    for (final view in views.data.where((v) => viewIds.contains(v.id))) {
      if (token.isCancelled) return null;
      ids.addAll(await client.documentIds(DocumentQuery.fromSavedView(view), cancelToken: token));
    }
    return ids;
  }

  /// "Keep offline" for one document: download it now (also on cellular, the user asked for it) and turn offline
  /// storage on if it was off. Later syncs keep the copy up to date and remove it when the document is deleted.
  Future<void> keepOffline(Document doc) async {
    final session = ref.read(sessionProvider).value;
    final client = session?.client;
    if (session == null || !session.isLoggedIn || client == null) throw ApiException(ApiErrorKind.unauthorized);
    final id = session.active!.id;
    final db = ref.read(cacheDbProvider);
    if (!ref.read(appSettingsProvider).offlineEnabled) {
      await ref.read(appSettingsProvider.notifier).update((s) => s.copyWith(offlineEnabled: true));
    }
    final store = ref.read(documentStoreProvider);
    final copy = await store.find(id, doc.id);
    final current = copy != null && copy.modified == doc.version;
    // Null: the document or the account was removed meanwhile.
    if (!(current && await db.keepOffline(id, doc.id)) && await store.download(client, id, doc) == null) {
      throw ApiException(ApiErrorKind.cancelled);
    }
    await db.put(id, offlineKey(doc.id), doc.toJson()..remove('content'));
    if (ref.mounted) {
      ref.invalidate(offlineIdsProvider);
      ref.invalidate(storageUsageProvider);
    }
  }

  /// Delete the offline copy of one document. With automatic downloads on, the next sync fetches it again.
  Future<void> dropOffline(int docId) async {
    final id = ref.read(activeAccountProvider).id;
    await ref.read(documentStoreProvider).remove(id, docId);
    if (ref.mounted) {
      ref.invalidate(offlineIdsProvider);
      ref.invalidate(storageUsageProvider);
    }
  }
}

/// One timer per logged-in shell. Changing unrelated preferences must not
/// restart it or trigger another startup sync.
class SyncScheduler extends ConsumerStatefulWidget {
  const SyncScheduler({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<SyncScheduler> createState() => _SyncSchedulerState();
}

class _SyncSchedulerState extends ConsumerState<SyncScheduler> {
  late final AppLifecycleListener _lifecycle;
  Timer? _timer;
  Timer? _tidying;
  String? _started;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: _schedule,
      onInactive: _stop,
      onHide: () => unawaited(ref.read(preloaderProvider).stop()),
      onShow: () => unawaited(ref.read(preloaderProvider).start()),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _schedule());
    // Not while the first screens read their data.
    _tidying = Timer(const Duration(seconds: 15), _tidy);
  }

  /// Clears away what an ended process or a removed account left behind.
  Future<void> _tidy() async {
    try {
      final store = ref.read(documentStoreProvider);
      final session = await ref.read(sessionProvider.future);
      await store.tidy({for (final account in session.accounts) account.id});
    } catch (_) {
      return; // Tried again with the next start.
    }
  }

  void _stop() => _timer?.cancel();

  void _schedule() {
    if (!mounted) return;
    _stop();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
    final id = ref.read(sessionProvider).value?.active?.id;
    if (id == null) return;
    final settings = ref.read(appSettingsProvider);
    if (_started != id) {
      _started = id;
      if (settings.autoSyncOnStart) _sync();
    }
    if (settings.syncIntervalMinutes > 0) {
      _timer = Timer.periodic(Duration(minutes: settings.syncIntervalMinutes), (_) => _sync());
    }
  }

  void _sync() => unawaited(ref.read(syncServiceProvider.notifier).syncNow());

  @override
  Widget build(BuildContext context) {
    ref.listen(appSettingsProvider.select((s) => s.syncIntervalMinutes), (_, _) => _schedule());
    // Keeps it listening to settings, account and connection.
    ref.listen(preloaderProvider, (_, _) {});
    ref.listen(
      sessionProvider.select((s) => s.value?.active?.id),
      (_, _) => WidgetsBinding.instance.addPostFrameCallback((_) => _schedule()),
    );
    return widget.child;
  }

  @override
  void dispose() {
    _stop();
    _tidying?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }
}
