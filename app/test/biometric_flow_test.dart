import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/features/security/biometric_widgets.dart';
import 'package:vault/src/features/security/secret_text_field.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

import 'fake_biometrics.dart';
import 'fake_vault_repository.dart';

void main() {
  late FakeVaultRepository repo;
  late FakeBiometrics biometrics;
  late ProviderContainer container;

  Future<void> pumpApp(WidgetTester tester) async {
    container = ProviderContainer(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repo),
        biometricUnlockProvider.overrideWithValue(biometrics),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const VaultApp()),
    );
    await tester.pumpAndSettle();
  }

  setUp(() {
    repo = FakeVaultRepository();
    biometrics = FakeBiometrics()..repository = repo;
  });

  testWidgets('the unlock screen uses secret fields', (tester) async {
    await pumpApp(tester);
    expect(find.byType(SecretTextField), findsOneWidget);
    expect(find.text('Unlock with biometrics'), findsNothing);
  });

  testWidgets('biometric unlock opens the vault without the passphrase', (
    tester,
  ) async {
    biometrics.enabled = true;
    repo.platformKeyEnrolled = true;
    await pumpApp(tester);
    expect(biometrics.calls, ['unlock']);
    expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());
    expect(find.text('Photos & videos'), findsOneWidget);
  });

  testWidgets('cancelling falls back to the passphrase', (tester) async {
    biometrics
      ..enabled = true
      ..nextResult = BiometricResult.cancelled;
    await pumpApp(tester);
    expect(container.read(vaultControllerProvider), isA<VaultLocked>());
    expect(find.text('Unlock with biometrics'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('passphrase')),
      'correct horse',
    );
    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
    expect(find.text('Photos & videos'), findsOneWidget);
  });

  group('turning biometrics on', () {
    final tile = find.widgetWithText(SwitchListTile, 'Biometric unlock');

    Future<void> toScreen(WidgetTester tester) async {
      await pumpApp(tester);
      await tester.enterText(
        find.byKey(const Key('passphrase')),
        'correct horse',
      );
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Menu'));
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pumpAndSettle();
    }

    Future<void> confirm(WidgetTester tester, String secret) async {
      await tester.enterText(find.byKey(const Key('passphrase')), secret);
      await tester.ensureVisible(find.text('Turn on'));
      await tester.pump();
      await tester.tap(find.text('Turn on'));
      await tester.pumpAndSettle();
    }

    testWidgets('warns, and does nothing if the user goes back', (
      tester,
    ) async {
      await toScreen(tester);
      expect(find.text(kBiometricWarning), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(biometrics.calls, isEmpty);
      expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    });

    testWidgets('needs the current secret', (tester) async {
      await toScreen(tester);
      await confirm(tester, 'wrong');
      expect(biometrics.calls, isEmpty);
      expect(repo.platformKeyEnrolled, isFalse);

      await confirm(tester, 'correct horse');
      expect(biometrics.calls, ['enable']);
      expect(repo.platformKeyEnrolled, isTrue);
      expect(tester.widget<SwitchListTile>(tile).value, isTrue);
    });

    testWidgets('says why it failed', (tester) async {
      biometrics.nextResult = BiometricResult.lockout;
      await toScreen(tester);
      await confirm(tester, 'correct horse');
      expect(find.text('Too many attempts. Try again later.'), findsOneWidget);
      expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    });
  });
}
