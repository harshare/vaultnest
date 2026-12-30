import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/camera/camera_screen.dart';
import 'package:vault/src/features/camera/vault_camera.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/home/home_screen.dart';
import 'package:vault/src/features/media/viewer_screen.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/features/unlock/unlock_screen.dart';
import 'package:vault/src/vault/vault_providers.dart';

import '../../fake_biometrics.dart';
import '../../fake_camera.dart';
import '../../fake_media.dart';
import '../../fake_vault_repository.dart';

void main() {
  late FakeVaultRepository repo;
  late FakeVaultCamera camera;
  late ProviderContainer container;

  Future<void> tapTip(WidgetTester tester, String tooltip) async {
    await tester.tap(find.byTooltip(tooltip));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  /// Unlocks. [prepare] runs before the camera is opened.
  Future<void> openCamera(
    WidgetTester tester, {
    void Function()? prepare,
  }) async {
    repo = FakeVaultRepository(thumbnail: tinyPng);
    camera = FakeVaultCamera(repo);
    prepare?.call();
    container = ProviderContainer(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repo),
        proStoreProvider.overrideWithValue(DemoStore.pro()),
        vaultCameraProvider.overrideWithValue(camera),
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
    await tapText(tester, 'Unlock');
    await tapText(tester, 'Camera');
  }

  Future<void> setState(
    WidgetTester tester,
    List<AppLifecycleState> states,
  ) async {
    for (final state in states) {
      tester.binding.handleAppLifecycleStateChanged(state);
      await tester.pump();
    }
  }

  testWidgets('a photo goes into the vault and can be looked at', (
    tester,
  ) async {
    await openCamera(tester);
    expect(camera.asked, [CameraPermission.camera]);
    expect(camera.opened!.keepLocation, isFalse);
    await tapTip(tester, 'Flash: off');
    await tapTip(tester, 'Take photo');
    expect(repo.importedNames, ['IMG.jpg']);
    expect(camera.flashes, [Flash.auto]);

    await tester.tap(find.byKey(const Key('last-capture')));
    await tester.pumpAndSettle();
    expect(find.byType(ViewerScreen), findsOneWidget);
    expect(camera.opened, isNull, reason: 'the camera is off again');
  });

  testWidgets('a video is saved when stopped, and back only stops it', (
    tester,
  ) async {
    await openCamera(tester);
    await tapText(tester, 'Video');
    expect(camera.asked, contains(CameraPermission.microphone));
    expect(camera.opened!.video, isTrue);
    await tapTip(tester, 'Start recording');
    expect(find.textContaining('●'), findsOneWidget);
    // Nobody touches the screen while recording.
    await tester.pump(const Duration(minutes: 2));
    expect(repo.isUnlocked, isTrue);
    await tapTip(tester, 'Stop recording');
    expect(repo.importedNames, ['VID.mp4']);

    await tapTip(tester, 'Start recording');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(repo.importedNames, ['VID.mp4', 'VID.mp4']);
    expect(find.byType(CameraScreen), findsOneWidget);
  });

  testWidgets('there is a labelled way back before and after a capture', (
    tester,
  ) async {
    await openCamera(tester);
    expect(find.text('Done'), findsNothing, reason: 'nothing captured yet');
    await tapText(tester, 'Vault');
    expect(find.byType(CameraScreen), findsNothing);
    expect(find.byType(HomeScreen), findsOneWidget);

    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    for (final size in const [Size(360, 640), Size(640, 360)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      for (final video in [false, true]) {
        await tapText(tester, 'Camera');
        if (video) {
          await tapText(tester, 'Video');
          await tapTip(tester, 'Start recording');
          expect(find.text('Done'), findsNothing);
          await tapTip(tester, 'Stop recording');
        } else {
          await tapTip(tester, 'Take photo');
        }
        await tapText(tester, 'Done');
        expect(find.byType(CameraScreen), findsNothing);
        expect(find.byType(HomeScreen), findsOneWidget);
        expect(camera.opened, isNull, reason: 'the camera is off again');
      }
    }
    expect(repo.importedNames, ['IMG.jpg', 'VID.mp4', 'IMG.jpg', 'VID.mp4']);
  });

  testWidgets('a refused microphone still allows video', (tester) async {
    await openCamera(
      tester,
      prepare: () => camera.refused.add(CameraPermission.microphone),
    );
    await tapText(tester, 'Video');
    expect(camera.opened!.video, isTrue);
  });

  testWidgets('leaving the app saves the recording, then locks', (
    tester,
  ) async {
    await openCamera(tester);
    await tapText(tester, 'Video');
    await tapTip(tester, 'Start recording');
    await setState(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]);
    expect(repo.importedNames, ['VID.mp4']);
    expect(repo.isUnlocked, isFalse);
    await setState(tester, [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    await tester.pumpAndSettle();
    expect(find.byType(CameraScreen), findsNothing);
    expect(camera.opened, isNull);
  });

  testWidgets('coming back shows only the unlock screen, from the first frame',
      (
    tester,
  ) async {
    await openCamera(tester);
    await setState(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    expect(find.byType(UnlockScreen), findsOneWidget);
    expect(find.byType(CameraScreen, skipOffstage: false), findsNothing);
    expect(camera.opened, isNull);
  });

  testWidgets('opening it takes no snapshot of a page', (tester) async {
    await openCamera(tester);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Camera'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // In the middle of the transition: both pages are there.
    expect(find.byType(CameraScreen), findsOneWidget);
    expect(find.byType(HomeScreen), findsOneWidget);
    final snapshots = tester.widgetList<SnapshotWidget>(
      find.byType(SnapshotWidget, skipOffstage: false),
    );
    expect(snapshots.where((s) => s.controller.allowSnapshotting), isEmpty);
    await tester.pumpAndSettle();
  });

  testWidgets('location is kept only after turning it on', (tester) async {
    await openCamera(tester);
    camera.refused.add(CameraPermission.location);
    await tapTip(tester, 'Location: left out');
    expect(repo.keepsLocation, isFalse, reason: 'permission refused');

    camera.refused.clear();
    await tapTip(tester, 'Location: left out');
    expect(repo.keepsLocation, isTrue);
    expect(camera.opened!.keepLocation, isTrue);

    await tapTip(tester, 'Location: kept');
    expect(repo.keepsLocation, isFalse);
    expect(camera.opened!.keepLocation, isFalse);
  });

  testWidgets('the location setting is remembered', (tester) async {
    await openCamera(tester, prepare: () => repo.keepsLocation = true);
    expect(camera.opened!.keepLocation, isTrue);
  });

  testWidgets('switches cameras', (tester) async {
    await openCamera(tester);
    await tapTip(tester, 'Switch camera');
    expect(camera.opened!.front, isTrue);
  });

  testWidgets('the controls are below the picture, or beside it in landscape', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(360, 640);
    await openCamera(tester);
    await tapText(tester, 'Video');
    final button = find.byTooltip('Start recording');
    expect(
      tester.getRect(button).top,
      greaterThan(tester.getRect(find.byType(Texture)).bottom),
    );

    // A small phone, with a camera cutout and the system bars.
    camera.quarterTurns = 0;
    tester.view
      ..physicalSize = const Size(640, 360)
      ..padding = const FakeViewPadding(left: 32, top: 24, right: 32);
    await tester.pumpAndSettle();
    await tapText(tester, 'Photo');
    await tapText(tester, 'Video');
    final picture = tester.getRect(find.byType(Texture));
    expect(tester.getRect(button).left, greaterThan(picture.right));
    expect(picture.width, greaterThan(640 / 2));

    final before = tester.getCenter(button);
    await tapTip(tester, 'Start recording');
    expect(tester.getCenter(find.byTooltip('Stop recording')), before);
    await tapTip(tester, 'Stop recording');
    expect(repo.importedNames, ['VID.mp4']);
  });

  testWidgets('captures into the album it was opened from', (tester) async {
    await openCamera(tester);
    final album = await repo.createAlbum('Trip');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tapText(tester, 'Albums & files');
    await tapText(tester, 'Trip');
    await tapTip(tester, 'Camera');
    await tapTip(tester, 'Take photo');
    expect((await repo.list(albumId: album)).single.name, 'IMG.jpg');
  });

  testWidgets('says what to do without permission', (tester) async {
    await openCamera(
      tester,
      prepare: () => camera.refused.add(CameraPermission.camera),
    );
    expect(
      find.textContaining('Vaultberry needs your permission'),
      findsOneWidget,
    );
    expect(camera.opened, isNull);
    await tapText(tester, 'Open settings');
    expect(camera.openedSettings, isTrue);
    camera.refused.clear();
    await tapText(tester, 'Try again');
    expect(camera.opened, isNotNull);
  });

  testWidgets('a failure is shown and nothing is saved', (tester) async {
    await openCamera(tester);
    camera.failure = CameraFailure.failed;
    await tapTip(tester, 'Take photo');
    expect(find.textContaining('Nothing was saved'), findsOneWidget);
    expect(repo.importedNames, isEmpty);

    camera.onFailed!();
    await tester.pump();
    expect(find.textContaining("isn't available"), findsOneWidget);
  });

  group('PlatformVaultCamera', () {
    const channel = MethodChannel('vaultberry/camera');
    late PlatformVaultCamera platform;
    late Object? Function(MethodCall) answer;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      final messenger = TestDefaultBinaryMessengerBinding
          .instance.defaultBinaryMessenger
        ..setMockMethodCallHandler(channel, (call) async => answer(call));
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      platform = PlatformVaultCamera();
    });

    test('works out the shape of the picture', () async {
      final views = <CameraView>[];
      answer = (call) => {
            'texture': 7,
            'width': 1600,
            'height': 1200,
            'swapped': true,
            'quarterTurns': 1,
            'mirror': true,
            'canSwitch': true,
          };
      final canSwitch = await platform.open(
        front: false,
        video: false,
        keepLocation: false,
        onView: views.add,
        onFailed: () {},
      );
      expect(canSwitch, isTrue);
      expect(views.single.textureId, 7);
      expect(views.single.aspectRatio, 0.75);
      expect(views.single.mirror, isTrue);
    });

    test('turns error codes into reasons', () async {
      for (final (code, reason) in [
        ('locked', CameraFailure.locked),
        ('denied', CameraFailure.denied),
        ('anything', CameraFailure.failed),
      ]) {
        answer = (call) => throw PlatformException(code: code);
        await expectLater(
          platform.takePhoto(Flash.off),
          throwsA(
            isA<CameraException>().having((e) => e.reason, 'reason', reason),
          ),
        );
      }
    });
  });

  // The real check runs on a device (integration_test/camera_test.dart). This
  // one runs in CI, and fails if someone adds another way out.
  test('the camera code has no way to write a file or a gallery entry', () {
    const dir = 'android/app/src/main/kotlin/com/example/vault';
    for (final name in ['VaultCamera', 'VaultMuxer', 'Previews']) {
      final code = File('$dir/$name.kt').readAsStringSync();
      for (final way in [
        'MediaStoreOutputOptions',
        'OutputFileOptions',
        'FileOutputStream',
        'createTempFile',
        'openOutputStream',
        'openFileDescriptor',
        'contentResolver.insert',
        'cacheDir',
      ]) {
        expect(code, isNot(contains(way)), reason: '$name.kt');
      }
    }
  });
}
