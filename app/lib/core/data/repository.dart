import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderOrFamily;

import '../accounts/session.dart';
import '../api/api_exception.dart';
import '../api/models.dart';
import '../storage/cache_db.dart';
import '../storage/document_index.dart';

/// A value that may come from the local cache.
class Cached<T> {
  const Cached(this.data, {this.fromCache = false, this.updatedAt, this.error, this.refresh});

  final T data;

  /// The server could not be reached, [data] is the last known state.
  final bool fromCache;

  /// When the data was fetched from the server (original time, also when served from cache).
  final DateTime? updatedAt;

  /// The error that forced the cache fallback.
  final ApiException? error;

  /// Set while stored data is shown and the server is asked in the background. Completes when the provider is about
  /// to be rebuilt with the answer.
  final Future<void>? refresh;
}

/// Waits for the server's answer (or the final fallback) instead of the stored data shown meanwhile.
Future<Cached<T>> settled<T>(Future<Cached<T>> Function() read) async {
  var value = await read();
  while (value.refresh != null) {
    await value.refresh;
    value = await read();
  }
  return value;
}

/// Counts how often the server took back or restored access, so that everything on show is reloaded.
class AccessChanges extends Notifier<int> {
  @override
  int build() => 0;
  void bump() => state++;
}

final accessChangesProvider = NotifierProvider<AccessChanges, int>(AccessChanges.new);

/// Records the outcome of a request to the account's server; see [CacheDb.accessDenied].
Future<void> recordAccess(Ref ref, String accountId, {required bool denied}) async {
  final db = ref.read(cacheDbProvider);
  if (denied == await db.accessDenied(accountId)) return;
  await db.setAccessDenied(accountId, denied: denied);
  if (ref.mounted) ref.read(accessChangesProvider.notifier).bump();
}

/// Background answers on their way into the rebuilt provider.
final _answers = Provider<Map<(String, String), (DateTime, Object? Function())>>((ref) => {});

/// Stored data first, then the server.
///
/// The first time a provider is read, the last stored copy (or [local]) is returned at once and the server is asked
/// in the background; the provider then rebuilds with the answer. A refresh of data already on show waits for the
/// server. When the server cannot be reached the last stored copy stays, marked with [Cached.fromCache].
/// Other errors (401, 403, 404…) are thrown so the UI shows them; what was stored is not shown any more, and is deleted
/// when Paperless itself refused it.
///
/// With [localOffline], [local] takes precedence over the stored copy once the server cannot be reached.
/// Data of the [pushServer] is always asked for first, and its errors say nothing about the Paperless account.
Future<Cached<T>> cachedFetch<T>(
  Ref ref, {
  required String key,
  required Future<T> Function() fetch,
  required Object? Function(T) encode,
  required T Function(Object?) decode,
  Future<Cached<T>?> Function()? local,
  bool localOffline = false,
  bool pushServer = false,
}) async {
  final account = ref.watch(activeAccountProvider);
  final db = ref.read(cacheDbProvider);
  final answers = ref.read(_answers);
  ref.watch(accessChangesProvider);

  final slot = (account.id, key);
  final answer = answers.remove(slot);
  // An answer nobody picked up in time is as good as none.
  if (answer != null && DateTime.now().difference(answer.$1) < const Duration(seconds: 2)) {
    return answer.$2() as Cached<T>;
  }

  Future<Cached<T>?> stored({bool offline = false}) async {
    if (!pushServer && await db.accessDenied(account.id)) return null;
    if (offline && localOffline) {
      final page = await local?.call();
      if (page != null) return page;
    }
    final row = await db.get(account.id, key);
    if (row != null) {
      try {
        return Cached(decode(row.value), updatedAt: row.updatedAt);
      } catch (_) {
        // Written by another version of the app: as good as missing.
        await db.delete(account.id, key);
      }
    }
    return local?.call();
  }

  Future<Cached<T>> ask() async {
    try {
      final data = await fetch();
      if (ref.mounted) {
        await db.put(account.id, key, encode(data));
        if (!pushServer) await recordAccess(ref, account.id, denied: false);
      }
      return Cached(data, updatedAt: DateTime.now());
    } on ApiException catch (e) {
      // The push server puts no mark on its answers.
      if (pushServer ? e.isOfflineError || e.kind == ApiErrorKind.server : e.isUnavailable) {
        final last = await stored(offline: true);
        if (last == null) rethrow;
        return Cached(last.data, fromCache: true, updatedAt: last.updatedAt, error: e);
      }
      if (pushServer) rethrow;
      if (e.kind == ApiErrorKind.unauthorized) {
        if (ref.mounted) await recordAccess(ref, account.id, denied: true);
      } else if (e.fromPaperless && (e.kind == ApiErrorKind.forbidden || e.kind == ApiErrorKind.notFound)) {
        await db.delete(account.id, key);
      }
      rethrow;
    }
  }

  if (!pushServer && !ref.isRefresh) {
    final first = await stored();
    if (first != null && ref.mounted) {
      final done = Completer<void>();
      Future<void> refresh() async {
        Object? Function() result;
        try {
          final value = await ask();
          result = () => value;
        } catch (e, stack) {
          result = () => Error.throwWithStackTrace(e, stack);
        }
        if (ref.mounted) {
          answers[slot] = (DateTime.now(), result);
          ref.invalidateSelf();
        }
        done.complete();
      }

      unawaited(refresh());
      return Cached(first.data, updatedAt: first.updatedAt, refresh: done.future);
    }
  }
  return ask();
}

List<Map<String, dynamic>> _maps(Object? v) => (v as List).cast<Map<String, dynamic>>();

final labelsProvider = FutureProvider.family<Cached<List<Label>>, LabelKind>((ref, kind) {
  final client = ref.watch(clientProvider);
  return cachedFetch(
    ref,
    key: 'labels.${kind.endpoint}',
    fetch: () => client.labels(kind),
    encode: (list) => list.map((l) => l.toJson()).toList(),
    decode: (v) => _maps(v).map((j) => Label.fromJson(kind, j)).toList(),
  );
});

final customFieldsProvider = FutureProvider<Cached<List<CustomField>>>((ref) {
  final client = ref.watch(clientProvider);
  return cachedFetch(
    ref,
    key: 'custom_fields',
    fetch: client.customFields,
    encode: (list) => list.map((f) => f.toJson()).toList(),
    decode: (v) => _maps(v).map(CustomField.fromJson).toList(),
  );
});

final statisticsProvider = FutureProvider<Cached<Statistics>>((ref) {
  final client = ref.watch(clientProvider);
  return cachedFetch(
    ref,
    key: 'statistics',
    fetch: client.statistics,
    encode: (s) => s.toJson(),
    decode: (v) => Statistics.fromJson(v! as Map<String, dynamic>),
  );
});

final savedViewsProvider = FutureProvider<Cached<List<SavedView>>>((ref) {
  final client = ref.watch(clientProvider);
  return cachedFetch(
    ref,
    key: 'saved_views',
    fetch: client.savedViews,
    encode: (list) => list.map((v) => v.toJson()).toList(),
    decode: (v) => _maps(v).map(SavedView.fromJson).toList(),
  );
});

/// Id → object maps of every label kind and custom field, for rendering names in lists.
class Lookup {
  const Lookup({
    this.tags = const {},
    this.correspondents = const {},
    this.documentTypes = const {},
    this.storagePaths = const {},
    this.customFields = const {},
  });

  final Map<int, Label> tags;
  final Map<int, Label> correspondents;
  final Map<int, Label> documentTypes;
  final Map<int, Label> storagePaths;
  final Map<int, CustomField> customFields;

  Map<int, Label> of(LabelKind kind) => switch (kind) {
    LabelKind.tag => tags,
    LabelKind.correspondent => correspondents,
    LabelKind.documentType => documentTypes,
    LabelKind.storagePath => storagePaths,
  };

  Set<int> get inboxTagIds => {
    for (final t in tags.values)
      if (t.isInboxTag) t.id,
  };
}

/// Combines all label lists. Missing lists (e.g. no permission) are treated as empty.
final lookupProvider = FutureProvider<Lookup>((ref) async {
  Future<Map<int, Label>> load(LabelKind k) async {
    try {
      final r = await ref.watch(labelsProvider(k).future);
      return {for (final l in r.data) l.id: l};
    } on ApiException catch (e) {
      if (e.kind == ApiErrorKind.forbidden) return {};
      rethrow;
    }
  }

  final results = await Future.wait([
    load(LabelKind.tag),
    load(LabelKind.correspondent),
    load(LabelKind.documentType),
    load(LabelKind.storagePath),
  ]);
  Map<int, CustomField> fields;
  try {
    final f = await ref.watch(customFieldsProvider.future);
    fields = {for (final c in f.data) c.id: c};
  } on ApiException catch (e) {
    if (e.kind != ApiErrorKind.forbidden) rethrow;
    fields = {};
  }
  return Lookup(
    tags: results[0],
    correspondents: results[1],
    documentTypes: results[2],
    storagePaths: results[3],
    customFields: fields,
  );
});

/// Names for the local document index, from the stored label lists. No request is made.
Future<DocumentNames> storedNames(CacheDb db, String accountId) async {
  Future<List<Label>> load(LabelKind kind) async {
    final row = await db.get(accountId, 'labels.${kind.endpoint}');
    return row == null ? const [] : _maps(row.value).map((j) => Label.fromJson(kind, j)).toList();
  }

  Map<int, String> names(List<Label> labels) => {for (final l in labels) l.id: l.name};
  final tags = await load(LabelKind.tag);
  return DocumentNames(
    tags: names(tags),
    correspondents: names(await load(LabelKind.correspondent)),
    documentTypes: names(await load(LabelKind.documentType)),
    inboxTagIds: {
      for (final t in tags)
        if (t.isInboxTag) t.id,
    },
  );
}

/// Re-fetches every metadata list (after edits or a manual sync).
/// Pass `ref.invalidate` of a [Ref] or [WidgetRef].
void invalidateMetadata(void Function(ProviderOrFamily) invalidate) {
  for (final k in LabelKind.values) {
    invalidate(labelsProvider(k));
  }
  invalidate(customFieldsProvider);
  invalidate(statisticsProvider);
  invalidate(savedViewsProvider);
}
