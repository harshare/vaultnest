import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:vault/src/features/vault/vault_repository.dart';
import 'package:vault/src/features/vault/vault_state.dart';

/// Photos in the unlocked vault, newest first. Recomputed after a lock and
/// unlock, and invalidated after an import.
final FutureProvider<List<PhotoSummary>> photosProvider =
    FutureProvider.autoDispose<List<PhotoSummary>>(
  (ref) {
    ref.watch(vaultStateProvider.select((s) => s.value));
    return ref.read(vaultRepositoryProvider).listPhotos();
  },
  retry: noRetry,
);

/// A photo's decrypted thumbnail. Memory only; dropped when no tile shows it.
final FutureProviderFamily<Uint8List?, String> thumbnailProvider =
    FutureProvider.autoDispose.family<Uint8List?, String>(
  (ref, id) => ref.read(vaultRepositoryProvider).readThumbnail(id),
  retry: noRetry,
);

/// A photo's decrypted bytes. Memory only; dropped when the viewer closes.
final FutureProviderFamily<Uint8List, String> photoBytesProvider =
    FutureProvider.autoDispose.family<Uint8List, String>(
  (ref, id) => ref.read(vaultRepositoryProvider).readItem(id),
  retry: noRetry,
);
