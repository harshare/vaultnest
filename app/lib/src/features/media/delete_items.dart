import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/media_providers.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Asks the user to confirm, then permanently deletes [items] from the vault
/// and says how it went. [onDeleting] is called once the user has confirmed.
///
/// Returns whether every item is gone. Never throws a [VaultException].
Future<bool> confirmAndDeleteItems(
  BuildContext context,
  List<VaultItem> items, {
  VoidCallback? onDeleting,
}) async {
  // Taken before any await: the screen may be left while deleting, and the
  // item list must be refreshed all the same.
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final repository = container.read(vaultRepositoryProvider);

  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => _ConfirmDeleteDialog(items: items),
  );
  // Unmounted means the vault was locked while the dialog was open.
  if (confirmed != true || !context.mounted) return false;
  onDeleting?.call();

  var failed = 0;
  try {
    for (final item in items) {
      try {
        await repository.delete(item.id);
      } on VaultException catch (e) {
        // Locked meanwhile: the unlock screen is showing, so say nothing.
        if (e.code == VaultError.locked) return false;
        // Already gone is what the user asked for.
        if (e.code != VaultError.notFound) failed++;
      }
    }
  } finally {
    // Decoded copies of deleted photos must not outlive them.
    PaintingBinding.instance.imageCache.clear();
    container.invalidate(vaultItemsProvider);
  }

  final noun = nounFor(items);
  final message = switch ((failed, items.length)) {
    (0, 1) => '${noun[0].toUpperCase()}${noun.substring(1)} deleted',
    (0, _) => '${countItems(items)} deleted',
    (_, 1) => "The $noun couldn't be deleted.",
    _ => "$failed of ${countItems(items)} couldn't be deleted.",
  };
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
  return failed == 0;
}

class _ConfirmDeleteDialog extends StatelessWidget {
  const _ConfirmDeleteDialog({required this.items});

  final List<VaultItem> items;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final one = items.length == 1;
    return AlertDialog(
      title: Text('Delete ${one ? nounFor(items) : countItems(items)}?'),
      content: Text(
        '${one ? 'It' : 'They'} will be permanently deleted from the vault. '
        "This can't be undone.",
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          style: TextButton.styleFrom(foregroundColor: colors.error),
          child: const Text('Delete'),
        ),
      ],
    );
  }
}
