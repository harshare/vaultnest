import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Tells the user about wrong unlock attempts since they last opened the
/// vault (threat model R12). Hidden when there were none or once dismissed.
class FailedAttemptsNotice extends ConsumerStatefulWidget {
  const FailedAttemptsNotice({super.key});

  @override
  ConsumerState<FailedAttemptsNotice> createState() =>
      _FailedAttemptsNoticeState();
}

class _FailedAttemptsNoticeState extends ConsumerState<FailedAttemptsNotice> {
  bool _dismissed = false;

  @override
  Widget build(BuildContext context) {
    final count = switch (ref.watch(vaultControllerProvider)) {
      VaultUnlocked(:final failedAttempts) => failedAttempts,
      _ => 0,
    };
    if (_dismissed || count == 0) return const SizedBox.shrink();
    return Card(
      margin: const EdgeInsets.all(16),
      child: ListTile(
        leading: const Icon(Icons.warning_amber),
        title: Text(
          count == 1
              ? '1 wrong unlock attempt'
              : '$count wrong unlock attempts',
        ),
        subtitle: const Text(
          "Since the vault was last opened. If that wasn't you, someone may "
          'be trying to get in.',
        ),
        trailing: IconButton(
          icon: const Icon(Icons.close),
          tooltip: 'Dismiss',
          onPressed: () => setState(() => _dismissed = true),
        ),
      ),
    );
  }
}
