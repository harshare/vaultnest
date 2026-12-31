import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/files/pdf_reader.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/media/vault_player.dart';
import 'package:vault/src/features/media/zoomable_image.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/router.dart';
import 'package:vault/src/rust/api/files.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

import '../../fake_biometrics.dart';
import '../../fake_media.dart';
import '../../fake_vault_repository.dart';

class _FakePdfReader implements PdfReader {
  PdfFailure? failure;
  final List<_FakePdf> opened = [];

  /// Keeps a PDF from opening until it completes.
  Completer<void>? gate;

  @override
  Future<OpenPdf> open(String id) async {
    await gate?.future;
    if (failure case final failure?) throw PdfException(failure);
    final pdf = _FakePdf();
    opened.add(pdf);
    return pdf;
  }
}

class _FakePdf implements OpenPdf {
  bool closed = false;
  final Set<int> drawn = {};

  @override
  int get pageCount => 40;

  @override
  Future<Uint8List> page(int page, {required int side}) async {
    drawn.add(page);
    return Uint8List.fromList(tinyPng);
  }

  @override
  Future<void> close() async => closed = true;
}

void main() {
  late FakeVaultRepository repo;
  late FakeMediaTransfer transfer;
  late FakeVaultPlayer player;
  late _FakePdfReader pdfs;
  late ProviderContainer container;

  /// Lets pictures be decoded, which takes real time. Until then a progress
  /// circle turns, and waiting for it to stop would end in the idle lock.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();
  }

  /// Opens the app without Pro, and the only file in it.
  Future<void> open(
    WidgetTester tester,
    String name,
    List<int> content, {
    OfficeText? office,
    void Function()? before,
  }) async {
    repo = FakeVaultRepository()..office = office;
    transfer = FakeMediaTransfer(repo);
    player = FakeVaultPlayer();
    pdfs = _FakePdfReader();
    before?.call();
    container = ProviderContainer(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repo),
        proStoreProvider.overrideWithValue(DemoStore()),
        mediaTransferProvider.overrideWithValue(transfer),
        vaultPlayerProvider.overrideWithValue(player),
        pdfReaderProvider.overrideWithValue(pdfs),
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
    await tester.enterText(
      find.byKey(const Key('passphrase')),
      'correct horse',
    );
    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
    await repo.importBytes(
      Uint8List.fromList(content),
      ImportOptions(name: name, kind: ItemKind.file, createdAt: 0),
    );
    container.invalidate(vaultItemsProvider);
    unawaited(container.read(routerProvider).push('/files'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(name));
    await settle(tester);
  }

  final pdf = ascii.encode('%PDF-1.7');

  testWidgets('a PDF: swipe, jump with the slider, close', (tester) async {
    await open(tester, 'lease.pdf', pdf);
    expect(find.text('1 / 40'), findsOneWidget);
    // The next one is ready, the others wait.
    expect(pdfs.opened.single.drawn, {0, 1});

    await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
    await settle(tester);
    expect(find.text('2 / 40'), findsOneWidget);

    await tester.drag(find.byType(Slider), const Offset(2000, 0));
    await settle(tester);
    expect(find.text('40 / 40'), findsOneWidget);
    expect(pdfs.opened.single.drawn, isNot(contains(20)));

    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(pdfs.opened.single.closed, isTrue);
  });

  testWidgets('locking closes a PDF at once, without another frame', (
    tester,
  ) async {
    await open(tester, 'lease.pdf', pdf);
    await container.read(vaultControllerProvider.notifier).lock();
    expect(pdfs.opened.single.closed, isTrue);
    await tester.pumpAndSettle();
    expect(find.text('Vault locked'), findsOneWidget);
  });

  testWidgets('a PDF that opens after the lock is closed again', (
    tester,
  ) async {
    final gate = Completer<void>();
    // It shows progress until then, which never settles.
    await open(tester, 'notes.txt', utf8.encode('x'));
    pdfs.gate = gate;
    await repo.importBytes(
      Uint8List.fromList(pdf),
      const ImportOptions(name: 'b.pdf', kind: ItemKind.file, createdAt: 0),
    );
    container.invalidate(vaultItemsProvider);
    final id = (await repo.list()).firstWhere((i) => i.name == 'b.pdf').id;
    unawaited(container.read(routerProvider).push('/files/$id'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    await container.read(vaultControllerProvider.notifier).lock();
    gate.complete();
    await tester.pumpAndSettle();
    expect(pdfs.opened.single.closed, isTrue);
    expect(tester.takeException(), isNull);
  });

  for (final (failure, text) in [
    (PdfFailure.password, 'protected by a password'),
    (PdfFailure.unsupported, "phone can't show PDFs"),
    (PdfFailure.unreadable, 'may be damaged'),
  ]) {
    testWidgets('a PDF that fails: ${failure.name}', (tester) async {
      await open(
        tester,
        'lease.pdf',
        pdf,
        before: () => pdfs.failure = failure,
      );
      expect(find.textContaining(text), findsOneWidget);
      expect(find.text('Export a copy'), findsOneWidget);
    });
  }

  testWidgets('a picture', (tester) async {
    await open(tester, 'scan.bin', tinyPng);
    expect(find.byType(ZoomableImage), findsOneWidget);
  });

  testWidgets('a video', (tester) async {
    await open(tester, 'clip.mp4', [0, 0, 0, 24]);
    expect(find.byTooltip('Play video'), findsOneWidget);
  });

  testWidgets('a sound', (tester) async {
    await open(tester, 'memo.m4a', [0, 0, 0, 24]);
    await tester.tap(find.byTooltip('Play'));
    await tester.pump();
    await tester.pump();
    expect(player.opened.single.playing, isTrue);
    expect(find.byIcon(Icons.music_note), findsOneWidget);
    expect(find.byType(Texture), findsNothing);
    await tester.tap(find.byTooltip('Pause'));
    await tester.pumpAndSettle();
  });

  for (final (name, play) in [
    ('memo.m4a', 'Play'),
    ('clip.mp4', 'Play video'),
  ]) {
    testWidgets('locking stops $name at once, without another frame', (
      tester,
    ) async {
      await open(tester, name, [0, 0, 0, 24]);
      await tester.tap(find.byTooltip(play));
      await tester.pump();
      await tester.pump();
      expect(player.opened.single.playing, isTrue);
      await container.read(vaultControllerProvider.notifier).lock();
      expect(player.opened.single.closed, isTrue);
      await tester.pumpAndSettle();
      expect(find.text('Vault locked'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('$name that opens after the lock never plays', (tester) async {
      final gate = Completer<void>();
      await open(tester, name, [0, 0, 0, 24], before: () => player.gate = gate);
      await tester.tap(find.byTooltip(play));
      await tester.pump();
      await container.read(vaultControllerProvider.notifier).lock();
      // Still without a frame, as in the background.
      gate.complete();
      await tester.idle();
      expect(player.opened.single.playing, isFalse);
      expect(player.opened.single.closed, isTrue);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('leaving the app pauses a sound, even if nothing locks', (
    tester,
  ) async {
    await open(tester, 'memo.m4a', [0, 0, 0, 24]);
    await tester.tap(find.byTooltip('Play'));
    await tester.pump();
    await tester.pump();
    // As while a system screen of the app's own is open.
    final back = Completer<void>();
    final away = container
        .read(vaultControllerProvider.notifier)
        .whileAway(() => back.future);
    void change(AppLifecycleState state) =>
        tester.binding.handleAppLifecycleStateChanged(state);
    change(AppLifecycleState.inactive);
    expect(player.opened.single.playing, isTrue);
    change(AppLifecycleState.hidden);
    expect(player.opened.single.playing, isFalse);
    change(AppLifecycleState.inactive);
    change(AppLifecycleState.resumed);
    back.complete();
    await away;
    await tester.pumpAndSettle();
    expect(player.opened.single.closed, isFalse);
    expect(find.byTooltip('Play'), findsOneWidget);
  });

  testWidgets('a text file', (tester) async {
    await open(tester, 'notes.txt', utf8.encode('first line\ncafé'));
    expect(find.text('first line'), findsOneWidget);
    expect(find.text('café'), findsOneWidget);
  });

  testWidgets('a Word document', (tester) async {
    await open(
      tester,
      'letter.docx',
      ascii.encode('PK'),
      office: const OfficeText(
        kind: OfficeKind.text,
        truncated: true,
        sections: [
          OfficeSection(
            lines: [
              OfficeLine(kind: OfficeLineKind.heading, cells: ['Dear all']),
              OfficeLine(kind: OfficeLineKind.paragraph, cells: ['Hello.']),
              OfficeLine(kind: OfficeLineKind.row, cells: ['Name', 'Age']),
            ],
          ),
        ],
      ),
    );
    for (final text in ['Dear all', 'Hello.', 'Name', 'Age']) {
      expect(find.text(text), findsOneWidget);
    }
    expect(find.textContaining('Shows the text only'), findsOneWidget);
    expect(find.textContaining('left out'), findsOneWidget);
  });

  testWidgets('a workbook, one sheet at a time', (tester) async {
    OfficeSection sheet(String name, String cell) => OfficeSection(
          name: name,
          lines: [
            OfficeLine(kind: OfficeLineKind.row, cells: [cell]),
            const OfficeLine(kind: OfficeLineKind.row, cells: []),
            // Wider than the screen, with more columns than the first row.
            OfficeLine(
              kind: OfficeLineKind.row,
              cells: List.filled(30, 'long text ' * 5),
            ),
          ],
        );
    await open(
      tester,
      'costs.xlsx',
      ascii.encode('PK'),
      office: OfficeText(
        kind: OfficeKind.sheets,
        truncated: false,
        sections: [sheet('2025', 'rent'), sheet('2026', 'heating')],
      ),
    );
    expect(find.text('rent'), findsOneWidget);
    await tester.tap(find.text('2026'));
    await tester.pumpAndSettle();
    expect(find.text('rent'), findsNothing);
    expect(find.text('heating'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('what cannot be shown says so and can be exported', (
    tester,
  ) async {
    const old = [0xD0, 0xCF, 0x11, 0xE0];
    await open(tester, 'letter.doc', old);
    expect(find.textContaining('before 2007'), findsOneWidget);
    await tester.tap(find.text('Export a copy'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Export'));
    await tester.pumpAndSettle();
    expect(transfer.exported, ['letter.doc']);
  });

  testWidgets('an unknown type, and deleting it', (tester) async {
    await open(tester, 'backup.zip', [0x50, 0x4B, 3, 4]);
    expect(find.textContaining("type of file can't be shown"), findsOneWidget);
    await tester.tap(find.byTooltip('Delete file'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.text('No files yet'), findsOneWidget);
  });
}
