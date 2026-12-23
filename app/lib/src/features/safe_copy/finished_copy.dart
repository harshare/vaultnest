import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/media/zoomable_image.dart';
import 'package:vault/src/features/safe_copy/safe_share.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// A copy that Rust has ready.
@immutable
class FinishedCopy {
  const FinishedCopy({
    required this.id,
    required this.pages,
    required this.asPdf,
    required this.hasBoxes,
  });

  final int id;
  final int pages;

  /// Otherwise a picture, which has one page.
  final bool asPdf;

  /// Whether something is blacked out.
  final bool hasBoxes;
}

/// Shows the pages of a copy exactly as they will be shared, and shares them.
class FinishedCopyView extends ConsumerStatefulWidget {
  const FinishedCopyView({required this.copy, required this.onEdit, super.key});

  final FinishedCopy copy;
  final VoidCallback onEdit;

  @override
  ConsumerState<FinishedCopyView> createState() => _FinishedCopyViewState();
}

class _FinishedCopyViewState extends ConsumerState<FinishedCopyView> {
  int _page = 0;
  bool _zoomed = false;
  bool _sharing = false;

  Future<void> _share() async {
    final messenger = ScaffoldMessenger.of(context);
    final share = ref.read(safeShareProvider);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Share this copy?'),
        content: Text(
          'The copy leaves the vault and is not encrypted. The app you choose, '
          'and everyone who gets the copy, can keep it and pass it on.'
          '${widget.copy.hasBoxes ? '' : '\n\nNothing in it is blacked out.'}'
          '\n\nThe vault locks when you leave this app.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Share'),
          ),
        ],
      ),
    );
    if (!(confirmed ?? false) || !mounted) return;
    setState(() => _sharing = true);
    try {
      await share.share(widget.copy.id, asPdf: widget.copy.asPdf);
    } on ShareException {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text("The copy couldn't be shared.")),
        );
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final repository = ref.watch(vaultRepositoryProvider);
    final copy = widget.copy;
    return Scaffold(
      appBar: AppBar(
        leading: BackButton(onPressed: widget.onEdit),
        title: Text(
          copy.pages == 1
              ? 'Check the copy'
              : 'Check the copy: ${_page + 1} of ${copy.pages}',
        ),
        actions: const [LockButton()],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: PageView.builder(
                // While zoomed in, dragging moves around the page instead.
                physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
                onPageChanged: (page) => setState(() {
                  _page = page;
                  _zoomed = false;
                }),
                itemCount: copy.pages,
                itemBuilder: (context, i) => ZoomableImage(
                  key: ValueKey(i),
                  image: VaultImage.safePage(repository, copy.id, i),
                  onZoomed: (zoomed) {
                    if (zoomed != _zoomed && i == _page) {
                      setState(() => _zoomed = zoomed);
                    }
                  },
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    copy.asPdf
                        ? 'This is what others get, as a PDF of pictures. '
                            'Nothing is left under black boxes.'
                        : 'This is what others get, as a picture. Nothing is '
                            'left under black boxes.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: _sharing ? null : _share,
                    icon: const Icon(Icons.ios_share),
                    label: const Text('Share'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
