import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show FutureProviderFamily;
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// The open vault's documents, newest first.
final Provider<AsyncValue<List<VaultItem>>> documentsProvider =
    Provider.autoDispose<AsyncValue<List<VaultItem>>>(
  (ref) => ref.watch(vaultItemsProvider).whenData(
        (items) => [
          for (final item in items)
            if (item.kind == ItemKind.document) item,
        ],
      ),
);

/// A document's fields, with its full number.
final FutureProviderFamily<DocumentDetails, String> documentDetailsProvider =
    FutureProvider.autoDispose.family<DocumentDetails, String>(
  (ref, id) async {
    ref.watch(vaultControllerProvider);
    return await ref.watch(vaultRepositoryProvider).documentDetails(id);
  },
  retry: (retryCount, error) => null,
);

/// Whether the text of pages is being read, so that it can be searched and
/// documents are recognised by it.
///
/// It runs one page at a time while the vault is open, and goes on where it
/// stopped the next time documents are opened.
final documentTextProvider = NotifierProvider<DocumentTextReader, bool>(
  DocumentTextReader.new,
);

class DocumentTextReader extends Notifier<bool> {
  /// Whether [start] was called while it was running, perhaps too late for
  /// the page that was looked for last.
  bool _again = false;

  @override
  bool build() => false;

  /// Reads every page that hasn't been read yet, unless that is running.
  Future<void> start() async {
    _again = true;
    if (state) return;
    final repository = ref.read(vaultRepositoryProvider);
    state = true;
    while (_again) {
      _again = false;
      try {
        while (true) {
          final id = await repository.readNextText();
          if (id == null) break;
          if (!ref.mounted) return;
          ref
            ..invalidate(vaultItemsProvider)
            ..invalidate(documentDetailsProvider(id));
        }
      } on VaultException {
        // Locked, or it can't be read now. It is tried again next time, or at
        // once if a vault was opened meanwhile.
      }
      if (!ref.mounted) return;
    }
    state = false;
  }

  /// Whether some of [items] still have pages to read.
  static bool hasUnread(Iterable<VaultItem> items) =>
      items.any((item) => (item.document?.unreadPages ?? 0) > 0);
}
