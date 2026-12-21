import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/idle_lock.dart';

void main() {
  late int locks;
  var suspended = false;

  setUp(() {
    locks = 0;
    suspended = false;
  });

  Widget harness({bool unlocked = true, Widget? child}) {
    return MaterialApp(
      home: IdleLock(
        unlocked: unlocked,
        onLock: () => locks++,
        isSuspended: () => suspended,
        idleTimeout: const Duration(seconds: 10),
        child: child ?? const Scaffold(body: Center(child: Text('vault'))),
      ),
    );
  }

  testWidgets('locks after the idle timeout, once', (tester) async {
    await tester.pumpWidget(harness());
    await tester.pump(const Duration(seconds: 9));
    expect(locks, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(locks, 1);
    await tester.pump(const Duration(seconds: 30));
    expect(locks, 1);
  });

  testWidgets('does nothing while locked', (tester) async {
    await tester.pumpWidget(harness(unlocked: false));
    await tester.pump(const Duration(minutes: 5));
    expect(locks, 0);
  });

  testWidgets('touches reset the idle timer', (tester) async {
    await tester.pumpWidget(harness());
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 8));
      await tester.tap(find.text('vault'));
    }
    expect(locks, 0);
    await tester.pump(const Duration(seconds: 10));
    expect(locks, 1);
  });

  testWidgets('key presses reset the idle timer', (tester) async {
    await tester.pumpWidget(
      harness(child: const Scaffold(body: TextField(autofocus: true))),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 8));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.pump(const Duration(seconds: 8));
    expect(locks, 0);
    await tester.pump(const Duration(seconds: 2));
    expect(locks, 1);
  });

  testWidgets('waits while a picker or camera is open', (tester) async {
    await tester.pumpWidget(harness());
    suspended = true;
    await tester.pump(const Duration(seconds: 25));
    expect(locks, 0);
    suspended = false;
    await tester.pump(const Duration(seconds: 10));
    expect(locks, 1);
  });

  testWidgets('unlocking again restarts the idle timer', (tester) async {
    await tester.pumpWidget(harness());
    await tester.pump(const Duration(seconds: 10));
    expect(locks, 1);
    await tester.pumpWidget(harness(unlocked: false));
    await tester.pumpWidget(harness());
    await tester.pump(const Duration(seconds: 10));
    expect(locks, 2);
  });

  testWidgets('covers the app-switcher snapshot on iOS', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await tester.pumpWidget(harness(unlocked: false));
    expect(find.byKey(const Key('privacy-cover')), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.byKey(const Key('privacy-cover')), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.byKey(const Key('privacy-cover')), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('no cover on Android, where FLAG_SECURE hides previews', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await tester.pumpWidget(harness(unlocked: false));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.byKey(const Key('privacy-cover')), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    debugDefaultTargetPlatformOverride = null;
  });
}
