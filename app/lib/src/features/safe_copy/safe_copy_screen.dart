import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show FutureProviderFamily;
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/dates/dates.dart';
import 'package:vault/src/features/documents/document_providers.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/media/progress_sheet.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/reminders/reminders.dart';
import 'package:vault/src/features/safe_copy/copy_options.dart';
import 'package:vault/src/features/safe_copy/finished_copy.dart';
import 'package:vault/src/features/safe_copy/page_canvas.dart';
import 'package:vault/src/features/safe_copy/redactions.dart';
import 'package:vault/src/features/safe_copy/stamp.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Parts of a document that people often black out. Found by its text, so
/// there are more once that has been read.
final FutureProviderFamily<List<SensitiveArea>, String> sensitiveAreasProvider =
    FutureProvider.autoDispose.family<List<SensitiveArea>, String>(
  (ref, id) async {
    // Also changes when a page has been read.
    ref.watch(documentDetailsProvider(id));
    return await ref.watch(vaultRepositoryProvider).sensitiveAreas(id);
  },
  retry: (retryCount, error) => null,
);

/// Makes a copy of a document that is safe to hand out: the user blacks out
/// parts of the pages, says what the copy is for, checks the result and
/// shares it. The document itself doesn't change.
class SafeCopyScreen extends ConsumerStatefulWidget {
  const SafeCopyScreen({required this.id, super.key});

  final String id;

  @override
  ConsumerState<SafeCopyScreen> createState() => _SafeCopyScreenState();
}

class _SafeCopyScreenState extends ConsumerState<SafeCopyScreen> {
  late final VaultRepository _repository = ref.read(vaultRepositoryProvider);

  Redactions _redactions = const Redactions();
  final List<Redactions> _undo = [];
  int _page = 0;
  CopyOptions _options = const CopyOptions();

  /// The finished copy, while it is checked.
  FinishedCopy? _copy;
  bool _busy = false;

  @override
  void dispose() {
    _repository.clearSafeCopy();
    super.dispose();
  }

  void _change(Redactions redactions) => setState(() {
        _undo.add(_redactions);
        _redactions = redactions;
      });

  void _goBackToEditing() {
    // Or a failure to share would cover "Next".
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    _repository.clearSafeCopy();
    setState(() => _copy = null);
  }

  Future<void> _onBack() async {
    if (_copy != null) {
      _goBackToEditing();
      return;
    }
    final navigator = Navigator.of(context);
    final discard = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Discard this copy?'),
        content: const Text(
          'What you blacked out is lost. The document stays as it is.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Keep editing'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    if ((discard ?? false) && mounted) navigator.pop();
  }

  /// Asks for the purpose, then makes the copy.
  Future<void> _next(List<int> pages) async {
    final options = await showCopyOptions(
      context,
      options: _options,
      canBePicture: pages.length == 1,
      today: ref.read(clockProvider)(),
    );
    if (options == null || !mounted) return;
    setState(() {
      _options = options;
      _busy = true;
    });
    try {
      await _make(pages, options);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _make(List<int> pages, CopyOptions options) async {
    final messenger = ScaffoldMessenger.of(context);
    final controller = ref.read(vaultControllerProvider.notifier);
    final redactions = _redactions;
    final text = stampText(
      options.purpose,
      formatDate(context, ref.read(clockProvider)()),
    );
    ProgressResult? result;
    final int copy;
    try {
      final stamp = text == null ? null : await drawStamp(text);
      copy = await _repository.startSafeCopy();
      if (!mounted) return;
      result = await controller.whileBusy(
        () => showProgressSheet(
          context,
          title: 'Making the copy',
          count: pages.length,
          step: (i, onProgress) async {
            try {
              await _repository.addSafePage(
                copy,
                widget.id,
                pages[i],
                black: [
                  for (final box in redactions.boxesOn(pages[i])) box.area,
                ],
                stamp: stamp,
              );
            } on VaultException catch (e) {
              throw TransferException(
                e.code == VaultError.locked
                    ? TransferFailure.locked
                    : TransferFailure.failed,
              );
            }
          },
        ),
      );
    } on VaultException {
      return; // locked
    }
    // Null after a lock, which wiped the copy.
    if (result == null || !mounted) return;
    if (result.failed > 0 || result.stopped) {
      // Never one with pages missing.
      _repository.clearSafeCopy();
      if (!result.stopped) {
        messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(content: Text("The copy couldn't be made.")),
          );
      }
      return;
    }
    setState(
      () => _copy = FinishedCopy(
        id: copy,
        pages: pages.length,
        asPdf: options.asPdf || pages.length > 1,
        hasBoxes: pages.any((page) => redactions.boxesOn(page).isNotEmpty),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final documents = ref.watch(documentsProvider);
    final item = documents.value?.where((i) => i.id == widget.id).firstOrNull;
    final copy = _copy;
    return PopScope(
      canPop: copy == null && _redactions.isEmpty && !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_busy) unawaited(_onBack());
      },
      child: copy != null
          ? FinishedCopyView(copy: copy, onEdit: _goBackToEditing)
          : Scaffold(
              appBar: AppBar(
                title: const Text('Share a safe copy'),
                actions: [
                  IconButton(
                    onPressed: _undo.isEmpty || _busy
                        ? null
                        : () => setState(
                              () => _redactions = _undo.removeLast(),
                            ),
                    tooltip: 'Undo',
                    icon: const Icon(Icons.undo),
                  ),
                  const LockButton(),
                ],
              ),
              body: item == null ? const SizedBox.shrink() : _editor(item),
            ),
    );
  }

  Widget _editor(VaultItem item) {
    final count = item.document?.pageCount ?? 0;
    final isReading = (item.document?.unreadPages ?? 0) > 0;
    final suggestions =
        ref.watch(sensitiveAreasProvider(widget.id)).value ?? const [];
    final pages = [
      for (var i = 0; i < count; i++)
        if (!_redactions.leftOut.contains(i)) i,
    ];
    final gestures = MediaQuery.systemGestureInsetsOf(context);
    return SafeArea(
      child: Column(
        children: [
          if (count > 1) _pageBar(count),
          Expanded(
            child: Padding(
              // Clear of the strips where Android takes a drag as Back.
              padding: EdgeInsets.only(
                left: gestures.left,
                right: gestures.right,
              ),
              child: PageCanvas(
                page: _page,
                image: VaultImage.page(_repository, widget.id, _page),
                redactions: _redactions,
                suggestions: suggestions,
                onChanged: _change,
              ),
            ),
          ),
          _suggestions(suggestions, isReading: isReading),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _busy || pages.isEmpty ? null : () => _next(pages),
                child: const Text('Next'),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _pageBar(int count) => Row(
        children: [
          IconButton(
            onPressed: _page == 0 ? null : () => setState(() => _page--),
            tooltip: 'Previous page',
            icon: const Icon(Icons.chevron_left),
          ),
          Text('Page ${_page + 1} of $count'),
          IconButton(
            onPressed:
                _page == count - 1 ? null : () => setState(() => _page++),
            tooltip: 'Next page',
            icon: const Icon(Icons.chevron_right),
          ),
          Expanded(
            child: CheckboxListTile(
              value: !_redactions.leftOut.contains(_page),
              onChanged: (included) => _change(
                _redactions.include(_page, included: included ?? true),
              ),
              title: const Text('In the copy'),
              controlAffinity: ListTileControlAffinity.trailing,
            ),
          ),
        ],
      );

  /// One chip for each kind of suggestion. It covers all pages.
  Widget _suggestions(List<SensitiveArea> found, {required bool isReading}) {
    final kinds = [
      for (final kind in SensitiveKind.values)
        if (found.any((area) => area.kind == kind)) kind,
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            switch ((kinds.isEmpty, isReading)) {
              (_, true) =>
                'Draw boxes over what to hide. Suggestions appear once this '
                    'document has been read.',
              (true, _) =>
                'Draw boxes over what to hide. Use two fingers to zoom.',
              (false, _) =>
                'Draw boxes over what to hide, or tap a suggestion. Check '
                    'every page: not everything is found.',
            },
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (kinds.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final kind in kinds)
                  _chip(kind, found.where((area) => area.kind == kind)),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _chip(SensitiveKind kind, Iterable<SensitiveArea> areas) {
    final selected = areas.every(_redactions.accepted.contains);
    return FilterChip(
      label: Text(kind.label),
      selected: selected,
      onSelected: (_) => _change(
        selected ? _redactions.dismiss(areas) : _redactions.accept(areas),
      ),
    );
  }
}
