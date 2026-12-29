import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/media_providers.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/media/progress_sheet.dart';
import 'package:vault/src/on_iphone.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// Warns that exported copies aren't encrypted, then writes decrypted copies
/// of [items] to the phone. They also stay in the vault.
///
/// Returns whether all of them were exported.
Future<bool> confirmAndExportItems(
  BuildContext context,
  List<VaultItem> items,
) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final controller = container.read(vaultControllerProvider.notifier);
  final transfer = container.read(mediaTransferProvider);

  void say(String message) => messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('Export ${countItems(items)}?'),
      content: Text(
        "Exported copies are not encrypted. They're saved to "
        '${onIPhone ? 'your photo library, or to a folder you choose' : 'your '
            'gallery or Downloads'}, where other apps and anyone using this '
        'phone can see them, and '
        '${onIPhone ? 'iCloud' : 'cloud backup'} may upload them.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Export'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return false;

  try {
    final ready = await controller.whileAway(transfer.prepareExport);
    if (!ready || !context.mounted) return false;
    var exported = 0;
    final result = await controller.whileBusy(
      () => showProgressSheet(
        context,
        title: 'Exporting',
        count: items.length,
        step: (i, onProgress) async {
          await transfer.export(items[i]);
          exported++;
        },
      ),
    );
    if (result == null) return false;
    say(
      result.failed == 0
          ? '$exported ${exported == 1 ? 'copy' : 'copies'} exported'
          : "${result.failed} of ${countItems(items)} couldn't be exported.",
    );
    return exported == items.length;
  } on TransferException {
    say("Exporting isn't available on this device yet.");
    return false;
  }
}
