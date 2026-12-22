import 'dart:async';

import 'package:vault/src/features/backup/backup_service.dart';

/// Plays Google Drive and Android's scheduler.
class FakeBackupService extends BackupService {
  bool available = true;

  /// The user's answer to Google's question.
  bool agrees = true;
  BackupFailure? signInFailure;
  final List<bool> signIns = [];

  /// Whether auto-lock was suspended while Google's screen was open.
  bool Function()? autoLockSuspended;
  final List<bool> suspendedWhileAway = [];

  /// Each call to [schedule], with its `now`.
  final List<bool> schedules = [];

  final progress = StreamController<double?>.broadcast();

  /// Thrown by the next calls of [fetchBackups] and [downloadBackup].
  final List<BackupFailure> failures = [];
  int damaged = 0;

  /// Completes the download; lets tests see it running.
  Completer<void>? downloadGate;
  int downloads = 0;
  int cancels = 0;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<bool> signIn({bool chooseAccount = false}) async {
    signIns.add(chooseAccount);
    suspendedWhileAway.add(autoLockSuspended?.call() ?? false);
    if (signInFailure case final failure?) throw BackupException(failure);
    return agrees;
  }

  @override
  Future<void> schedule({bool now = false}) async => schedules.add(now);

  @override
  Stream<double?> get uploads => progress.stream;

  void _maybeFail() {
    if (failures.isNotEmpty) throw BackupException(failures.removeAt(0));
  }

  @override
  Future<void> fetchBackups() async => _maybeFail();

  @override
  Future<int> downloadBackup({
    required void Function(double) onProgress,
  }) async {
    downloads++;
    onProgress(0.5);
    await downloadGate?.future;
    _maybeFail();
    onProgress(1);
    return damaged;
  }

  @override
  Future<void> cancelRestore() async {
    cancels++;
    final gate = downloadGate;
    if (gate != null && !gate.isCompleted) {
      failures.insert(0, BackupFailure.stopped);
      gate.complete();
    }
  }
}
