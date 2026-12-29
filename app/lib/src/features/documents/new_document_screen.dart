import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/documents/add_documents.dart';
import 'package:vault/src/features/documents/document_form.dart';
import 'package:vault/src/features/documents/document_providers.dart';
import 'package:vault/src/features/documents/document_type.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/on_iphone.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Checks a scan before it is saved: its pages, name and type. Pops with a
/// [SavedScan], or null if the scan was discarded.
class NewDocumentScreen extends ConsumerStatefulWidget {
  const NewDocumentScreen({super.key});

  @override
  ConsumerState<NewDocumentScreen> createState() => _NewDocumentScreenState();
}

class _NewDocumentScreenState extends ConsumerState<NewDocumentScreen> {
  late final VaultRepository _repository = ref.read(vaultRepositoryProvider);
  late List<ScannedPage> _pages = _repository.scanPages();
  final _name = TextEditingController();

  /// Null until the user chooses one: then it is recognised by its text.
  DocumentType? _type;
  bool _saving = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() => _pages = _repository.scanPages());
  }

  void _say(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Future<void> _addPage() async {
    await context.push<void>('/documents/scan');
    _refresh();
  }

  Future<void> _adjust(ScannedPage page) async {
    await context.push<void>('/documents/new/${page.id}');
    _refresh();
  }

  void _rotate(ScannedPage page) {
    try {
      _repository.adjustScanPage(
        page.id,
        page.corners,
        (page.quarterTurns + 1) % 4,
      );
    } on VaultException {
      return; // locked
    }
    _refresh();
  }

  void _remove(ScannedPage page) {
    _repository.removeScanPage(page.id);
    _refresh();
  }

  Future<void> _save() async {
    // Taken before any await: the screen may be gone by the end.
    final container = ProviderScope.containerOf(context, listen: false);
    if (!await mayAddDocument(context) || !mounted) return;
    setState(() => _saving = true);
    try {
      final pages = {for (final page in _pages) page.id};
      final type = _type;
      // Without a name or a type, it is named once it has been recognised.
      final name = _name.text.trim();
      final item =
          await container.read(vaultControllerProvider.notifier).whileBusy(
                () => _repository.saveScan(
                  name.isEmpty ? type?.label ?? '' : name,
                  DocumentDetails(
                    docType: type?.stored ?? DocumentType.unknown,
                  ),
                ),
              );
      container.invalidate(vaultItemsProvider);
      unawaited(container.read(documentTextProvider.notifier).start());
      if (mounted) context.pop(SavedScan(id: item.id, pages: pages));
    } on VaultException catch (e) {
      if (mounted && e.code != VaultError.locked) {
        _say("The document couldn't be saved. Is the phone's storage full?");
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _discard() async {
    final discard = _pages.isEmpty ||
        (await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('Discard this scan?'),
                content: const Text("Its pages haven't been saved."),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(false),
                    child: const Text('Keep'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(true),
                    child: const Text('Discard'),
                  ),
                ],
              ),
            ) ??
            false);
    if (!discard || !mounted) return;
    _repository.clearScan();
    // Decoded copies must not outlive it.
    PaintingBinding.instance.imageCache.clear();
    context.pop();
  }

  @override
  Widget build(BuildContext context) {
    final count = _pages.length;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && !_saving) unawaited(_discard());
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('New document'),
          actions: const [LockButton()],
        ),
        body: ListView(
          padding: const EdgeInsets.symmetric(vertical: 16),
          children: [
            SizedBox(
              height: 340,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: count,
                separatorBuilder: (context, i) => const SizedBox(width: 16),
                itemBuilder: (context, i) => _page(i),
              ),
            ),
            if (hasCamera)
              Center(
                child: TextButton.icon(
                  onPressed: _saving || count >= _repository.maxScanPages
                      ? null
                      : _addPage,
                  icon: const Icon(Icons.add_a_photo_outlined),
                  label: const Text('Add page'),
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  DocumentTypeField(
                    type: _type,
                    canBeUnknown: true,
                    onChanged:
                        _saving ? null : (type) => setState(() => _type = type),
                  ),
                  const SizedBox(height: 16),
                  DocumentTextField(
                    key: const Key('document-name'),
                    controller: _name,
                    label: 'Name (optional)',
                    hint: _type?.label,
                    capitalization: TextCapitalization.sentences,
                    enabled: !_saving,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Not saved yet. Leaving the app locks the vault and '
                    'discards this scan.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: _saving || count == 0 ? null : _save,
                    child: _saving
                        ? const SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Save'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _page(int i) {
    final page = _pages[i];
    return SizedBox(
      key: ValueKey(page.id),
      width: 220,
      child: Column(
        children: [
          Expanded(
            child: Center(
              child: InkWell(
                onTap: _saving ? null : () => _adjust(page),
                child: Image(
                  image: VaultImage.scanPreview(_repository, page),
                  gaplessPlayback: true,
                  semanticLabel: 'Page ${i + 1}',
                  frameBuilder: (context, child, frame, wasSync) =>
                      frame == null ? const PagePlaceholder() : child,
                  errorBuilder: (context, error, stack) =>
                      const Icon(Icons.broken_image_outlined),
                ),
              ),
            ),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                onPressed: _saving ? null : () => _adjust(page),
                tooltip: 'Adjust corners of page ${i + 1}',
                icon: const Icon(Icons.crop_free),
              ),
              IconButton(
                onPressed: _saving ? null : () => _rotate(page),
                tooltip: 'Rotate page ${i + 1}',
                icon: const Icon(Icons.rotate_90_degrees_cw_outlined),
              ),
              IconButton(
                onPressed: _saving ? null : () => _remove(page),
                tooltip: 'Remove page ${i + 1}',
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
