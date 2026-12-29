import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/on_iphone.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// Shown before biometrics are turned on (threat model, adversary 2 and 5).
const kBiometricWarning =
    'Anyone whose fingerprint or face is enrolled on this phone will be able '
    'to open this vault. Someone who forces your finger opens this vault, '
    'not a decoy. Your PIN, pattern or passphrase keeps working, and adding a '
    'new fingerprint or face turns biometric unlock off.';

/// Text for a failed attempt to turn biometrics on; `null` when there is
/// nothing to say.
String? biometricEnableError(BiometricResult result) => switch (result) {
      BiometricResult.ok || BiometricResult.cancelled => null,
      BiometricResult.lockout => 'Too many attempts. Try again later.',
      _ => 'Biometric unlock could not be turned on.',
    };

/// Settings switch for opt-in biometric unlock of the open vault (R4).
class BiometricSettingTile extends ConsumerStatefulWidget {
  const BiometricSettingTile({super.key});

  @override
  ConsumerState<BiometricSettingTile> createState() =>
      _BiometricSettingTileState();
}

class _BiometricSettingTileState extends ConsumerState<BiometricSettingTile> {
  BiometricAvailability? _availability;
  bool _enabled = false;
  bool _hasDecoy = false;
  bool _busy = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final biometrics = ref.read(biometricUnlockProvider);
    final availability = await biometrics.availability();
    final onDevice = await biometrics.isEnabled();
    // Only the open vault's own slot counts, so a decoy never shows
    // another vault's setting.
    var inThisVault = false;
    var hasDecoy = false;
    final repository = ref.read(vaultRepositoryProvider);
    try {
      inThisVault = await repository.hasPlatformKey();
      hasDecoy = await repository.hasDecoy();
    } on Object {
      // Locked or unreadable: show biometric unlock as off.
    }
    if (!mounted) return;
    setState(() {
      _availability = availability;
      _enabled = onDevice && inThisVault;
      _hasDecoy = hasDecoy;
    });
  }

  Future<void> _toggle(bool on) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    if (on) {
      final result = await context.push<BiometricResult>('/biometrics');
      _message = result == null ? null : biometricEnableError(result);
    } else {
      final biometrics = ref.read(biometricUnlockProvider);
      try {
        await ref.read(vaultRepositoryProvider).removePlatformKey();
      } on Object {
        // The device key is deleted below either way, which is what
        // turns biometric unlock off.
      }
      await biometrics.disable();
    }
    if (!mounted) return; // locked
    await _load();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final availability = _availability;
    if (availability == null ||
        availability == BiometricAvailability.unavailable) {
      return const SizedBox.shrink();
    }
    final noneEnrolled = availability == BiometricAvailability.noneEnrolled;
    return SwitchListTile(
      secondary: const Icon(Icons.fingerprint),
      title: const Text('Biometric unlock'),
      subtitle: Text(
        _message ??
            (_hasDecoy
                ? 'Not available while this vault has a decoy. You can turn '
                    'it on in the decoy.'
                : noneEnrolled
                    ? 'Add a fingerprint or face in system settings first.'
                    : 'Open the vault with your fingerprint or face. Your '
                        'PIN, pattern or passphrase always works too.'),
      ),
      value: _enabled,
      onChanged: _busy || noneEnrolled || _hasDecoy ? null : _toggle,
    );
  }
}

/// Unlock-screen button. Shown only when biometric unlock is on. After
/// Rust has unlocked the vault it refreshes `vaultControllerProvider` and
/// calls [onUnlocked].
class BiometricUnlockButton extends ConsumerStatefulWidget {
  const BiometricUnlockButton({
    this.onUnlocked,
    this.autoPrompt = true,
    super.key,
  });

  final VoidCallback? onUnlocked;

  /// Show the prompt as soon as the screen opens (biometric first, then
  /// the passphrase as fallback), unless another screen covers it.
  ///
  /// On iOS not when the vault was locked in front of the user: Face ID needs
  /// no touch, so it would open again at once. There it asks when the app is
  /// next opened.
  final bool autoPrompt;

  @override
  ConsumerState<BiometricUnlockButton> createState() =>
      _BiometricUnlockButtonState();
}

class _BiometricUnlockButtonState extends ConsumerState<BiometricUnlockButton> {
  AppLifecycleListener? _lifecycle;

  /// Ask once the app is in front: iOS refuses to before.
  bool _promptOnResume = false;
  bool _enabled = false;
  bool _busy = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    if (onIPhone && widget.autoPrompt) {
      _lifecycle = AppLifecycleListener(
        onHide: () => _promptOnResume = true,
        onResume: () {
          if (_promptOnResume) unawaited(_prompt());
        },
      );
    }
    unawaited(_init());
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    final enabled = await ref.read(biometricUnlockProvider).isEnabled();
    if (!mounted) return;
    setState(() => _enabled = enabled);
    if (!widget.autoPrompt) return;
    if (onIPhone) {
      if (ref.read(vaultControllerProvider.notifier).lockedInFront) return;
      final state = WidgetsBinding.instance.lifecycleState;
      if (state != null && state != AppLifecycleState.resumed) {
        _promptOnResume = true;
        return;
      }
    }
    await _prompt();
  }

  Future<void> _prompt() async {
    _promptOnResume = false;
    // The unlock screen is also built underneath the recovery screen, where
    // a prompt would cover what the user asked for.
    final onTop = ModalRoute.of(context)?.isCurrent ?? true;
    if (_enabled && onTop) await _unlock();
  }

  Future<void> _unlock() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    final result = await ref
        .read(biometricUnlockProvider)
        .unlock(title: 'Unlock vault', cancel: 'Use another way');
    if (!mounted) return;
    setState(() {
      _busy = false;
      switch (result) {
        case BiometricResult.ok:
        case BiometricResult.cancelled:
          break;
        case BiometricResult.invalidated:
          _enabled = false;
          _message = 'A new fingerprint or face was added to this phone, so '
              'biometric unlock was turned off. Use your PIN, '
              'pattern or passphrase.';
        case BiometricResult.notEnabled:
          _enabled = false;
        case BiometricResult.lockout:
          _message = 'Too many attempts. Use your PIN, pattern or passphrase.';
        case BiometricResult.locked:
        case BiometricResult.unavailable:
        case BiometricResult.failed:
          _message =
              'Biometric unlock failed. Use your PIN, pattern or passphrase.';
      }
    });
    if (result == BiometricResult.ok) {
      await ref
          .read(vaultControllerProvider.notifier)
          .refreshAfterBiometricUnlock();
      widget.onUnlocked?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final message = _message;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_enabled)
          OutlinedButton.icon(
            onPressed: _busy ? null : _unlock,
            icon: const Icon(Icons.fingerprint),
            label: const Text('Unlock with biometrics'),
          ),
        if (message != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(message, textAlign: TextAlign.center),
          ),
      ],
    );
  }
}
