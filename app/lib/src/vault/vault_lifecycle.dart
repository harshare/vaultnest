import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Locks the vault and wipes plaintext playback files whenever the app is
/// hidden or paused (sent to the background), unless the app is deliberately
/// away for a picker or camera (see [VaultController.whileAway]).
class VaultLifecycleGuard extends ConsumerStatefulWidget {
  const VaultLifecycleGuard({required this.child, super.key});

  final Widget child;

  @override
  ConsumerState<VaultLifecycleGuard> createState() =>
      _VaultLifecycleGuardState();
}

class _VaultLifecycleGuardState extends ConsumerState<VaultLifecycleGuard> {
  late final AppLifecycleListener _listener;

  @override
  void initState() {
    super.initState();
    _listener = AppLifecycleListener(
      onHide: _onBackground,
      onPause: _onBackground,
    );
  }

  @override
  void dispose() {
    _listener.dispose();
    super.dispose();
  }

  Future<void> _onBackground() async {
    final controller = ref.read(vaultControllerProvider.notifier);
    if (controller.autoLockSuspended) return;
    if (ref.read(vaultControllerProvider) is VaultUnlocked) {
      await controller.lock(); // also wipes playback files
    } else {
      await ref.read(vaultRepositoryProvider).wipePlaybackFiles();
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
