import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';

import '../../core/api/models.dart';
import '../../core/widgets/common.dart';
import '../../core/widgets/document_thumbnail.dart';
import 'document_files.dart';

/// Matrix changes can arrive during layout or while the tree is torn down, so the parent hears about them
/// after the frame instead of rebuilding in the middle of one.
void notifyZoomed(ValueChanged<bool>? callback, bool value) {
  if (callback == null) return;
  if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
    callback(value);
  } else {
    SchedulerBinding.instance.addPostFrameCallback((_) => callback(value));
  }
}

class DocumentPreview extends ConsumerStatefulWidget {
  const DocumentPreview({super.key, required this.doc, required this.openOriginal, this.onZoomedChanged});
  final Document doc;
  final VoidCallback openOriginal;

  /// Reports whether the preview is zoomed beyond the fitting size, so that a surrounding pager can stop
  /// claiming horizontal drags that the zoomed preview needs for panning.
  final ValueChanged<bool>? onZoomedChanged;
  @override
  ConsumerState<DocumentPreview> createState() => _DocumentPreviewState();
}

class _DocumentPreviewState extends ConsumerState<DocumentPreview> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  CancelToken token = CancelToken();
  final progress = ValueNotifier<double?>(null);
  late final files = DocumentFiles(ref);
  Uint8List? content;
  Object? error;
  final transform = TransformationController();

  /// What the surrounding pager was last told.
  bool zoomed = false;

  /// Whether the content itself is zoomed beyond the fitting size.
  bool contentZoomed = false;

  /// Touch pointers currently down on the preview. A second finger starts a pinch, so the pager must let go of
  /// the gesture before its horizontal drag wins the arena and switches the tab instead of zooming.
  final pointers = <int>{};

  void setZoomed(bool value) {
    contentZoomed = value;
    report();
  }

  void report({bool now = false}) {
    final value = contentZoomed || pointers.length >= 2;
    if (value == zoomed) return;
    zoomed = value;
    if (now) {
      // Pointer events arrive outside of a frame; telling the pager right away lets it drop its drag
      // recognizer before the fingers have moved far enough for it to win.
      widget.onZoomedChanged?.call(value);
    } else {
      notifyZoomed(widget.onZoomedChanged, value);
    }
  }

  void pointerDown(PointerDownEvent e) {
    pointers.add(e.pointer);
    report(now: true);
  }

  void pointerGone(PointerEvent e) {
    if (pointers.remove(e.pointer)) report(now: true);
  }

  /// A copy that cannot be displayed is fetched again once.
  bool repaired = false;

  @override
  void initState() {
    super.initState();
    transform.addListener(() => setZoomed(transform.value.getMaxScaleOnAxis() > 1.01));
    load();
  }

  @override
  void didUpdateWidget(DocumentPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Shown from the stored metadata first: the server may know a newer version. The old one stays until it is here.
    if (oldWidget.doc.modified != widget.doc.modified) load();
  }

  Future<void> load({bool fresh = false}) async {
    token.cancel();
    final current = token = CancelToken();
    try {
      final bytes = await files.bytes(
        widget.doc,
        fresh: fresh,
        token: current,
        progress: (received, total) {
          if (mounted && !current.isCancelled) progress.value = total > 0 ? received / total : null;
        },
      );
      if (!mounted || current.isCancelled) return;
      if (content == null || !listEquals(content, bytes)) setState(() => content = bytes);
    } catch (e) {
      if (mounted && !current.isCancelled && content == null) setState(() => error = e);
    }
  }

  void retry({bool fresh = false}) {
    setState(() {
      progress.value = null;
      error = null;
      content = null;
    });
    load(fresh: fresh);
  }

  void repair() {
    if (repaired || !mounted) return;
    repaired = true;
    retry(fresh: true);
  }

  @override
  void dispose() {
    token.cancel();
    if (zoomed) notifyZoomed(widget.onZoomedChanged, false);
    pointers.clear();
    progress.dispose();
    transform.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final doc = widget.doc;
    final bytes = content;
    final Widget view;
    if (error != null) {
      view = SingleChildScrollView(
        child: ErrorView(error: error!, onRetry: retry),
      );
    } else if (bytes == null) {
      view = Center(
        child: ValueListenableBuilder(
          valueListenable: progress,
          builder: (_, v, _) => CircularProgressIndicator(value: v),
        ),
      );
    } else if (doc.isPdf) {
      view = _Pdf(
        key: ObjectKey(bytes),
        docId: doc.id,
        content: bytes,
        onUnreadable: repair,
        onZoomedChanged: setZoomed,
      );
    } else {
      view = InteractiveViewer(
        transformationController: transform,
        maxScale: 8,
        child: Image.memory(
          bytes,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) =>
              DocumentThumbnail(docId: doc.id, width: 240, height: 320, version: doc.version ?? ''),
        ),
      );
    }
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: pointerDown,
      onPointerUp: pointerGone,
      onPointerCancel: pointerGone,
      child: doc.isPdf
          ? view
          : Column(
              children: [
                Expanded(child: Center(child: view)),
                FilledButton.icon(
                  onPressed: widget.openOriginal,
                  icon: const Icon(Icons.ios_share),
                  label: Text(context.l10n.docsOpenOriginal),
                ),
              ],
            ),
    );
  }
}

class _Pdf extends StatefulWidget {
  const _Pdf({
    super.key,
    required this.docId,
    required this.content,
    required this.onUnreadable,
    required this.onZoomedChanged,
  });
  final int docId;
  final Uint8List content;
  final VoidCallback onUnreadable;
  final ValueChanged<bool> onZoomedChanged;
  @override
  State<_Pdf> createState() => _PdfState();
}

class _PdfState extends State<_Pdf> {
  final viewer = PdfViewerController();
  late final searcher = PdfTextSearcher(viewer);
  final page = ValueNotifier<int>(1);
  final ready = ValueNotifier<bool>(false);
  bool searching = false;

  @override
  void initState() {
    super.initState();
    viewer.addListener(onMatrixChanged);
  }

  /// The document can be panned sideways once its laid-out width exceeds the view port.
  void onMatrixChanged() {
    if (!mounted || !ready.value) return;
    final wide = viewer.documentSize.width * viewer.currentZoom > viewer.viewSize.width + 1;
    widget.onZoomedChanged(wide);
  }

  @override
  void dispose() {
    viewer.removeListener(onMatrixChanged);
    searcher.dispose();
    page.dispose();
    ready.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Column(
      children: [
        Expanded(
          child: PdfViewer.data(
            widget.content,
            // pdfrx shares open documents by name: a new version needs one of its own.
            sourceName: 'document-${widget.docId}-${identityHashCode(widget.content)}',
            controller: viewer,
            params: PdfViewerParams(
              onViewerReady: (_, _) {
                if (!mounted) return;
                ready.value = true;
                onMatrixChanged();
              },
              onPageChanged: (n) {
                if (n != null && mounted) page.value = n;
              },
              pagePaintCallbacks: [searcher.pageTextMatchPaintCallback],
              errorBannerBuilder: (_, e, _, _) {
                WidgetsBinding.instance.addPostFrameCallback((_) => widget.onUnreadable());
                return SingleChildScrollView(child: ErrorView(error: e));
              },
            ),
          ),
        ),
        if (searching)
          ListenableBuilder(
            listenable: searcher,
            builder: (_, _) => Row(
              children: [
                Expanded(
                  child: TextField(
                    autofocus: true,
                    decoration: InputDecoration(hintText: l.actionSearch, isDense: true),
                    onChanged: (v) {
                      if (v.isEmpty) {
                        searcher.resetTextSearch();
                      } else {
                        searcher.startTextSearch(v);
                      }
                    },
                  ),
                ),
                if (searcher.isSearching)
                  const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                else
                  Text('${(searcher.currentIndex ?? -1) + 1}/${searcher.matches.length}'),
                IconButton(
                  tooltip: l.docsPrevious,
                  icon: const Icon(Icons.expand_less),
                  onPressed: searcher.hasMatches ? searcher.goToPrevMatch : null,
                ),
                IconButton(
                  tooltip: l.docsNext,
                  icon: const Icon(Icons.expand_more),
                  onPressed: searcher.hasMatches ? searcher.goToNextMatch : null,
                ),
                IconButton(
                  tooltip: l.actionClose,
                  icon: const Icon(Icons.close),
                  onPressed: () {
                    searcher.resetTextSearch();
                    setState(() => searching = false);
                  },
                ),
              ],
            ),
          )
        else
          ValueListenableBuilder(
            valueListenable: ready,
            builder: (_, loaded, _) => !loaded
                ? const SizedBox.shrink()
                : Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      IconButton(
                        tooltip: l.docsZoomOut,
                        onPressed: () => viewer.zoomDown(),
                        icon: const Icon(Icons.zoom_out),
                      ),
                      ValueListenableBuilder(
                        valueListenable: page,
                        builder: (_, number, _) => Text('$number / ${viewer.pageCount}'),
                      ),
                      IconButton(
                        tooltip: l.docsZoomIn,
                        onPressed: () => viewer.zoomUp(),
                        icon: const Icon(Icons.zoom_in),
                      ),
                      IconButton(
                        tooltip: l.actionSearch,
                        onPressed: () => setState(() => searching = true),
                        icon: const Icon(Icons.search),
                      ),
                    ],
                  ),
          ),
      ],
    );
  }
}
