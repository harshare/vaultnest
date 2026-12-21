import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/features/vault/photo_picker.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Grid of the vault's photos, with encrypted thumbnails decrypted into
/// memory as tiles appear.
class PhotoGridScreen extends ConsumerStatefulWidget {
  const PhotoGridScreen({super.key});

  @override
  ConsumerState<PhotoGridScreen> createState() => _PhotoGridScreenState();
}

class _PhotoGridScreenState extends ConsumerState<PhotoGridScreen> {
  bool _importing = false;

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
    return Scaffold(
      appBar: AppBar(
        title: const Text('Photos'),
        actions: const [LockButton()],
      ),
      floatingActionButton: FloatingActionButton.extended(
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
            itemBuilder: (context, i) =>
                _PhotoTile(key: ValueKey(items[i].id), photo: items[i]),
          ),
        AsyncError() => const Center(
            child: Text("Couldn't load your photos."),
          ),
        _ => const Center(child: CircularProgressIndicator()),
      },
    );
  }
}

class _PhotoTile extends ConsumerWidget {
  const _PhotoTile({required this.photo, super.key});

  final VaultItem photo;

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
      child: InkWell(
        key: Key('tile-${photo.id}'),
        onTap: () => context.push('/photos/${photo.id}'),
        child: child,
      ),
    );
  }
}
