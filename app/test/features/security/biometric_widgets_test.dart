import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/features/security/biometric_widgets.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

import '../../fake_vault_repository.dart';

/// Plays the Kotlin side: on success it enrols or unlocks in [repository],
/// as the JNI call into Rust would.
class FakeBiometrics extends BiometricUnlock {
  FakeBiometrics({
    this.availabilityValue = BiometricAvailability.available,
    this.enabled = false,
  });

  late FakeVaultRepository repository;

  BiometricAvailability availabilityValue;
  bool enabled;
  BiometricResult nextResult = BiometricResult.ok;
  final calls = <String>[];

  @override
  Future<BiometricAvailability> availability() async => availabilityValue;

  @override
  Future<bool> isEnabled() async => enabled;

  @override
  Future<BiometricResult> enable({
    required String title,
    required String cancel,
  }) async {
    calls.add('enable');
    if (nextResult == BiometricResult.ok) {
      enabled = true;
      repository.platformKeyEnrolled = true;
    }
    return nextResult;
  }

  @override
  Future<BiometricResult> unlock({
    required String title,
    required String cancel,
  }) async {
    calls.add('unlock');
    if (nextResult == BiometricResult.invalidated) enabled = false;
    if (nextResult == BiometricResult.ok) repository.unlockNatively();
    return nextResult;
  }

  @override
  Future<void> disable() async {
    calls.add('disable');
    enabled = false;
  }
}

void main() {
  late FakeVaultRepository repository;

  /// [unlocked]: the settings tile lives inside an open vault; the unlock
  /// button on the locked unlock screen.
  Widget harness(
    FakeBiometrics biometrics,
    Widget child, {
    bool unlocked = true,
    bool enrolled = false,
  }) {
    repository = FakeVaultRepository()..platformKeyEnrolled = enrolled;
    if (unlocked) repository.unlockNatively();
    biometrics.repository = repository;
    return ProviderScope(
      overrides: [
        biometricUnlockProvider.overrideWithValue(biometrics),
        vaultRepositoryProvider.overrideWithValue(repository),
      ],
      child: MaterialApp(home: Scaffold(body: Center(child: child))),
    );
  }

  ProviderContainer container(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(Scaffold)));

  group('BiometricSettingTile', () {
    testWidgets('hidden when the device has no strong biometrics', (
      tester,
    ) async {
      final fake = FakeBiometrics(
        availabilityValue: BiometricAvailability.unavailable,
      );
      await tester.pumpWidget(harness(fake, const BiometricSettingTile()));
      await tester.pumpAndSettle();
      expect(find.byType(SwitchListTile), findsNothing);
    });

    testWidgets('disabled until a biometric is enrolled on the device', (
      tester,
    ) async {
      final fake = FakeBiometrics(
        availabilityValue: BiometricAvailability.noneEnrolled,
      );
      await tester.pumpWidget(harness(fake, const BiometricSettingTile()));
      await tester.pumpAndSettle();
      final tile = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
      expect(tile.onChanged, isNull);
    });

    testWidgets('warns before turning on and does nothing if cancelled', (
      tester,
    ) async {
      final fake = FakeBiometrics();
      await tester.pumpWidget(harness(fake, const BiometricSettingTile()));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      expect(find.text(kBiometricWarning), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(fake.calls, isEmpty);
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isFalse,
      );
    });

    testWidgets('turns on after the warning', (tester) async {
      final fake = FakeBiometrics();
      await tester.pumpWidget(harness(fake, const BiometricSettingTile()));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Turn on'));
      await tester.pumpAndSettle();
      expect(fake.calls, ['enable']);
      expect(repository.platformKeyEnrolled, isTrue);
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isTrue,
      );
    });

    testWidgets('a decoy vault does not show another vault as enrolled', (
      tester,
    ) async {
      // The device has a key (enabled from the real vault), but the open
      // vault has no slot.
      final fake = FakeBiometrics(enabled: true);
      await tester.pumpWidget(harness(fake, const BiometricSettingTile()));
      await tester.pumpAndSettle();
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isFalse,
      );
    });

    testWidgets('turning off removes the slot and the device key', (
      tester,
    ) async {
      final fake = FakeBiometrics(enabled: true);
      await tester.pumpWidget(
        harness(fake, const BiometricSettingTile(), enrolled: true),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isTrue,
      );
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      expect(repository.platformKeyEnrolled, isFalse);
      expect(fake.calls, ['disable']);
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isFalse,
      );
    });
  });

  group('BiometricUnlockButton', () {
    testWidgets('not shown when biometric unlock is off', (tester) async {
      final fake = FakeBiometrics();
      await tester.pumpWidget(
        harness(fake, const BiometricUnlockButton(), unlocked: false),
      );
      await tester.pumpAndSettle();
      expect(find.text('Unlock with biometrics'), findsNothing);
      expect(fake.calls, isEmpty);
    });

    testWidgets('prompts first and reports a successful unlock', (
      tester,
    ) async {
      final fake = FakeBiometrics(enabled: true);
      var unlocked = 0;
      await tester.pumpWidget(
        harness(
          fake,
          BiometricUnlockButton(onUnlocked: () => unlocked++),
          unlocked: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(fake.calls, ['unlock']);
      expect(unlocked, 1);
      expect(
        container(tester).read(vaultControllerProvider),
        isA<VaultUnlocked>(),
      );
    });

    testWidgets('cancel falls back quietly; the button retries', (
      tester,
    ) async {
      final fake = FakeBiometrics(enabled: true)
        ..nextResult = BiometricResult.cancelled;
      var unlocked = 0;
      await tester.pumpWidget(
        harness(
          fake,
          BiometricUnlockButton(onUnlocked: () => unlocked++),
          unlocked: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(unlocked, 0);
      fake.nextResult = BiometricResult.ok;
      await tester.tap(find.text('Unlock with biometrics'));
      await tester.pumpAndSettle();
      expect(fake.calls, ['unlock', 'unlock']);
      expect(unlocked, 1);
    });

    testWidgets('a new enrolment turns biometrics off and explains why', (
      tester,
    ) async {
      final fake = FakeBiometrics(enabled: true)
        ..nextResult = BiometricResult.invalidated;
      var unlocked = 0;
      await tester.pumpWidget(
        harness(
          fake,
          BiometricUnlockButton(onUnlocked: () => unlocked++),
          unlocked: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(unlocked, 0);
      expect(find.text('Unlock with biometrics'), findsNothing);
      expect(find.textContaining('turned off'), findsOneWidget);
    });

    testWidgets('lockout points to the passphrase', (tester) async {
      final fake = FakeBiometrics(enabled: true)
        ..nextResult = BiometricResult.lockout;
      await tester.pumpWidget(
        harness(fake, const BiometricUnlockButton(), unlocked: false),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Use your passphrase'), findsOneWidget);
    });
  });
}
