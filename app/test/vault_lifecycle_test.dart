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
    expect(repository.wipeCalls, greaterThanOrEqualTo(1));
    await bringToForeground(tester);
  });

  testWidgets('background while locked still wipes playback files', (
    tester,
  ) async {
    await pumpGuard(tester);
    await sendToBackground(tester);
    expect(repository.lockCalls, 0);
    expect(repository.wipeCalls, greaterThanOrEqualTo(1));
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
