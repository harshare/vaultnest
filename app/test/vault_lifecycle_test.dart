import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/vault/vault_lifecycle.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

import 'fake_vault_repository.dart';

void main() {
  late FakeVaultRepository repository;

  Future<ProviderContainer> pumpGuard(WidgetTester tester) async {
    repository = FakeVaultRepository();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
        child: const VaultLifecycleGuard(child: SizedBox()),
      ),
    );
    return ProviderScope.containerOf(tester.element(find.byType(SizedBox)));
  }

  Future<void> sendToBackground(WidgetTester tester) async {
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
      await tester.pump();
    }
  }

  Future<void> bringToForeground(WidgetTester tester) async {
    for (final s in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
      await tester.pump();
    }
  }

  testWidgets('going to background locks an unlocked vault', (tester) async {
    final container = await pumpGuard(tester);
    await container
        .read(vaultControllerProvider.notifier)
        .unlock('correct horse');
    expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());

    await sendToBackground(tester);

    expect(container.read(vaultControllerProvider), isA<VaultLocked>());
    expect(repository.lockCalls, 1);
    await bringToForeground(tester);
  });

  testWidgets('no auto-lock while away for a picker', (tester) async {
    final container = await pumpGuard(tester);
    final controller = container.read(vaultControllerProvider.notifier);
    await controller.unlock('correct horse');

    await controller.whileAway(() => sendToBackground(tester));

    expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());
    expect(repository.lockCalls, 0);
    await bringToForeground(tester);
  });

  testWidgets('leaving with a picker open locks after the limit', (
    tester,
  ) async {
    final container = await pumpGuard(tester);
    final controller = container.read(vaultControllerProvider.notifier);
    await controller.unlock('correct horse');
    final picker = Completer<int>();
    final picked = controller.whileAway(() => picker.future);
    await sendToBackground(tester);

    await tester.pump(kAwayLimit - const Duration(seconds: 1));
    expect(repository.isUnlocked, isTrue);
    await tester.pump(const Duration(seconds: 1));
    expect(container.read(vaultControllerProvider), isA<VaultLocked>());
    expect(repository.isUnlocked, isFalse);

    // An answer that comes later changes nothing.
    await bringToForeground(tester);
    picker.complete(1);
    await tester.pumpAndSettle();
    expect(await picked, 1);
    expect(repository.isUnlocked, isFalse);
  });

  testWidgets('a question left open on screen locks after the limit too', (
    tester,
  ) async {
    final container = await pumpGuard(tester);
    final controller = container.read(vaultControllerProvider.notifier);
    await controller.unlock('correct horse');
    await tester.pump();
    unawaited(controller.whileAway(() => Completer<bool>().future));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(kAwayLimit);
    expect(repository.isUnlocked, isFalse);
    expect(controller.autoLockSuspended, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('locks on return if the timer stood still meanwhile', (
    tester,
  ) async {
    final container = await pumpGuard(tester);
    final controller = container.read(vaultControllerProvider.notifier);
    await controller.unlock('correct horse');
    var time = DateTime(2026);
    controller.now = () => time;
    final picker = Completer<int>();
    final picked = controller.whileAway(() => picker.future);
    await sendToBackground(tester);
    time = time.add(kAwayLimit);
    await bringToForeground(tester);
    expect(repository.isUnlocked, isFalse);
    picker.complete(0);
    await tester.pumpAndSettle();
    await picked;
  });

  testWidgets('a capture is completed before the background lock', (
    tester,
  ) async {
    final container = await pumpGuard(tester);
    final controller = container.read(vaultControllerProvider.notifier);
    await controller.unlock('correct horse');
    final saved = Completer<void>();
    final done = controller.finishBeforeLock(() => saved.future);

    await sendToBackground(tester);
    expect(repository.isUnlocked, isTrue);
    saved.complete();
    await tester.pump();
    expect(container.read(vaultControllerProvider), isA<VaultLocked>());
    await bringToForeground(tester);

    // A capture that has ended is not waited for.
    done();
    await controller.unlock('correct horse');
    await sendToBackground(tester);
    expect(repository.isUnlocked, isFalse);
    await bringToForeground(tester);
  });

  testWidgets('a capture that hangs or fails does not prevent the lock', (
    tester,
  ) async {
    final container = await pumpGuard(tester);
    final controller = container.read(vaultControllerProvider.notifier);
    await controller.unlock('correct horse');
    final done = controller.finishBeforeLock(() => Completer<void>().future);
    await sendToBackground(tester);
    expect(repository.isUnlocked, isTrue);
    await tester.pump(kFinishBeforeLock);
    expect(repository.isUnlocked, isFalse);
    await bringToForeground(tester);
    done();

    await controller.unlock('correct horse');
    controller.finishBeforeLock(() async => throw Exception());
    await sendToBackground(tester);
    expect(repository.isUnlocked, isFalse);
    await bringToForeground(tester);
  });

  testWidgets('locks after a minute without input', (tester) async {
    final container = await pumpGuard(tester);
    await container
        .read(vaultControllerProvider.notifier)
        .unlock('correct horse');
    await tester.pump();

    await tester.pump(const Duration(seconds: 59));
    expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(container.read(vaultControllerProvider), isA<VaultLocked>());
    expect(repository.lockCalls, 1);
  });

  testWidgets('a wait that ends gives the user the full minute again', (
    tester,
  ) async {
    final container = await pumpGuard(tester);
    final controller = container.read(vaultControllerProvider.notifier);
    await controller.unlock('correct horse');
    await tester.pump();
    final waits = [controller.whileAway<void>, controller.whileBusy<void>];

    for (final wait in waits) {
      final done = Completer<void>();
      final waited = wait(() => done.future);
      await tester.pump(const Duration(seconds: 50));
      done.complete();
      await waited;
      await tester.pump(const Duration(seconds: 59));
      expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());
    }

    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(container.read(vaultControllerProvider), isA<VaultLocked>());
  });

  testWidgets('biometric unlock outside Dart shows up after refresh', (
    tester,
  ) async {
    final container = await pumpGuard(tester);
    repository.unlockNatively();
    await container
        .read(vaultControllerProvider.notifier)
        .refreshAfterBiometricUnlock();
    expect(
      container.read(vaultControllerProvider),
      isA<VaultUnlocked>().having((s) => s.vaultId, 'vaultId', 'v1'),
    );
    await container.read(vaultControllerProvider.notifier).lock();
    await container
        .read(vaultControllerProvider.notifier)
        .refreshAfterBiometricUnlock();
    expect(container.read(vaultControllerProvider), isA<VaultLocked>());
  });

  testWidgets(
      'going to the background while unlocking does not leave the '
      'vault open', (tester) async {
    final container = await pumpGuard(tester);
    repository.unlockGate = Completer<void>();
    final unlocking = container
        .read(vaultControllerProvider.notifier)
        .unlock('correct horse');
    expect(container.read(vaultControllerProvider), isA<VaultUnlocking>());
    tester.binding
      ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
      ..handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();

    repository.unlockGate!.complete();
    await unlocking;
    expect(container.read(vaultControllerProvider), isA<VaultLocked>());
    expect(repository.isUnlocked, isFalse);
    tester.binding
      ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
      ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('copying the recovery phrase gets a longer idle timeout', (
    tester,
  ) async {
    final container = await pumpGuard(tester);
    await container.read(setupProvider.notifier).createVault('839201');
    await tester.pump();
    expect(container.read(setupProvider), isA<SetupShowPhrase>());

    await tester.pump(const Duration(minutes: 4, seconds: 59));
    expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(container.read(vaultControllerProvider), isA<VaultLocked>());
    expect(container.read(setupProvider), isNull);
  });
}
