import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/documents/document_details.dart';
import 'package:vault/src/features/documents/document_form.dart';
import 'package:vault/src/features/documents/document_providers.dart';
import 'package:vault/src/features/documents/document_type.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/entitlements/paywall.dart';
import 'package:vault/src/features/media/delete_items.dart';
import 'package:vault/src/features/media/export_items.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/media/zoomable_image.dart';
import 'package:vault/src/features/reminders/reminders.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/documents.dart';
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

  /// Stores what the user said about the details that were read.
  Future<void> _update(VaultItem item, DocumentDetails details) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    try {
      await container
          .read(vaultRepositoryProvider)
          .updateDocument(item.id, item.name, details);
      container
        ..invalidate(vaultItemsProvider)
        ..invalidate(documentDetailsProvider(item.id));
    } on VaultException catch (e) {
      // After a lock the unlock screen is showing, so say nothing.
      if (e.code != VaultError.locked) {
        messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(content: Text("That couldn't be saved.")),
          );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _share(VaultItem item) async {
    if (await requirePro(context, ProFeature.safeCopy) && mounted) {
      unawaited(context.push('/documents/item/${item.id}/share'));
    }
  }

  void _edit(VaultItem item) =>
      unawaited(context.push('/documents/item/${item.id}/edit'));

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
              onPressed: _busy ? null : () => _edit(item),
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
              children: [
                _pages(item),
                if ((item.document?.pageCount ?? 0) > 0)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: OutlinedButton.icon(
                      onPressed: _busy ? null : () => _share(item),
                      icon: const Icon(Icons.ios_share),
                      label: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(child: Text('Share a safe copy')),
                          ProBadge(margin: EdgeInsets.only(left: 8)),
                        ],
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
                ..._fields(item),
              ],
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

  List<Widget> _fields(VaultItem item) {
    final details = ref.watch(documentDetailsProvider(widget.id)).value;
    if (details == null) return const [];
    String day(int? seconds) =>
        seconds == null ? '' : formatDay(context, seconds);
    final isReading = (item.document?.unreadPages ?? 0) > 0;
    final isExpired = (daysLeft(item, ref.watch(clockProvider)()) ?? 0) < 0;
    final isUnknown = details.docType == DocumentType.unknown;
    final type = DocumentType.of(details.docType);
    return [
      if (isReading && ref.watch(documentTextProvider))
        const ListTile(
          dense: true,
          leading: SizedBox.square(
            dimension: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          title: Text(
            'Reading this document on this phone. Empty fields are filled in '
            'with what it says.',
          ),
        ),
      if (details.dateQuestions.isNotEmpty)
        _DateQuestions(
          questions: details.dateQuestions,
          onAnswer: _busy
              ? null
              : (dayFirst) =>
                  _update(item, details.withDates(dayFirst: dayFirst)),
          onNeither: _busy
              ? null
              : () async {
                  await _update(
                    item,
                    details.copyWith(dateQuestions: const []),
                  );
                  if (mounted) _edit(item);
                },
        )
      else if (details.unchecked)
        _Note(
          title: isExpired ? 'Has it expired?' : 'Check these details',
          text: isExpired
              ? 'The page seems to say that it expired on '
                  '${day(details.expiryDate)}. The year may have been '
                  'misread, and then you would get no reminder. Compare it, '
                  'and the other details, with the page.'
              : 'They were read from the pages, and reading makes mistakes.',
          actions: [
            TextButton(
              onPressed: _busy ? null : () => _edit(item),
              child: const Text('Change'),
            ),
            FilledButton.tonal(
              onPressed: _busy
                  ? null
                  : () => _update(item, details.copyWith(unchecked: false)),
              child: const Text('All correct'),
            ),
          ],
        ),
      for (final (label, value) in [
        ('Type', isUnknown ? 'Not known yet' : type.label),
        ('Holder', details.holder ?? ''),
        ('Number', details.number ?? ''),
        if (type.isPersonal || details.nationality != null)
          ('Nationality', details.nationality ?? ''),
        if (type.isPersonal || details.birthDate != null)
          ('Born', day(details.birthDate)),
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

/// Something about the details that needs the user.
class _Note extends StatelessWidget {
  const _Note({
    required this.title,
    required this.text,
    required this.actions,
  });

  final String title;
  final String text;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Card(
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(text),
              const SizedBox(height: 12),
              Wrap(spacing: 8, runSpacing: 8, children: actions),
            ],
          ),
        ),
      );
}

/// Asks how to read dates such as 03/04/2032.
class _DateQuestions extends StatelessWidget {
  const _DateQuestions({
    required this.questions,
    required this.onAnswer,
    required this.onNeither,
  });

  final List<DateQuestion> questions;

  /// Called with whether the day comes first. Null while it can't be answered.
  final ValueChanged<bool>? onAnswer;
  final VoidCallback? onNeither;

  @override
  Widget build(BuildContext context) {
    String reading({required bool dayFirst}) => [
          for (final question in questions)
            '${switch (question.field) {
              DateField.birth => 'Born',
              DateField.issue => 'Issued',
              DateField.expiry => 'Expires',
            }} ${formatDay(
              context,
              dayFirst ? question.dayFirst : question.monthFirst,
            )}',
        ].join('\n');
    return _Note(
      title: questions.length == 1 ? 'Which date is it?' : 'Which dates?',
      text: "The page doesn't show whether the day or the month comes first.",
      actions: [
        for (final dayFirst in [true, false])
          FilledButton.tonal(
            onPressed: onAnswer == null ? null : () => onAnswer!(dayFirst),
            child: Text(reading(dayFirst: dayFirst)),
          ),
        TextButton(onPressed: onNeither, child: const Text('Neither')),
      ],
    );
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
