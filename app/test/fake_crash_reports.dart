import 'package:vault/src/features/crash_reports/crash_reports.dart';

/// Plays `Crashes.kt`.
class FakeCrashReports extends CrashReports {
  bool on = false;
  List<String> kept = [];
  int shares = 0;

  @override
  Future<bool?> isOn() async => on;

  @override
  Future<void> set({required bool on}) async {
    this.on = on;
    if (!on) kept = [];
  }

  @override
  Future<List<String>> reports() async => kept;

  @override
  Future<void> clear() async => kept = [];

  @override
  Future<void> share() async => shares++;
}
