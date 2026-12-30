import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/reminders/reminders.dart';
import 'package:vault/src/features/safe_copy/page_canvas.dart';
import 'package:vault/src/features/safe_copy/safe_share.dart';
import 'package:vault/src/features/safe_copy/stamp.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

import '../../fake_biometrics.dart';
import '../../fake_media.dart';
import '../../fake_vault_repository.dart';

class _FakeShare implements SafeShare {
  final List<(int, bool)> shared = [];
  bool fails = false;

  @override
  Future<void> share(int copy, {required bool asPdf}) async {
    if (fails) throw const ShareException();
    shared.add((copy, asPdf));
  }
}

SensitiveArea _area(SensitiveKind kind, int page, double top) => SensitiveArea(
      kind: kind,
      page: page,
      area: PageArea(left: 0.1, top: top, right: 0.5, bottom: top + 0.05),
    );

void main() {
  late FakeVaultRepository repo;
  late _FakeShare share;

  /// Decoding pictures and drawing the stamp take real time. Doesn't wait
  /// until it settles, because a spinner turns while pages are read.
  Future<void> wait(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    await tester.pump();
  }

  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.tap(find.text(text).last);
    await wait(tester);
  }

  Future<void> tapTip(WidgetTester tester, String tooltip) async {
    await tester.tap(find.byTooltip(tooltip));
    await wait(tester);
  }

  /// Opens the editor for a document with [pages]. They have been read,
  /// unless [read] is false.
  Future<void> open(
    WidgetTester tester, {
    int pages = 1,
    List<SensitiveArea> sensitive = const [],
    bool read = true,
  }) async {
    tester.view
      ..physicalSize = const Size(1200, 2700)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.localesTestValue = const [Locale('en', 'GB')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    share = _FakeShare();
    repo = FakeVaultRepository(thumbnail: tinyPng)
      ..sensitive = sensitive
      ..unlockNatively()
      ..addDocument('Passport', pages: pages);
    if (!read) repo.readGate = Completer<void>();
    await repo.lock();
    final container = ProviderContainer(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repo),
        proStoreProvider.overrideWithValue(DemoStore.pro()),
        safeShareProvider.overrideWithValue(share),
        clockProvider.overrideWithValue(() => DateTime(2026, 12, 20)),
        biometricUnlockProvider.overrideWithValue(
          FakeBiometrics(availabilityValue: BiometricAvailability.unavailable),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const VaultApp()),
    );
    await wait(tester);
    await tester.enterText(
      find.byKey(const Key('passphrase')),
      'correct horse',
    );
    await tapText(tester, 'Unlock');
    await tapText(tester, 'Documents');
    await tapText(tester, 'Passport');
    await tapText(tester, 'Share a safe copy');
  }

  /// The square page of the fakes, on the screen.
  Rect pageRect(WidgetTester tester) => tester.getRect(
        find.descendant(
          of: find.byType(PageCanvas),
          matching: find.byType(Image),
        ),
      );

  Offset at(WidgetTester tester, double x, double y) {
    final page = pageRect(tester);
    return page.topLeft + Offset(x * page.width, y * page.height);
  }

  Future<void> draw(
    WidgetTester tester,
    (double, double) from,
    (double, double) to,
  ) async {
    final start = at(tester, from.$1, from.$2);
    final end = at(tester, to.$1, to.$2);
    final gesture = await tester.startGesture(start);
    for (var i = 1; i <= 5; i++) {
      await gesture.moveTo(Offset.lerp(start, end, i / 5)!);
      await tester.pump();
    }
    await gesture.up();
    await wait(tester);
  }

  Future<void> make(WidgetTester tester, {String purpose = ''}) async {
    await tapText(tester, 'Next');
    if (purpose.isNotEmpty) {
      await tester.enterText(find.byKey(const Key('copy-purpose')), purpose);
      await tester.pump();
    }
    await tapText(tester, 'Make the copy');
  }

  Finder blackBoxes() => find.bySemanticsLabel('Black box');

  testWidgets('a drawn box and the purpose end up in the shared copy', (
    tester,
  ) async {
    await open(tester);
    expect(find.byTooltip('Next page'), findsNothing);
    await draw(tester, (0.2, 0.3), (0.6, 0.4));
    expect(blackBoxes(), findsOneWidget);

    await tapText(tester, 'Next');
    expect(find.text('Nothing is printed'), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('copy-purpose')),
      'tenancy application',
    );
    await tester.pump();
    expect(
      find.text('For tenancy application, 20 Dec 2026'),
      findsOneWidget,
    );
    await tester.tapAt(const Offset(200, 50));
    await wait(tester);
    await make(tester, purpose: 'tenancy application');

    final page = repo.safePages.single;
    expect(page.page, 0);
    final black = page.black.single;
    expect(black.left, moreOrLessEquals(0.2, epsilon: 0.01));
    expect(black.top, moreOrLessEquals(0.3, epsilon: 0.01));
    expect(black.right, moreOrLessEquals(0.6, epsilon: 0.01));
    expect(black.bottom, moreOrLessEquals(0.4, epsilon: 0.01));
    final stamp = page.stamp!;
    expect(stamp.opacity, hasLength(stamp.width * stamp.height));
    expect(stamp.opacity.where((o) => o > 200), isNotEmpty);

    expect(find.text('Check the copy'), findsOneWidget);
    expect(share.shared, isEmpty);
    await tapText(tester, 'Share');
    expect(find.textContaining('is not encrypted'), findsOneWidget);
    expect(find.textContaining('Nothing in it'), findsNothing);
    await tapText(tester, 'Cancel');
    expect(share.shared, isEmpty);
    await tapText(tester, 'Share');
    await tapText(tester, 'Share');
    expect(share.shared, [(repo.safeCopy!, true)]);

    share.fails = true;
    await tapText(tester, 'Share');
    await tapText(tester, 'Share');
    expect(find.text("The copy couldn't be shared."), findsOneWidget);

    // Back to the editor, with everything still there.
    await tapTip(tester, 'Back');
    expect(repo.safeCopy, isNull);
    expect(blackBoxes(), findsOneWidget);
    await tapText(tester, 'Next');
    final field = find.descendant(
      of: find.byKey(const Key('copy-purpose')),
      matching: find.byType(TextField),
    );
    expect(
      tester.widget<TextField>(field).controller!.text,
      'tenancy application',
    );
  });

  testWidgets('suggestions are taken by chip or by tap', (tester) async {
    final number = _area(SensitiveKind.number, 0, 0.1);
    final second = _area(SensitiveKind.number, 1, 0.5);
    final birth = _area(SensitiveKind.birth, 0, 0.3);
    await open(tester, pages: 2, sensitive: [number, second, birth]);
    expect(find.text('Signature'), findsNothing);
    expect(find.bySemanticsLabel('Black out document number'), findsOne);

    // On every page.
    await tapText(tester, 'Document number');
    expect(
      find.bySemanticsLabel('Document number, blacked out'),
      findsOneWidget,
    );
    await tapTip(tester, 'Next page');
    expect(
      find.bySemanticsLabel('Document number, blacked out'),
      findsOneWidget,
    );
    await tapTip(tester, 'Previous page');
    await tester.tapAt(at(tester, 0.3, 0.325));
    await wait(tester);
    expect(find.bySemanticsLabel('Date of birth, blacked out'), findsOne);

    await make(tester);
    expect(
      [for (final page in repo.safePages) page.black.length],
      [2, 1],
    );
    expect(repo.safePages.first.stamp, isNull);
    expect(repo.safePages.last.black.single, second.area);
    await tapTip(tester, 'Back');

    // And back again.
    await tester.tapAt(at(tester, 0.3, 0.325));
    await wait(tester);
    expect(find.bySemanticsLabel('Black out date of birth'), findsOne);
    await tapTip(tester, 'Undo');
    expect(find.bySemanticsLabel('Date of birth, blacked out'), findsOne);
    await tapText(tester, 'Document number');
    expect(find.bySemanticsLabel('Black out document number'), findsOne);
  });

  testWidgets('pages can be left out, and one page can be a picture', (
    tester,
  ) async {
    await open(tester, pages: 3);
    await tapText(tester, 'Next');
    expect(find.text('Picture'), findsNothing);
    await tester.tapAt(const Offset(200, 50));
    await wait(tester);

    await tapText(tester, 'In the copy');
    await tapTip(tester, 'Next page');
    await tapTip(tester, 'Next page');
    await tapText(tester, 'In the copy');
    await tapText(tester, 'Next');
    await tapText(tester, 'Picture');
    await tester.tapAt(const Offset(200, 50));
    await wait(tester);
    // Not chosen by going back.
    await tapText(tester, 'Next');
    await tapText(tester, 'Picture');
    await tapText(tester, 'Make the copy');
    expect(repo.safePages.single.page, 1);
    await tapText(tester, 'Share');
    expect(find.textContaining('Nothing in it is blacked out'), findsOne);
    await tapText(tester, 'Share');
    expect(share.shared.single.$2, isFalse);
    await tapTip(tester, 'Back');

    await tapTip(tester, 'Previous page');
    await tapText(tester, 'In the copy');
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
  });

  testWidgets('taps and stray touches draw nothing, a line draws a box', (
    tester,
  ) async {
    await open(tester);
    await tester.tapAt(at(tester, 0.5, 0.5));
    await wait(tester);
    expect(blackBoxes(), findsNothing);
    await draw(tester, (0.2, 0.5), (0.8, 0.5));
    expect(blackBoxes(), findsOneWidget);
    expect(tester.getSize(blackBoxes()).height, greaterThan(10));
    // Out over the edge.
    await draw(tester, (0.8, 0.8), (1.3, 1.2));
    expect(blackBoxes(), findsNWidgets(2));
    final page = pageRect(tester).inflate(0.1);
    for (final box in blackBoxes().evaluate()) {
      final rect = tester.getRect(find.byElementPredicate((e) => e == box));
      expect(page.contains(rect.topLeft), isTrue);
      expect(page.contains(rect.bottomRight), isTrue);
    }
    await tester.tapAt(at(tester, 0.5, 0.5));
    await wait(tester);
    expect(blackBoxes(), findsOneWidget);
  });

  testWidgets('two fingers zoom, and boxes still land where they are drawn', (
    tester,
  ) async {
    await open(tester);
    final before = pageRect(tester);
    final center = before.center;
    final one = await tester.startGesture(center - const Offset(40, 0));
    final two = await tester.startGesture(center + const Offset(40, 0));
    for (var i = 1; i <= 5; i++) {
      await one.moveTo(center - Offset(40 + 12.0 * i, 0));
      await two.moveTo(center + Offset(40 + 12.0 * i, 0));
      await tester.pump();
    }
    await one.up();
    await two.up();
    await wait(tester);
    expect(blackBoxes(), findsNothing);
    expect(pageRect(tester).width, greaterThan(before.width * 1.5));

    await draw(tester, (0.4, 0.45), (0.6, 0.5));
    await make(tester);
    final black = repo.safePages.single.black.single;
    expect(black.left, moreOrLessEquals(0.4, epsilon: 0.01));
    expect(black.bottom, moreOrLessEquals(0.5, epsilon: 0.01));
  });

  testWidgets('leaving asks first, and locking drops the copy', (
    tester,
  ) async {
    await open(tester);
    await draw(tester, (0.2, 0.3), (0.6, 0.4));
    await tester.pageBack();
    await wait(tester);
    await tapText(tester, 'Keep editing');
    expect(blackBoxes(), findsOneWidget);
    await make(tester);
    expect(repo.safeCopy, isNotNull);
    await tapTip(tester, 'Lock vault');
    expect(find.text('Vault locked'), findsOneWidget);
    expect(repo.safeCopy, isNull);
  });

  testWidgets('discarding goes back to the document', (tester) async {
    await open(tester);
    await draw(tester, (0.2, 0.3), (0.6, 0.4));
    await tester.pageBack();
    await wait(tester);
    await tapText(tester, 'Discard');
    expect(find.text('Share a safe copy'), findsOneWidget);
    expect(find.text('Holder'), findsOneWidget);
  });

  testWidgets('a copy that was stopped or failed is not offered', (
    tester,
  ) async {
    await open(tester, pages: 2);
    final gate = Completer<void>();
    repo.onSafePage = (_) => gate.future;
    await tapText(tester, 'Next');
    await tester.tap(find.text('Make the copy'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Making the copy'), findsOneWidget);
    await tester.tap(find.text('Stop'));
    gate.complete();
    await wait(tester);
    expect(find.text('Next'), findsOneWidget);
    expect(repo.safeCopy, isNull);

    repo.onSafePage = (page) async {
      if (page == 1) throw const VaultException(VaultError.storage);
    };
    await tapText(tester, 'Next');
    await tapText(tester, 'Make the copy');
    expect(find.text("The copy couldn't be made."), findsOneWidget);
    expect(find.text('Next'), findsOneWidget);
    expect(repo.safeCopy, isNull);
  });

  testWidgets('suggestions come once the document has been read', (
    tester,
  ) async {
    final number = _area(SensitiveKind.number, 0, 0.1);
    await open(tester, sensitive: [number], read: false);
    expect(find.textContaining('Suggestions appear once'), findsOneWidget);
    expect(find.text('Document number'), findsNothing);
    repo.readGate!.complete();
    await wait(tester);
    expect(find.text('Document number'), findsOneWidget);
  });

  test('the printed text names the purpose and the day', () {
    const day = '20 Dec 2026';
    expect(
      stampText(' tenancy application ', day),
      'For tenancy application, 20 Dec 2026',
    );
    expect(stampText('For the bank', day), 'For the bank, 20 Dec 2026');
    expect(stampText('Fortis Bank', day), 'For Fortis Bank, 20 Dec 2026');
    for (final nothing in ['', '  ', 'for', 'For ']) {
      expect(stampText(nothing, day), isNull);
    }
  });

  testWidgets('a long text is drawn no wider than phones can', (tester) async {
    final stamp = await tester.runAsync(() => drawStamp('W' * 80));
    expect(stamp!.width, lessThanOrEqualTo(4001));
    expect(stamp.height, greaterThan(20));
  });
}
