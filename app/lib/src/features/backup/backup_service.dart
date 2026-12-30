import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/on_iphone.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Why talking to the backup storage failed.
enum BackupFailure {
  /// No connection, or a temporary failure.
  unavailable,

  /// The app went to the background, or the user stopped it.
  stopped,

  /// The user has to sign in or give permission again.
  signIn,

  /// The Google account holds no backup.
  notFound,

  /// Anything else.
  failed,
}

/// Thrown by [BackupService].
class BackupException implements Exception {
  const BackupException(this.reason);

  final BackupFailure reason;

  @override
  String toString() => 'BackupException(${reason.name})';
}

/// The platform's side of encrypted backup: signing in, scheduling uploads
/// and the downloads of a restore. It only moves ciphertext. What goes into a
/// backup, and all secrets, are between `VaultRepository` and Rust.
///
/// Methods throw [BackupException].
abstract class BackupService {
  /// Whether this phone can back up.
  Future<bool> isAvailable();

  /// Asks for permission to store backups in the user's Google Drive, unless
  /// it was given before. Returns false if the user declined.
  ///
  /// Opens a system screen: call it in `VaultController.whileAway`.
  Future<bool> signIn({bool chooseAccount = false});

  /// Matches the background uploads to the vaults' settings, and starts one
  /// if something is waiting, or if [now].
  Future<void> schedule({bool now = false});

  /// How far a running upload is, from 0 to 1, then null once it ends.
  Stream<double?> get uploads;

  /// Downloads what is needed to try a PIN or recovery phrase.
  Future<void> fetchBackups();

  /// Downloads the backup opened with `VaultRepository.openBackup` and
  /// verifies every file. Returns how many items are damaged.
  Future<int> downloadBackup({required void Function(double) onProgress});

  /// Makes a running [fetchBackups] or [downloadBackup] stop.
  Future<void> cancelRestore();

  /// [schedule] when nobody is waiting for the result.
  Future<void> scheduleQuietly() async {
    try {
      await schedule();
    } on BackupException {
      // The daily run catches up.
    }
  }
}

/// [BackupService] on `Backup.kt`, or `Backup.swift` on iOS.
class PlatformBackupService extends BackupService {
  PlatformBackupService() {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'backupProgress':
          _uploads.add((call.arguments as num).toDouble());
        case 'backupFinished':
          _uploads.add(null);
        case 'restoreProgress':
          _onRestoreProgress?.call((call.arguments as num).toDouble());
      }
    });
  }

  static const _channel = MethodChannel('vaultberry/backup');

  final _uploads = StreamController<double?>.broadcast();
  void Function(double)? _onRestoreProgress;

  @override
  Stream<double?> get uploads => _uploads.stream;

  @override
  Future<bool> isAvailable() async {
    try {
      return await _channel.invokeMethod<bool>('isAvailable') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> signIn({bool chooseAccount = false}) async =>
      await _invoke<bool>('signIn', chooseAccount) ?? false;

  @override
  Future<void> schedule({bool now = false}) => _invoke<void>('schedule', now);

  @override
  Future<void> fetchBackups() => _invoke<void>('fetchBackups');

  @override
  Future<int> downloadBackup({
    required void Function(double) onProgress,
  }) async {
    _onRestoreProgress = onProgress;
    try {
      return await _invoke<int>('downloadBackup') ?? 0;
    } finally {
      _onRestoreProgress = null;
    }
  }

  @override
  Future<void> cancelRestore() => _invoke<void>('cancelRestore');

  static Future<T?> _invoke<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      throw const BackupException(BackupFailure.failed);
    } on PlatformException catch (e) {
      throw BackupException(
        BackupFailure.values.asNameMap()[e.code] ?? BackupFailure.failed,
      );
    }
  }
}

/// Tests override it with a fake.
final backupServiceProvider = Provider<BackupService>(
  (ref) => PlatformBackupService(),
);

/// Whether this phone can back up. While false, screens say so rather than
/// offer a switch that does nothing.
final FutureProvider<bool> backupAvailableProvider = FutureProvider<bool>(
  (ref) => ref.watch(backupServiceProvider).isAvailable(),
);

/// The open vault's backup; null if it is off or the vault is locked.
/// Invalidate after changing it.
final FutureProvider<BackupStatus?> backupStatusProvider =
    FutureProvider.autoDispose<BackupStatus?>((ref) async {
  if (ref.watch(vaultControllerProvider) is! VaultUnlocked) return null;
  final subscription = ref.watch(backupServiceProvider).uploads.listen((at) {
    if (at == null) ref.invalidateSelf();
  });
  ref.onDispose(subscription.cancel);
  return await ref.watch(vaultRepositoryProvider).backupStatus();
});

/// How far a running upload is; null if none runs.
final StreamProvider<double?> backupUploadProvider =
    StreamProvider.autoDispose<double?>(
  (ref) => ref.watch(backupServiceProvider).uploads,
);

/// Shown where backup is offered.
const kBackupExplanation =
    'Keeps an encrypted copy in your own Google Drive, in case you lose this '
    'phone. Everything is encrypted here first, so Google cannot read it. To '
    'restore it you need your 24 recovery words.';

/// Shown instead of [kBackupExplanation] where there is no backup. On iPhone
/// that is a build without the app's id at Google.
String get backupUnavailable => onIPhone
    ? "Backup isn't available on iPhone yet."
    : "Backup needs Google Play services, which this phone doesn't have.";

/// Shown when [turnOnBackup] throws.
const kBackupNotTurnedOn =
    "Backup couldn't be turned on. Check your connection and try again.";

/// Shown when Google's screen closed without permission: the user declined,
/// or the phone is offline. Google doesn't say which.
const kBackupStillOff =
    "Backup is still off, because Google Drive wasn't allowed. If you didn't "
    'cancel, check your connection and try again.';

/// Asks for permission and turns backup on for the open vault. Returns false
/// if permission wasn't given. Throws [BackupException] or `VaultException`.
Future<bool> turnOnBackup(WidgetRef ref) async {
  final container = ProviderScope.containerOf(ref.context, listen: false);
  final service = container.read(backupServiceProvider);
  final allowed = await container
      .read(vaultControllerProvider.notifier)
      .whileAway(service.signIn);
  if (!allowed) return false;
  try {
    await container.read(vaultRepositoryProvider).enableBackup(wifiOnly: true);
  } finally {
    container.invalidate(backupStatusProvider);
  }
  await service.schedule(now: true);
  return true;
}
