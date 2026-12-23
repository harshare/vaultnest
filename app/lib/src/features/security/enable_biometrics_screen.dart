import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/features/security/biometric_widgets.dart';
import 'package:vault/src/features/unlock/current_secret_form.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Turns biometric unlock on for the open vault: warns, asks for the current
/// PIN, pattern or passphrase, then for the finger or face. Rust refuses
/// without the second step, so that someone who picks up the phone unlocked
/// can't give themselves lasting access.
///
/// Pops with the [BiometricResult].
class EnableBiometricsScreen extends ConsumerStatefulWidget {
  const EnableBiometricsScreen({super.key});

  @override
  ConsumerState<EnableBiometricsScreen> createState() =>
      _EnableBiometricsScreenState();
}

class _EnableBiometricsScreenState
    extends ConsumerState<EnableBiometricsScreen> {
  Future<VaultError?> _enable(String secret) async {
    final biometrics = ref.read(biometricUnlockProvider);
    try {
      await ref.read(vaultControllerProvider.notifier).verifySecret(secret);
    } on VaultException catch (e) {
      return e.code;
    }
    // Locked meanwhile, or the user went back.
    if (!mounted) return null;
    final result = await biometrics.enable(
      title: 'Turn on biometric unlock',
      cancel: 'Cancel',
    );
    if (mounted) context.pop(result);
    return null;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Text('Biometric unlock'),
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
                    const Text(kBiometricWarning),
                    const SizedBox(height: 24),
                    CurrentSecretForm(
                      icon: Icons.fingerprint,
                      title: "First, confirm it's you",
                      typeMessage: 'Enter your current PIN or passphrase.',
                      drawMessage: 'Draw your current pattern.',
                      submitLabel: 'Turn on',
                      onSubmit: _enable,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
}
