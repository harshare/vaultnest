import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/photos/delete_photos.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/features/vault/photo_picker.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Grid of the vault's photos, with encrypted thumbnails decrypted into
/// memory as tiles appear. Long-press a photo, or tap Select, to pick photos
/// to delete.
class PhotoGridScreen extends ConsumerStatefulWidget {
  const PhotoGridScreen({super.key});

  @override
  ConsumerState<PhotoGridScreen> createState() => _PhotoGridScreenState();
}

class _PhotoGridScreenState extends ConsumerState<PhotoGridScreen> {
  bool _importing = false;
  bool _selecting = false;
  bool _deleting = false;
  final Set<String> _selected = {};

  void _startSelecting([String? id]) {
    if (_deleting) return;
    setState(() {
      _selecting = true;
      if (id != null) _selected.add(id);
    });
  }

  void _stopSelecting() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  void _toggle(String id) {
    if (_deleting) return;
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  Future<void> _deleteSelected() async {
    try {
      final deleted = await confirmAndDeletePhotos(
        context,
        {..._selected},
        onDeleting: () => setState(() => _deleting = true),
      );
      if (deleted && mounted) _stopSelecting();
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  Future<void> _import() async {
    final controller = ref.read(vaultControllerProvider.notifier);
    final picker = ref.read(photoPickerProvider);
    final repository = ref.read(vaultRepositoryProvider);
    setState(() => _importing = true);
    try {
      // The system picker backgrounds the app; don't auto-lock for that.
      final picked = await controller.whileAway(picker.pickPhoto);
      if (picked == null) return;
      // importBytes zeroes the bytes afterwards.
      await repository.importBytes(
        picked.bytes,
        ImportOptions(
          name: picked.name,
          kind: ItemKind.photo,
          createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        ),
      );
      ref.invalidate(vaultItemsProvider);
      _showMessage('Photo imported');
    } on PhotoPickException catch (e) {
      final message = switch (e.reason) {
        PhotoPickFailure.tooLarge => 'That photo is too large to import.',
        PhotoPickFailure.unsupported =>
          "Importing photos isn't available on this device yet.",
        PhotoPickFailure.unreadable => "That photo couldn't be read.",
      };
      _showMessage(message);
    } on VaultException catch (e) {
      // A lock while importing sends us to the unlock screen anyway.
      if (e.code != VaultError.locked) {
        _showMessage("The photo couldn't be imported.");
      }
    } on Object {
      // Never fail silently; the message says nothing about the photo.
      _showMessage("The photo couldn't be imported.");
      rethrow;
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final photos = ref.watch(
      vaultItemsProvider.select(
        (items) => items.whenData(
          (all) => [
            for (final item in all)
              if (item.kind == ItemKind.photo) item,
          ],
        ),
      ),
    );
    // After a partly failed delete, only photos that still exist count.
    ref.listen(vaultItemsProvider, (previous, next) {
      if (next case AsyncData(value: final items)) {
        final ids = {for (final item in items) item.id};
        if (!ids.containsAll(_selected)) {
          setState(() => _selected.retainAll(ids));
        }
      }
    });
    final hasPhotos = photos.value?.isNotEmpty ?? false;
    final scaffold = Scaffold(
      appBar: _selecting
          ? AppBar(
              leading: IconButton(
                onPressed: _deleting ? null : _stopSelecting,
                tooltip: 'Cancel selection',
                icon: const Icon(Icons.close),
              ),
              title: Text('${_selected.length} selected'),
              actions: [
                IconButton(
                  onPressed:
                      _selected.isEmpty || _deleting ? null : _deleteSelected,
                  tooltip: 'Delete selected',
                  icon: _deleting
                      ? const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.delete_outline),
                ),
                const LockButton(),
              ],
            )
          : AppBar(
              title: const Text('Photos'),
              actions: [
                if (hasPhotos)
                  TextButton(
                    onPressed: _startSelecting,
                    child: const Text('Select'),
                  ),
                const LockButton(),
              ],
            ),
      floatingActionButton: _selecting
          ? null
          : FloatingActionButton.extended(
              onPressed: _importing ? null : _import,
              icon: _importing
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.add_photo_alternate_outlined),
              label: const Text('Import photo'),
            ),
      body: switch (photos) {
        AsyncData(value: final items) when items.isEmpty => const Center(
            child: Text('No photos yet'),
          ),
        AsyncData(value: final items) => GridView.builder(
            padding: const EdgeInsets.all(2),
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 128,
              mainAxisSpacing: 2,
              crossAxisSpacing: 2,
            ),
            itemCount: items.length,
            itemBuilder: (context, i) {
              final id = items[i].id;
              return _PhotoTile(
                key: ValueKey(id),
                photo: items[i],
                selected: _selecting ? _selected.contains(id) : null,
                onTap: _selecting
                    ? () => _toggle(id)
                    : () => context.push('/photos/$id'),
                onLongPress:
                    _selecting ? () => _toggle(id) : () => _startSelecting(id),
              );
            },
          ),
        AsyncError() => const Center(
            child: Text("Couldn't load your photos."),
          ),
        _ => const Center(child: CircularProgressIndicator()),
      },
    );
    // Back leaves selection first, then the screen.
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && !_deleting) _stopSelecting();
      },
      child: scaffold,
    );
  }
}

class _PhotoTile extends ConsumerWidget {
  const _PhotoTile({
    required this.photo,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    super.key,
  });

  final VaultItem photo;

  /// Whether the photo is selected, or `null` when not selecting.
  final bool? selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = Theme.of(context).colorScheme;
    final placeholder = ColoredBox(
      color: colors.surfaceContainerHighest,
      child: Icon(Icons.photo_outlined, color: colors.onSurfaceVariant),
    );
    final Widget child;
    if (!photo.hasThumbnail) {
      child = placeholder;
    } else {
      child = switch (ref.watch(vaultThumbnailProvider(photo.id))) {
        AsyncData(value: final bytes?) => Image.memory(
            bytes,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (context, error, stack) => placeholder,
          ),
        _ => placeholder,
      };
    }
    return Semantics(
      button: true,
      label: 'Photo',
      selected: selected,
      child: InkWell(
        key: Key('tile-${photo.id}'),
        onTap: onTap,
        onLongPress: onLongPress,
        child: switch (selected) {
          null => child,
          final selected => Stack(
              fit: StackFit.expand,
              children: [
                child,
                if (selected)
                  ColoredBox(color: colors.primary.withValues(alpha: 0.4)),
                Align(
                  alignment: Alignment.topRight,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      selected
                          ? Icons.check_circle
                          : Icons.radio_button_unchecked,
                      color: Colors.white,
                      shadows: const [Shadow(blurRadius: 4)],
                    ),
                  ),
                ),
              ],
            ),
        },
      ),
    );
  }
}
