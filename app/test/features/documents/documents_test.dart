import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/camera/vault_camera.dart';
import 'package:vault/src/features/documents/document_form.dart';
import 'package:vault/src/features/documents/document_providers.dart';
import 'package:vault/src/features/documents/document_type.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/vault/vault_providers.dart';

import '../../fake_biometrics.dart';
import '../../fake_camera.dart';
import '../../fake_media.dart';
import '../../fake_vault_repository.dart';

void main() {
  late FakeVaultRepository repo;
  late FakeVaultCamera camera;
  late FakeMediaTransfer transfer;
  late ProviderContainer container;

  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  Future<void> tapTip(WidgetTester tester, String tooltip) async {
    await tester.ensureVisible(find.byTooltip(tooltip));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(tooltip));
    await tester.pumpAndSettle();
  }

  Future<void> unlock(WidgetTester tester, [String? secret]) async {
    await tester.enterText(
      find.byKey(const Key('passphrase')),
      secret ?? 'correct horse',
    );
    await tapText(tester, 'Unlock');
    await tapText(tester, 'Documents');
  }

  /// Opens the documents. [prepare] runs with the vault open, before that.
  Future<void> openDocuments(
    WidgetTester tester, {
    void Function()? prepare,
    bool isPro = true,
  }) async {
    tester.view
      ..physicalSize = const Size(1200, 2700)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    repo = FakeVaultRepository(thumbnail: tinyPng);
    camera = FakeVaultCamera(repo);
    transfer = FakeMediaTransfer(repo);
    repo.unlockNatively();
    prepare?.call();
    await repo.lock();
    container = ProviderContainer(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repo),
        vaultCameraProvider.overrideWithValue(camera),
        mediaTransferProvider.overrideWithValue(transfer),
        proStoreProvider.overrideWithValue(
          isPro ? DemoStore.pro() : DemoStore(),
        ),
        biometricUnlockProvider.overrideWithValue(
          FakeBiometrics(availabilityValue: BiometricAvailability.unavailable),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const VaultApp()),
    );
    await tester.pumpAndSettle();
    await unlock(tester);
  }

  Future<void> add(WidgetTester tester, String how) async {
    await tapText(tester, 'Add');
    await tapText(tester, how);
  }

  Future<void> chooseType(WidgetTester tester, String label) async {
    await tester.tap(find.byKey(const Key('document-type')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  testWidgets('a scan is checked, saved, read and then found by its text', (
    tester,
  ) async {
    await openDocuments(tester);
    expect(find.textContaining('No documents yet'), findsOneWidget);
    repo.textOnPages = 'Republic of Utopia';

    await add(tester, 'Scan');
    expect(camera.opened!.keepLocation, isFalse);
    expect(camera.opened!.front, isFalse);
    await tapTip(tester, 'Scan page');
    await tapTip(tester, 'Scan page');
    await tapText(tester, 'Done (2)');
    expect(camera.opened, isNull);

    await tapTip(tester, 'Rotate page 1');
    expect(repo.scanPages().first.quarterTurns, 1);
    await tapTip(tester, 'Remove page 2');
    await tapText(tester, 'Add page');
    await tapTip(tester, 'Scan page');
    await tapText(tester, 'Done (2)');

    await chooseType(tester, 'Passport');
    final gate = repo.readGate = Completer<void>();
    await tester.tap(find.text('Save'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    // Named after its type, and open.
    expect(find.widgetWithText(AppBar, 'Passport'), findsOneWidget);
    expect(find.byKey(const Key('page-1')), findsOneWidget);
    expect(repo.scanPages(), isEmpty);

    await tester.pageBack();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Passports'), findsOneWidget);
    expect(find.textContaining('Reading new pages'), findsOneWidget);
    Future<void> search(String text) async {
      await tester.enterText(find.byKey(const Key('document-search')), text);
      await tester.pump();
      await tester.pump();
    }

    await search('utopia');
    expect(find.text('Nothing found'), findsOneWidget);
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('Reading new pages'), findsNothing);
    // The search that was open found the new text.
    expect(find.text('Nothing found'), findsNothing);
    expect(find.text('Passport'), findsOneWidget);
    await search('atlantis');
    expect(find.text('Nothing found'), findsOneWidget);
    await tapTip(tester, 'Clear search');
    expect(find.text('Passport'), findsOneWidget);
  });

  testWidgets('every field can be changed, and lists mask the number', (
    tester,
  ) async {
    await openDocuments(tester, prepare: () => repo.addDocument('scan'));
    expect(find.text('Other'), findsOneWidget);
    await tapText(tester, 'scan');
    expect(find.text('Not set'), findsNWidgets(4));

    await tapTip(tester, 'Edit');
    Future<void> type(String key, String text) =>
        tester.enterText(find.byKey(Key('document-$key')), text);
    await type('name', 'Licence');
    await type('holder', 'Alex Doe');
    await type('number', 'AB1234567');
    await chooseType(tester, 'Driving licence');
    for (final day in ['Issued', 'Expires']) {
      await tester.tap(find.byKey(Key('day-$day')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('15'));
      await tapText(tester, 'OK');
    }
    await tapText(tester, 'Save');

    final details = await repo.documentDetails('item0');
    expect(details.docType, 'driving licence');
    final now = DateTime.now();
    final day = dayToSeconds(DateTime(now.year, now.month, 15));
    expect((details.issueDate, details.expiryDate), (day, day));
    expect(day % Duration.secondsPerDay, 0);
    expect(find.widgetWithText(AppBar, 'Licence'), findsOneWidget);
    expect(find.text('AB1234567'), findsOneWidget);
    expect(find.text('Alex Doe'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Driving licences'), findsOneWidget);
    expect(find.textContaining('AB1234567'), findsNothing);
    // The 15th of this month can be over.
    expect(
      find.textContaining(RegExp('Alex Doe · •••• 4567 · Expire[sd] ')),
      findsOne,
    );

    // A date can be taken out, and can't make things impossible.
    await tester.tap(find.byKey(const Key('tile-item0')));
    await tester.pumpAndSettle();
    await tapTip(tester, 'Edit');
    await tapTip(tester, 'Remove expires date');
    await tester.tap(find.byKey(const Key('day-Expires')));
    await tester.pumpAndSettle();
    await tapTip(tester, 'Previous month');
    await tester.tap(find.text('15'));
    await tapText(tester, 'OK');
    await tapText(tester, 'Save');
    expect(find.textContaining('before it was issued'), findsOneWidget);
    await tapTip(tester, 'Remove expires date');
    repo.failWrites = true;
    await tapText(tester, 'Save');
    expect(find.text("The changes couldn't be saved."), findsOneWidget);
    repo.failWrites = false;
    await tapText(tester, 'Save');
    expect((await repo.documentDetails('item0')).expiryDate, isNull);
  });

  int seconds(int year, int month, int day) =>
      dayToSeconds(DateTime(year, month, day));

  testWidgets('a scan is recognised, and its details are checked', (
    tester,
  ) async {
    await openDocuments(tester);
    repo
      ..recognisedName = 'Passport'
      ..recognised = DocumentDetails(
        docType: 'passport',
        holder: 'Alex Doe',
        number: 'X4471882',
        nationality: 'UTO',
        birthDate: seconds(1974, 8, 12),
        expiryDate: seconds(2032, 4, 15),
      );
    await add(tester, 'Scan');
    await tapTip(tester, 'Scan page');
    await tapText(tester, 'Done (1)');
    expect(find.text('Recognise automatically'), findsOneWidget);
    final gate = repo.readGate = Completer<void>();
    await tester.tap(find.text('Save'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.widgetWithText(AppBar, 'Document'), findsOneWidget);
    expect(find.text('Not known yet'), findsOneWidget);
    expect(find.textContaining('Empty fields are filled in'), findsOneWidget);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('Empty fields are filled in'), findsNothing);
    expect(find.widgetWithText(AppBar, 'Passport'), findsOneWidget);
    expect(find.text('Check these details'), findsOneWidget);
    for (final text in [
      'Alex Doe',
      'X4471882',
      'UTO',
      'Aug 12, 1974',
      'Apr 15, 2032',
    ]) {
      await tester.scrollUntilVisible(
        find.text(text),
        100,
        scrollable: find.byType(Scrollable).first,
      );
    }
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Alex Doe · •••• 1882 · Expires Apr 15, 2032 · Check the details',
      ),
      findsOneWidget,
    );

    await tapText(tester, 'Passport');
    repo.failWrites = true;
    await tapText(tester, 'All correct');
    expect(find.text("That couldn't be saved."), findsOneWidget);
    expect(find.text('Check these details'), findsOneWidget);
    repo.failWrites = false;
    await tapText(tester, 'All correct');
    expect(find.text('Check these details'), findsNothing);
    final details = await repo.documentDetails('item0');
    expect(details.unchecked, isFalse);
    expect(details.nationality, 'UTO');
    expect(details.birthDate, seconds(1974, 8, 12));
  });

  testWidgets('a date read as past is pointed out until it is checked', (
    tester,
  ) async {
    await openDocuments(
      tester,
      prepare: () => repo
        ..recognised = DocumentDetails(
          docType: 'insurance',
          expiryDate: seconds(2020, 3, 11),
        )
        ..addDocument('policy'),
    );
    expect(
      find.text('Expired Mar 11, 2020 · Check the expiry date'),
      findsOneWidget,
    );
    await tapText(tester, 'policy');
    expect(find.text('Has it expired?'), findsOneWidget);
    expect(find.textContaining('expired on Mar 11, 2020'), findsOneWidget);
    expect(find.text('Check these details'), findsNothing);
    await tapText(tester, 'All correct');
    expect(find.text('Has it expired?'), findsNothing);
    expect(
      (await repo.documentDetails('item0')).expiryDate,
      seconds(2020, 3, 11),
    );
  });

  group('unclear dates', () {
    final unclear = DocumentDetails(
      docType: 'insurance',
      dateQuestions: [
        DateQuestion(
          field: DateField.issue,
          dayFirst: seconds(2026, 2, 1),
          monthFirst: seconds(2026, 1, 2),
        ),
        DateQuestion(
          field: DateField.expiry,
          dayFirst: seconds(2027, 4, 3),
          monthFirst: seconds(2027, 3, 4),
        ),
      ],
      unchecked: true,
    );

    for (final (answer, issued, expires) in [
      ('Issued Feb 1, 2026\nExpires Apr 3, 2027', (2, 1), (4, 3)),
      ('Issued Jan 2, 2026\nExpires Mar 4, 2027', (1, 2), (3, 4)),
    ]) {
      testWidgets('are asked about: $expires', (tester) async {
        await openDocuments(
          tester,
          prepare: () => repo
            ..recognised = unclear
            ..addDocument('policy'),
        );
        await tapText(tester, 'policy');
        expect(find.text('Which dates?'), findsOneWidget);
        expect(find.text('Check these details'), findsNothing);
        await tapText(tester, answer);
        final details = await repo.documentDetails('item0');
        expect(details.issueDate, seconds(2026, issued.$1, issued.$2));
        expect(details.expiryDate, seconds(2027, expires.$1, expires.$2));
        expect(details.dateQuestions, isEmpty);
        // What was read still has to be checked.
        expect(find.text('Which dates?'), findsNothing);
        expect(find.text('Check these details'), findsOneWidget);
      });
    }

    testWidgets('can both be wrong', (tester) async {
      await openDocuments(
        tester,
        prepare: () => repo
          ..recognised = unclear
          ..addDocument('policy'),
      );
      await tapText(tester, 'policy');
      await tapText(tester, 'Neither');
      expect(find.text('Edit document'), findsOneWidget);
      final details = await repo.documentDetails('item0');
      expect(details.dateQuestions, isEmpty);
      expect((details.issueDate, details.expiryDate), (null, null));
    });
  });

  testWidgets('what is read while editing goes into untouched fields', (
    tester,
  ) async {
    await openDocuments(tester);
    repo.recognised = DocumentDetails(
      docType: 'insurance',
      holder: 'Alex Doe',
      number: 'PN 123456',
      expiryDate: seconds(2027, 4, 3),
    );
    final gate = repo.readGate = Completer<void>();
    transfer.phone = [PhoneItem('policy.pdf')];
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose a PDF'));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('Edit document'), findsOneWidget);
    expect(find.text('Recognise automatically'), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('document-holder')),
      'Sam Doe',
    );
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('Sam Doe'), findsOneWidget);
    expect(find.text('PN 123456'), findsOneWidget);
    expect(find.text('Apr 3, 2027'), findsOneWidget);
    expect(find.text('Recognise automatically'), findsNothing);
    // Not about a person.
    expect(find.byKey(const Key('document-nationality')), findsNothing);
    await tapText(tester, 'Save');
    final details = await repo.documentDetails('item0');
    expect((details.holder, details.number), ('Sam Doe', 'PN 123456'));
    expect(details.docType, 'insurance');
    expect(details.expiryDate, seconds(2027, 4, 3));
    // Saving means that the user has seen them.
    expect(details.unchecked, isFalse);
  });

  test('types are the same as in Rust', () {
    final kinds = File('../scan/src/recognise/kind.rs').readAsStringSync();
    for (final type in DocumentType.values) {
      expect(kinds, contains('=> "${type.stored}",'));
      expect(kinds, contains('=> "${type.label}",'));
    }
    expect(
      RegExp('=> ".*",').allMatches(kinds).length,
      DocumentType.values.length * 2,
    );
  });

  testWidgets('pages fill the screen, and a document can be deleted', (
    tester,
  ) async {
    await openDocuments(
      tester,
      prepare: () => repo.addDocument('scan', pages: 3),
    );
    await tapText(tester, 'scan');
    await tester.ensureVisible(find.byKey(const Key('page-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('page-1')));
    await tester.pumpAndSettle();
    expect(find.text('2 of 3'), findsOneWidget);
    await tester.fling(find.byType(PageView), const Offset(-300, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('3 of 3'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tapTip(tester, 'Export');
    await tapText(tester, 'Export');
    expect(transfer.exported, ['scan']);
    await tapTip(tester, 'Delete document');
    await tapText(tester, 'Delete');
    expect(find.textContaining('No documents yet'), findsOneWidget);
  });

  testWidgets('the free version stops at 5 documents and keeps them usable', (
    tester,
  ) async {
    await openDocuments(
      tester,
      isPro: false,
      prepare: () {
        for (var i = 0; i < 5; i++) {
          repo.addDocument('document $i');
        }
      },
    );
    transfer.phone = [PhoneItem('one.jpg')];
    for (final how in ['Scan', 'Choose photos', 'Choose a PDF']) {
      await add(tester, how);
      expect(find.text('You have reached the free limit'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
    }
    expect(camera.opened, isNull);
    expect(transfer.suspendedWhileAway, isEmpty, reason: 'no picker opened');

    await tapText(tester, 'document 3');
    await tapTip(tester, 'Edit');
    await tapText(tester, 'Save');
    await tapTip(tester, 'Delete document');
    await tapText(tester, 'Delete');
    await add(tester, 'Scan');
    expect(find.byTooltip('Scan page'), findsOneWidget);
  });

  testWidgets('over the limit, documents stay usable but none can be added', (
    tester,
  ) async {
    await openDocuments(
      tester,
      isPro: false,
      // As after a restore, or when a subscription ends.
      prepare: () {
        for (var i = 0; i < 7; i++) {
          repo.addDocument('document $i');
        }
      },
    );
    Future<void> isStopped() async {
      await add(tester, 'Scan');
      expect(find.text('You have reached the free limit'), findsOneWidget);
      expect(find.textContaining('fewer than 5'), findsOneWidget);
      expect(find.textContaining('You have 5'), findsNothing);
      await tester.pageBack();
      await tester.pumpAndSettle();
    }

    await isStopped();
    await tapText(tester, 'document 6');
    await tapTip(tester, 'Export');
    await tapText(tester, 'Export');
    expect(transfer.exported, ['document 6']);
    await tapTip(tester, 'Delete document');
    await tapText(tester, 'Delete');
    for (final name in ['document 5', 'document 4']) {
      await isStopped();
      await tapText(tester, name);
      await tapTip(tester, 'Delete document');
      await tapText(tester, 'Delete');
    }
    await add(tester, 'Scan');
    expect(find.byTooltip('Scan page'), findsOneWidget);
  });

  testWidgets('the limit is checked again when saving', (tester) async {
    await openDocuments(tester, isPro: false);
    await add(tester, 'Scan');
    await tapTip(tester, 'Scan page');
    await tapText(tester, 'Done (1)');
    for (var i = 0; i < 5; i++) {
      repo.addDocument('document $i');
    }
    await tapText(tester, 'Save');
    expect(find.text('You have reached the free limit'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(repo.scanPages(), hasLength(1));
  });

  testWidgets('without a limit there can be more', (tester) async {
    await openDocuments(
      tester,
      prepare: () {
        for (var i = 0; i < 9; i++) {
          repo.addDocument('document $i');
        }
      },
    );
    await add(tester, 'Scan');
    expect(find.byTooltip('Scan page'), findsOneWidget);
  });

  testWidgets('photos become a document; only originals in it are deleted', (
    tester,
  ) async {
    await openDocuments(tester);
    transfer.phone = [
      PhoneItem('front.jpg'),
      PhoneItem('broken.jpg', readable: false),
      PhoneItem('cat.jpg'),
      PhoneItem('cloud.jpg', inGallery: false),
    ];
    await add(tester, 'Choose photos');
    expect(find.text("1 of 4 photos couldn't be read."), findsOneWidget);
    await tapTip(tester, 'Remove page 2');
    await tester.ensureVisible(find.text('Save'));
    await tapText(tester, 'Save');
    expect(find.text('Delete the original?'), findsOneWidget);
    await tapText(tester, 'Delete original');
    expect(transfer.deletedOriginals, ['front.jpg']);
    expect(find.widgetWithText(AppBar, 'Document'), findsOneWidget);
  });

  testWidgets('a PDF is imported and asks what it is', (tester) async {
    await openDocuments(tester);
    transfer.phone = [PhoneItem('policy.pdf')];
    for (final (failure, message) in [
      (TransferFailure.tooLong, 'too long'),
      (TransferFailure.unreadable, 'password'),
      (TransferFailure.failed, "couldn't be imported"),
    ]) {
      transfer.pdfFailure = failure;
      await add(tester, 'Choose a PDF');
      expect(find.textContaining(message), findsOneWidget);
    }
    transfer.pdfFailure = null;
    await add(tester, 'Choose a PDF');
    expect(find.text('Edit document'), findsOneWidget);
    await chooseType(tester, 'Insurance');
    await tapText(tester, 'Save');
    expect(find.widgetWithText(AppBar, 'policy.pdf'), findsOneWidget);
    expect((await repo.documentDetails('item0')).docType, 'insurance');
  });

  test('reading goes on after a lock that interrupted it', () async {
    final gate = Completer<void>();
    final repo = FakeVaultRepository()
      ..unlockNatively()
      ..addDocument('scan')
      ..readGate = gate
      ..failNextRead = true;
    final container = ProviderContainer(
      overrides: [vaultRepositoryProvider.overrideWithValue(repo)],
    );
    addTearDown(container.dispose);
    final reader = container.read(documentTextProvider.notifier);
    final reading = reader.start();
    // A vault is opened before the reading has noticed the lock.
    await reader.start();
    gate.complete();
    await reading;
    expect((await repo.list()).single.document!.unreadPages, 0);
    expect(container.read(documentTextProvider), isFalse);

    // Without that, it stops and is tried again next time.
    repo
      ..addDocument('second')
      ..failNextRead = true;
    await reader.start();
    expect((await repo.list()).last.document!.unreadPages, 1);
    await reader.start();
    expect((await repo.list()).last.document!.unreadPages, 0);
  });

  testWidgets('corners can be dragged, but not into nonsense', (tester) async {
    await openDocuments(tester);
    await add(tester, 'Scan');
    await tapTip(tester, 'Scan page');
    await tapText(tester, 'Done (1)');
    await tapTip(tester, 'Adjust corners of page 1');
    final corner = find.byKey(const Key('corner-0'));
    await tester.drag(corner, const Offset(2000, 0));
    await tapText(tester, 'Done');
    expect(find.textContaining("don't form a page"), findsOneWidget);
    await tapText(tester, 'Whole photo');
    await tapText(tester, 'Done');
    expect(repo.scanPages().single.corners, [0, 0, 1, 0, 1, 1, 0, 1]);
  });

  testWidgets('corners at the edge are clear of the Back gesture', (
    tester,
  ) async {
    await openDocuments(tester);
    // 30 on each side of a screen that is 400 wide.
    tester.view.systemGestureInsets = const FakeViewPadding(
      left: 90,
      right: 90,
    );
    await add(tester, 'Scan');
    await tapTip(tester, 'Scan page');
    await tapText(tester, 'Done (1)');
    await tapTip(tester, 'Adjust corners of page 1');
    await tapText(tester, 'Whole photo');
    for (var i = 0; i < 4; i++) {
      final handle = tester.getRect(find.byKey(Key('corner-$i')));
      expect(handle.left, greaterThanOrEqualTo(30));
      expect(handle.right, lessThanOrEqualTo(370));
    }
    // Each can be held anywhere, also outside the photo.
    const inwards = [
      Offset(1, 1),
      Offset(-1, 1),
      Offset(-1, -1),
      Offset(1, -1),
    ];
    for (final (i, direction) in inwards.indexed) {
      final handle = tester.getRect(find.byKey(Key('corner-$i')));
      await tester.dragFrom(
        handle.center - direction * 24,
        direction * 60,
      );
      await tester.pumpAndSettle();
      final moved = tester.getRect(find.byKey(Key('corner-$i')));
      final by = moved.center - handle.center;
      expect(by.dx * direction.dx, greaterThan(20), reason: 'corner $i');
      expect(by.dy * direction.dy, greaterThan(20), reason: 'corner $i');
    }
    await tapText(tester, 'Done');
    final corners = repo.scanPages().single.corners;
    for (final (i, value) in corners.indexed) {
      final near = const [0, 0, 1, 0, 1, 1, 0, 1][i];
      expect((value - near).abs(), inExclusiveRange(0.05, 0.4));
    }
  });

  testWidgets('leaving a scan asks first, and locking wipes it', (
    tester,
  ) async {
    await openDocuments(tester);
    await add(tester, 'Scan');
    await tapTip(tester, 'Scan page');
    await tapText(tester, 'Done (1)');
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tapText(tester, 'Keep');
    expect(repo.scanPages(), hasLength(1));
    await tapTip(tester, 'Lock vault');
    expect(find.text('Vault locked'), findsOneWidget);
    expect(repo.scanPages(), isEmpty);

    await unlock(tester);
    await add(tester, 'Scan');
    await tapTip(tester, 'Scan page');
    await tapText(tester, 'Done (1)');
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tapText(tester, 'Discard');
    expect(repo.scanPages(), isEmpty);
    expect(find.textContaining('No documents yet'), findsOneWidget);
  });

  testWidgets('a failed save keeps the scan', (tester) async {
    await openDocuments(tester);
    await add(tester, 'Scan');
    camera.failure = CameraFailure.failed;
    await tapTip(tester, 'Scan page');
    expect(find.textContaining("That didn't work"), findsOneWidget);
    camera.failure = null;
    await tapTip(tester, 'Scan page');
    await tapText(tester, 'Done (1)');
    repo.failWrites = true;
    await tapText(tester, 'Save');
    expect(find.textContaining("couldn't be saved"), findsOneWidget);
    expect(repo.scanPages(), hasLength(1));
  });

  testWidgets('the decoy counts and shows only its own documents', (
    tester,
  ) async {
    await openDocuments(
      tester,
      isPro: false,
      prepare: () {
        repo.decoyPassphrase = 'decoy secret';
        for (var i = 0; i < 5; i++) {
          repo.addDocument(
            'document $i',
            details: const DocumentDetails(docType: 'passport'),
          );
        }
      },
    );
    expect(find.text('document 0'), findsOneWidget);
    await tapTip(tester, 'Lock vault');
    await unlock(tester, 'decoy secret');
    expect(find.textContaining('No documents yet'), findsOneWidget);
    await add(tester, 'Scan');
    expect(find.byTooltip('Scan page'), findsOneWidget);
  });
}
