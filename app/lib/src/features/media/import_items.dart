import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/media/progress_sheet.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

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

    final originals = [
      for (final MapEntry(key: index, value: item) in imported.entries)
        if (item.canDeleteOriginal) (index: index, id: item.id),
    ];
    if (originals.isEmpty) return;
    final backedUp = await _backupIsOn(container);
    if (!context.mounted) return;
    final agreed = await showDialog<bool>(
      context: context,
      builder: (context) => _DeleteOriginalsDialog(
        count: originals.length,
        backedUp: backedUp,
      ),
    );
    if (agreed != true || !context.mounted) return;

    // There is no way back after this, so first make sure that the vault's
    // copies can really be read.
    final repository = container.read(vaultRepositoryProvider);
    final safe = <int>[];
    final checked = await controller.whileBusy(
      () => showProgressSheet(
        context,
        title: 'Checking the copies',
        count: originals.length,
        step: (i, onProgress) async {
          try {
            await repository.verify(originals[i].id);
          } on VaultException {
            throw TransferException(
              repository.isUnlocked
                  ? TransferFailure.failed
                  : TransferFailure.locked,
            );
          }
          safe.add(originals[i].index);
        },
      ),
    );
    if (checked == null || checked.stopped) return;
    if (checked.failed > 0) {
      say(
        "${checked.failed} of ${originals.length} copies couldn't be read "
        'back. Those originals were kept.',
      );
    }
    if (safe.isEmpty) return;
    final deleted = await controller.whileAway(
      () => transfer.deleteOriginals(safe),
    );
    if (deleted && checked.failed == 0) {
      say(safe.length == 1 ? 'Original deleted' : 'Originals deleted');
    }
  } on TransferException catch (e) {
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

Future<bool> _backupIsOn(ProviderContainer container) async {
  try {
    final status = await container.read(vaultRepositoryProvider).backupStatus();
    return status != null && !status.deleting;
  } on VaultException {
    return false;
  }
}

class _DeleteOriginalsDialog extends StatelessWidget {
  const _DeleteOriginalsDialog({required this.count, required this.backedUp});

  final int count;

  /// Whether backup is on. These items are uploaded only later, though.
  final bool backedUp;

  @override
  Widget build(BuildContext context) {
    final one = count == 1;
    return AlertDialog(
      title: Text(one ? 'Delete the original?' : 'Delete $count originals?'),
      content: Text(
        '${one ? 'It is' : 'They are'} in the vault now, but the '
        '${one ? 'original is' : 'originals are'} still in your gallery, '
        'unencrypted. Android will ask you to confirm. Deleting '
        "${one ? 'it' : 'them'} can't be undone, and the vault has the only "
        'copy ${backedUp ? 'until its next backup.' : 'after that. Backup is '
            'off.'}',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Keep'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(one ? 'Delete original' : 'Delete originals'),
        ),
      ],
    );
  }
}
