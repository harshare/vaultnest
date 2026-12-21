import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/security/keep_awake.dart';
import 'package:vault/src/features/security/secret_text_field.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Shows a vault's new 24-word recovery phrase once. There is no copy
/// button: the phrase must not reach the clipboard.
class RecoveryPhraseScreen extends ConsumerWidget {
  const RecoveryPhraseScreen({required this.words, super.key});

  final List<String> words;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return KeepAwake(
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Recovery phrase'),
          automaticallyImplyLeading: false,
          actions: const [LockButton()],
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              const Text(
                'Write these 24 words down, in order, and keep them somewhere '
                "safe. They're the only way back in if you forget your PIN, "
                "pattern or passphrase. They won't be shown again after "
                "setup, and we can't recover them for you.",
              ),
              const SizedBox(height: 24),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final (i, word) in words.indexed)
                    Chip(label: Text('${i + 1}. $word')),
                ],
              ),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: ref.read(setupProvider.notifier).askForWords,
                child: const Text("I've written them down"),
              ),
              const SizedBox(height: 8),
              Text(
                'Anyone with these words can open your vault.',
                style: Theme.of(context).textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Asks for a few words of the phrase before moving on.
class ConfirmPhraseScreen extends ConsumerStatefulWidget {
  const ConfirmPhraseScreen({required this.positions, super.key});

  /// Zero-based positions of the words to ask for.
  final List<int> positions;

  @override
  ConsumerState<ConfirmPhraseScreen> createState() =>
      _ConfirmPhraseScreenState();
}

class _ConfirmPhraseScreenState extends ConsumerState<ConfirmPhraseScreen> {
  late final List<TextEditingController> _answers = [
    for (final _ in widget.positions) TextEditingController(),
  ];
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    for (final answer in _answers) {
      answer
        ..clear()
        ..dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    try {
      final correct = await ref
          .read(setupProvider.notifier)
          .confirmWords([for (final a in _answers) a.text]);
      if (!correct) {
        error = "Those words don't match. Check what you wrote down.";
      }
    } on VaultException {
      error = 'Something went wrong. Try again.';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return KeepAwake(
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Check your words'),
          automaticallyImplyLeading: false,
          actions: const [LockButton()],
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              const Text('Type these words from the list you wrote down.'),
              const SizedBox(height: 24),
              for (final (i, position) in widget.positions.indexed) ...[
                SecretTextField(
                  key: Key('word$i'),
                  controller: _answers[i],
                  label: 'Word ${position + 1}',
                  obscureText: false,
                  textInputAction: i == widget.positions.length - 1
                      ? TextInputAction.done
                      : TextInputAction.next,
                  onSubmitted: i == widget.positions.length - 1
                      ? (_) => _submit()
                      : null,
                ),
                const SizedBox(height: 12),
              ],
              if (_error case final error?) ...[
                Text(
                  error,
                  style: TextStyle(color: theme.colorScheme.error),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
              ],
              const SizedBox(height: 12),
              FilledButton(
                onPressed: _busy ? null : _submit,
                child: const Text('Continue'),
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: _busy
                    ? null
                    : ref.read(setupProvider.notifier).showWordsAgain,
                child: const Text('Show the words again'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
