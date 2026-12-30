import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// How long the unlocked vault may sit untouched before it locks (R5).
const kIdleLockTimeout = Duration(seconds: 60);

/// Locks the vault after [idleTimeout] without touches or key presses
/// (threat model R5). Locking on background is `VaultLifecycleGuard`'s job.
///
/// On iOS it also paints an opaque cover while the app is not in the
/// foreground, so the app-switcher snapshot shows nothing. Android gets the
/// same from `FLAG_SECURE` in `MainActivity`.
class IdleLock extends StatefulWidget {
  const IdleLock({
    required this.unlocked,
    required this.onLock,
    required this.child,
    this.isSuspended,
    this.restartOn,
    this.idleTimeout = kIdleLockTimeout,
    super.key,
  });

  /// Whether a vault is open. Nothing is timed while locked.
  final bool unlocked;

  /// Locks the vault. Called at most once per unlock.
  final VoidCallback onLock;

  /// Checked when the timer fires. While true (a system picker is open, or a
  /// video plays, so no touches are expected) the timer starts over instead.
  final bool Function()? isSuspended;

  /// Starts the timer over, e.g. when a system picker has closed: the user was
  /// there, but their touches went to the picker.
  final Listenable? restartOn;

  final Duration idleTimeout;
  final Widget child;

  @override
  State<IdleLock> createState() => _IdleLockState();
}

class _IdleLockState extends State<IdleLock> {
  late final AppLifecycleListener _lifecycle;
  Timer? _idle;
  bool _covered = false;

  bool get _coverSnapshots => defaultTargetPlatform == TargetPlatform.iOS;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        final covered = state != AppLifecycleState.resumed;
        if (_coverSnapshots && covered != _covered) {
          setState(() => _covered = covered);
        }
      },
    );
    widget.restartOn?.addListener(_restart);
    _restart();
  }

  @override
  void didUpdateWidget(IdleLock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.restartOn != widget.restartOn) {
      oldWidget.restartOn?.removeListener(_restart);
      widget.restartOn?.addListener(_restart);
    }
    if (oldWidget.unlocked != widget.unlocked ||
        oldWidget.idleTimeout != widget.idleTimeout) {
      _restart();
    }
  }

  @override
  void dispose() {
    widget.restartOn?.removeListener(_restart);
    _idle?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  void _restart() {
    _idle?.cancel();
    _idle = widget.unlocked ? Timer(widget.idleTimeout, _fire) : null;
  }

  void _fire() {
    if (widget.isSuspended?.call() ?? false) {
      _restart();
      return;
    }
    _idle = null;
    if (widget.unlocked) widget.onLock();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (node, event) {
        _restart();
        return KeyEventResult.ignored;
      },
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _restart(),
        onPointerMove: (_) => _restart(),
        onPointerSignal: (_) => _restart(),
        child: Stack(
          textDirection: TextDirection.ltr,
          children: [
            widget.child,
            if (_covered)
              const Positioned.fill(
                child: ColoredBox(
                  key: Key('privacy-cover'),
                  color: Color(0xFF000000),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
