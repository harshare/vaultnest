import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/vault/load_rust.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// The header of a vault made before PINs needed the phone's own key. Its PIN
/// is 482913.
const _oldVault = '6752c1c75222ddb7a7a6b02312358402';
const _oldHeader =
    'Vk5WSwEAAEwAAAAAAgAAAAGQ92Nlww6NwqOnWbwP6ecOAZyZ0FsD7HFhcTegt/E8'
    'OKrmoVSjepLYmTEHd2hadIBzXwtid05JtIABqyR/fLXTDpAdyTDdwmumRwXniTJ4'
    'DkpWJoTyv8yGQcDfZiIucr92GeEPm1EhHY9cfq1aoTHdpEk968mS7msyJr2fBVbN'
    '4FYFAad50a+0Qmx6dwWJ4p/nBmzuZAh3y6loPvuUHQUGDuDclYOU/gxIbHp6Svra'
    'Z26Nm8mSL7JCBwae8zxtqNZ2nTtCaDpRvydWQAA=';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  test(
    'FLAG_SECURE is set on the main window',
    () async {
      expect(await BiometricUnlock().isFlagSecure(), isTrue);
    },
    skip: !Platform.isAndroid,
  );

  // What copied files can't be guessed at without: see HardwareKey.kt and
  // HardwareKey.swift.
  group(
    "a PIN needs this phone's own key",
    () {
      late Directory temp;
      late BridgeVaultRepository repository;

      File header(String vault) => File('${temp.path}/vaults/$vault/header');
      Uint8List pin(String digits) => utf8.encode(digits);

      setUpAll(loadRust);
      setUp(() async {
        temp = await Directory.systemTemp.createTemp('vault_pin');
        repository = await BridgeVaultRepository.open(root: temp);
      });
      tearDown(() async {
        await repository.lock();
        await temp.delete(recursive: true);
      });

      test('in a new vault', () async {
        final created = await repository.createVault(pin('739164'));
        // The format's version, which says so.
        expect(header(created.vaultId).readAsBytesSync()[4], 2);
        expect(await repository.unlock(pin('739164')), created.vaultId);
        await expectLater(
          repository.unlock(pin('739165')),
          throwsA(isA<VaultException>()),
        );
      });

      test('in an old vault, once it was opened', () async {
        final file = header(_oldVault);
        await file.parent.create(recursive: true);
        await Directory('${file.parent.path}/records').create();
        await Directory('${file.parent.path}/blobs').create();
        await file.writeAsBytes(base64.decode(_oldHeader));

        expect(await repository.unlock(pin('482913')), _oldVault);
        await repository.lock();
        expect(file.readAsBytesSync()[4], 2);
        expect(await repository.unlock(pin('482913')), _oldVault);
      });
    },
    skip: !Platform.isAndroid && !Platform.isIOS,
  );
}
