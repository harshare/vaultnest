import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/documents/document_providers.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/media/delete_originals.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/media/progress_sheet.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// A scan that was saved.
class SavedScan {
  const SavedScan({required this.id, required this.pages});

  /// The new document.
  final String id;

  /// Ids that its pages had in the scan.
  final Set<int> pages;
}

/// Whether the open vault may get another document. If not, says why.
Future<bool> mayAddDocument(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final limit = container.read(entitlementsProvider).documentLimit;
  if (limit == null) return true;
  final List<VaultItem> items;
  try {
    // Counted in the vault, since the list on screen could be out of date.
    items = await container.read(vaultRepositoryProvider).list();
  } on VaultException {
    return false; // locked
  }
  final count = items.where((i) => i.kind == ItemKind.document).length;
  if (count < limit) return true;
  if (!context.mounted) return false;
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('You have $count documents'),
      content: Text(
        'The free version keeps up to $limit documents. To add another, '
        'delete one you no longer need. Photos, videos and files have no '
        'limit.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('OK'),
        ),
      ],
    ),
  );
  return false;
}

/// Scans pages with the camera, then lets the user check and save them.
Future<void> scanDocument(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final repository = container.read(vaultRepositoryProvider);
  if (!await mayAddDocument(context) || !context.mounted) return;
  repository.clearScan();
  await context.push<void>('/documents/scan');
  if (!context.mounted || repository.scanPages().isEmpty) return;
  final saved = await context.push<SavedScan>('/documents/new');
  if (saved == null || !context.mounted) return;
  unawaited(context.push('/documents/item/${saved.id}'));
}

/// Makes a document from photos on the phone, then offers to delete them
/// from the gallery.
Future<void> importDocumentPhotos(BuildContext context) => _withPicked(
      context,
      PickKind.photos,
      (container, transfer, count, say) async {
        final repository = container.read(vaultRepositoryProvider)..clearScan();
        final max = repository.maxScanPages;
        if (count > max) {
          say('A document can have up to $max photos. Choose fewer.');
          return;
        }
        final deletable = <int, int>{};
        final controller = container.read(vaultControllerProvider.notifier);
        final result = await controller.whileBusy(
          () => showProgressSheet(
            context,
            title: 'Finding the pages',
            count: count,
            step: (i, onProgress) async {
              final photo = await transfer.scan(i);
              if (photo.canDeleteOriginal) deletable[photo.page] = i;
            },
          ),
        );
        if (result == null || !context.mounted) return;
        if (result.failed > 0) {
          say(
            count == 1
                ? "That photo couldn't be read."
                : "${result.failed} of $count photos couldn't be read.",
          );
        }
        if (result.stopped) repository.clearScan();
        if (repository.scanPages().isEmpty) return;
        final saved = await context.push<SavedScan>('/documents/new');
        if (saved == null || !context.mounted) return;
        await offerToDeleteOriginals(
          context,
          [
            for (final MapEntry(key: page, value: index) in deletable.entries)
              // Not a photo that was taken out of the scan.
              if (saved.pages.contains(page)) (index: index, id: saved.id),
          ],
          intro: 'The document is in the vault now, cut out and straightened.',
        );
        if (!context.mounted) return;
        unawaited(context.push('/documents/item/${saved.id}'));
      },
    );

/// Imports a PDF as a document. The PDF itself stays as it is.
Future<void> importPdf(BuildContext context) => _withPicked(
      context,
      PickKind.pdf,
      (container, transfer, count, say) async {
        ImportedItem? imported;
        TransferFailure? failure;
        final controller = container.read(vaultControllerProvider.notifier);
        await controller.whileBusy(
          () => showProgressSheet(
            context,
            title: 'Importing',
            count: 1,
            step: (i, onProgress) async {
              try {
                imported = await transfer.importPdf(onProgress: onProgress);
              } on TransferException catch (e) {
                failure = e.reason;
                rethrow;
              }
            },
            onStop: transfer.cancelImport,
          ),
        );
        container.invalidate(vaultItemsProvider);
        if (!context.mounted) return;
        switch (failure) {
          case TransferFailure.tooLong:
            say(
              'That PDF is too long for a document. You can keep it under '
              'Albums & files instead.',
            );
          case TransferFailure.unreadable:
            say(
              "That PDF couldn't be opened. If it has a password, you can "
              'keep it under Albums & files instead.',
            );
          case TransferFailure.failed || TransferFailure.unsupported:
            say("That PDF couldn't be imported.");
          case TransferFailure.locked || TransferFailure.cancelled || null:
        }
        final id = imported?.id;
        if (id == null) return;
        unawaited(container.read(documentTextProvider.notifier).start());
        unawaited(context.push('/documents/item/$id'));
        // A PDF doesn't say what it is.
        unawaited(context.push('/documents/item/$id/edit'));
      },
    );

Future<void> _withPicked(
  BuildContext context,
  PickKind kind,
  Future<void> Function(
    ProviderContainer container,
    MediaTransfer transfer,
    int count,
    void Function(String) say,
  ) use,
) async {
  // Taken before any await: the screen may be gone by the end.
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final controller = container.read(vaultControllerProvider.notifier);
  final transfer = container.read(mediaTransferProvider);

  void say(String message) => messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  if (!await mayAddDocument(context)) return;
  try {
    final count = await controller.whileAway(() => transfer.pick(kind));
    if (count == 0 || !context.mounted) return;
    await use(container, transfer, count, say);
  } on TransferException catch (e) {
    if (!context.mounted) return; // locked
    say(
      e.reason == TransferFailure.unsupported
          ? "That isn't available on this device yet."
          : "That didn't work.",
    );
  } finally {
    try {
      await transfer.release();
    } on TransferException {
      // Nothing was picked.
    }
  }
}
