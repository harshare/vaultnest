import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/secret_text_field.dart';
import 'package:vault/src/features/unlock/vault_error_message.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

const _wordCount = 24;

/// "Forgot PIN": unlocks with the recovery phrase. The router then asks for
/// a new PIN, pattern or passphrase.
class RecoveryUnlockScreen extends ConsumerStatefulWidget {
  const RecoveryUnlockScreen({super.key});

  @override
  ConsumerState<RecoveryUnlockScreen> createState() =>
      _RecoveryUnlockScreenState();
}

class _RecoveryUnlockScreenState extends ConsumerState<RecoveryUnlockScreen> {
  final _phrase = TextEditingController();
  int _count = 0;
  String? _error;

  @override
  void dispose() {
    _phrase
      ..clear()
      ..dispose();
    super.dispose();
  }

  static List<String> _words(String text) =>
      text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();

  Future<void> _submit() async {
    setState(() => _error = null);
    // The text stays in the field on failure: retyping 24 words because of
    // one typo would be cruel.
    await ref
        .read(vaultControllerProvider.notifier)
        .unlockWithRecoveryPhrase(_words(_phrase.text).join(' '));
    if (!mounted) return;
    if (ref.read(vaultControllerProvider) case VaultLocked(:final error?)) {
      setState(
        () => _error = switch (error) {
          VaultError.invalidRecoveryPhrase =>
            "That isn't a valid recovery phrase. Check for typos and that "
                'the words are in order.',
          VaultError.wrongSecretOrCorrupted =>
            "That recovery phrase doesn't open a vault on this phone.",
          _ => vaultErrorMessage(error),
        },
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy =
        ref.watch(vaultControllerProvider.select((s) => s is VaultUnlocking));
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Use your recovery phrase')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const Text(
              'Type the 24 words you wrote down, in order, with a space '
              'between each. Then you can choose a new PIN, pattern or '
              'passphrase.',
            ),
            const SizedBox(height: 24),
            SecretTextField(
              key: const Key('recovery'),
              controller: _phrase,
              label: 'Recovery phrase',
              obscureText: false,
              maxLines: 6,
              enabled: !busy,
              onChanged: (text) => setState(() {
                _count = _words(text).length;
                _error = null;
              }),
            ),
            const SizedBox(height: 8),
            Text(
              '$_count of $_wordCount words',
              style: theme.textTheme.bodySmall,
            ),
            if (_error case final error?) ...[
              const SizedBox(height: 12),
              Text(error, style: TextStyle(color: theme.colorScheme.error)),
            ],
            const SizedBox(height: 24),
            FilledButton(
              onPressed: busy || _count != _wordCount ? null : _submit,
              child: busy
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Unlock'),
            ),
            const SizedBox(height: 16),
            Text(
              'Without your PIN, pattern, passphrase or recovery phrase, the '
              "vault can't be opened. We have no copy of any of them.",
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}
