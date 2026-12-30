import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';
import 'package:vault/src/features/entitlements/paywall.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/media/items_screen.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/media/vault_player.dart';
import 'package:vault/src/features/media/viewer_screen.dart';
import 'package:vault/src/features/media/zoomable_image.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

import '../../fake_biometrics.dart';
import '../../fake_media.dart';
import '../../fake_vault_repository.dart';

void main() {
  late FakeVaultRepository repo;
  late FakeMediaTransfer transfer;
  late FakeVaultPlayer player;
  late ProviderContainer container;
  late DemoStore store;

  setUp(() => store = DemoStore());

  Future<void> pumpUnlocked(WidgetTester tester) async {
    repo = FakeVaultRepository(thumbnail: tinyPng);
    transfer = FakeMediaTransfer(repo);
    player = FakeVaultPlayer();
    container = ProviderContainer(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repo),
        proStoreProvider.overrideWithValue(store),
        mediaTransferProvider.overrideWithValue(transfer),
        vaultPlayerProvider.overrideWithValue(player),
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
  }

  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  Future<void> tapTip(WidgetTester tester, String tooltip) async {
    await tester.tap(find.byTooltip(tooltip));
    await tester.pumpAndSettle();
  }

  Future<void> back(WidgetTester tester) async {
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
  }

  /// Opens Photos & videos after importing [items] there.
  Future<void> openWith(WidgetTester tester, List<PhoneItem> items) async {
    await pumpUnlocked(tester);
    await tapText(tester, 'Photos & videos');
    transfer.phone = items;
    await tapText(tester, 'Import');
  }

  PhoneItem notInGallery(String name, {ItemKind kind = ItemKind.photo}) =>
      PhoneItem(name, kind: kind, inGallery: false);

  Finder tile(int i) => find.byKey(Key('tile-item$i'));
  bool locked() => container.read(vaultControllerProvider) is VaultLocked;

  group('import', () {
    testWidgets('several at once, then deletes the originals', (tester) async {
      await openWith(tester, [
        PhoneItem('a.jpg'),
        PhoneItem('b.mp4', kind: ItemKind.video),
        notInGallery('cloud.jpg'),
      ]);
      expect(repo.importedNames, ['a.jpg', 'b.mp4', 'cloud.jpg']);
      expect(find.text('3 items imported'), findsOneWidget);
      // Only the two that are in the gallery are offered.
      expect(find.text('Delete 2 originals?'), findsOneWidget);
      expect(transfer.deletedOriginals, isEmpty);
      await tapText(tester, 'Delete originals');
      expect(transfer.deletedOriginals, ['a.jpg', 'b.mp4']);
      expect(find.text('Originals deleted'), findsOneWidget);
      expect(locked(), isFalse);
    });

    for (final (platform, says, never) in [
      (TargetPlatform.android, "can't be undone", 'Recently Deleted'),
      (TargetPlatform.iOS, 'Recently Deleted for up to 30 days', 'Android'),
    ]) {
      testWidgets(
        'says what happens to the originals on ${platform.name}',
        variant: TargetPlatformVariant.only(platform),
        (tester) async {
          await openWith(tester, [PhoneItem('a.jpg')]);
          expect(find.textContaining(says), findsOneWidget);
          expect(find.textContaining(never), findsNothing);
        },
      );
    }

    testWidgets('keeping the originals deletes nothing', (tester) async {
      await openWith(tester, [PhoneItem('a.jpg')]);
      await tapText(tester, 'Keep');
      expect(transfer.deletedOriginals, isEmpty);
      expect(tile(0), findsOneWidget);
    });

    testWidgets('an original is kept when its copy reads back wrong', (
      tester,
    ) async {
      await openWith(tester, [PhoneItem('a.jpg'), PhoneItem('b.jpg')]);
      repo.damaged.add('item0');
      await tapText(tester, 'Delete originals');
      expect(transfer.deletedOriginals, ['b.jpg']);
      expect(find.textContaining("1 of 2 copies couldn't"), findsOneWidget);
    });

    testWidgets('one failure does not stop the rest or offer its original', (
      tester,
    ) async {
      await openWith(tester, [
        PhoneItem('a.jpg', readable: false),
        PhoneItem('b.jpg'),
      ]);
      expect(repo.importedNames, ['b.jpg']);
      expect(find.text("1 of 2 items couldn't be imported."), findsOneWidget);
      await tapText(tester, 'Delete original');
      expect(transfer.deletedOriginals, ['b.jpg']);
    });

    testWidgets('Stop ends it and keeps what was done', (tester) async {
      await pumpUnlocked(tester);
      await tapText(tester, 'Photos & videos');
      final gate = Completer<void>();
      transfer
        ..phone = [for (var i = 0; i < 3; i++) notInGallery('$i.jpg')]
        ..onImport = (i) async {
          if (i == 1) await gate.future;
        };
      await tester.tap(find.text('Import'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('2 of 3'), findsOneWidget);
      // Back does not dismiss it.
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('2 of 3'), findsOneWidget);

      await tester.tap(find.text('Stop'));
      gate.complete();
      await tester.pumpAndSettle();
      expect(repo.importedNames, ['0.jpg']);
      expect(find.text('1 item imported'), findsOneWidget);
    });

    testWidgets('a long one does not idle-lock, but leaving the app locks', (
      tester,
    ) async {
      await pumpUnlocked(tester);
      await tapText(tester, 'Photos & videos');
      final gate = Completer<void>();
      transfer
        ..phone = [PhoneItem('long.mp4', kind: ItemKind.video)]
        ..onImport = (_) => gate.future;
      await tester.tap(find.text('Import'));
      await tester.pump(const Duration(minutes: 5));
      expect(locked(), isFalse);

      [AppLifecycleState.inactive, AppLifecycleState.hidden]
          .forEach(tester.binding.handleAppLifecycleStateChanged);
      await tester.pump();
      expect(locked(), isTrue);
      gate.complete();
      [AppLifecycleState.inactive, AppLifecycleState.resumed]
          .forEach(tester.binding.handleAppLifecycleStateChanged);
      await tester.pumpAndSettle();
      expect(find.text('Vault locked'), findsOneWidget);
      expect(repo.importedNames, isEmpty);
      expect(find.textContaining('original'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('files go to the Files album', (tester) async {
      await pumpUnlocked(tester);
      await tapText(tester, 'Albums & files');
      await tapText(tester, 'Files');
      expect(find.text('No files yet'), findsOneWidget);
      transfer.phone = [notInGallery('lease.pdf', kind: ItemKind.file)];
      await tapText(tester, 'Import');
      expect(find.text('lease.pdf'), findsOneWidget);

      // It holds a picture, whatever its name says, and pictures are decoded in
      // real time.
      await tester.tap(find.text('lease.pdf'));
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(ZoomableImage), findsOneWidget);
      await tester.tap(find.byTooltip('Export'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Export'));
      await tester.pumpAndSettle();
      expect(transfer.exported, ['lease.pdf']);

      await back(tester);
      await back(tester);
      await back(tester);
      await tapText(tester, 'Photos & videos');
      expect(find.text('No photos or videos yet'), findsOneWidget);
    });
  });

  testWidgets('albums: create, move in, rename, import into, delete', (
    tester,
  ) async {
    await openWith(tester, [notInGallery('a.jpg'), notInGallery('b.jpg')]);
    await tester.longPress(tile(0));
    await tester.pumpAndSettle();
    await tapTip(tester, 'Move selected');
    await tapText(tester, 'New album');
    await tester.enterText(find.byKey(const Key('album-name')), 'Trip');
    await tapText(tester, 'Create');
    expect(find.text('1 photo moved'), findsOneWidget);
    expect(find.text('1 selected'), findsNothing);

    await back(tester);
    await tapText(tester, 'Albums & files');
    await tapText(tester, 'Trip');
    expect(tile(0), findsOneWidget);
    expect(tile(1), findsNothing);

    transfer.phone = [notInGallery('c.jpg')];
    await tapText(tester, 'Import');
    expect(tile(2), findsOneWidget);

    await tapTip(tester, 'Album options');
    await tapText(tester, 'Rename album');
    await tester.enterText(find.byKey(const Key('album-name')), 'Norway');
    await tapText(tester, 'Rename');
    expect(find.text('Norway'), findsOneWidget);

    // Moving the open item out of the album closes the viewer.
    await tester.tap(tile(2));
    await tester.pumpAndSettle();
    await tapTip(tester, 'Move to album');
    await tapText(tester, 'No album');
    expect(tile(0), findsOneWidget);
    expect(tile(2), findsNothing);

    await tapTip(tester, 'Album options');
    await tapText(tester, 'Delete album');
    await tester.tap(find.widgetWithText(TextButton, 'Delete album'));
    await tester.pumpAndSettle();
    expect(find.text('Norway'), findsNothing);
    expect(find.text('Files'), findsOneWidget);
    expect(await repo.list(), hasLength(3), reason: 'its items stay');
  });

  testWidgets('export warns first, and reports failures', (tester) async {
    await openWith(tester, [notInGallery('a.jpg'), notInGallery('b.jpg')]);
    transfer.unexportable.add('item1');
    await tester.longPress(tile(0));
    await tester.pumpAndSettle();
    await tester.tap(tile(1));
    await tester.pumpAndSettle();
    await tapTip(tester, 'Export selected');
    expect(find.textContaining('not encrypted'), findsOneWidget);
    await tapText(tester, 'Cancel');
    expect(transfer.exported, isEmpty);

    await tapTip(tester, 'Export selected');
    await tapText(tester, 'Export');
    expect(transfer.exported, ['a.jpg']);
    expect(find.text("1 of 2 photos couldn't be exported."), findsOneWidget);
    expect(await repo.list(), hasLength(2));
  });

  group('viewer', () {
    Finder open(String id) => find.byKey(ValueKey(id));

    testWidgets('swipes between items, but not while zoomed in', (
      tester,
    ) async {
      await openWith(tester, [notInGallery('a.jpg'), notInGallery('b.jpg')]);
      await tester.tap(tile(0));
      await tester.pumpAndSettle();
      expect(open('item0'), findsOneWidget);

      Future<void> doubleTap() async {
        final centre = tester.getCenter(find.byType(PageView));
        await tester.tapAt(centre);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tapAt(centre);
        await tester.pumpAndSettle();
      }

      await doubleTap();
      await tester.drag(find.byType(PageView), const Offset(-600, 0));
      await tester.pumpAndSettle();
      expect(open('item0'), findsOneWidget);

      await doubleTap();
      await tester.drag(find.byType(PageView), const Offset(-600, 0));
      await tester.pumpAndSettle();
      expect(open('item1'), findsOneWidget);
      expect(open('item0'), findsNothing);

      // Delete applies to the item on screen.
      await tapTip(tester, 'Delete photo');
      await tapText(tester, 'Delete');
      expect(tile(0), findsOneWidget);
      expect(tile(1), findsNothing);
    });

    testWidgets('pinching zooms instead of swiping', (tester) async {
      await openWith(tester, [notInGallery('a.jpg'), notInGallery('b.jpg')]);
      await tester.tap(tile(0));
      await tester.pumpAndSettle();
      final centre = tester.getCenter(find.byType(PageView));
      final left = await tester.startGesture(centre - const Offset(30, 0));
      final right = await tester.startGesture(centre + const Offset(30, 0));
      for (var i = 0; i < 10; i++) {
        await left.moveBy(const Offset(-15, 0));
        await right.moveBy(const Offset(15, 0));
        await tester.pump();
      }
      await left.up();
      await right.up();
      await tester.pumpAndSettle();
      expect(open('item0'), findsOneWidget);
      final viewer = tester.widget<InteractiveViewer>(
        find.byType(InteractiveViewer),
      );
      expect(
        viewer.transformationController!.value.getMaxScaleOnAxis(),
        greaterThan(1.5),
      );
    });

    testWidgets('plays a video without idle-locking, and closes it', (
      tester,
    ) async {
      await openWith(tester, [notInGallery('a.mp4', kind: ItemKind.video)]);
      await tester.tap(tile(0));
      await tester.pumpAndSettle();
      expect(player.opened, isEmpty, reason: 'only when asked');
      await tester.tap(find.byTooltip('Play video'));
      await tester.pump();
      await tester.pump();
      final video = player.opened.single;
      expect(video.playing, isTrue);
      video.at = const Duration(seconds: 65);
      await tester.pump(const Duration(minutes: 3));
      await tester.pump();
      expect(find.text('1:05 / 5:00'), findsOneWidget);
      expect(locked(), isFalse);

      // Playback doesn't pull the slider from under the user's finger.
      // (Once the import message below it is gone.)
      await tester.pump(const Duration(seconds: 1));
      final slider = find.byType(Slider);
      double shown() => tester.widget<Slider>(slider).value;
      final drag = await tester.startGesture(tester.getCenter(slider));
      await drag.moveBy(const Offset(40, 0));
      await tester.pump();
      await drag.moveBy(const Offset(40, 0));
      await tester.pump();
      final dropped = shown();
      expect(dropped, greaterThan(65000));
      await tester.pump(const Duration(seconds: 1));
      expect(shown(), dropped);
      await drag.up();
      await tester.pump();
      expect(video.at.inMilliseconds, dropped.round());

      // Once it ends, the idle lock runs again.
      video.ended.value = VideoEnd.completed;
      await tester.pumpAndSettle();
      expect(find.text('5:00 / 5:00'), findsOneWidget);
      await tester.pump(const Duration(minutes: 2));
      await tester.pumpAndSettle();
      expect(locked(), isTrue);
      expect(video.closed, isTrue);
    });

    testWidgets('says so when a video cannot be played', (tester) async {
      await openWith(tester, [notInGallery('a.mp4', kind: ItemKind.video)]);
      player.broken = true;
      await tester.tap(tile(0));
      await tester.pumpAndSettle();
      await tapTip(tester, 'Play video');
      expect(find.text("This video can't be played."), findsOneWidget);
    });
  });

  test('sizes are readable', () {
    expect(
      [0, 999, 1000, 9949, 12000, 999499, 1400000, 2500000000].map(formatSize),
      [
        '0 B',
        '999 B',
        '1.0 kB',
        '9.9 kB',
        '12 kB',
        '999 kB',
        '1.4 MB',
        '2.5 GB',
      ],
    );
  });

  /// Puts [count] photos in the vault, before Photos & videos is opened.
  Future<void> openWithPhotos(WidgetTester tester, int count) async {
    await pumpUnlocked(tester);
    for (var i = 0; i < count; i++) {
      await repo.importBytes(
        tinyPng,
        ImportOptions(name: '$i.png', kind: ItemKind.photo, createdAt: 0),
      );
    }
    // The home screen has counted them already.
    container.invalidate(vaultItemsProvider);
    await tapText(tester, 'Photos & videos');
  }

  Future<int> stored() async => (await repo.list()).length;

  testWidgets('a full free vault offers Pro before the picker', (
    tester,
  ) async {
    await openWithPhotos(tester, 75);
    transfer.phone = [PhoneItem('one.jpg')];
    await tapText(tester, 'Import');
    expect(find.text('Your vault is full'), findsOneWidget);
    expect(transfer.suspendedWhileAway, isEmpty, reason: 'no picker opened');
    await back(tester);
    expect(await stored(), 75);

    // Documents have a limit of their own.
    repo.addDocument('scan');
    await tapText(tester, 'Import');
    await tapText(tester, r'Unlock Pro for $39.99');
    expect(find.text('1 item imported'), findsOneWidget);
  });

  testWidgets('over the limit, photos can still be viewed and exported', (
    tester,
  ) async {
    // As after a restore, or when a subscription ends.
    await openWithPhotos(tester, 78);
    transfer.phone = [PhoneItem('one.jpg')];
    await tapText(tester, 'Import');
    expect(find.textContaining('fewer than 75'), findsOneWidget);
    await back(tester);

    // The oldest is at the end.
    await tester.scrollUntilVisible(tile(0), 100);
    await tester.pumpAndSettle();
    await tester.tap(tile(0));
    await tester.pumpAndSettle();
    expect(find.byType(ViewerScreen), findsOneWidget);
    await back(tester);
    await tester.longPress(tile(0));
    await tester.pumpAndSettle();
    await tapTip(tester, 'Export selected');
    await tapText(tester, 'Export');
    expect(transfer.exported, hasLength(1));
    expect(find.byType(PaywallScreen), findsNothing);
    expect(await stored(), 78);
  });

  testWidgets('if only some fit, the user decides', (tester) async {
    await openWithPhotos(tester, 73);
    transfer.phone = [
      for (final name in ['a', 'b', 'c']) PhoneItem('$name.jpg'),
    ];
    await tapText(tester, 'Import');
    expect(find.text('Only 2 of 3 fit'), findsOneWidget);
    await tapText(tester, 'Cancel');
    expect(await stored(), 73);

    await tapText(tester, 'Import');
    await tapText(tester, 'Import the first 2');
    expect(find.text('2 items imported'), findsOneWidget);
    expect(await stored(), 75);
  });

  testWidgets('with Pro, all of them fit', (tester) async {
    await openWithPhotos(tester, 74);
    transfer.phone = [PhoneItem('a.jpg'), PhoneItem('b.jpg')];
    await tapText(tester, 'Import');
    await tapText(tester, 'See Pro');
    await tapText(tester, r'Unlock Pro for $39.99');
    expect(find.text('2 items imported'), findsOneWidget);
    expect(await stored(), 76);
  });
}
