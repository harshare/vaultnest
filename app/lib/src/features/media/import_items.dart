import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/delete_originals.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/media/progress_sheet.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// Lets the user choose items on the phone, imports them, then offers to
/// delete the originals from the gallery.
Future<void> importItems(
  BuildContext context,
  PickKind kind, {
  String? albumId,
}) async {
  // Taken before any await: the screen may be gone by the end.
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final controller = container.read(vaultControllerProvider.notifier);
  final transfer = container.read(mediaTransferProvider);

  void say(String message) => messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  try {
    // The system picker backgrounds the app; don't auto-lock for that.
    final count = await controller.whileAway(() => transfer.pick(kind));
    if (count == 0 || !context.mounted) return;

    final imported = <int, ImportedItem>{};
    final ProgressResult? result;
    try {
      result = await controller.whileBusy(
        () => showProgressSheet(
          context,
          title: 'Importing',
          count: count,
          step: (i, onProgress) async => imported[i] = await transfer.import(
            i,
            albumId: albumId,
            onProgress: onProgress,
          ),
          onStop: transfer.cancelImport,
        ),
      );
    } finally {
      if (imported.isNotEmpty) container.invalidate(vaultItemsProvider);
    }
    if (result == null || !context.mounted) return;

    say(
      switch ((result.failed, imported.length)) {
        (0, 0) => 'Nothing imported',
        (0, 1) => '1 item imported',
        (0, final done) => '$done items imported',
        (1, 0) when count == 1 => "That item couldn't be imported.",
        (final failed, _) => "$failed of $count items couldn't be imported.",
      },
    );

    await offerToDeleteOriginals(context, [
      for (final MapEntry(key: index, value: item) in imported.entries)
        if (item.canDeleteOriginal) (index: index, id: item.id),
    ]);
  } on TransferException catch (e) {
    if (!context.mounted) return; // locked
    say(
      e.reason == TransferFailure.unsupported
          ? "That isn't available on this device yet."
          : "That didn't work. Nothing was deleted from your phone.",
    );
  } finally {
    try {
      await transfer.release();
    } on TransferException {
      // Nothing was picked.
    }
  }
}
