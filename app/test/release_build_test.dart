import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Rust calls these by name, which R8 can't see. A renamed method only fails
/// in a release build, and quietly.
void main() {
  test('release builds keep what Rust calls', () {
    final rust = File('rust/src/android.rs').readAsStringSync();
    final rules = File('android/app/proguard-rules.pro').readAsStringSync();
    final called = RegExp(r'`com\.example\.vault\.(\w+)` as a')
        .allMatches(rust)
        .map((m) => m[1]!)
        .toSet();
    expect(called, {'HardwareKey', 'BackupRemote'});
    for (final name in called) {
      expect(rules, contains('com.example.vault.$name { *; }'));
    }
  });
}
