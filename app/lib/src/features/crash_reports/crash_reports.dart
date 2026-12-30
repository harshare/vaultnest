import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Reports of what went wrong in the app (`Crashes.kt`). They are kept on the
/// phone, only if the user wants that, and nothing sends them: the user can
/// read them and share them.
///
/// The switch and the reports belong to the phone, so every vault shows the
/// same.
class CrashReports {
  static const _channel = MethodChannel('vaultberry/crashes');

  /// So that an error in every frame doesn't fill the list.
  static const _maxPerRun = 5;
  static final Set<String> _recorded = {};

  /// Whether reports are kept, or null if this phone can't.
  Future<bool?> isOn() => _call('isOn');

  /// Turning it off deletes the reports.
  Future<void> set({required bool on}) => _call<void>('set', on);

  /// Oldest first.
  Future<List<String>> reports() async =>
      (await _call<List<Object?>>('reports'))?.cast<String>() ?? [];

  /// Deletes the reports.
  Future<void> clear() => _call<void>('clear');

  /// Lets the user choose an app to send all reports with.
  Future<void> share() => _call<void>('share');

  /// Keeps where [error] happened, but nothing that it says. Never throws.
  Future<void> record(Object error, StackTrace? stack) async {
    final report = '${errorKind(error)}\n${codePlaces(stack)}'.trimRight();
    if (_recorded.length >= _maxPerRun || !_recorded.add(report)) return;
    await _call<void>('record', report);
  }

  Future<T?> _call<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      return null; // iOS for now, tests
    } on PlatformException {
      return null;
    }
  }
}

/// What kind of error it is, from a fixed list. Release builds rename types,
/// and an error's own text can quote anything.
@visibleForTesting
String errorKind(Object error) => switch (error) {
      VaultException(:final code) => 'VaultException ${code.name}',
      FrbException() => 'bridge error',
      PlatformException() => 'PlatformException',
      MissingPluginException() => 'MissingPluginException',
      FlutterError() => 'FlutterError',
      AssertionError() => 'AssertionError',
      TypeError() => 'TypeError',
      RangeError() => 'RangeError',
      ArgumentError() => 'ArgumentError',
      StateError() => 'StateError',
      UnsupportedError() => 'UnsupportedError',
      ConcurrentModificationError() => 'ConcurrentModificationError',
      OutOfMemoryError() => 'OutOfMemoryError',
      StackOverflowError() => 'StackOverflowError',
      FormatException() => 'FormatException',
      Error() => 'other error',
      _ => 'other exception',
    };

/// The lines of a release build's stack trace: addresses in the app, and what
/// the Dart tools need to turn them into places in the code.
final RegExp _address = RegExp(
  r'^(\*\*\* ){15}\*\*\*$'
  r'|^os: \w+ arch: \w+ comp: \w+ sim: \w+$'
  r"|^build_id: '[0-9a-f]+'$"
  '|^isolate_dso_base: [0-9a-f]+, vm_dso_base: [0-9a-f]+'
  r'(, [a-z_]+: [0-9a-f]+)*$'
  '|^isolate_instructions: [0-9a-f]+, vm_instructions: [0-9a-f]+'
  r'(, [a-z_]+: [0-9a-f]+)*$'
  '|^#[0-9]+ abs [0-9a-f]+( unit [0-9]+)?( virt [0-9a-f]+)?'
  r' _kDart\w+\+0x[0-9a-f]+$',
);

/// The same for builds that aren't obfuscated.
final RegExp _place = RegExp(
  r'^#[0-9]+\s+[\w.<> \[\]=+*/%&|^~-]+ \((package|dart):[\w./-]+(:[0-9]+){0,2}\)$',
);

/// The lines of [stack] that are known to say only where in the code
/// something happened. Everything else is left out.
@visibleForTesting
String codePlaces(StackTrace? stack) => [
      for (final line in '${stack ?? ''}'.split('\n').map((l) => l.trim()))
        if (_address.hasMatch(line) || _place.hasMatch(line)) line,
    ].take(50).join('\n');

/// Tests override it with a fake.
final crashReportsProvider = Provider<CrashReports>((ref) => CrashReports());

/// [CrashReports.isOn].
final FutureProvider<bool?> crashReportsOnProvider =
    FutureProvider.autoDispose<bool?>(
  (ref) => ref.watch(crashReportsProvider).isOn(),
);

/// [CrashReports.reports].
final FutureProvider<List<String>> crashReportListProvider =
    FutureProvider.autoDispose<List<String>>(
  (ref) => ref.watch(crashReportsProvider).reports(),
);
