import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/onboarding/new_secret_form.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/onboarding/welcome_pages.dart';
import 'package:vault/src/features/security/biometric_widgets.dart';
import 'package:vault/src/features/unlock/current_secret_form.dart';
import 'package:vault/src/features/unlock/vault_error_message.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Welcomes a new user and creates the first vault, or unlocks an existing
/// one.
class UnlockScreen extends ConsumerWidget {
  const UnlockScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final exists = ref.watch(vaultExistsProvider);
    return Scaffold(
      body: SafeArea(
        child: switch (exists) {
          AsyncData(value: true) => const _Centered(child: _UnlockForm()),
          AsyncData() => const _FirstRun(),
          AsyncError() => _Centered(
              child: _OpenFailed(
                onRetry: () => ref.invalidate(vaultExistsProvider),
              ),
            ),
          _ => const Center(child: CircularProgressIndicator()),
        },
      ),
    );
  }
}

class _Centered extends StatelessWidget {
  const _Centered({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: child,
        ),
      ),
    );
  }
}

class _OpenFailed extends StatelessWidget {
  const _OpenFailed({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Text("The vault's storage couldn't be opened."),
        const SizedBox(height: 16),
        FilledButton(onPressed: onRetry, child: const Text('Try again')),
      ],
    );
  }
}

/// Welcome screens, then the first PIN, pattern or passphrase.
class _FirstRun extends ConsumerStatefulWidget {
  const _FirstRun();

  @override
  ConsumerState<_FirstRun> createState() => _FirstRunState();
}

class _FirstRunState extends ConsumerState<_FirstRun> {
  bool _welcomed = false;

  @override
  Widget build(BuildContext context) {
    if (!_welcomed) {
      return WelcomePages(
        onDone: () => setState(() => _welcomed = true),
        onRestore: () => context.go('/unlock/restore'),
      );
    }
    final vault = ref.watch(vaultControllerProvider);
    return _Centered(
      child: NewSecretForm(
        title: 'Create your vault',
        message: 'Choose how to unlock it. Everything in the vault is '
            'encrypted with this on your phone.',
        submitLabel: 'Create vault',
        busy: vault is VaultUnlocking,
        error: switch (vault) {
          VaultLocked(:final error?) => vaultErrorMessage(error),
          _ => null,
        },
        onSubmit: (secret) =>
            unawaited(ref.read(setupProvider.notifier).createVault(secret)),
      ),
    );
  }
}

class _UnlockForm extends ConsumerWidget {
  const _UnlockForm();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final busy =
        ref.watch(vaultControllerProvider.select((s) => s is VaultUnlocking));
    return CurrentSecretForm(
      icon: Icons.lock,
      title: 'Vault locked',
      typeMessage: 'Enter your PIN or passphrase to unlock.',
      drawMessage: 'Draw your pattern to unlock.',
      submitLabel: 'Unlock',
      busy: busy,
      onSubmit: (secret) async {
        await ref.read(vaultControllerProvider.notifier).unlock(secret);
        if (!context.mounted) return null;
        return switch (ref.read(vaultControllerProvider)) {
          VaultLocked(:final error) => error,
          _ => null,
        };
      },
      footer: [
        // Prompts on open when biometric unlock is on; the field above is
        // always the fallback. Hidden otherwise.
        const BiometricUnlockButton(),
        TextButton(
          onPressed: busy ? null : () => context.go('/unlock/recover'),
          child: const Text('Forgot your PIN, pattern or passphrase?'),
        ),
      ],
    );
  }
}
