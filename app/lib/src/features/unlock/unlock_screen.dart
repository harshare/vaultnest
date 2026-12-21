import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/unlock/recovery_phrase.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Shortest passphrase accepted when creating a vault. A placeholder until
/// onboarding adds a strength check.
const minPassphraseLength = 8;

/// Creates the first vault, or unlocks an existing one.
class UnlockScreen extends ConsumerWidget {
  const UnlockScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final exists = ref.watch(vaultExistsProvider);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: switch (exists) {
                AsyncData(value: final exists) => _PassphraseForm(
                    create: !exists,
                  ),
                AsyncError() => _OpenFailed(
                    onRetry: () => ref.invalidate(vaultExistsProvider),
                  ),
                _ => const Center(child: CircularProgressIndicator()),
              },
            ),
          ),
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

class _PassphraseForm extends ConsumerStatefulWidget {
  const _PassphraseForm({required this.create});

  /// Create a new vault (with confirmation) rather than unlock.
  final bool create;

  @override
  ConsumerState<_PassphraseForm> createState() => _PassphraseFormState();
}

class _PassphraseFormState extends ConsumerState<_PassphraseForm> {
  final _passphrase = TextEditingController();
  final _confirm = TextEditingController();
  bool _creating = false;
  String? _error;

  @override
  void dispose() {
    _passphrase
      ..clear()
      ..dispose();
    _confirm
      ..clear()
      ..dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final passphrase = _passphrase.text;
    if (widget.create) {
      if (passphrase.length < minPassphraseLength) {
        const message = 'Use at least $minPassphraseLength characters.';
        setState(() => _error = message);
        return;
      }
      if (passphrase != _confirm.text) {
        setState(() => _error = "The passphrases don't match.");
        return;
      }
    } else if (passphrase.isEmpty) {
      setState(() => _error = 'Enter your passphrase.');
      return;
    }

    setState(() => _error = null);
    _passphrase.clear();
    _confirm.clear();
    if (widget.create) {
      await _create(passphrase);
    } else {
      await _unlock(passphrase);
    }
  }

  Future<void> _create(String passphrase) async {
    final controller = ref.read(vaultControllerProvider.notifier);
    setState(() => _creating = true);
    try {
      final created = await controller.createVault(passphrase);
      await controller.unlock(passphrase);
      if (ref.read(vaultControllerProvider) is VaultUnlocked) {
        ref
            .read(pendingRecoveryPhraseProvider.notifier)
            .show(created.recoveryWords.split(' '));
      }
      ref.invalidate(vaultExistsProvider);
    } on VaultException catch (e) {
      if (mounted) setState(() => _error = _message(e.code));
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Future<void> _unlock(String passphrase) async {
    await ref.read(vaultControllerProvider.notifier).unlock(passphrase);
    if (!mounted) return;
    if (ref.read(vaultControllerProvider) case VaultLocked(:final error?)) {
      setState(() => _error = _message(error));
    }
  }

  static String _message(VaultError error) => switch (error) {
        VaultError.wrongSecretOrCorrupted => 'Wrong passphrase.',
        VaultError.emptyPassphrase => 'Enter your passphrase.',
        VaultError.passphraseInUse => 'Choose a different passphrase.',
        VaultError.storage => "Couldn't read or write the vault's storage.",
        _ => 'Something went wrong. Try again.',
      };

  @override
  Widget build(BuildContext context) {
    final busy = _creating ||
        ref.watch(vaultControllerProvider.select((s) => s is VaultUnlocking));
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(
          widget.create ? Icons.lock_outline : Icons.lock,
          size: 48,
          color: theme.colorScheme.primary,
        ),
        const SizedBox(height: 16),
        Text(
          widget.create ? 'Create your vault' : 'Vault locked',
          style: theme.textTheme.headlineSmall,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        Text(
          widget.create
              ? 'Choose a passphrase. Everything in the vault is encrypted '
                  "with it on this phone. Don't reuse your phone's PIN."
              : 'Enter your passphrase to unlock.',
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 24),
        _SecretField(
          key: const Key('passphrase'),
          controller: _passphrase,
          label: 'Passphrase',
          enabled: !busy,
          onSubmitted: widget.create ? null : _submit,
        ),
        if (widget.create) ...[
          const SizedBox(height: 12),
          _SecretField(
            key: const Key('confirm'),
            controller: _confirm,
            label: 'Confirm passphrase',
            enabled: !busy,
            onSubmitted: _submit,
          ),
        ],
        if (_error case final error?) ...[
          const SizedBox(height: 12),
          Text(
            error,
            style: TextStyle(color: theme.colorScheme.error),
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: 24),
        FilledButton(
          onPressed: busy ? null : _submit,
          child: busy
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(widget.create ? 'Create vault' : 'Unlock'),
        ),
      ],
    );
  }
}

/// A passphrase field that keeps the keyboard from learning or suggesting
/// what is typed.
class _SecretField extends StatelessWidget {
  const _SecretField({
    required this.controller,
    required this.label,
    required this.enabled,
    required this.onSubmitted,
    super.key,
  });

  final TextEditingController controller;
  final String label;
  final bool enabled;
  final VoidCallback? onSubmitted;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      enabled: enabled,
      obscureText: true,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      keyboardType: TextInputType.visiblePassword,
      textInputAction:
          onSubmitted == null ? TextInputAction.next : TextInputAction.done,
      onSubmitted: onSubmitted == null ? null : (_) => onSubmitted!(),
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
      ),
    );
  }
}
