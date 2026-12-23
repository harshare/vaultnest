import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/onboarding/new_secret_form.dart';
import 'package:vault/src/features/unlock/current_secret_form.dart';
import 'package:vault/src/features/unlock/vault_error_message.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Replaces the open vault's PIN, pattern or passphrase: asks for the
/// current one, then for a new one of any kind. Rust refuses the change
/// without the first step.
class ChangeSecretScreen extends ConsumerStatefulWidget {
  const ChangeSecretScreen({super.key});

  @override
  ConsumerState<ChangeSecretScreen> createState() => _ChangeSecretScreenState();
}

class _ChangeSecretScreenState extends ConsumerState<ChangeSecretScreen> {
  bool _verified = false;
  bool _saving = false;
  String? _error;

  Future<VaultError?> _verify(String secret) async {
    try {
      await ref.read(vaultControllerProvider.notifier).verifySecret(secret);
    } on VaultException catch (e) {
      return e.code;
    }
    if (mounted) setState(() => _verified = true);
    return null;
  }

  Future<void> _save(String secret) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    String? error;
    try {
      await ref.read(vaultControllerProvider.notifier).changeSecret(secret);
    } on VaultException catch (e) {
      error = vaultErrorMessage(e.code);
    }
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = error;
    });
    if (error != null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Changed. Use the new one from now on.')),
    );
    context.pop();
  }

  /// Locks, so that the recovery phrase is the only way on.
  Future<void> _forgot() async {
    final router = GoRouter.of(context);
    final cover = ref.read(calculatorCoverProvider.notifier);
    await ref.read(vaultControllerProvider.notifier).lock();
    cover.open();
    router.go('/unlock/recover');
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Leaving mid-save would hide whether it worked.
      canPop: !_saving,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Change how you unlock'),
          actions: const [LockButton()],
        ),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: _verified ? _newSecret() : _currentSecret(),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _currentSecret() => CurrentSecretForm(
        icon: Icons.lock_open,
        title: "First, confirm it's you",
        typeMessage: 'Enter your current PIN or passphrase.',
        drawMessage: 'Draw your current pattern.',
        submitLabel: 'Continue',
        onSubmit: _verify,
        footer: [
          TextButton(
            onPressed: () => unawaited(_forgot()),
            child: const Text('Forgot it? Use your recovery phrase'),
          ),
        ],
      );

  Widget _newSecret() => NewSecretForm(
        title: 'Choose a new PIN, pattern or passphrase',
        message: 'It replaces your current PIN, pattern or passphrase, which '
            'will no longer work. Your recovery phrase and biometric unlock '
            'stay the same.',
        submitLabel: 'Save',
        busy: _saving,
        error: _error,
        onSubmit: _save,
      );
}
