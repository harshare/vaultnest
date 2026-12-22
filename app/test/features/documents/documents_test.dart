import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/camera/vault_camera.dart';
import 'package:vault/src/features/documents/document_form.dart';
import 'package:vault/src/features/documents/document_providers.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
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
    Entitlements? entitlements,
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
        if (entitlements != null)
          entitlementsProvider.overrideWithValue(entitlements),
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
    await tester.pumpAndSettle();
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
    expect(find.textContaining('Alex Doe · •••• 4567 · Expires '), findsOne);

    // A date can be taken out, and can't make things impossible.
    await tapText(tester, 'Licence');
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
      prepare: () {
        for (var i = 0; i < 5; i++) {
          repo.addDocument('document $i');
        }
      },
    );
    transfer.phone = [PhoneItem('one.jpg')];
    for (final how in ['Scan', 'Choose photos', 'Choose a PDF']) {
      await add(tester, how);
      expect(find.text('You have 5 documents'), findsOneWidget);
      await tapText(tester, 'OK');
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

  testWidgets('the limit is checked again when saving', (tester) async {
    await openDocuments(tester);
    await add(tester, 'Scan');
    await tapTip(tester, 'Scan page');
    await tapText(tester, 'Done (1)');
    for (var i = 0; i < 5; i++) {
      repo.addDocument('document $i');
    }
    await tapText(tester, 'Save');
    expect(find.text('You have 5 documents'), findsOneWidget);
    await tapText(tester, 'OK');
    expect(repo.scanPages(), hasLength(1));
  });

  testWidgets('without a limit there can be more', (tester) async {
    await openDocuments(
      tester,
      entitlements: const _Unlimited(),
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
    expect(find.widgetWithText(AppBar, 'Other'), findsOneWidget);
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

class _Unlimited implements Entitlements {
  const _Unlimited();

  @override
  int? get documentLimit => null;
}
