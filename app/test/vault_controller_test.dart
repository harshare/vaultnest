import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

import 'fake_vault_repository.dart';

void main() {
  late FakeVaultRepository repository;
  late ProviderContainer container;

  setUp(() {
    repository = FakeVaultRepository();
    container = ProviderContainer(
      overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
    );
    addTearDown(container.dispose);
  });

  VaultState state() => container.read(vaultControllerProvider);
  VaultController controller() =>
      container.read(vaultControllerProvider.notifier);

  test('starts locked', () {
    expect(state(), isA<VaultLocked>());
  });

  test('locked -> unlocking -> unlocked', () async {
    repository.unlockGate = Completer<void>();
    final pending = controller().unlock('correct horse');
    expect(state(), isA<VaultUnlocking>());
    repository.unlockGate!.complete();
    await pending;
    expect(state(), isA<VaultUnlocked>());
    expect((state() as VaultUnlocked).vaultId, 'v1');
  });

  test('wrong passphrase returns to locked with an error', () async {
    await controller().unlock('wrong');
    final s = state();
    expect(s, isA<VaultLocked>());
    expect((s as VaultLocked).error, VaultError.wrongSecretOrCorrupted);
  });

  test('a second unlock while unlocking is ignored', () async {
    repository.unlockGate = Completer<void>();
    final first = controller().unlock('correct horse');
    final second = controller().unlock('wrong');
    repository.unlockGate!.complete();
    await Future.wait([first, second]);
    expect(state(), isA<VaultUnlocked>());
  });

  test('recovery phrase unlocks', () async {
    await controller().unlockWithRecoveryPhrase(repository.recoveryWords);
    expect(state(), isA<VaultUnlocked>());
    await controller().lock();
    await controller().unlockWithRecoveryPhrase('too short');
    expect((state() as VaultLocked).error, VaultError.invalidRecoveryPhrase);
  });

  test('lock clears item lists', () async {
    await controller().unlock('correct horse');
    await repository.importBytes(
      Uint8List.fromList([1, 2, 3]),
      const ImportOptions(name: 'a.jpg', kind: ItemKind.photo, createdAt: 0),
    );
    expect(await container.read(vaultItemsProvider.future), hasLength(1));

    await controller().lock();
    expect(state(), isA<VaultLocked>());
    expect(repository.lockCalls, 1);
    expect(await container.read(vaultItemsProvider.future), isEmpty);
  });

  test('whileAway suspends auto-lock only during the action', () async {
    expect(controller().autoLockSuspended, isFalse);
    await controller().whileAway(() async {
      expect(controller().autoLockSuspended, isTrue);
    });
    expect(controller().autoLockSuspended, isFalse);
  });

  test('the idle lock waits while busy, auto-lock does not', () async {
    await controller().whileBusy(() async {
      final release = controller().holdIdleLock();
      release();
      release(); // twice is harmless
      expect(controller().idleLockSuspended, isTrue);
      expect(controller().autoLockSuspended, isFalse);
    });
    expect(controller().idleLockSuspended, isFalse);
  });
}
