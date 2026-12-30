import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/entitlements/paywall.dart';
import 'package:vault/src/features/onboarding/new_secret_form.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/features/unlock/current_secret_form.dart';
import 'package:vault/src/features/unlock/vault_error_message.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/on_iphone.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Whether the open vault has a decoy. Inside the decoy this is false, as in
/// any vault without one. Invalidate after changing it.
final FutureProvider<bool> hasDecoyProvider =
    FutureProvider.autoDispose<bool>((ref) async {
  if (ref.watch(vaultControllerProvider) is! VaultUnlocked) return false;
  return await ref.watch(vaultRepositoryProvider).hasDecoy();
});

/// Menu entry. It is there in every vault: if a decoy lacked it, that
/// would give the decoy away.
class DecoyTile extends ConsumerWidget {
  const DecoyTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(hasDecoyProvider).value ?? false;
    return ListTile(
      leading: const Icon(Icons.theater_comedy_outlined),
      title: const Text('Decoy vault'),
      subtitle: Text(
        '${on ? 'On' : 'Off'}. A separate vault with its own PIN',
      ),
      trailing: on ? null : const ProBadge(),
      onTap: () => context.push('/decoy'),
    );
  }
}

enum _Step { explain, verify, choose }

/// Sets up or deletes the open vault's decoy.
class DecoyScreen extends ConsumerStatefulWidget {
  const DecoyScreen({super.key});

  @override
  ConsumerState<DecoyScreen> createState() => _DecoyScreenState();
}

class _DecoyScreenState extends ConsumerState<DecoyScreen> {
  _Step _step = _Step.explain;
  bool _busy = false;
  String? _error;

  Future<void> _begin() async {
    if (await requirePro(context, ProFeature.decoy) && mounted) {
      setState(() => _step = _Step.verify);
    }
  }

  Future<VaultError?> _verify(String secret) async {
    try {
      await ref.read(vaultControllerProvider.notifier).verifySecret(secret);
    } on VaultException catch (e) {
      return e.code;
    }
    if (mounted) setState(() => _step = _Step.choose);
    return null;
  }

  Future<void> _create(String secret) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final container = ProviderScope.containerOf(context, listen: false);
    String? error;
    try {
      // On success the router goes on to the decoy's recovery phrase.
      await ref.read(setupProvider.notifier).createDecoy(secret);
    } on VaultException catch (e) {
      error = vaultErrorMessage(e.code);
    }
    container.invalidate(hasDecoyProvider);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  Future<void> _delete() async {
    final agreed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete the decoy vault?'),
        content: const Text(
          'Everything in it is deleted, and its backup if it has one. This '
          "can't be undone. The vault you are in now is not touched.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (!(agreed ?? false) || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final container = ProviderScope.containerOf(context, listen: false);
    String? error;
    try {
      await container.read(vaultRepositoryProvider).removeDecoy();
      // It can only have been for the decoy: this vault can't have it.
      await container.read(biometricUnlockProvider).disable();
      // Deletes the decoy's backup.
      unawaited(container.read(backupServiceProvider).scheduleQuietly());
    } on VaultException catch (e) {
      error = vaultErrorMessage(e.code);
    }
    container.invalidate(hasDecoyProvider);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final on = ref.watch(hasDecoyProvider).value;
    return PopScope(
      // Leaving meanwhile would hide whether it worked.
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Decoy vault'),
          actions: const [LockButton()],
        ),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: switch ((on, _step)) {
                  (null, _) => const CircularProgressIndicator(),
                  (true, _) => _manage(),
                  (_, _Step.explain) => _explain(),
                  (_, _Step.verify) => CurrentSecretForm(
                      icon: Icons.lock_open,
                      title: "First, confirm it's you",
                      typeMessage: 'Enter your current PIN or passphrase.',
                      drawMessage: 'Draw your current pattern.',
                      submitLabel: 'Continue',
                      onSubmit: _verify,
                    ),
                  (_, _Step.choose) => NewSecretForm(
                      title: 'Choose how to open the decoy',
                      message: 'Not similar to the one for this vault, or '
                          'someone who knows one could guess the other.',
                      submitLabel: 'Create decoy vault',
                      busy: _busy,
                      error: _error,
                      onSubmit: _create,
                    ),
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _explain() => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'A decoy is a second, separate vault with its own PIN, pattern or '
            'passphrase. If someone makes you unlock the app, open the decoy '
            'instead. It looks and works the same.',
          ),
          const SizedBox(height: 16),
          Text(
            'Put some harmless photos in it, or it will look like a decoy.'
            '${hasBackup ? ' Leave backup off in it: someone who gets into '
                'your Google account could see that two vaults are backed '
                'up.' : ''}',
          ),
          const SizedBox(height: 16),
          const Text(
            'Biometric unlock will be off for this vault as long as it has a '
            'decoy. You can turn it on in the decoy.',
          ),
          const SizedBox(height: 16),
          Text(
            'So will reminders ${hasExpiryWidget ? 'and the widget ' : ''}for '
            'documents that expire: they would be about documents that '
            "aren't in the decoy."
            '${onIPhone ? '' : ' Notifications that Android has shown before '
                'can stay in its notification history for a day.'}',
          ),
          const SizedBox(height: 16),
          const _Limits(),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: _begin,
            child: const Text('Set up a decoy vault'),
          ),
        ],
      );

  Widget _manage() => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'This vault has a decoy. To open it, lock the app and use the '
            "decoy's PIN, pattern or passphrase. You can change that inside "
            'the decoy.',
          ),
          const SizedBox(height: 16),
          const _Limits(),
          if (_error case final error?)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          const SizedBox(height: 24),
          OutlinedButton(
            onPressed: _busy ? null : _delete,
            child: const Text('Delete the decoy vault'),
          ),
        ],
      );
}

/// Threat model R6: never promise more than this.
class _Limits extends StatelessWidget {
  const _Limits();

  @override
  Widget build(BuildContext context) => const Text(
        'A decoy helps against someone who takes a quick look. It is not '
        'invisible: anyone can read that this app has decoys, and an expert '
        "who examines the phone's files can see that there are two vaults.",
      );
}
