import 'package:material_ui/material_ui.dart';

/// The three welcome screens shown before the first vault is created.
class WelcomePages extends StatefulWidget {
  const WelcomePages({
    required this.onDone,
    required this.onRestore,
    super.key,
  });

  final VoidCallback onDone;

  /// The user has a backup from another phone.
  final VoidCallback onRestore;

  @override
  State<WelcomePages> createState() => _WelcomePagesState();
}

class _WelcomePagesState extends State<WelcomePages> {
  static const List<(IconData, String, String)> _pages = [
    (
      Icons.enhanced_encryption_outlined,
      'Encrypted on this phone',
      'Your photos, videos and documents are encrypted on this phone before '
          'they are stored. No account, no ads, no tracking.',
    ),
    (
      Icons.key_outlined,
      "We can't recover a lost PIN",
      'Only you can open your vault. Next, you will get 24 recovery words to '
          'write down. If you forget your PIN, pattern or passphrase, they are '
          'the only way back in.',
    ),
    (
      Icons.cloud_outlined,
      'Backups stay encrypted',
      'Nothing leaves this phone unless you turn on backup. Backups are '
          'encrypted here first, so the backup provider cannot read them.',
    ),
  ];

  final _controller = PageController();
  int _page = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _next() {
    if (_page == _pages.length - 1) {
      widget.onDone();
      return;
    }
    _controller.nextPage(
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: [
        Expanded(
          child: PageView(
            controller: _controller,
            onPageChanged: (page) => setState(() => _page = page),
            children: [
              for (final (icon, title, body) in _pages)
                Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(32),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 420),
                      child: Column(
                        children: [
                          Icon(
                            icon,
                            size: 72,
                            color: theme.colorScheme.primary,
                          ),
                          const SizedBox(height: 24),
                          Text(
                            title,
                            style: theme.textTheme.headlineSmall,
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 12),
                          Text(body, textAlign: TextAlign.center),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        Semantics(
          label: 'Page ${_page + 1} of ${_pages.length}',
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (var i = 0; i < _pages.length; i++)
                Container(
                  width: 8,
                  height: 8,
                  margin: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: i == _page
                        ? theme.colorScheme.primary
                        : theme.colorScheme.outlineVariant,
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FilledButton(
                onPressed: _next,
                child:
                    Text(_page == _pages.length - 1 ? 'Get started' : 'Next'),
              ),
              TextButton(
                onPressed: widget.onRestore,
                child: const Text('Restore from a backup'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
