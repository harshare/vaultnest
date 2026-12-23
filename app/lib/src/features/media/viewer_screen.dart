import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/album_dialogs.dart';
import 'package:vault/src/features/media/delete_items.dart';
import 'package:vault/src/features/media/export_items.dart';
import 'package:vault/src/features/media/media_providers.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/media/video_view.dart';
import 'package:vault/src/features/media/zoomable_image.dart';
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
    final repository = ref.watch(vaultRepositoryProvider);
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
                    : ZoomableImage(
                        key: ValueKey(item.id),
                        image: VaultImage.photo(repository, item.id),
                        // Until the photo is decrypted.
                        placeholder: item.hasThumbnail
                            ? VaultImage.thumbnail(repository, item.id)
                            : null,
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

class _Message extends StatelessWidget {
  const _Message(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(text, style: const TextStyle(color: Colors.white70));
  }
}
