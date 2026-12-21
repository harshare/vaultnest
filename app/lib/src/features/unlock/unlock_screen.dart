import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/onboarding/new_secret_form.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/onboarding/welcome_pages.dart';
import 'package:vault/src/features/security/biometric_widgets.dart';
import 'package:vault/src/features/security/secret_text_field.dart';
import 'package:vault/src/features/unlock/vault_error_message.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';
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

/// Welcome screens, then the first PIN or passphrase.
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
      return WelcomePages(onDone: () => setState(() => _welcomed = true));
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

class _UnlockForm extends ConsumerStatefulWidget {
  const _UnlockForm();

  @override
  ConsumerState<_UnlockForm> createState() => _UnlockFormState();
}

class _UnlockFormState extends ConsumerState<_UnlockForm> {
  final _secret = TextEditingController();
  late final AppLifecycleListener _lifecycle;
  Timer? _ticker;
  bool _numberPad = false;

  /// Seconds left before another attempt is allowed. Rust enforces it; this
  /// only drives the countdown.
  int _wait = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    // Timers don't run reliably in the background, so ask again on return.
    _lifecycle = AppLifecycleListener(onResume: _loadDelay);
    unawaited(_loadDelay());
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _lifecycle.dispose();
    _secret
      ..clear()
      ..dispose();
    super.dispose();
  }

  Future<void> _loadDelay() async {
    var delay = Duration.zero;
    try {
      delay = await ref.read(vaultRepositoryProvider).unlockDelay();
    } on VaultException {
      // Rust still enforces the delay if there is one.
    }
    if (!mounted) return;
    _ticker?.cancel();
    setState(() => _wait = delay.inSeconds);
    if (_wait == 0) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      setState(() => _wait--);
      if (_wait > 0) return;
      _ticker?.cancel();
      _error = null;
      unawaited(_loadDelay());
    });
  }

  Future<void> _submit() async {
    if (_wait > 0) return;
    final secret = _secret.text;
    if (secret.isEmpty) {
      setState(() => _error = 'Enter your PIN or passphrase.');
      return;
    }
    setState(() => _error = null);
    _secret.clear();
    await ref.read(vaultControllerProvider.notifier).unlock(secret);
    if (!mounted) return;
    if (ref.read(vaultControllerProvider) case VaultLocked(:final error?)) {
      setState(() => _error = vaultErrorMessage(error));
      await _loadDelay();
    }
  }

  static String _format(int seconds) {
    final minutes = seconds ~/ 60;
    return '$minutes:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final busy =
        ref.watch(vaultControllerProvider.select((s) => s is VaultUnlocking));
    final theme = Theme.of(context);
    final error = _wait > 0
        ? 'Too many wrong attempts. Try again in ${_format(_wait)}.'
        : _error;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(Icons.lock, size: 48, color: theme.colorScheme.primary),
        const SizedBox(height: 16),
        Text(
          'Vault locked',
          style: theme.textTheme.headlineSmall,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        const Text(
          'Enter your PIN or passphrase to unlock.',
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 24),
        SecretTextField(
          key: const Key('passphrase'),
          controller: _secret,
          label: 'PIN or passphrase',
          // Which one this vault uses is not stored, because that would tell
          // an attacker what to guess. The default keyboard types both.
          keyboardType:
              _numberPad ? TextInputType.number : TextInputType.visiblePassword,
          suffixIcon: IconButton(
            icon: Icon(_numberPad ? Icons.keyboard : Icons.dialpad),
            tooltip: _numberPad ? 'Use full keyboard' : 'Use number pad',
            onPressed: () => setState(() => _numberPad = !_numberPad),
          ),
          enabled: !busy && _wait == 0,
          onSubmitted: (_) => _submit(),
        ),
        if (error != null) ...[
          const SizedBox(height: 12),
          Text(
            error,
            style: TextStyle(color: theme.colorScheme.error),
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: 24),
        FilledButton(
          onPressed: busy || _wait > 0 ? null : _submit,
          child: busy
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Unlock'),
        ),
        const SizedBox(height: 12),
        // Prompts on open when biometric unlock is on; the field above is
        // always the fallback. Hidden otherwise.
        const BiometricUnlockButton(),
        TextButton(
          onPressed: busy ? null : () => context.go('/unlock/recover'),
          child: const Text('Forgot your PIN or passphrase?'),
        ),
      ],
    );
  }
}
