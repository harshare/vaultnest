import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/unlock/current_secret_form.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Gives the open vault new recovery words, for someone whose paper is lost
/// or wrong: explains, then asks for the current PIN, pattern or passphrase.
/// Rust refuses without that step. The router then shows the words.
class NewRecoveryPhraseScreen extends ConsumerStatefulWidget {
  const NewRecoveryPhraseScreen({super.key});

  @override
  ConsumerState<NewRecoveryPhraseScreen> createState() =>
      _NewRecoveryPhraseScreenState();
}

class _NewRecoveryPhraseScreenState
    extends ConsumerState<NewRecoveryPhraseScreen> {
  Future<VaultError?> _start(String secret) async {
    final setup = ref.read(setupProvider.notifier);
    try {
      await ref.read(vaultControllerProvider.notifier).verifySecret(secret);
      // Locked meanwhile, or the user went back.
      if (!mounted) return null;
      await setup.replacePhrase();
    } on VaultException catch (e) {
      return e.code;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Text('New recovery words'),
          actions: const [LockButton()],
        ),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  children: [
                    const Text(
                      'Get 24 new words if yours are lost or have a mistake '
                      'in them. The old ones stop working as soon as you have '
                      'typed the new ones back. Until then nothing changes, '
                      'so you can stop at any time.',
                    ),
                    const SizedBox(height: 24),
                    CurrentSecretForm(
                      icon: Icons.key_outlined,
                      title: "First, confirm it's you",
                      typeMessage: 'Enter your current PIN or passphrase.',
                      drawMessage: 'Draw your current pattern.',
                      submitLabel: 'Show new words',
                      onSubmit: _start,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
}
