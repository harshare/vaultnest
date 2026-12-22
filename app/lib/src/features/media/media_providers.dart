import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderFamily;
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Which items a screen shows.
sealed class ItemSource {
  const ItemSource();

  bool contains(VaultItem item);
}

/// Every photo and video.
final class AllMedia extends ItemSource {
  const AllMedia();

  @override
  bool contains(VaultItem item) => isMedia(item);
}

/// The photos and videos in one album.
@immutable
final class InAlbum extends ItemSource {
  const InAlbum(this.albumId);

  final String albumId;

  @override
  bool contains(VaultItem item) => isMedia(item) && item.albumId == albumId;

  @override
  bool operator ==(Object other) =>
      other is InAlbum && other.albumId == albumId;

  @override
  int get hashCode => albumId.hashCode;
}

/// Plain files such as PDFs. Shown as an album that is always there.
final class PlainFiles extends ItemSource {
  const PlainFiles();

  @override
  bool contains(VaultItem item) => item.kind == ItemKind.file;
}

bool isMedia(VaultItem item) =>
    item.kind == ItemKind.photo || item.kind == ItemKind.video;

/// The items of a source, newest first.
final ProviderFamily<AsyncValue<List<VaultItem>>, ItemSource> itemsProvider =
    Provider.autoDispose.family<AsyncValue<List<VaultItem>>, ItemSource>(
  (ref, source) => ref.watch(vaultItemsProvider).whenData(
        (items) => [
          for (final item in items)
            if (source.contains(item)) item,
        ],
      ),
);

/// The open vault's albums, by name.
final FutureProvider<List<VaultAlbum>> albumsProvider =
    FutureProvider.autoDispose<List<VaultAlbum>>((ref) async {
  if (ref.watch(vaultControllerProvider) is! VaultUnlocked) return const [];
  final albums = [...await ref.watch(vaultRepositoryProvider).listAlbums()]
    ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  return albums;
});

/// "3 photos", "1 video", or "4 items" for a mix.
String countItems(Iterable<VaultItem> items) =>
    '${items.length} ${nounFor(items)}';

/// The word for these items, in the plural unless there is exactly one.
String nounFor(Iterable<VaultItem> items) {
  final kinds = {for (final item in items) item.kind};
  final noun = switch (kinds.length == 1 ? kinds.single : null) {
    ItemKind.photo => 'photo',
    ItemKind.video => 'video',
    ItemKind.document => 'document',
    ItemKind.file => 'file',
    null => 'item',
  };
  return items.length == 1 ? noun : '${noun}s';
}
