import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/unlock/recovery_phrase.dart';

/// Shows a new vault's 24-word recovery phrase once. There is no copy
/// button: the phrase must not reach the clipboard.
class RecoveryPhraseScreen extends ConsumerStatefulWidget {
  const RecoveryPhraseScreen({super.key});

  @override
  ConsumerState<RecoveryPhraseScreen> createState() =>
      _RecoveryPhraseScreenState();
}

class _RecoveryPhraseScreenState extends ConsumerState<RecoveryPhraseScreen> {
  bool _confirmed = false;

  @override
  Widget build(BuildContext context) {
    final words = ref.watch(pendingRecoveryPhraseProvider) ?? const [];
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Recovery phrase'),
        automaticallyImplyLeading: false,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const Text(
              'Write these 24 words down, in order, and keep them somewhere '
              "safe. They're the only way back in if you forget your "
              "passphrase. They won't be shown again, and we can't recover "
              'them for you.',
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
            CheckboxListTile(
              value: _confirmed,
              onChanged: (v) => setState(() => _confirmed = v ?? false),
              title: const Text("I've written down all 24 words"),
              controlAffinity: ListTileControlAffinity.leading,
              contentPadding: EdgeInsets.zero,
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: _confirmed
                  ? () =>
                      ref.read(pendingRecoveryPhraseProvider.notifier).dismiss()
                  : null,
              child: const Text('Continue'),
            ),
            const SizedBox(height: 8),
            Text(
              'Anyone with these words can open your vault.',
              style: theme.textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}
