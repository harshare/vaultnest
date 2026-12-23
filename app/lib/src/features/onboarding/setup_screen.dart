import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/features/onboarding/new_secret_form.dart';
import 'package:vault/src/features/onboarding/recovery_phrase_screen.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/features/security/biometric_widgets.dart';
import 'package:vault/src/features/unlock/vault_error_message.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Shows the current [SetupStep].
class SetupScreen extends ConsumerWidget {
  const SetupScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return switch (ref.watch(setupProvider)) {
      SetupNewSecret() => const _NewSecretStep(),
      SetupInterrupted() => const _InterruptedStep(),
      SetupShowPhrase(:final words, :final replacing) =>
        RecoveryPhraseScreen(words: words, replacing: replacing),
      SetupDecoyPhrase(:final words) =>
        RecoveryPhraseScreen(words: words, forDecoy: true),
      SetupConfirmPhrase(:final typed, :final replacing) =>
        ConfirmPhraseScreen(typed: typed, replacing: replacing),
      SetupPhraseReplaced() => const _PhraseReplacedStep(),
      SetupBiometrics() => const _BiometricStep(),
      SetupBackup() => const _BackupStep(),
      // For the frame before the router leaves this screen.
      null => const Scaffold(),
    };
  }
}

/// Layout shared by the short steps.
class _StepScaffold extends StatelessWidget {
  const _StepScaffold({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        actions: const [LockButton()],
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: children,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

List<Widget> _heading(
  BuildContext context,
  IconData icon,
  String title,
  String body,
) {
  final theme = Theme.of(context);
  return [
    Icon(icon, size: 48, color: theme.colorScheme.primary),
    const SizedBox(height: 16),
    Text(
      title,
      style: theme.textTheme.headlineSmall,
      textAlign: TextAlign.center,
    ),
    const SizedBox(height: 8),
    Text(body, textAlign: TextAlign.center),
  ];
}

Widget _errorText(BuildContext context, String error) => Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Text(
        error,
        style: TextStyle(color: Theme.of(context).colorScheme.error),
        textAlign: TextAlign.center,
      ),
    );

class _NewSecretStep extends ConsumerStatefulWidget {
  const _NewSecretStep();

  @override
  ConsumerState<_NewSecretStep> createState() => _NewSecretStepState();
}

class _NewSecretStepState extends ConsumerState<_NewSecretStep> {
  bool _busy = false;
  String? _error;

  Future<void> _submit(String secret) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    try {
      await ref.read(setupProvider.notifier).setNewSecret(secret);
    } on VaultException catch (e) {
      error = vaultErrorMessage(e.code);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    return _StepScaffold(
      children: [
        NewSecretForm(
          title: 'Choose a new PIN, pattern or passphrase',
          message: 'It replaces your old PIN, pattern or passphrase, which '
              'will no longer work. Your recovery phrase stays the same.',
          submitLabel: 'Save',
          busy: _busy,
          error: _error,
          onSubmit: _submit,
        ),
      ],
    );
  }
}

class _InterruptedStep extends ConsumerStatefulWidget {
  const _InterruptedStep();

  @override
  ConsumerState<_InterruptedStep> createState() => _InterruptedStepState();
}

class _InterruptedStepState extends ConsumerState<_InterruptedStep> {
  bool _busy = false;
  String? _error;

  Future<void> _renew() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    try {
      await ref.read(setupProvider.notifier).renewPhrase();
    } on VaultException catch (e) {
      error = vaultErrorMessage(e.code);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    return _StepScaffold(
      children: [
        ..._heading(
          context,
          Icons.key_outlined,
          'Finish saving your recovery phrase',
          'The vault locked before you confirmed your 24 words. You will get '
              'a new set. If you wrote any words down before, throw them '
              'away: they will no longer work.',
        ),
        if (_error case final error?) _errorText(context, error),
        const SizedBox(height: 24),
        FilledButton(
          onPressed: _busy ? null : _renew,
          child: const Text('Show new recovery phrase'),
        ),
      ],
    );
  }
}

class _PhraseReplacedStep extends ConsumerWidget {
  const _PhraseReplacedStep();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final backup = ref.watch(backupStatusProvider).value;
    return _StepScaffold(
      children: [
        ..._heading(
          context,
          Icons.check_circle_outline,
          'Your new recovery words work now',
          backup == null || backup.deleting
              ? 'The old ones no longer do, so throw them away.'
              : 'The old ones no longer open this vault. Keep them until the '
                  'next backup is finished: the one you have now still opens '
                  'with them. Then throw them away.',
        ),
        const SizedBox(height: 24),
        FilledButton(
          onPressed: ref.read(setupProvider.notifier).phraseReplacedDone,
          child: const Text('Done'),
        ),
      ],
    );
  }
}

class _BiometricStep extends ConsumerStatefulWidget {
  const _BiometricStep();

  @override
  ConsumerState<_BiometricStep> createState() => _BiometricStepState();
}

class _BiometricStepState extends ConsumerState<_BiometricStep> {
  bool _busy = false;
  String? _error;

  Future<void> _enable() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await ref
        .read(biometricUnlockProvider)
        .enable(title: 'Turn on biometric unlock', cancel: 'Cancel');
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = biometricEnableError(result);
    });
    if (result == BiometricResult.ok) {
      ref.read(setupProvider.notifier).biometricsDone();
    }
  }

  @override
  Widget build(BuildContext context) {
    return _StepScaffold(
      children: [
        ..._heading(
          context,
          Icons.fingerprint,
          'Unlock with your fingerprint or face?',
          kBiometricWarning,
        ),
        if (_error case final error?) _errorText(context, error),
        const SizedBox(height: 24),
        FilledButton(
          onPressed: _busy ? null : _enable,
          child: const Text('Turn on biometric unlock'),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed:
              _busy ? null : ref.read(setupProvider.notifier).biometricsDone,
          child: const Text('Not now'),
        ),
      ],
    );
  }
}

class _BackupStep extends ConsumerStatefulWidget {
  const _BackupStep();

  @override
  ConsumerState<_BackupStep> createState() => _BackupStepState();
}

class _BackupStepState extends ConsumerState<_BackupStep> {
  bool _busy = false;
  String? _error;

  Future<void> _turnOn() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final on = await turnOnBackup(ref);
      if (!mounted) return;
      if (on) {
        ref.read(setupProvider.notifier).finish();
      } else {
        setState(() => _error = kBackupStillOff);
      }
    } on Exception {
      if (mounted) setState(() => _error = kBackupNotTurnedOn);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final available = ref.watch(backupAvailableProvider).value ?? false;
    final finish = ref.read(setupProvider.notifier).finish;
    return _StepScaffold(
      children: [
        ..._heading(
          context,
          Icons.cloud_outlined,
          'Encrypted backup',
          available
              ? kBackupExplanation
              : "Backup needs Google Play services, which this phone doesn't "
                  'have. This phone holds the only copy of your vault, so '
                  "don't delete originals you can't lose.",
        ),
        if (_error case final error?) _errorText(context, error),
        const SizedBox(height: 24),
        if (available) ...[
          FilledButton(
            onPressed: _busy ? null : _turnOn,
            child: const Text('Turn on backup'),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: _busy ? null : finish,
            child: const Text('Not now'),
          ),
        ] else
          FilledButton(onPressed: finish, child: const Text('Open my vault')),
      ],
    );
  }
}
