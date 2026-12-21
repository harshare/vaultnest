import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Encrypted backup. A stub: nothing is backed up yet. The product plan's
/// Prompt 9 replaces it with the real service.
class BackupService {
  const BackupService();

  /// Whether this build can back up. While false, screens must say so
  /// rather than offer a switch that does nothing.
  bool get isAvailable => false;

  /// Turns encrypted backup on for the open vault.
  Future<void> turnOn() => throw UnsupportedError('Backup is not built yet');
}

final backupServiceProvider = Provider<BackupService>(
  (ref) => const BackupService(),
);
