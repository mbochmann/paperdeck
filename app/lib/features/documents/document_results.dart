import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/accounts/session.dart';
import '../../core/api/api_exception.dart';
import '../../core/api/document_query.dart';
import '../../core/api/models.dart';
import '../../core/data/local_documents.dart';
import '../../core/data/repository.dart';
import '../../core/storage/app_settings.dart';
import '../../core/widgets/common.dart';
import '../../core/widgets/document_card.dart';
import '../sync/index_sync.dart';
import '../sync/offline_storage.dart';
import 'quick_edit_sheet.dart';

final documentsPageProvider = FutureProvider.autoDispose.family<Cached<Paginated<Document>>, (String, DocumentQuery)>((
  ref,
  key,
) {
  final (account, q) = key;
  // Riverpod can refresh the previous search while the account switch rebuilds the shell.
  if (account != ref.watch(activeAccountProvider).id) throw ApiException(ApiErrorKind.cancelled);
  final client = ref.watch(clientProvider);
  final db = ref.watch(cacheDbProvider);
  final store = ref.watch(documentStoreProvider);
  final token = CancelToken();
  ref.onDispose(token.cancel);
  return cachedFetch(
    ref,
    key: 'docs.${q.cacheKey}',
    fetch: () async {
      try {
        return await client.documents(q, pageSize: documentPageSize, summaryOnly: true, cancelToken: token);
      } on ApiException catch (e) {
        // The user may not see documents any more.
        if (e.kind == ApiErrorKind.forbidden) purgeIfRefused(client, account, store).ignore();
        rethrow;
      }
    },
    local: () => localDocuments(db, account, q),
    localOffline: true,
    encode: (page) => {
      'count': page.count,
      'results': [
        for (final doc in page.results)
          {
            ...(doc.toJson()..remove('content')),
            if (doc.searchHit != null) '__search_hit__': {'highlights': doc.searchHit!.highlights},
          },
      ],
    },
    decode: (v) => Paginated.fromJson(v as Map<String, dynamic>, Document.fromJson),
  );
}, retry: (_, _) => null);

/// Documents known to be deleted or withdrawn: they leave every open list at once.
class GoneDocuments extends Notifier<Set<int>> {
  @override
  Set<int> build() {
    ref.watch(clientProvider); // Ids only mean something for one server.
    return const {};
  }

  void add(Iterable<int> ids) => state = {...state, ...ids};

  /// A document restored from the trash is back.
  void remove(Iterable<int> ids) => state = state.difference(ids.toSet());
}

final goneDocumentsProvider = NotifierProvider<GoneDocuments, Set<int>>(GoneDocuments.new);

void invalidateDocuments(WidgetRef ref) {
  ref.invalidate(documentsPageProvider);
  ref.invalidate(statisticsProvider);
}

/// After documents were deleted from here: nothing of them stays on this device or on show.
void forgetDocuments(WidgetRef ref, Iterable<int> ids) {
  ref.read(goneDocumentsProvider.notifier).add(ids);
  final account = ref.read(activeAccountProvider).id;
  ref.read(documentStoreProvider).purge(account, ids.toSet()).ignore();
}

String? plainHighlight(String? html) => html
    ?.replaceAll(RegExp(r'<[^>]*>'), '')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&amp;', '&')
    .trim();

class DocumentResults extends ConsumerWidget {
  const DocumentResults({
    super.key,
    required this.query,
    required this.onTap,
    this.onLongPress,
    this.selected = const {},
    this.mode = DocumentViewMode.detailed,
    this.hero = true,
    this.quickEdit = true,
    this.enabled,
  });
  final DocumentQuery query;
  final bool quickEdit;
  final ValueChanged<Document> onTap;
  final ValueChanged<Document>? onLongPress;
  final Set<int> selected;
  final DocumentViewMode mode;
  final bool hero;

  /// Documents it rejects are greyed out and cannot be tapped (pick mode).
  final bool Function(Document)? enabled;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final account = ref.watch(activeAccountProvider).id;
    final provider = documentsPageProvider((account, query));
    final page = ref.watch(provider);
    Future<void> refresh() async {
      try {
        ref.invalidate(provider);
        await ref.read(provider.future);
      } catch (_) {
        /* Rendered by AsyncView. */
      }
    }

    return RefreshIndicator(
      onRefresh: refresh,
      child: AsyncView(
        value: page,
        onRetry: refresh,
        data: (first) => _Pages(key: ValueKey((account, query)), first: first, options: this),
      ),
    );
  }
}

// A new first page replaces the list while the user is at its top. Further down only what changed is updated, so that
// nothing moves under the finger; new documents appear on the way back up.
class _Pages extends ConsumerStatefulWidget {
  const _Pages({super.key, required this.first, required this.options});
  final Cached<Paginated<Document>> first;
  final DocumentResults options;
  @override
  ConsumerState<_Pages> createState() => _PagesState();
}

class _PagesState extends ConsumerState<_Pages> {
  late List<Document> docs = [...widget.first.data.results];
  late bool more = widget.first.data.hasMore;
  bool behind = false;

  /// Pages that brought nothing new after a [merge] had shortened the list.
  int skipped = 0;
  int localSkipped = 0;
  Object? error;
  final token = CancelToken();
  final scroll = ScrollController();
  bool loading = false;

  @override
  void initState() {
    super.initState();
    scroll.addListener(() {
      if (behind && atTop) setState(replace);
    });
  }

  bool get atTop => !scroll.hasClients || scroll.offset < 8;

  void replace() {
    docs = [...widget.first.data.results];
    more = widget.first.data.hasMore;
    error = null;
    behind = false;
    skipped = localSkipped = 0;
  }

  void merge() {
    final fresh = {for (final d in widget.first.data.results) d.id: d};
    // Everything down to the last document of the new page that is known here is covered by that page.
    final covered = docs.lastIndexWhere((d) => fresh.containsKey(d.id));
    docs = [
      for (final (i, d) in docs.indexed)
        if (fresh.containsKey(d.id) || i > covered) fresh[d.id] ?? d,
    ];
    behind = true;
    skipped = localSkipped = 0;
  }

  @override
  void didUpdateWidget(_Pages oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.first, widget.first)) atTop ? replace() : merge();
  }

  @override
  void dispose() {
    token.cancel();
    scroll.dispose();
    super.dispose();
  }

  Future<void> next() async {
    if (loading || !more || !mounted) return;
    loading = true;
    try {
      final (result, local) = await following();
      if (!mounted) return;
      final ids = docs.map((d) => d.id).toSet();
      setState(() {
        final added = result.results.where((d) => ids.add(d.id)).toList();
        if (added.isEmpty) local ? localSkipped++ : skipped++;
        docs.addAll(added);
        more = result.hasMore && result.results.isNotEmpty;
      });
    } catch (e) {
      if (mounted) setState(() => error = e);
    } finally {
      loading = false;
    }
  }

  /// The next page, and whether it comes from this device.
  Future<(Paginated<Document>, bool)> following() async {
    final query = widget.options.query;
    final db = ref.read(cacheDbProvider);
    final account = ref.read(activeAccountProvider).id;
    Future<Paginated<Document>?> local() async =>
        (await localDocuments(db, account, query, offset: docs.length + localSkipped * documentPageSize))?.data;
    if (widget.first.fromCache) {
      if (await local() case final page?) return (page, true);
    }
    try {
      final page = await ref
          .read(clientProvider)
          .documents(
            query,
            page: docs.length ~/ documentPageSize + 1 + skipped,
            pageSize: documentPageSize,
            summaryOnly: true,
            cancelToken: token,
          );
      return (page, false);
    } on ApiException catch (e) {
      if (!e.isUnavailable) rethrow;
      return (await local() ?? (throw e), true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final options = widget.options;
    final gone = ref.watch(goneDocumentsProvider);
    // They no longer count when the next page is worked out.
    ref.listen(goneDocumentsProvider, (_, gone) {
      final before = this.docs.length;
      this.docs.removeWhere((d) => gone.contains(d.id));
      if (this.docs.length < before) skipped = localSkipped = 0;
    });
    final docs = [
      for (final d in this.docs)
        if (!gone.contains(d.id)) d,
    ];
    final grid = options.mode == DocumentViewMode.grid;
    final l = context.l10n;
    Widget card(BuildContext context, int index) {
      final d = docs[index];
      final enabled = options.enabled?.call(d) ?? true;
      final child = Padding(
        padding: EdgeInsets.only(bottom: grid ? 0 : 8),
        child: DocumentCard(
          document: d,
          mode: options.mode,
          selected: options.selected.contains(d.id),
          hero: options.hero,
          highlight: plainHighlight(d.searchHit?.highlights),
          onTap: () => options.onTap(d),
          onLongPress: options.onLongPress == null ? null : () => options.onLongPress!(d),
          onQuickEdit: options.quickEdit && !widget.first.fromCache && d.userCanChange
              ? () async {
                  final updated = await showQuickEdit(context, d);
                  if (updated == null || !mounted) return;
                  setState(() {
                    final i = this.docs.indexWhere((x) => x.id == updated.id);
                    if (i >= 0) this.docs[i] = updated;
                  });
                  ref.invalidate(statisticsProvider);
                }
              : null,
        ),
      );
      return enabled ? child : IgnorePointer(child: Opacity(opacity: 0.38, child: child));
    }

    return CustomScrollView(
      controller: scroll,
      physics: const AlwaysScrollableScrollPhysics(),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        if (widget.first.fromCache) ...[
          SliverToBoxAdapter(child: OfflineBanner(updatedAt: widget.first.updatedAt)),
          if (options.query.text.trim().isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 8, 16, 0),
                child: Text(l.docsOfflineSearch, style: context.text.bodySmall),
              ),
            ),
        ],
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 6, 16, 10),
            child: Text(l.docsViewCount(widget.first.data.count), style: context.text.labelLarge),
          ),
        ),
        if (docs.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyState(
              icon: options.query.isFiltered ? Icons.search_off : Icons.folder_open_outlined,
              title: options.query.isFiltered ? l.docsNoResults : l.docsEmptyArchive,
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            sliver: grid
                ? SliverGrid.builder(
                    gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: 240,
                      mainAxisExtent: 225 + MediaQuery.textScalerOf(context).scale(52),
                      crossAxisSpacing: 8,
                      mainAxisSpacing: 8,
                    ),
                    itemCount: docs.length,
                    itemBuilder: card,
                  )
                : SliverList.builder(itemCount: docs.length, itemBuilder: card),
          ),
        if (more)
          SliverLayoutBuilder(
            builder: (context, constraints) {
              // Slivers may be laid out far beyond the viewport to estimate the scroll extent.
              if (constraints.remainingCacheExtent <= 0) return const SliverToBoxAdapter();
              if (error != null) {
                return SliverToBoxAdapter(
                  child: TextButton.icon(
                    icon: const Icon(Icons.refresh),
                    label: Text('${errorMessage(context, error!)} · ${l.actionRetry}'),
                    onPressed: () => setState(() => error = null),
                  ),
                );
              }
              WidgetsBinding.instance.addPostFrameCallback((_) => next());
              return const SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(child: CircularProgressIndicator()),
                ),
              );
            },
          ),
        const SliverToBoxAdapter(child: SizedBox(height: 16)),
      ],
    );
  }
}
