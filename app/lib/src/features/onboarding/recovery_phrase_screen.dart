import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/security/keep_awake.dart';
import 'package:vault/src/features/unlock/recovery_phrase_form.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Shows a vault's new 24-word recovery phrase once. There is no copy
/// button: the phrase must not reach the clipboard.
class RecoveryPhraseScreen extends ConsumerWidget {
  const RecoveryPhraseScreen({
    required this.words,
    this.forDecoy = false,
    this.replacing = false,
    super.key,
  });

  final List<String> words;

  /// Whether they are the words of a new decoy, which the user may skip.
  final bool forDecoy;

  /// Whether they are to replace words that still work and can be kept.
  final bool replacing;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return KeepAwake(
      child: Scaffold(
        appBar: AppBar(
          title: Text(forDecoy ? "Decoy's recovery phrase" : 'Recovery phrase'),
          automaticallyImplyLeading: false,
          actions: const [LockButton()],
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              Text(
                forDecoy
                    ? 'The decoy is ready. These 24 words open it if you '
                        'forget its PIN, pattern or passphrase. They are not '
                        'the words of your own vault, so keep the two apart. '
                        "They won't be shown again. You can do without them: "
                        'you can always delete the decoy and make a new one.'
                    : 'Write these 24 words down, in order, and keep them '
                        "somewhere safe. They're the only way back in if you "
                        "forget your PIN, pattern or passphrase. They won't be "
                        "shown again after setup, and we can't recover them "
                        'for you. Next, you type them back from your paper.'
                        '${replacing ? ' Until then, your old words still '
                            'work.' : ''}',
              ),
              const SizedBox(height: 24),
              // One word per line: side by side, some people read down and
              // some across, and copy them in the wrong order.
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final (i, word) in words.indexed)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(
                        '${i + 1}. $word',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: forDecoy
                    ? ref.read(setupProvider.notifier).decoyPhraseDone
                    : ref.read(setupProvider.notifier).askForWords,
                child: Text(forDecoy ? 'Done' : "I've written them down"),
              ),
              if (replacing)
                TextButton(
                  onPressed: ref.read(setupProvider.notifier).keepOldPhrase,
                  child: const Text('Stop and keep my old words'),
                ),
              const SizedBox(height: 8),
              Text(
                forDecoy
                    ? 'Anyone with these words can open the decoy.'
                    : 'Anyone with these words can open your vault.',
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

/// Asks for all the words of the phrase before moving on. A copying mistake
/// would otherwise show only when the words are needed.
class ConfirmPhraseScreen extends ConsumerStatefulWidget {
  const ConfirmPhraseScreen({
    this.typed = '',
    this.replacing = false,
    super.key,
  });

  /// What the user typed before looking at the words again.
  final String typed;

  /// Whether the old words still work and can be kept.
  final bool replacing;

  @override
  ConsumerState<ConfirmPhraseScreen> createState() =>
      _ConfirmPhraseScreenState();
}

class _ConfirmPhraseScreenState extends ConsumerState<ConfirmPhraseScreen> {
  late String _typed = widget.typed;
  bool _busy = false;

  Future<String?> _submit(String words) async {
    setState(() => _busy = true);
    final answers = words.split(' ');
    try {
      final wrong =
          await ref.read(setupProvider.notifier).confirmWords(answers);
      return wrong.isEmpty ? null : differentWordsMessage(answers, wrong);
    } on VaultException {
      return 'Something went wrong. Try again.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final setup = ref.read(setupProvider.notifier);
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
              RecoveryPhraseForm(
                message: 'Type all 24 words from your paper, in order. This '
                    'is how you find a mistake now, and not on the day you '
                    'need them.',
                submitLabel: 'Continue',
                busy: _busy,
                initialText: widget.typed,
                onChanged: (text) => _typed = text,
                // Every wrong word is named below, on the list or not.
                checkList: false,
                onSubmit: _submit,
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: _busy ? null : () => setup.showWordsAgain(_typed),
                child: const Text('Show the words again'),
              ),
              if (widget.replacing)
                TextButton(
                  onPressed: _busy ? null : setup.keepOldPhrase,
                  child: const Text('Stop and keep my old words'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
