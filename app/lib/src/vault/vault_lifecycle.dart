import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/security/idle_lock.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Idle timeout while the recovery phrase is shown or being checked. Writing
/// down 24 words takes longer than the usual timeout, with no touches.
const kPhraseIdleTimeout = Duration(minutes: 5);

/// Locks the vault whenever the app is
/// hidden or paused (sent to the background), unless the app is deliberately
/// away for a picker or camera (see [VaultController.whileAway]). That only
/// postpones the lock, for at most [kAwayLimit].
///
/// Also locks after [idleTimeout] without input, and covers the iOS
/// app-switcher snapshot (see [IdleLock]).
class VaultLifecycleGuard extends ConsumerStatefulWidget {
  const VaultLifecycleGuard({
    required this.child,
    this.idleTimeout = kIdleLockTimeout,
    super.key,
  });

  final Widget child;
  final Duration idleTimeout;

  @override
  ConsumerState<VaultLifecycleGuard> createState() =>
      _VaultLifecycleGuardState();
}

class _VaultLifecycleGuardState extends ConsumerState<VaultLifecycleGuard> {
  late final AppLifecycleListener _listener;
  late final VaultController _controller;

  @override
  void initState() {
    super.initState();
    _controller = ref.read(vaultControllerProvider.notifier)
      ..onAwayTooLong = _onBackground;
    _listener = AppLifecycleListener(
      onHide: _onBackground,
      onPause: _onBackground,
      onShow: _onReturn,
      onResume: _onReturn,
    );
  }

  void _onReturn() => unawaited(_controller.lockIfAwayTooLong());

  @override
  void dispose() {
    _controller.onAwayTooLong = null;
    _listener.dispose();
    super.dispose();
  }

  Future<void> _onBackground() async {
    final controller = ref.read(vaultControllerProvider.notifier);
    if (controller.autoLockSuspended) return;
    ref.read(calculatorCoverProvider.notifier).close();
    // Also while unlocking, so the vault doesn't open in the background.
    if (ref.read(vaultControllerProvider) is! VaultLocked) {
      await controller.lockInBackground();
    }
  }

  @override
  Widget build(BuildContext context) {
    final unlocked = ref.watch(vaultControllerProvider) is VaultUnlocked;
    final controller = ref.read(vaultControllerProvider.notifier);
    final copyingPhrase = switch (ref.watch(setupProvider)) {
      SetupShowPhrase() || SetupConfirmPhrase() || SetupDecoyPhrase() => true,
      _ => false,
    };
    return IdleLock(
      unlocked: unlocked,
      idleTimeout: copyingPhrase ? kPhraseIdleTimeout : widget.idleTimeout,
      isSuspended: () => controller.idleLockSuspended,
      restartOn: controller.idleLockResumed,
      onLock: () => unawaited(controller.lock()),
      child: widget.child,
    );
  }
}
