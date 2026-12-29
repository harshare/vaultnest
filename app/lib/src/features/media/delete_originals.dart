import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/media/progress_sheet.dart';
import 'package:vault/src/on_iphone.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Offers to delete [originals] from the gallery, once the vault's copies
/// have been read back. Each is a picked item, and the vault item it is in
/// now. [intro] replaces the sentence that says they are in the vault.
///
/// Throws [TransferException].
Future<void> offerToDeleteOriginals(
  BuildContext context,
  List<({int index, String id})> originals, {
  String? intro,
}) async {
  // Taken before any await: the screen may be gone by the end.
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final controller = container.read(vaultControllerProvider.notifier);
  final transfer = container.read(mediaTransferProvider);

  void say(String message) => messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  if (originals.isEmpty) return;
  final backedUp = await _backupIsOn(container);
  if (!context.mounted) return;
  final agreed = await showDialog<bool>(
    context: context,
    builder: (context) => _DeleteOriginalsDialog(
      count: originals.length,
      intro: intro,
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
  // The vault may have locked meanwhile, and the lock screen must not say
  // what was in it.
  if (deleted && checked.failed == 0 && context.mounted) {
    say(safe.length == 1 ? 'Original deleted' : 'Originals deleted');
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
  const _DeleteOriginalsDialog({
    required this.count,
    required this.intro,
    required this.backedUp,
  });

  final int count;
  final String? intro;

  /// Whether backup is on. These items are uploaded only later, though.
  final bool backedUp;

  String get _androidDeletes => 'Android will ask you to confirm. Deleting '
      "${count == 1 ? 'it' : 'them'} can't be undone.";

  /// iOS keeps deleted photos, and an app can't empty that album.
  String get _iPhoneDeletes => 'Your iPhone will ask you to confirm, and then '
      'keeps ${count == 1 ? 'it' : 'them'} in Recently Deleted for up to 30 '
      'days. To remove ${count == 1 ? 'it' : 'them'} at once, delete '
      '${count == 1 ? 'it' : 'them'} there too, in the Photos app.';

  @override
  Widget build(BuildContext context) {
    final one = count == 1;
    return AlertDialog(
      title: Text(one ? 'Delete the original?' : 'Delete $count originals?'),
      content: Text(
        '${intro ?? '${one ? 'It is' : 'They are'} in the vault now.'} The '
        '${one ? 'original is' : 'originals are'} still in your '
        '${onIPhone ? 'photo library' : 'gallery'}, unencrypted. '
        '${onIPhone ? _iPhoneDeletes : _androidDeletes} The vault has the only '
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
