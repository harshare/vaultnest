import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_format.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/features/security/keep_awake.dart';
import 'package:vault/src/features/unlock/current_secret_form.dart';
import 'package:vault/src/features/unlock/recovery_phrase_form.dart';
import 'package:vault/src/features/unlock/vault_error_message.dart';
import 'package:vault/src/on_iphone.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';
import 'package:vault/src/vault/vault_state.dart';

enum _Step { signIn, secret, confirm, downloading, damaged }

/// Restores a vault on a new phone: sign in, open the backup with the
/// recovery words (or the PIN, if the backup allows it), download, verify.
///
/// From the moment the backup is open, Rust holds the vault's key. So going
/// to the background stops the restore, as it locks an open vault. The next
/// attempt continues with what was downloaded.
class RestoreScreen extends ConsumerStatefulWidget {
  const RestoreScreen({super.key});

  @override
  ConsumerState<RestoreScreen> createState() => _RestoreScreenState();
}

class _RestoreScreenState extends ConsumerState<RestoreScreen> {
  late final AppLifecycleListener _lifecycle;
  late final BackupService _service;
  late final VaultRepository _repository;

  _Step _step = _Step.signIn;
  bool _busy = false;
  bool _byWords = true;
  BackupSummary? _summary;
  double _progress = 0;
  int _damaged = 0;
  String? _error;

  /// Whether another account may help.
  bool _offerOtherAccount = false;

  @override
  void initState() {
    super.initState();
    _service = ref.read(backupServiceProvider);
    _repository = ref.read(vaultRepositoryProvider);
    _lifecycle =
        AppLifecycleListener(onHide: _onBackground, onPause: _onBackground);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _stop();
    super.dispose();
  }

  void _stop() {
    _repository.cancelRestore();
    unawaited(
      _service.cancelRestore().onError<BackupException>((_, __) {}),
    );
  }

  void _onBackground() {
    if (ref.read(vaultControllerProvider.notifier).autoLockSuspended) return;
    if (_step == _Step.signIn) return;
    _stop();
    setState(() {
      _step = _Step.secret;
      _summary = null;
      _error = 'The restore stopped because you left the app. Open the backup '
          'again to continue where it stopped.';
    });
  }

  Future<void> _signIn({bool chooseAccount = false}) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    var step = _Step.signIn;
    var otherAccount = false;
    try {
      final allowed = await ref
          .read(vaultControllerProvider.notifier)
          .whileAway(() => _service.signIn(chooseAccount: chooseAccount));
      if (allowed) {
        await _service.fetchBackups();
        step = _Step.secret;
      } else {
        error = "Google Drive wasn't allowed, so there is nothing to restore "
            "from yet. If you didn't cancel, check your connection and try "
            'again.';
      }
    } on BackupException catch (e) {
      otherAccount = e.reason == BackupFailure.notFound;
      error = _message(e.reason);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
      _step = step;
      _offerOtherAccount = otherAccount;
    });
  }

  static String _message(BackupFailure reason) => switch (reason) {
        BackupFailure.notFound => 'That Google account has no backup.',
        BackupFailure.signIn => 'Permission to use your Google Drive is '
            'missing. Sign in again.',
        BackupFailure.stopped => 'The restore stopped. You can continue it.',
        BackupFailure.unavailable =>
          "Google Drive can't be reached. Check your connection and try "
              'again. The restore continues where it stopped.',
        BackupFailure.failed => "That didn't work. Try again.",
      };

  /// Tries a secret. Returns why it failed.
  Future<VaultError?> _open(Future<BackupSummary> Function() open) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    VaultError? error;
    BackupSummary? summary;
    try {
      summary = await open();
    } on VaultException catch (e) {
      error = e.code;
    }
    if (!mounted) return null;
    setState(() {
      _busy = false;
      _summary = summary;
      if (summary != null) _step = _Step.confirm;
    });
    return error;
  }

  Future<String?> _openWithWords(String words) async {
    final error =
        await _open(() => _repository.openBackupWithRecoveryPhrase(words));
    return switch (error) {
      null => null,
      VaultError.wrongSecretOrCorrupted =>
        "Those words don't open a backup in this Google account. If you got "
            'new words after your last backup, use the ones from before.',
      _ => vaultErrorMessage(error),
    };
  }

  Future<VaultError?> _openWithSecret(String secret) => _open(
        () => ref.read(vaultControllerProvider.notifier).openBackup(secret),
      );

  Future<void> _download() async {
    setState(() {
      _step = _Step.downloading;
      _progress = 0;
      _error = null;
    });
    try {
      final damaged = await _service.downloadBackup(
        onProgress: (fraction) {
          if (mounted) setState(() => _progress = fraction);
        },
      );
      if (!mounted || _step != _Step.downloading) return;
      if (damaged > 0) {
        setState(() {
          _damaged = damaged;
          _step = _Step.damaged;
        });
        return;
      }
      await _finish(withoutDamaged: false);
    } on BackupException catch (e) {
      // Still open, unless it was stopped by leaving the app.
      if (!mounted || _step != _Step.downloading) return;
      setState(() {
        _step = _Step.confirm;
        _error = _message(e.reason);
      });
    }
  }

  /// Opens the restored vault. The router then leaves this screen.
  Future<void> _finish({required bool withoutDamaged}) async {
    setState(() => _busy = true);
    final container = ProviderScope.containerOf(context, listen: false);
    await container.read(vaultControllerProvider.notifier).finishRestore(
          withoutDamaged: withoutDamaged,
          byRecoveryPhrase: _byWords,
        );
    final state = container.read(vaultControllerProvider);
    if (state is VaultUnlocked) {
      // Backup stays on for it.
      await _service.scheduleQuietly();
      return;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _step = _Step.secret;
      _error = switch (state) {
        VaultLocked(:final error?) => vaultErrorMessage(error),
        _ => null,
      };
    });
  }

  @override
  Widget build(BuildContext context) {
    final available = ref.watch(backupAvailableProvider).value ?? true;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Restore from a backup')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            if (_error case final error?) ...[
              Text(error, style: TextStyle(color: theme.colorScheme.error)),
              const SizedBox(height: 16),
            ],
            ...switch (_step) {
              _Step.signIn => _signInStep(available: available),
              _Step.secret => _secretStep(),
              _Step.confirm => _confirmStep(),
              _Step.downloading => _downloadingStep(),
              _Step.damaged => _damagedStep(),
            },
          ],
        ),
      ),
    );
  }

  List<Widget> _signInStep({required bool available}) => [
        Text(
          available
              ? 'Sign in with the Google account you used on your old phone. '
                  'This app can only see its own encrypted backup there, not '
                  'your other files.'
              : onIPhone
                  ? "Restoring a backup isn't available on iPhone yet."
                  : 'Restoring needs Google Play services, which this phone '
                      "doesn't have.",
        ),
        const SizedBox(height: 24),
        FilledButton(
          onPressed: available && !_busy ? _signIn : null,
          child: _busy
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Continue with Google Drive'),
        ),
        if (_offerOtherAccount)
          TextButton(
            onPressed: _busy ? null : () => _signIn(chooseAccount: true),
            child: const Text('Use another account'),
          ),
      ];

  List<Widget> _secretStep() => _byWords
      ? [
          RecoveryPhraseForm(
            message: 'Type your 24 recovery words, in order, with a space '
                'between each. Then you can choose a new PIN, pattern or '
                'passphrase.',
            submitLabel: 'Open backup',
            busy: _busy,
            onSubmit: _openWithWords,
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: _busy ? null : () => _setByWords(false),
            child: const Text('Use my PIN, pattern or passphrase'),
          ),
        ]
      : [
          CurrentSecretForm(
            icon: Icons.cloud_outlined,
            title: 'Open your backup',
            typeMessage: 'This works only if you allowed it in the backup '
                'settings. Otherwise use your 24 recovery words.',
            drawMessage: 'This works only if you allowed it in the backup '
                'settings. Otherwise use your 24 recovery words.',
            submitLabel: 'Open backup',
            busy: _busy,
            onSubmit: _openWithSecret,
            footer: [
              TextButton(
                onPressed: _busy ? null : () => _setByWords(true),
                child: const Text('Use my recovery words'),
              ),
            ],
          ),
        ];

  void _setByWords(bool byWords) => setState(() {
        _byWords = byWords;
        _error = null;
      });

  List<Widget> _confirmStep() {
    final summary = _summary!;
    final items = summary.items == 1 ? '1 item' : '${summary.items} items';
    return [
      Text(
        'Backup from ${formatBackupTime(context, summary.createdAt)}',
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: 8),
      Text('$items, ${formatSize(summary.size)}'),
      const SizedBox(height: 16),
      const Text(
        'If you remember a newer backup than this, someone may have replaced '
        'it with an old one.',
      ),
      const SizedBox(height: 16),
      const Text(
        'Your old phone will stop backing up this vault once this one does.',
      ),
      const SizedBox(height: 24),
      FilledButton(onPressed: _download, child: const Text('Restore')),
    ];
  }

  List<Widget> _downloadingStep() => [
        KeepAwake(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Downloading and checking',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 16),
              LinearProgressIndicator(value: _progress),
              const SizedBox(height: 16),
              const Text(
                'Keep the app open. If you leave it, the restore stops, and '
                'you can continue it later.',
              ),
            ],
          ),
        ),
      ];

  List<Widget> _damagedStep() {
    final one = _damaged == 1;
    return [
      Text(
        one ? '1 item is damaged' : '$_damaged items are damaged',
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: 8),
      Text(
        '${one ? 'It is' : 'They are'} missing from the backup or '
        "changed, and can't be restored. Everything else was checked and is "
        'fine. If you still have your old phone, look for '
        '${one ? 'it' : 'them'} there before you go on: the next backup from '
        'this phone will no longer include ${one ? 'it' : 'them'}.',
      ),
      const SizedBox(height: 24),
      FilledButton(
        onPressed: _busy ? null : () => _finish(withoutDamaged: true),
        child: const Text('Restore the rest'),
      ),
    ];
  }
}
