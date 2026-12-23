import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' show VoidCallback;

import 'package:vault/src/features/camera/vault_camera.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_repository.dart';

import 'fake_media.dart';
import 'fake_vault_repository.dart';

/// A [VaultCamera] that saves a tiny picture into [repository].
class FakeVaultCamera implements VaultCamera {
  FakeVaultCamera(this.repository);

  final VaultRepository repository;

  /// Permissions the user refuses.
  final Set<CameraPermission> refused = {};
  final List<CameraPermission> asked = [];
  bool openedSettings = false;

  /// Makes [open] and captures fail.
  CameraFailure? failure;

  /// How it was last opened; null while closed.
  ({bool front, bool video, bool keepLocation, String? albumId})? opened;
  VoidCallback? onFailed;

  /// How far the 4:3 picture is turned: 1 in portrait, 0 in landscape.
  int quarterTurns = 1;
  final List<Flash> flashes = [];
  Completer<void>? _stop;

  bool get recording => _stop != null;

  @override
  Future<bool> request(CameraPermission permission) async {
    asked.add(permission);
    return !refused.contains(permission);
  }

  @override
  Future<void> openSettings() async => openedSettings = true;

  @override
  Future<bool> open({
    required bool front,
    required bool video,
    required bool keepLocation,
    required void Function(CameraView) onView,
    required VoidCallback onFailed,
    String? albumId,
  }) async {
    if (failure case final failure?) throw CameraException(failure);
    opened = (
      front: front,
      video: video,
      keepLocation: keepLocation,
      albumId: albumId,
    );
    this.onFailed = onFailed;
    onView(
      CameraView(
        textureId: 1,
        aspectRatio: 4 / 3,
        quarterTurns: quarterTurns,
      ),
    );
    return true;
  }

  @override
  Future<void> close() async => opened = null;

  @override
  Future<String> takePhoto(Flash flash) {
    flashes.add(flash);
    return _save('IMG.jpg', ItemKind.photo);
  }

  @override
  Future<int> scanPage(Flash flash) async {
    if (failure case final failure?) throw CameraException(failure);
    flashes.add(flash);
    return (repository as FakeVaultRepository).addScanPage();
  }

  @override
  Future<String> record({required VoidCallback onStarted}) async {
    final stop = _stop = Completer<void>();
    onStarted();
    await stop.future;
    _stop = null;
    return await _save('VID.mp4', ItemKind.video);
  }

  @override
  Future<void> stopRecording() async => _stop?.complete();

  Future<String> _save(String name, ItemKind kind) async {
    if (failure case final failure?) throw CameraException(failure);
    try {
      final item = await repository.importBytes(
        Uint8List.fromList(tinyPng),
        ImportOptions(
          name: name,
          kind: kind,
          createdAt: 0,
          albumId: opened?.albumId,
        ),
      );
      return item.id;
    } on VaultException {
      throw const CameraException(CameraFailure.locked);
    }
  }
}
