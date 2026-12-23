import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/unlock/current_secret_form.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Lets the PIN, pattern or passphrase open the backup: warns, then asks for
/// it. The backup needs a key slot of its own for that, because the vault's
/// works only on this phone.
///
/// Pops with `true` when done.
class AllowBackupPinScreen extends ConsumerWidget {
  const AllowBackupPinScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    Future<VaultError?> allow(String secret) async {
      try {
        await ref
            .read(vaultControllerProvider.notifier)
            .allowBackupSecret(secret);
      } on VaultException catch (e) {
        return e.code;
      }
      if (context.mounted) context.pop(true);
      return null;
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('PIN for the backup'),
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
                    'You could then restore without your 24 words. But anyone '
                    'who gets into your Google account could try every PIN, '
                    'with no waiting time. A 6-digit PIN or a pattern can be '
                    'found that way in days. A long passphrase is much safer.',
                  ),
                  const SizedBox(height: 24),
                  CurrentSecretForm(
                    icon: Icons.cloud_outlined,
                    title: 'Let your PIN open the backup?',
                    typeMessage: 'Enter your current PIN or passphrase.',
                    drawMessage: 'Draw your current pattern.',
                    submitLabel: 'Allow',
                    onSubmit: allow,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
