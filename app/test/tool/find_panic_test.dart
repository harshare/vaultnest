import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/find_panic.dart';

void main() {
  test('a panic is found again by its hash', () {
    // The same example is in rust/src/panics.rs.
    expect(panicHash('a'), 'e40c292c');
    expect(
      panicHash('/build/core/src/store/decoy.rs'),
      panicHash('/home/someone/vaultnest/core/src/store/decoy.rs'),
    );
    final found = findPanic(
      panicHash('/build/core/src/store/decoy.rs'),
      [Directory('../core/src').absolute],
    );
    expect(found.single, endsWith('core/src/store/decoy.rs'));
  });
}
