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
    await controller().unlockWithRecoveryPhrase(List.filled(24, 'w').join(' '));
    expect(state(), isA<VaultUnlocked>());
    await controller().lock();
    await controller().unlockWithRecoveryPhrase('too short');
    expect((state() as VaultLocked).error, VaultError.invalidRecoveryPhrase);
  });

  test('lock wipes playback files and clears item lists', () async {
    await controller().unlock('correct horse');
    await repository.importBytes(
      Uint8List.fromList([1, 2, 3]),
      const ImportOptions(name: 'a.jpg', kind: ItemKind.photo, createdAt: 0),
    );
    expect(await container.read(vaultItemsProvider.future), hasLength(1));

    await controller().lock();
    expect(state(), isA<VaultLocked>());
    expect(repository.lockCalls, 1);
    expect(repository.wipeCalls, 1);
    expect(await container.read(vaultItemsProvider.future), isEmpty);
  });

  test('image bytes are only available while unlocked', () async {
    await controller().unlock('correct horse');
    final item = await repository.importBytes(
      Uint8List.fromList([9, 8, 7]),
      const ImportOptions(name: 'b.png', kind: ItemKind.photo, createdAt: 0),
    );
    final sub =
        container.listen(vaultImageBytesProvider(item.id), (previous, next) {});
    expect(
      await container.read(vaultImageBytesProvider(item.id).future),
      [9, 8, 7],
    );
    await controller().lock();
    expect(
      await container.read(vaultImageBytesProvider(item.id).future),
      isNull,
    );
    sub.close();
  });

  test('whileAway suspends auto-lock only during the action', () async {
    expect(controller().autoLockSuspended, isFalse);
    await controller().whileAway(() async {
      expect(controller().autoLockSuspended, isTrue);
    });
    expect(controller().autoLockSuspended, isFalse);
  });
}
