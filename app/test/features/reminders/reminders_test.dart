import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/documents/document_form.dart';
import 'package:vault/src/features/reminders/reminders.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/api/expiry.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

import '../../fake_biometrics.dart';
import '../../fake_reminders.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

void main() {
  late FakeVaultRepository repo;
  late FakeReminderService reminders;
  late ProviderContainer container;
  late DateTime now;

  /// Late in the evening, when it is another day in UTC in half the world.
  setUp(() {
    now = DateTime(2026, 12, 22, 23, 30);
    repo = FakeVaultRepository(passphrase: '839201');
    reminders = FakeReminderService();
  });

  int inDays(int days) => dayToSeconds(DateTime(2026, 12, 22 + days));

  int day(int days) => inDays(days) ~/ 86400;

  VaultItem document(String name, int? days) => repo.addDocument(
        name,
        details: DocumentDetails(
          docType: 'passport',
          expiryDate: days == null ? null : inDays(days),
        ),
      );

  Future<void> start(WidgetTester tester, {bool disguised = false}) async {
    tester.view.physicalSize = const Size(1080, 4200);
    addTearDown(tester.view.reset);
    container = await pumpVaultApp(
      tester,
      repo,
      FakeBiometrics()..repository = repo,
      disguised: disguised,
      reminders: reminders,
      clock: () => now,
    );
    reminders.autoLockSuspended = () =>
        container.read(vaultControllerProvider.notifier).autoLockSuspended;
  }

  Future<void> unlock(WidgetTester tester, [String pin = '839201']) async {
    await enter(tester, 'passphrase', pin);
    await tapText(tester, 'Unlock');
  }

  Future<void> lock(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
  }

  Future<void> openReminders(WidgetTester tester) async {
    await tapText(tester, 'Documents');
    await tester.tap(find.byTooltip('Reminders'));
    await tester.pumpAndSettle();
  }

  /// With documents in the vault that is opened first.
  Future<void> startWith(WidgetTester tester, Map<String, int?> days) async {
    repo.unlockNatively();
    days.forEach(document);
    await repo.lock();
    await start(tester);
    await unlock(tester);
  }

  const remind = 'Remind me before documents expire';

  test('days left are counted by the calendar on the wall', () {
    repo.unlockNatively();
    for (final days in [-1, 0, 1, 90]) {
      final item = document('x', days);
      expect(daysLeft(item, now), days);
      expect(daysLeft(item, DateTime(2026, 12, 22, 0, 1)), days);
    }
    expect(daysLeft(document('x', null), now), isNull);
  });

  test('soon is 90 days ahead and 30 back, the most urgent first', () {
    repo.unlockNatively();
    final documents = [
      for (final days in [91, 90, null, 0, -30, -31, 7])
        document('$days', days),
    ];
    expect(
      [for (final item in expiringSoon(documents, now)) item.name],
      ['-30', '0', '7', '90'],
    );
  });

  test('words for the time left', () {
    expect(
      [2, 1, 0, -1, -2].map(expiryText),
      [
        'Expires in 2 days',
        'Expires tomorrow',
        'Expires today',
        'Expired yesterday',
        'Expired 2 days ago',
      ],
    );
  });

  testWidgets('expiring soon is at the top, but not in a search', (
    tester,
  ) async {
    await startWith(tester, {'Late': 200, 'Soon': 12, 'Gone': -3});
    await tapText(tester, 'Documents');
    expect(find.text('Expiring soon'), findsOneWidget);
    expect(find.text('Expires in 12 days'), findsOneWidget);
    expect(find.text('Expired 3 days ago'), findsOneWidget);
    expect(find.byKey(const Key('expiring-item0')), findsNothing);
    expect(
      tester.getTopLeft(find.text('Expired 3 days ago')).dy,
      lessThan(tester.getTopLeft(find.text('Expires in 12 days')).dy),
    );
    expect(
      tester.getTopLeft(find.text('Expires in 12 days')).dy,
      lessThan(tester.getTopLeft(find.text('Passports')).dy),
    );

    await tester.enterText(find.byKey(const Key('document-search')), 'soon');
    await tester.pumpAndSettle();
    expect(find.text('Expiring soon'), findsNothing);
    await tester.tap(find.byTooltip('Clear search'));
    await tester.pumpAndSettle();
    await tapText(tester, 'Expires in 12 days');
    expect(find.byTooltip('Delete document'), findsOneWidget);
  });

  testWidgets('nothing leaves the vault until it is turned on', (tester) async {
    await startWith(tester, {'Passport': 12});
    expect(reminders.plan, isNull);
    await tapText(tester, 'Documents');
    await tapText(tester, 'Get a reminder before documents expire');
    await tapText(tester, remind);
    expect(reminders.requests, 1);
    expect(reminders.suspendedWhileAsking, isTrue);
    expect(reminders.plan!.daysBefore, [90, 30, 7, 0]);
    expect(reminders.plan!.widget, ExpiryWidget.off);
    expect(reminders.plan!.documents, [(day: day(12), name: null)]);

    await tapText(tester, '30 days before');
    await tapText(tester, '14 days before');
    expect(reminders.plan!.daysBefore, [90, 14, 7, 0]);

    await tapText(tester, remind);
    expect(reminders.plan, isNull);
  });

  testWidgets('the last day cannot be taken away', (tester) async {
    await startWith(tester, {'Passport': 12});
    await openReminders(tester);
    await tapText(tester, remind);
    for (final chip in ['90 days before', '30 days before', '7 days before']) {
      await tapText(tester, chip);
    }
    await tapText(tester, 'On the day');
    expect(reminders.plan!.daysBefore, [0]);
  });

  testWidgets('names leave the vault only for a widget that shows them', (
    tester,
  ) async {
    await startWith(tester, {'Passport': 12, 'Old': -1, 'Never': null});
    await openReminders(tester);
    await tapText(tester, 'Number');
    expect(reminders.requests, 0, reason: 'a widget needs no permission');
    expect(reminders.plan!.daysBefore, isEmpty);
    expect(reminders.plan!.documents, [(day: day(12), name: null)]);
    await tapText(tester, 'Names');
    expect(reminders.plan!.documents, [(day: day(12), name: 'Passport')]);
    expect(find.textContaining('can read the names'), findsOneWidget);
    await tapText(tester, 'Nothing');
    expect(reminders.plan, isNull);
  });

  testWidgets('without permission it stays off and says why', (tester) async {
    reminders.agrees = false;
    await startWith(tester, {'Passport': 12});
    await openReminders(tester);
    await tapText(tester, remind);
    expect(reminders.plan, isNull);
    expect((await repo.expirySettings()).remind, isFalse);
    await tapText(tester, 'Open settings');
    expect(reminders.openedSettings, 1);
  });

  testWidgets('follows the documents, and every unlock plans it again', (
    tester,
  ) async {
    await startWith(tester, {'Passport': 12});
    await openReminders(tester);
    await tapText(tester, remind);
    await tester.runAsync(
      () => repo.updateDocument(
        'item0',
        'Passport',
        DocumentDetails(docType: 'passport', expiryDate: inDays(400)),
      ),
    );
    container.invalidate(vaultItemsProvider);
    await tester.pumpAndSettle();
    expect(reminders.plan!.documents, [(day: day(400), name: null)]);
    await repo.delete('item0');
    container.invalidate(vaultItemsProvider);
    await tester.pumpAndSettle();
    expect(reminders.plan!.documents, isEmpty);

    // As on a new phone, after a restore: Android knows nothing yet.
    document('ID', 5);
    await lock(tester);
    expect(reminders.plan, isNotNull, reason: 'they work while locked');
    reminders
      ..plan = null
      ..allowed = false;
    await unlock(tester);
    expect(reminders.plan!.documents, [(day: day(5), name: null)]);
    await tapText(tester, 'Documents');
    expect(find.text('Reminders are blocked by Android'), findsOneWidget);
  });

  testWidgets('a decoy takes them over, and neither vault tells', (
    tester,
  ) async {
    await startWith(tester, {'Secret': 12});
    await openReminders(tester);
    await tapText(tester, remind);
    await tapText(tester, 'Names');
    expect(reminders.plan, isNotNull);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tapInMenu(tester, 'Decoy vault');
    await tapText(tester, 'Set up a decoy vault');
    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Continue');
    await enter(tester, 'passphrase', '471082');
    await enter(tester, 'confirm', '471082');
    repo.failWrites = true;
    await tapText(tester, 'Create decoy vault');
    expect(reminders.plan, isNotNull, reason: 'there is no decoy yet');
    repo.failWrites = false;
    await enter(tester, 'passphrase', '471082');
    await enter(tester, 'confirm', '471082');
    await tapText(tester, 'Create decoy vault');
    await tapText(tester, 'Done');
    expect(reminders.plan, isNull);

    // In the own vault: off, and it says why.
    await openReminders(tester);
    expect(find.textContaining('as long as it has a decoy'), findsOneWidget);
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
      isNull,
    );
    await lock(tester);

    // In the decoy: like in any vault.
    await unlock(tester, '471082');
    document('Library card', 20);
    await openReminders(tester);
    expect(find.textContaining('decoy'), findsNothing);
    await tapText(tester, remind);
    await tapText(tester, 'Names');
    final decoys = reminders.plan;
    expect(decoys!.documents, [(day: day(20), name: 'Library card')]);
    await lock(tester);

    // Opening the own vault leaves the decoy's alone.
    final clears = reminders.clears;
    await unlock(tester);
    expect(reminders.plan, same(decoys));
    expect(reminders.clears, clears);
    await tapText(tester, 'Documents');
    expect(find.text('Expires in 12 days'), findsOneWidget);
    expect(find.textContaining('Get a reminder'), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();

    // Without the decoy, its reminders go too.
    await tapInMenu(tester, 'Decoy vault');
    await tapText(tester, 'Delete the decoy vault');
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(reminders.plan, isNull);
  });

  testWidgets('says that the disguise silences them', (tester) async {
    await start(tester, disguised: true);
    repo.unlockNatively();
    await container
        .read(vaultControllerProvider.notifier)
        .refreshAfterBiometricUnlock();
    await tester.pumpAndSettle();
    await openReminders(tester);
    expect(find.textContaining('disguised as a calculator'), findsOneWidget);
  });

  testWidgets(
    'on iPhone there is no widget, and it says what iOS keeps',
    (tester) async {
      await startWith(tester, {'Passport': 12});
      await openReminders(tester);
      expect(find.textContaining('widget'), findsNothing);
      await tapText(tester, remind);
      expect(reminders.plan, isNotNull);
      expect(find.textContaining('and not encrypted'), findsOneWidget);
      expect(find.textContaining('widget'), findsNothing);
      expect(find.textContaining('Android'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('phones without them show no settings', (tester) async {
    reminders.allowed = null;
    await startWith(tester, {'Passport': 12});
    await tapText(tester, 'Documents');
    expect(find.text('Expiring soon'), findsOneWidget);
    expect(find.byTooltip('Reminders'), findsNothing);
    expect(find.textContaining('Get a reminder'), findsNothing);
  });
}
