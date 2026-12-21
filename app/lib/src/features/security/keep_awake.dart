import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Keeps the screen on while [child] is shown, for screens the user copies
/// onto paper or watches. The phone going to sleep would lock the vault
/// half-way.
class KeepAwake extends StatefulWidget {
  const KeepAwake({required this.child, super.key});

  final Widget child;

  @override
  State<KeepAwake> createState() => _KeepAwakeState();
}

class _KeepAwakeState extends State<KeepAwake> {
  static const _channel = MethodChannel('vaultnest/security');

  @override
  void initState() {
    super.initState();
    unawaited(_set(on: true));
  }

  @override
  void dispose() {
    unawaited(_set(on: false));
    super.dispose();
  }

  Future<void> _set({required bool on}) async {
    try {
      await _channel.invokeMethod<void>('keepScreenOn', on);
    } on MissingPluginException {
      // iOS for now, tests: the screen may sleep, which only locks.
    } on PlatformException {
      // Same.
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
