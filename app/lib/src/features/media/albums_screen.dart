import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/entitlements/free_usage.dart';
import 'package:vault/src/features/media/album_dialogs.dart';
import 'package:vault/src/features/media/media_providers.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// The user's albums, after the built-in Files album.
class AlbumsScreen extends ConsumerWidget {
  const AlbumsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final albums = ref.watch(albumsProvider);
    // One pass over the items, however many albums there are. They are newest
    // first, so an album's first item is its cover.
    final contents = <String, List<VaultItem>>{};
    var files = 0;
    for (final item
        in ref.watch(vaultItemsProvider).value ?? const <VaultItem>[]) {
      if (item.kind == ItemKind.file) files++;
      if (item.albumId case final album? when isMedia(item)) {
        (contents[album] ??= []).add(item);
      }
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('Albums'),
        actions: const [LockButton()],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => unawaited(createAlbum(context)),
        icon: const Icon(Icons.add),
        label: const Text('New album'),
      ),
      body: albums.hasError
          ? const Center(child: Text("Couldn't load your albums."))
          : ListView(
              // Room for the button below the last album.
              padding: EdgeInsets.only(
                bottom: 88 + MediaQuery.paddingOf(context).bottom,
              ),
              children: [
                const FreeUsageBar(documents: false),
                ListTile(
                  leading: const _Cover(icon: Icons.folder_outlined),
                  title: const Text('Files'),
                  subtitle: Text('$files'),
                  onTap: () => context.push('/files'),
                ),
                for (final album in albums.value ?? const <VaultAlbum>[])
                  ListTile(
                    leading: _Cover(
                      icon: Icons.photo_album_outlined,
                      item: contents[album.id]?.first,
                    ),
                    title: Text(album.name),
                    subtitle: Text('${contents[album.id]?.length ?? 0}'),
                    onTap: () => context.push('/albums/${album.id}'),
                  ),
              ],
            ),
    );
  }
}

class _Cover extends ConsumerWidget {
  const _Cover({required this.icon, this.item});

  final IconData icon;
  final VaultItem? item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final placeholder = ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Icon(icon),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox.square(
        dimension: 48,
        child: switch (item) {
          VaultItem(hasThumbnail: true, :final id) => Image(
              image: VaultImage.thumbnail(
                ref.watch(vaultRepositoryProvider),
                id,
              ),
              fit: BoxFit.cover,
              errorBuilder: (context, error, stack) => placeholder,
            ),
          _ => placeholder,
        },
      ),
    );
  }
}
