import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/vault/vault_repository.dart';
import 'package:vault/src/features/vault/vault_state.dart';

/// Shortest passphrase accepted when creating a vault.
const minPassphraseLength = 8;

/// Creates the first vault, or unlocks an existing one.
class UnlockScreen extends ConsumerWidget {
  const UnlockScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(vaultStateProvider);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: switch (state) {
                AsyncData(value: VaultState.noVault) => const _PassphraseForm(
                    create: true,
                  ),
                AsyncData() => const _PassphraseForm(create: false),
                AsyncError() => _OpenFailed(
                    onRetry: () => ref.invalidate(vaultStateProvider),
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
        setState(
          () => _error = 'Use at least $minPassphraseLength characters.',
        );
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
    final notifier = ref.read(vaultStateProvider.notifier);
    try {
      if (widget.create) {
        await notifier.create(passphrase);
      } else {
        await notifier.unlock(passphrase);
      }
    } on VaultError catch (e) {
      if (!mounted) return;
      setState(() => _error = _message(e));
    } finally {
      // The vault screens replace this one on success; clear either way.
      if (mounted) {
        _passphrase.clear();
        _confirm.clear();
      }
    }
  }

  static String _message(VaultError error) => switch (error) {
        VaultError.wrongPassphrase => 'Wrong passphrase.',
        VaultError.emptyPassphrase => 'Enter your passphrase.',
        VaultError.passphraseInUse => 'Choose a different passphrase.',
        VaultError.storage => "Couldn't read or write the vault's storage.",
        _ => 'Something went wrong. Try again.',
      };

  @override
  Widget build(BuildContext context) {
    final busy = ref.watch(
      vaultStateProvider.select((s) => s.value == VaultState.unlocking),
    );
    final theme = Theme.of(context);
    return AutofillGroup(
      child: Column(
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
      ),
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
