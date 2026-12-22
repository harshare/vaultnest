import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/documents/document_form.dart';
import 'package:vault/src/features/documents/document_providers.dart';
import 'package:vault/src/features/documents/document_type.dart';
import 'package:vault/src/features/media/delete_items.dart';
import 'package:vault/src/features/media/export_items.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/media/zoomable_image.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// A page large enough for the strip of pages. Also shown until the whole one
/// is there.
ImageProvider _small(VaultRepository repository, String id, int page) =>
    VaultImage.page(repository, id, page, side: 1000);

/// One document: its pages and what is known about it.
class DocumentScreen extends ConsumerStatefulWidget {
  const DocumentScreen({required this.id, super.key});

  final String id;

  @override
  ConsumerState<DocumentScreen> createState() => _DocumentScreenState();
}

class _DocumentScreenState extends ConsumerState<DocumentScreen> {
  bool _busy = false;

  Future<void> _delete(VaultItem item) async {
    try {
      final deleted = await confirmAndDeleteItems(
        context,
        [item],
        onDeleting: () => setState(() => _busy = true),
      );
      // Not if the user already went back while it was deleting.
      if (deleted && mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
        context.pop();
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final documents = ref.watch(documentsProvider);
    final item = documents.value?.where((i) => i.id == widget.id).firstOrNull;
    return Scaffold(
      appBar: AppBar(
        title: Text(item?.name ?? ''),
        actions: [
          if (item != null) ...[
            IconButton(
              onPressed: _busy
                  ? null
                  : () => context.push('/documents/item/${item.id}/edit'),
              tooltip: 'Edit',
              icon: const Icon(Icons.edit_outlined),
            ),
            IconButton(
              onPressed:
                  _busy ? null : () => confirmAndExportItems(context, [item]),
              tooltip: 'Export',
              icon: const Icon(Icons.file_upload_outlined),
            ),
            IconButton(
              onPressed: _busy ? null : () => _delete(item),
              tooltip: 'Delete document',
              icon: const Icon(Icons.delete_outline),
            ),
          ],
          const LockButton(),
        ],
      ),
      body: item == null
          ? Center(
              child: documents.isLoading || _busy
                  ? const CircularProgressIndicator()
                  : const Text("This document couldn't be opened."),
            )
          : ListView(
              padding: const EdgeInsets.symmetric(vertical: 16),
              children: [_pages(item), const SizedBox(height: 8), ..._fields()],
            ),
    );
  }

  Widget _pages(VaultItem item) {
    final repository = ref.watch(vaultRepositoryProvider);
    final count = item.document?.pageCount ?? 0;
    return SizedBox(
      height: 280,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: count,
        separatorBuilder: (context, i) => const SizedBox(width: 12),
        itemBuilder: (context, i) => InkWell(
          key: Key('page-$i'),
          onTap: () => context.push('/documents/item/${item.id}/page/$i'),
          child: Image(
            image: _small(repository, item.id, i),
            semanticLabel: 'Page ${i + 1} of $count',
            frameBuilder: (context, child, frame, wasSync) =>
                frame == null ? const PagePlaceholder() : child,
            errorBuilder: (context, error, stack) => const SizedBox(
              width: 198,
              child: Center(child: Text("This page can't be shown.")),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _fields() {
    final details = ref.watch(documentDetailsProvider(widget.id)).value;
    if (details == null) return const [];
    String day(int? seconds) =>
        seconds == null ? '' : formatDay(context, seconds);
    return [
      for (final (label, value) in [
        ('Type', DocumentType.of(details.docType).label),
        ('Holder', details.holder ?? ''),
        ('Number', details.number ?? ''),
        ('Issued', day(details.issueDate)),
        ('Expires', day(details.expiryDate)),
      ])
        ListTile(
          title: Text(label, style: Theme.of(context).textTheme.labelMedium),
          subtitle: Text(
            value.isEmpty ? 'Not set' : value,
            style: Theme.of(context).textTheme.bodyLarge,
          ),
        ),
    ];
  }
}

/// A document's pages, filling the screen. Swipe to move between them.
class DocumentPagesScreen extends ConsumerStatefulWidget {
  const DocumentPagesScreen({required this.id, required this.page, super.key});

  final String id;

  /// The page to show first.
  final int page;

  @override
  ConsumerState<DocumentPagesScreen> createState() =>
      _DocumentPagesScreenState();
}

class _DocumentPagesScreenState extends ConsumerState<DocumentPagesScreen> {
  late final _pages = PageController(initialPage: widget.page);
  late int _page = widget.page;
  bool _zoomed = false;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final repository = ref.watch(vaultRepositoryProvider);
    final documents = ref.watch(documentsProvider).value ?? const [];
    final item = documents.where((i) => i.id == widget.id).firstOrNull;
    final count = item?.document?.pageCount ?? 0;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: count == 0 ? null : Text('${_page + 1} of $count'),
        actions: const [LockButton()],
      ),
      body: PageView.builder(
        controller: _pages,
        // While zoomed in, dragging moves around the page instead.
        physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
        onPageChanged: (page) => setState(() {
          _page = page;
          _zoomed = false;
        }),
        itemCount: count,
        itemBuilder: (context, i) => ZoomableImage(
          key: ValueKey(i),
          image: VaultImage.page(repository, widget.id, i),
          placeholder: _small(repository, widget.id, i),
          onZoomed: (zoomed) {
            if (zoomed != _zoomed && i == _page) {
              setState(() => _zoomed = zoomed);
            }
          },
        ),
      ),
    );
  }
}
