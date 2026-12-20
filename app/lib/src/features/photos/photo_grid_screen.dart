import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/photos/photos_providers.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/features/vault/photo_picker.dart';
import 'package:vault/src/features/vault/vault_repository.dart';
import 'package:vault/src/features/vault/vault_state.dart';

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
    final notifier = ref.read(vaultStateProvider.notifier);
    final picker = ref.read(photoPickerProvider);
    final repo = ref.read(vaultRepositoryProvider);
    setState(() => _importing = true);
    try {
      // The system picker backgrounds the app; don't auto-lock for that.
      final picked = await notifier.runWithoutAutoLock(picker.pickPhoto);
      if (picked == null) return;
      try {
        await repo.importPhoto(name: picked.name, bytes: picked.bytes);
      } finally {
        picked.bytes.fillRange(0, picked.bytes.length, 0);
      }
      ref.invalidate(photosProvider);
    } on PhotoPickException catch (e) {
      _showError(
        switch (e.reason) {
          PhotoPickFailure.tooLarge => 'That photo is too large to import.',
          PhotoPickFailure.unsupported =>
            "Importing photos isn't available on this device yet.",
          PhotoPickFailure.unreadable => "That photo couldn't be read.",
        },
      );
    } on VaultError catch (e) {
      // A lock while importing sends us to the unlock screen anyway.
      if (e != VaultError.locked) _showError("The photo couldn't be imported.");
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final photos = ref.watch(photosProvider);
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
            itemBuilder: (context, i) => _PhotoTile(
              key: ValueKey(items[i].id),
              photo: items[i],
            ),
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

  final PhotoSummary photo;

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
      child = switch (ref.watch(thumbnailProvider(photo.id))) {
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
        onTap: () => context.push('/photos/${photo.id}'),
        child: child,
      ),
    );
  }
}
