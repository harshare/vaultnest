import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_format.dart';
import 'package:vault/src/features/dates/dates.dart';
import 'package:vault/src/features/documents/document_form.dart';
import 'package:vault/src/rust/api/documents.dart';

import 'fake_biometrics.dart';
import 'fake_media.dart';
import 'fake_vault_repository.dart';
import 'pump_vault_app.dart';

const _uk = Locale('en', 'GB');
const _us = Locale('en', 'US');

void main() {
  test('only a phone set to the US gets the month first', () {
    for (final (phone, expected) in [
      ([_uk], _uk),
      ([_us], _us),
      ([const Locale('es', 'US')], _us),
      ([const Locale('en', 'AU'), _us], _uk),
      ([const Locale('fr', 'FR'), _us], _uk),
      ([const Locale('en')], _uk),
      (<Locale>[], _uk),
      (null, _uk),
    ]) {
      expect(
        resolveLocale(phone, supportedLocales),
        expected,
        reason: '$phone',
      );
    }
  });

  late FakeVaultRepository repo;

  void setRegion(WidgetTester tester, Locale phone) {
    tester.platformDispatcher.localesTestValue = [phone];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  /// Scrolls to [text], which is below the pages.
  Future<void> see(WidgetTester tester, String text) async {
    await tester.scrollUntilVisible(
      find.text(text),
      100,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text(text), findsOneWidget);
  }

  /// Opens a document that expires on 11 March 2027.
  Future<void> openDocument(WidgetTester tester, Locale phone) async {
    setRegion(tester, phone);
    tester.view
      ..physicalSize = const Size(1200, 2700)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    repo = FakeVaultRepository(thumbnail: tinyPng)
      ..unlockNatively()
      ..recognised = DocumentDetails(
        docType: 'insurance',
        expiryDate: dayToSeconds(DateTime(2027, 3, 11)),
      )
      ..addDocument('policy');
    await repo.lock();
    await pumpVaultApp(
      tester,
      repo,
      FakeBiometrics(),
      clock: () => DateTime(2026, 6),
    );
    await enter(tester, 'passphrase', 'correct horse');
    await tap(tester, find.text('Unlock'));
    await tap(tester, find.text('Documents'));
    await tap(tester, find.text('policy'));
  }

  /// Types [text] into the calendar for the expiry date.
  Future<void> typeExpiry(WidgetTester tester, String text) async {
    await tap(tester, find.byKey(const Key('day-Expires')));
    await tap(tester, find.byIcon(Icons.edit_outlined).last);
    await tester.enterText(
      find.descendant(
        of: find.byType(DatePickerDialog),
        matching: find.byType(TextField),
      ),
      text,
    );
    await tap(tester, find.text('OK'));
  }

  for (final (phone, before, after, saved, backup) in [
    (
      _uk,
      '11 Mar 2027',
      '3 Apr 2027',
      DateTime(2027, 4, 3),
      '5 Mar 2027, 14:07'
    ),
    (
      _us,
      'Mar 11, 2027',
      'Mar 4, 2027',
      DateTime(2027, 3, 4),
      'Mar 5, 2027, 2:07 PM'
    ),
    (
      const Locale('de', 'DE'),
      '11 Mar 2027',
      '3 Apr 2027',
      DateTime(2027, 4, 3),
      '5 Mar 2027, 14:07',
    ),
  ]) {
    testWidgets('dates are shown and typed as in $phone', (tester) async {
      await openDocument(tester, phone);
      await see(tester, before);
      final made = DateTime(2027, 3, 5, 14, 7).millisecondsSinceEpoch ~/ 1000;
      expect(formatBackupTime(tester.element(find.text(before)), made), backup);

      await tap(tester, find.byTooltip('Edit'));
      await typeExpiry(tester, '03/04/2027');
      await see(tester, after);
      await tap(tester, find.text('Save'));
      final details = await repo.documentDetails('item0');
      expect(details.expiryDate, dayToSeconds(saved));
      await see(tester, after);
    });
  }

  testWidgets('a date of the other order is refused, not guessed', (
    tester,
  ) async {
    await openDocument(tester, _uk);
    await tap(tester, find.byTooltip('Edit'));
    await typeExpiry(tester, '12/25/2027');
    expect(find.byType(DatePickerDialog), findsOneWidget);
    expect(find.text('Invalid format.'), findsOneWidget);
  });

  testWidgets('saved dates keep their day when the region changes', (
    tester,
  ) async {
    await openDocument(tester, _uk);
    await see(tester, '11 Mar 2027');
    setRegion(tester, _us);
    await tester.pumpAndSettle();
    await see(tester, 'Mar 11, 2027');

    // Saving something else in the new region doesn't move it either.
    await tap(tester, find.byTooltip('Edit'));
    await enter(tester, 'document-holder', 'Alex Doe');
    await tap(tester, find.text('Save'));
    final details = await repo.documentDetails('item0');
    expect(details.holder, 'Alex Doe');
    expect(details.expiryDate, dayToSeconds(DateTime(2027, 3, 11)));
  });
}
