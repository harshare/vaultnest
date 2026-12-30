import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_format.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/features/unlock/vault_error_message.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/on_iphone.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Menu entry. Says when backup is off or stuck.
class BackupTile extends ConsumerWidget {
  const BackupTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(backupStatusProvider).value;
    final last = status?.lastBackup;
    final subtitle = switch (status) {
      null => 'Off. This phone has the only copy.',
      BackupStatus(deleting: true) => 'Off. Deleting the backup.',
      BackupStatus(problem: _?) => 'Needs your attention',
      _ when last == null => 'Waiting for the first backup',
      _ => 'Last backup: ${formatBackupTime(context, last)}',
    };
    return ListTile(
      leading: const Icon(Icons.cloud_outlined),
      title: const Text('Encrypted backup'),
      subtitle: Text(
        '$subtitle\nKeeps an encrypted copy in your Google Drive',
      ),
      onTap: () => context.push('/backup'),
    );
  }
}

/// Tells the user on the home screen that the open vault's backup is stuck,
/// which they would otherwise only see in the menu.
class BackupProblemNotice extends ConsumerWidget {
  const BackupProblemNotice({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final stuck = switch (ref.watch(backupStatusProvider).value) {
      BackupStatus(deleting: false, problem: _?) => true,
      _ => false,
    };
    if (!stuck) return const SizedBox.shrink();
    return Card(
      margin: const EdgeInsets.all(16),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: const Icon(Icons.cloud_off_outlined),
        title: const Text('Backup needs your attention'),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => context.push('/backup'),
      ),
    );
  }
}

/// Settings of the open vault's backup.
class BackupScreen extends ConsumerStatefulWidget {
  const BackupScreen({super.key});

  @override
  ConsumerState<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends ConsumerState<BackupScreen> {
  bool _busy = false;
  String? _error;

  /// Runs [action], shows what went wrong, and reloads the status.
  Future<void> _do(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final container = ProviderScope.containerOf(context, listen: false);
    String? error;
    try {
      await action();
    } on _NotAllowed catch (e) {
      error = e.message;
    } on VaultException catch (e) {
      error = vaultErrorMessage(e.code);
    } on BackupException {
      error = "That didn't work. Check your connection and try again.";
    }
    container.invalidate(backupStatusProvider);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  VaultRepository get _repository => ref.read(vaultRepositoryProvider);
  BackupService get _service => ref.read(backupServiceProvider);

  Future<void> _turnOn() => _do(() async {
        if (!await turnOnBackup(ref)) throw const _NotAllowed(kBackupStillOff);
      });

  Future<void> _backUpNow() => _do(() async {
        final (repository, service) = (_repository, _service);
        await repository.prepareBackup();
        await service.schedule(now: true);
      });

  Future<void> _signInAgain() => _do(() async {
        final service = _service;
        final allowed = await ref
            .read(vaultControllerProvider.notifier)
            .whileAway(service.signIn);
        if (!allowed) {
          throw const _NotAllowed(
            "Google Drive wasn't allowed, so backup is still paused. If you "
            "didn't cancel, check your connection and try again.",
          );
        }
        await service.schedule(now: true);
      });

  Future<void> _setWifiOnly(bool on) => _do(() async {
        final (repository, service) = (_repository, _service);
        await repository.enableBackup(wifiOnly: on);
        await service.schedule();
      });

  Future<void> _setPassphrase(bool on) async {
    if (on && await context.push<bool>('/backup-pin') != true) return;
    if (!mounted) return;
    await _do(() async {
      final (repository, service) = (_repository, _service);
      if (!on) await repository.forbidBackupPassphrase();
      await service.schedule();
    });
  }

  Future<void> _takeOver() async {
    final agreed = await _confirm(
      title: 'Use this phone instead?',
      body: "This phone's vault will replace the backup. Anything that is "
          'only on the other phone will no longer be backed up.',
      action: 'Use this phone',
    );
    if (!agreed) return;
    await _do(() async {
      final (repository, service) = (_repository, _service);
      await repository.takeOverBackup();
      await service.schedule(now: true);
    });
  }

  Future<void> _turnOff() async {
    final agreed = await _confirm(
      title: 'Turn off and delete the backup?',
      body: 'The encrypted copy in your Google Drive will be deleted. This '
          'phone will then have the only copy of your vault.',
      action: 'Turn off and delete',
    );
    if (!agreed) return;
    await _do(() async {
      final (repository, service) = (_repository, _service);
      await repository.disableBackup();
      await service.schedule(now: true);
    });
  }

  Future<bool> _confirm({
    required String title,
    required String body,
    required String action,
  }) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(action),
            ),
          ],
        ),
      ) ??
      false;

  @override
  Widget build(BuildContext context) {
    final status = ref.watch(backupStatusProvider);
    final available = ref.watch(backupAvailableProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Encrypted backup'),
        actions: const [LockButton()],
      ),
      body: SafeArea(
        child: switch ((status, available)) {
          (AsyncError(), _) => const Center(
              child: Text("The backup's state couldn't be read."),
            ),
          (AsyncValue(hasValue: true, :final value), AsyncData(value: final a))
              when value == null || value.deleting =>
            _off(available: a, deleting: value?.deleting ?? false),
          (AsyncValue(hasValue: true, value: final value?), _) => _on(value),
          _ => const Center(child: CircularProgressIndicator()),
        },
      ),
    );
  }

  Widget _errorText() => Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          _error!,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      );

  Widget _off({required bool available, required bool deleting}) => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            available ? kBackupExplanation : backupUnavailable,
          ),
          if (deleting) ...[
            const SizedBox(height: 16),
            const Text(
              'The old backup is being deleted. That needs a connection.',
            ),
          ],
          if (_error != null) _errorText(),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: available && !_busy ? _turnOn : null,
            child: const Text('Turn on backup'),
          ),
        ],
      );

  Widget _on(BackupStatus status) {
    final last = status.lastBackup;
    final checked = status.lastChecked;
    final check = checked != null && !status.pending && status.problem == null
        ? '\nChecked ${formatBackupTime(context, checked)}: nothing new to '
            'back up'
        : '';
    // The upload may be another vault's, which this one must not show.
    final upload =
        status.pending ? ref.watch(backupUploadProvider).value : null;
    final problem = status.problem;
    return ListView(
      children: [
        if (problem != null) _ProblemCard(problem, action: _fix(problem)),
        ListTile(
          title: const Text('Last backup'),
          subtitle: Text(
            last == null
                ? 'None yet'
                : '${formatBackupTime(context, last)}$check',
          ),
        ),
        ListTile(
          title: const Text('Size'),
          subtitle: Text(last == null ? '–' : formatSize(status.size)),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: upload != null
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LinearProgressIndicator(value: upload),
                    const SizedBox(height: 8),
                    Text(
                      onIPhone
                          ? 'Backing up. Keep the app open until it is done. '
                              'If you leave, the rest may wait until you open '
                              'it again.'
                          : 'Backing up. You can leave the app; it carries on.',
                    ),
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (status.pending && problem == null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          'Changes are waiting to be backed up'
                          '${status.wifiOnly ? ' over Wi-Fi' : ''}.',
                        ),
                      ),
                    FilledButton(
                      onPressed: _busy || problem == BackupProblem.otherPhone
                          ? null
                          : _backUpNow,
                      child: const Text('Back up now'),
                    ),
                  ],
                ),
        ),
        if (_error != null) _errorText(),
        const Divider(),
        SwitchListTile(
          title: const Text('Only on Wi-Fi'),
          value: status.wifiOnly,
          onChanged: _busy ? null : _setWifiOnly,
        ),
        SwitchListTile(
          title: const Text('PIN can open the backup'),
          subtitle: Text(
            status.passphraseOpens
                ? 'Your PIN, pattern or passphrase or your 24 recovery words '
                    'restore it.'
                : 'Only your 24 recovery words restore it. Keep them safe.',
          ),
          value: status.passphraseOpens,
          onChanged: _busy ? null : _setPassphrase,
        ),
        const Divider(),
        ListTile(
          leading: const Icon(Icons.cloud_off_outlined),
          title: const Text('Turn off and delete backup'),
          enabled: !_busy,
          onTap: _turnOff,
        ),
      ],
    );
  }

  /// What the user can do about [problem].
  (String, VoidCallback)? _fix(BackupProblem problem) {
    if (_busy) return null;
    return switch (problem) {
      BackupProblem.signIn => ('Sign in', () => unawaited(_signInAgain())),
      BackupProblem.otherPhone => (
          'Use this phone',
          () => unawaited(_takeOver())
        ),
      BackupProblem.rolledBack => (
          'OK',
          () => unawaited(_do(_repository.dismissBackupWarning))
        ),
      _ => null,
    };
  }
}

/// Google's screen closed without permission.
class _NotAllowed implements Exception {
  const _NotAllowed(this.message);

  final String message;
}

class _ProblemCard extends StatelessWidget {
  const _ProblemCard(this.problem, {required this.action});

  final BackupProblem problem;
  final (String, VoidCallback)? action;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      color: colors.errorContainer,
      margin: const EdgeInsets.all(16),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              switch (problem) {
                BackupProblem.signIn =>
                  'Backup needs permission to use your Google Drive again.',
                BackupProblem.storageFull =>
                  'Your Google storage is full. Free up space, then back up '
                      'again.',
                BackupProblem.otherPhone =>
                  'Another phone now backs up this vault, so this one '
                      'stopped.',
                BackupProblem.damaged =>
                  "Some items in this vault can't be read. Your last good "
                      'backup is kept and not replaced.',
                BackupProblem.rolledBack =>
                  'The backup in your Google Drive was older than the last '
                      'one made here. It has been replaced with a current '
                      "one. If you didn't restore an old version yourself, "
                      'check who can get into your Google account.',
                BackupProblem.failed =>
                  "The last backup didn't work. It will be tried again.",
              },
              style: TextStyle(color: colors.onErrorContainer),
            ),
            if (action case (final label, final onPressed))
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(onPressed: onPressed, child: Text(label)),
              ),
          ],
        ),
      ),
    );
  }
}
