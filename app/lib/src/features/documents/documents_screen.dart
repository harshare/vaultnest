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
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// The vault's documents by type, and a search through what is written on
/// them.
class DocumentsScreen extends ConsumerStatefulWidget {
  const DocumentsScreen({super.key});

  @override
  ConsumerState<DocumentsScreen> createState() => _DocumentsScreenState();
}

class _DocumentsScreenState extends ConsumerState<DocumentsScreen> {
  final _query = TextEditingController();

  /// Ids that match the query; null without one.
  Set<String>? _found;

  /// Whether the results for the query are still to come. The first search
  /// after unlocking takes a while in a large vault.
  bool _searching = false;
  bool _adding = false;

  @override
  void initState() {
    super.initState();
    // After the first frame: providers can't change while building.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(ref.read(documentTextProvider.notifier).start());
    });
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final query = _query.text;
    if (query.trim().isEmpty) {
      setState(() {
        _found = null;
        _searching = false;
      });
      return;
    }
    setState(() => _searching = true);
    try {
      final items = await ref.read(vaultRepositoryProvider).search(query);
      // Unless the user has typed on since.
      if (!mounted || query != _query.text) return;
      setState(() {
        _found = {for (final item in items) item.id};
        _searching = false;
      });
    } on VaultException {
      // Locked; this screen is going away.
    }
  }

  Future<void> _add() async {
    final add = await showModalBottomSheet<Future<void> Function(BuildContext)>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (icon, label, action) in const [
              (Icons.document_scanner_outlined, 'Scan', scanDocument),
              (
                Icons.photo_library_outlined,
                'Choose photos',
                importDocumentPhotos,
              ),
              (Icons.picture_as_pdf_outlined, 'Choose a PDF', importPdf),
            ])
              ListTile(
                leading: Icon(icon),
                title: Text(label),
                onTap: () => Navigator.of(context).pop(action),
              ),
          ],
        ),
      ),
    );
    if (add == null || !mounted) return;
    setState(() => _adding = true);
    try {
      await add(context);
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final documents = ref.watch(documentsProvider);
    // Text that was just read, or a changed document, can match now.
    ref.listen(documentsProvider, (previous, next) {
      if (_found != null && next.hasValue) unawaited(_search());
    });
    return Scaffold(
      appBar: AppBar(
        title: const Text('Documents'),
        actions: const [LockButton()],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _adding ? null : _add,
        icon: const Icon(Icons.add),
        label: const Text('Add'),
      ),
      body: switch (documents) {
        AsyncValue(value: final all?) when all.isEmpty => const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'No documents yet. Scan one, or add photos or a PDF.',
                textAlign: TextAlign.center,
              ),
            ),
          ),
        AsyncValue(value: final all?) => _list(all),
        AsyncError() =>
          const Center(child: Text("Couldn't load your documents.")),
        _ => const Center(child: CircularProgressIndicator()),
      },
    );
  }

  Widget _list(List<VaultItem> all) {
    final found = _found;
    final shown = [
      for (final item in all)
        if (found == null || found.contains(item.id)) item,
    ];
    final reading =
        ref.watch(documentTextProvider) && DocumentTextReader.hasUnread(all);
    return ListView(
      // Room for the button below the last document.
      padding:
          EdgeInsets.only(bottom: 88 + MediaQuery.paddingOf(context).bottom),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: TextField(
            key: const Key('document-search'),
            controller: _query,
            onChanged: (_) => unawaited(_search()),
            textInputAction: TextInputAction.search,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            autofillHints: null,
            decoration: InputDecoration(
              hintText: 'Search names and text',
              prefixIcon: _searching
                  ? const Padding(
                      padding: EdgeInsets.all(14),
                      child: SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  : const Icon(Icons.search),
              suffixIcon: _query.text.isEmpty
                  ? null
                  : IconButton(
                      onPressed: () {
                        _query.clear();
                        unawaited(_search());
                      },
                      tooltip: 'Clear search',
                      icon: const Icon(Icons.clear),
                    ),
              border: const OutlineInputBorder(),
            ),
          ),
        ),
        if (reading)
          const ListTile(
            dense: true,
            leading: SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            title: Text(
              'Reading new pages on this phone, to recognise and search them',
            ),
          ),
        if (shown.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Text('Nothing found', textAlign: TextAlign.center),
          ),
        for (final type in DocumentType.values)
          if ([
            for (final item in shown)
              if (DocumentType.of(item.document?.docType) == type) item,
          ]
              case final items when items.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Semantics(
                header: true,
                child: Text(
                  type.plural,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
            ),
            for (final item in items) _DocumentTile(item, type),
          ],
      ],
    );
  }
}

class _DocumentTile extends ConsumerWidget {
  const _DocumentTile(this.item, this.type);

  final VaultItem item;
  final DocumentType type;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final document = item.document;
    final details = [
      if (document?.holder case final holder?) holder,
      if (document?.maskedNumber case final number?) number,
      if (document?.expiryDate case final day?)
        'Expires ${formatDay(context, day)}',
      if (document?.unchecked ?? false) 'Check the details',
    ].join(' · ');
    return ListTile(
      key: Key('tile-${item.id}'),
      leading: SizedBox.square(
        dimension: 48,
        child: item.hasThumbnail
            ? Image(
                image: VaultImage.thumbnail(
                  ref.watch(vaultRepositoryProvider),
                  item.id,
                ),
                fit: BoxFit.cover,
                errorBuilder: (context, error, stack) => Icon(type.icon),
              )
            : Icon(type.icon),
      ),
      title: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: details.isEmpty ? null : Text(details),
      onTap: () => context.push('/documents/item/${item.id}'),
    );
  }
}
