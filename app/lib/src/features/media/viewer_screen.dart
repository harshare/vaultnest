import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/album_dialogs.dart';
import 'package:vault/src/features/media/delete_items.dart';
import 'package:vault/src/features/media/export_items.dart';
import 'package:vault/src/features/media/media_providers.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/media/video_view.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// Full-screen photos and videos, decrypted into memory. Swipe to move
/// between the items of [source]; pinch or double-tap to zoom.
class ViewerScreen extends ConsumerStatefulWidget {
  const ViewerScreen({
    required this.id,
    this.source = const AllMedia(),
    super.key,
  });

  /// The item to show first.
  final String id;
  final ItemSource source;

  @override
  ConsumerState<ViewerScreen> createState() => _ViewerScreenState();
}

class _ViewerScreenState extends ConsumerState<ViewerScreen> {
  /// The items when the viewer opened. Fixed, so that nothing moves under the
  /// user's finger; the viewer closes when it changes one of them.
  List<VaultItem>? _items;
  PageController? _pages;
  int _page = 0;
  bool _zoomed = false;
  bool _busy = false;

  @override
  void dispose() {
    _pages?.dispose();
    super.dispose();
  }

  void _start(List<VaultItem> items) {
    final index = items.indexWhere((item) => item.id == widget.id);
    if (index < 0) return;
    _items = items;
    _page = index;
    _pages = PageController(initialPage: index);
  }

  Future<void> _delete(VaultItem item) async {
    try {
      final deleted = await confirmAndDeleteItems(
        context,
        [item],
        onDeleting: () => setState(() => _busy = true),
      );
      // Not if the user already went back while it was deleting.
      if (deleted && mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
        context.pop();
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _move(VaultItem item) async {
    final moved = await moveItems(context, [item]);
    // It may not be in the album being viewed any more.
    if (moved && mounted && widget.source is InAlbum) context.pop();
  }

  @override
  Widget build(BuildContext context) {
    final loaded = ref.watch(itemsProvider(widget.source));
    if (_items == null && loaded.hasValue) _start(loaded.requireValue);
    final items = _items;
    final current = items?[_page];
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        actions: [
          if (current != null) ...[
            IconButton(
              onPressed: _busy ? null : () => _move(current),
              tooltip: 'Move to album',
              icon: const Icon(Icons.drive_file_move_outline),
            ),
            IconButton(
              onPressed: _busy
                  ? null
                  : () => confirmAndExportItems(context, [current]),
              tooltip: 'Export',
              icon: const Icon(Icons.file_upload_outlined),
            ),
            IconButton(
              onPressed: _busy ? null : () => _delete(current),
              tooltip: 'Delete ${nounFor([current])}',
              icon: const Icon(Icons.delete_outline),
            ),
          ],
          const LockButton(),
        ],
      ),
      body: items == null
          ? Center(
              child: loaded.isLoading
                  ? const CircularProgressIndicator()
                  : const _Message("This item couldn't be opened."),
            )
          : PageView.builder(
              controller: _pages,
              // While zoomed in, dragging moves around the photo instead.
              physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
              onPageChanged: (page) => setState(() {
                _page = page;
                _zoomed = false;
              }),
              itemCount: items.length,
              itemBuilder: (context, i) {
                final item = items[i];
                return item.kind == ItemKind.video
                    ? VideoView(key: ValueKey(item.id), video: item)
                    : _PhotoView(
                        key: ValueKey(item.id),
                        photo: item,
                        onZoomed: (zoomed) {
                          if (zoomed != _zoomed && i == _page) {
                            setState(() => _zoomed = zoomed);
                          }
                        },
                      );
              },
            ),
    );
  }
}

class _PhotoView extends ConsumerStatefulWidget {
  const _PhotoView({required this.photo, required this.onZoomed, super.key});

  final VaultItem photo;

  /// Called when the photo becomes, or stops being, larger than the screen,
  /// or a second finger lands to make it so.
  final ValueChanged<bool> onZoomed;

  @override
  ConsumerState<_PhotoView> createState() => _PhotoViewState();
}

class _PhotoViewState extends ConsumerState<_PhotoView> {
  final _transform = TransformationController();
  final _fingers = <int>{};
  Offset _doubleTap = Offset.zero;

  bool get _enlarged => _transform.value.getMaxScaleOnAxis() > 1.01;

  @override
  void initState() {
    super.initState();
    _transform.addListener(_report);
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  void _report() => widget.onZoomed(_enlarged || _fingers.length > 1);

  void _toggleZoom() {
    if (_enlarged) {
      _transform.value = Matrix4.identity();
      return;
    }
    const scale = 3.0;
    // Keeps the tapped point where it is.
    _transform.value = Matrix4.identity()
      ..translateByDouble(
        _doubleTap.dx * (1 - scale),
        _doubleTap.dy * (1 - scale),
        0,
        1,
      )
      ..scaleByDouble(scale, scale, 1, 1);
  }

  @override
  Widget build(BuildContext context) {
    final repository = ref.watch(vaultRepositoryProvider);
    final photo = widget.photo;
    return Listener(
      onPointerDown: (event) {
        _fingers.add(event.pointer);
        _report();
      },
      onPointerUp: (event) {
        _fingers.remove(event.pointer);
        _report();
      },
      onPointerCancel: (event) {
        _fingers.remove(event.pointer);
        _report();
      },
      child: GestureDetector(
        onDoubleTapDown: (details) => _doubleTap = details.localPosition,
        onDoubleTap: _toggleZoom,
        child: InteractiveViewer(
          transformationController: _transform,
          maxScale: 8,
          minScale: 1,
          child: SizedBox.expand(
            child: Image(
              key: const Key('photo'),
              image: VaultImage.photo(repository, photo.id),
              fit: BoxFit.contain,
              // The thumbnail stands in until the photo is decrypted.
              frameBuilder: (context, child, frame, wasSync) => frame != null
                  ? child
                  : photo.hasThumbnail
                      ? Image(
                          image: VaultImage.thumbnail(repository, photo.id),
                          fit: BoxFit.contain,
                          errorBuilder: (context, error, stack) =>
                              const SizedBox.shrink(),
                        )
                      : const Center(child: CircularProgressIndicator()),
              errorBuilder: (context, error, stack) => const Center(
                child: _Message("This photo can't be shown."),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(text, style: const TextStyle(color: Colors.white70));
  }
}
