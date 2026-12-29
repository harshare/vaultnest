import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/about/privacy_policy_screen.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/features/camera/vault_camera.dart';
import 'package:vault/src/features/crash_reports/crash_reports.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/reminders/reminder_service.dart';
import 'package:vault/src/features/reminders/reminders.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/features/security/pattern_pad.dart';
import 'package:vault/src/vault/vault_providers.dart';

import 'fake_backup_service.dart';
import 'fake_biometrics.dart';
import 'fake_camera.dart';
import 'fake_crash_reports.dart';
import 'fake_disguise.dart';
import 'fake_reminders.dart';
import 'fake_vault_repository.dart';

/// Starts the whole app on fakes. The user has Pro, unless [store] says
/// otherwise. [disguised] is null on a phone that can't change the icon.
Future<ProviderContainer> pumpVaultApp(
  WidgetTester tester,
  FakeVaultRepository repository,
  FakeBiometrics biometrics, {
  FakeBackupService? backup,
  FakeDisguise? disguise,
  bool? disguised,
  FakeReminderService? reminders,
  FakeCrashReports? crashes,
  DateTime Function()? clock,
  DemoStore? store,
  Set<ProPlan>? plans,
  String? policy,
}) async {
  final container = ProviderContainer(
    overrides: [
      vaultRepositoryProvider.overrideWithValue(repository),
      proStoreProvider.overrideWithValue(
        store ?? DemoStore.pro(),
      ),
      if (plans != null) proPlansProvider.overrideWithValue(plans),
      biometricUnlockProvider.overrideWithValue(biometrics),
      backupServiceProvider.overrideWithValue(backup ?? FakeBackupService()),
      crashReportsProvider.overrideWithValue(crashes ?? FakeCrashReports()),
      disguiseProvider.overrideWithValue(disguise ?? FakeDisguise()),
      disguisedProvider.overrideWithValue(disguised),
      reminderServiceProvider.overrideWithValue(
        reminders ?? FakeReminderService(),
      ),
      if (policy != null) privacyPolicyProvider.overrideWith((ref) => policy),
      if (clock != null) clockProvider.overrideWithValue(clock),
      vaultCameraProvider.overrideWithValue(FakeVaultCamera(repository)),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(container: container, child: const VaultApp()),
  );
  await tester.pumpAndSettle();
  return container;
}

/// Types into the field with [key], scrolling to it first.
Future<void> enter(WidgetTester tester, String key, String text) async {
  final field = find.byKey(Key(key));
  await tester.ensureVisible(field);
  await tester.enterText(field, text);
  await tester.pump();
}

/// Taps the widget with [text], scrolling to it first.
Future<void> tapText(WidgetTester tester, String text) async {
  await tester.scrollUntilVisible(
    find.text(text),
    100,
    scrollable: find.byType(Scrollable).first,
  );
  // It was scrolled to, but hasn't moved there yet.
  await tester.pump();
  await tester.tap(find.text(text));
  await tester.pumpAndSettle();
}

/// Opens the menu from the home screen and taps the entry with [text].
Future<void> tapInMenu(WidgetTester tester, String text) async {
  await tester.tap(find.byTooltip('Menu'));
  await tester.pumpAndSettle();
  await tapText(tester, text);
}

/// A 5x5 pattern: `pattern5:bfgmlqr`.
const goodPattern = [1, 5, 6, 12, 11, 16, 17];

/// Draws through [dots] on the pattern grid in one stroke.
Future<void> drawPattern(
  WidgetTester tester,
  List<int> dots, {
  PatternGrid grid = PatternGrid.fiveByFive,
}) async {
  final pad = find.byType(PatternPad);
  await tester.ensureVisible(pad);
  await tester.pumpAndSettle();
  final origin = tester.getTopLeft(pad);
  final gesture = await tester.startGesture(
    origin + PatternPad.centerOf(dots.first, grid),
  );
  for (final dot in dots.skip(1)) {
    await gesture.moveTo(origin + PatternPad.centerOf(dot, grid));
    await tester.pump();
  }
  await gesture.up();
  await tester.pumpAndSettle();
}
