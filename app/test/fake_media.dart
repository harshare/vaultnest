import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/media/vault_player.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_repository.dart';

import 'fake_vault_repository.dart';

/// A valid 1x1 PNG, so `Image.memory` can decode it in tests.
final Uint8List tinyPng = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00,
  0x0C, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x70, 0x68, 0x38, 0x00,
  0x00, 0x02, 0x84, 0x01, 0x81, 0x26, 0x97, 0xA7, 0x2B, 0x00, 0x00, 0x00,
  0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

/// An item on the pretend phone.
class PhoneItem {
  PhoneItem(
    this.name, {
    this.kind = ItemKind.photo,
    this.inGallery = true,
    this.readable = true,
  });

  final String name;
  final ItemKind kind;
  final bool inGallery;
  final bool readable;
}

/// A [MediaTransfer] that imports [phone] items into [repository].
class FakeMediaTransfer implements MediaTransfer {
  FakeMediaTransfer(this.repository);

  final VaultRepository repository;

  /// Makes [importPdf] fail.
  TransferFailure? pdfFailure;

  /// What the user picks next; empty means they cancel.
  List<PhoneItem> phone = [];
  List<PhoneItem> _picked = [];

  /// Whether auto-lock was suspended while a system screen was open.
  bool Function()? autoLockSuspended;
  final List<bool> suspendedWhileAway = [];

  /// Keeps the picker open until it completes.
  Completer<void>? pickerGate;

  /// Keeps Android's delete question open until it completes.
  Completer<void>? deleteGate;

  /// Runs before each import; lets tests see it running.
  Future<void> Function(int index)? onImport;

  /// The answer to Android's own delete question.
  bool agreesToDelete = true;
  final List<String> deletedOriginals = [];
  final List<String> exported = [];
  final Set<String> unexportable = {};
  bool _cancelled = false;

  void _away() => suspendedWhileAway.add(autoLockSuspended?.call() ?? false);

  @override
  Future<int> pick(PickKind kind) async {
    _away();
    await pickerGate?.future;
    _picked = phone;
    return _picked.length;
  }

  @override
  Future<ImportedItem> import(
    int index, {
    required void Function(double) onProgress,
    String? albumId,
  }) async {
    _cancelled = false;
    onProgress(0.5);
    await onImport?.call(index);
    if (_cancelled) throw const TransferException(TransferFailure.cancelled);
    if (!repository.isUnlocked) {
      throw const TransferException(TransferFailure.locked);
    }
    final item = _picked[index];
    if (!item.readable) {
      throw const TransferException(TransferFailure.unreadable);
    }
    final stored = await repository.importBytes(
      Uint8List.fromList(tinyPng),
      ImportOptions(
        name: item.name,
        kind: item.kind,
        createdAt: 0,
        albumId: albumId,
      ),
    );
    return ImportedItem(id: stored.id, canDeleteOriginal: item.inGallery);
  }

  @override
  Future<ScannedPhoto> scan(int index) async {
    final item = _picked[index];
    if (!item.readable) {
      throw const TransferException(TransferFailure.unreadable);
    }
    return ScannedPhoto(
      page: (repository as FakeVaultRepository).addScanPage(),
      canDeleteOriginal: item.inGallery,
    );
  }

  @override
  Future<ImportedItem> importPdf({
    required void Function(double) onProgress,
  }) async {
    onProgress(0.5);
    if (pdfFailure case final failure?) throw TransferException(failure);
    final item = (repository as FakeVaultRepository)
        .addDocument(_picked.single.name, pages: 2);
    return ImportedItem(id: item.id, canDeleteOriginal: false);
  }

  @override
  Future<void> cancelImport() async => _cancelled = true;

  @override
  Future<bool> deleteOriginals(List<int> indexes) async {
    _away();
    await deleteGate?.future;
    if (agreesToDelete) {
      deletedOriginals.addAll([for (final i in indexes) _picked[i].name]);
    }
    return agreesToDelete;
  }

  @override
  Future<void> release() async => _picked = [];

  @override
  Future<bool> prepareExport() async => true;

  @override
  Future<void> export(VaultItem item) async {
    if (unexportable.contains(item.id)) {
      throw const TransferException(TransferFailure.failed);
    }
    exported.add(item.name);
  }
}

/// Opens every video as a [FakeVideo], or fails if [broken].
class FakeVaultPlayer implements VaultPlayer {
  bool broken = false;
  final List<FakeVideo> opened = [];

  /// Holds up opening until it completes.
  Completer<void>? gate;

  @override
  Future<OpenVideo> open(VaultItem video) async {
    if (broken) throw const VideoException();
    await gate?.future;
    final open = FakeVideo();
    opened.add(open);
    return open;
  }
}

class FakeVideo implements OpenVideo {
  bool playing = false;
  bool closed = false;
  Duration at = Duration.zero;

  @override
  int get textureId => 1;
  @override
  double get aspectRatio => 16 / 9;
  @override
  int get quarterTurns => 0;
  @override
  Duration get duration => const Duration(minutes: 5);
  @override
  final ValueNotifier<VideoEnd?> ended = ValueNotifier(null);

  @override
  Future<void> play() async => playing = true;
  @override
  Future<void> pause() async => playing = false;
  @override
  Future<void> seek(Duration position) async => at = position;
  @override
  Future<Duration> position() async => at;
  @override
  Future<void> close() async => closed = true;
}
