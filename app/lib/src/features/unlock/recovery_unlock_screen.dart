import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/unlock/recovery_phrase_form.dart';
import 'package:vault/src/features/unlock/vault_error_message.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// "Forgot PIN": unlocks with the recovery phrase. The router then asks for
/// a new PIN, pattern or passphrase.
class RecoveryUnlockScreen extends ConsumerWidget {
  const RecoveryUnlockScreen({super.key});

  static Future<String?> _unlock(WidgetRef ref, String words) async {
    final controller = ref.read(vaultControllerProvider.notifier);
    await controller.unlockWithRecoveryPhrase(words);
    if (!ref.context.mounted) return null;
    return switch (ref.read(vaultControllerProvider)) {
      VaultLocked(error: VaultError.wrongSecretOrCorrupted) =>
        "That recovery phrase doesn't open a vault on this phone.",
      VaultLocked(:final error?) => vaultErrorMessage(error),
      _ => null,
    };
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final busy =
        ref.watch(vaultControllerProvider.select((s) => s is VaultUnlocking));
    return Scaffold(
      appBar: AppBar(title: const Text('Use your recovery phrase')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            RecoveryPhraseForm(
              message: 'Type the 24 words you wrote down, in order, with a '
                  'space between each. Then you can choose a new PIN, pattern '
                  'or passphrase.',
              submitLabel: 'Unlock',
              busy: busy,
              onSubmit: (words) => _unlock(ref, words),
            ),
            const SizedBox(height: 16),
            Text(
              'Without your PIN, pattern, passphrase or recovery phrase, the '
              "vault can't be opened. We have no copy of any of them.",
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}
