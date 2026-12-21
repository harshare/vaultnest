import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Asks the user to confirm, then permanently deletes the photos in [ids]
/// from the vault and says how it went. [onDeleting] is called once the user
/// has confirmed.
///
/// Returns whether every photo is gone. Never throws a [VaultException].
Future<bool> confirmAndDeletePhotos(
  BuildContext context,
  Set<String> ids, {
  VoidCallback? onDeleting,
}) async {
  // Taken before any await: the screen may be left while deleting, and the
  // photo list must be refreshed all the same.
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final repository = container.read(vaultRepositoryProvider);

  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => _ConfirmDeleteDialog(count: ids.length),
  );
  // Unmounted means the vault was locked while the dialog was open.
  if (confirmed != true || !context.mounted) return false;
  onDeleting?.call();

  var failed = 0;
  try {
    for (final id in ids) {
      try {
        await repository.delete(id);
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

  final message = switch ((failed, ids.length)) {
    (0, 1) => 'Photo deleted',
    (0, final count) => '$count photos deleted',
    (_, 1) => "The photo couldn't be deleted.",
    (final failed, final count) => "$failed of $count photos couldn't be "
        'deleted.',
  };
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
  return failed == 0;
}

class _ConfirmDeleteDialog extends StatelessWidget {
  const _ConfirmDeleteDialog({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(count == 1 ? 'Delete photo?' : 'Delete $count photos?'),
      content: Text(
        count == 1
            ? "It will be permanently deleted from the vault. This can't be "
                'undone.'
            : "They will be permanently deleted from the vault. This can't be "
                'undone.',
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
