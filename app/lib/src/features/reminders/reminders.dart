import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/features/decoy/decoy_screen.dart';
import 'package:vault/src/features/reminders/reminder_service.dart';
import 'package:vault/src/rust/api/expiry.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';
import 'package:vault/src/vault/vault_state.dart';

/// How far ahead "Expiring soon" and the widget look. As `SOON_DAYS` in
/// `ExpiryPlan.kt`.
const kSoonDays = 90;

/// How long "Expiring soon" keeps a document that has expired.
const kExpiredDays = 30;

const int _secondsPerDay = 24 * 60 * 60;

/// The time. Tests override it.
final clockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// What the open vault may show while it is locked; null while there is none.
/// Invalidate after changing it.
final FutureProvider<ExpirySettings?> expirySettingsProvider =
    FutureProvider.autoDispose<ExpirySettings?>(
  (ref) async {
    if (ref.watch(vaultControllerProvider) is! VaultUnlocked) return null;
    return await ref.watch(vaultRepositoryProvider).expirySettings();
  },
  retry: (retryCount, error) => null,
);

/// [ReminderService.isAllowed]. The user can only change it outside the app,
/// which locks the vault.
final FutureProvider<bool?> remindersAllowedProvider =
    FutureProvider.autoDispose<bool?>((ref) async {
  ref.watch(vaultControllerProvider);
  return await ref.watch(reminderServiceProvider).isAllowed();
});

/// Hands the open vault's dates to the phone, whenever a vault is opened and
/// when its documents or settings change. That also covers a restore.
///
/// A vault with a decoy never touches what is planned: it can't have
/// reminders itself, and those that are planned may be the decoy's.
final FutureProvider<void> reminderSyncProvider =
    FutureProvider.autoDispose<void>((ref) async {
  if (ref.watch(vaultControllerProvider) is! VaultUnlocked) return;
  final service = ref.watch(reminderServiceProvider);
  try {
    final settings = await ref.watch(expirySettingsProvider.future);
    if (!ref.mounted || settings == null) return;
    final hasDecoy = await ref.watch(hasDecoyProvider.future);
    if (!ref.mounted || hasDecoy) return;
    if (!settings.remind && settings.widget == ExpiryWidget.off) {
      await service.clear();
      return;
    }
    final items = await ref.watch(vaultItemsProvider.future);
    if (!ref.mounted) return;
    final now = ref.read(clockProvider)();
    final names = settings.widget == ExpiryWidget.names;
    await service.update(settings, [
      for (final item in items)
        if (daysLeft(item, now) case final left? when left >= 0)
          (day: _expiryDay(item)!, name: names ? item.name : null),
    ]);
  } on VaultException {
    // Locked meanwhile. The next unlock does it.
  }
});

int? _expiryDay(VaultItem item) => switch (item.document?.expiryDate) {
      null => null,
      final seconds => (seconds / _secondsPerDay).floor(),
    };

/// Days from today until [item] expires: 0 today, negative once it has. Null
/// if it doesn't expire.
int? daysLeft(VaultItem item, DateTime now) => switch (_expiryDay(item)) {
      null => null,
      final day => day -
          DateTime.utc(now.year, now.month, now.day).millisecondsSinceEpoch ~/
              (_secondsPerDay * 1000),
    };

/// Those of [documents] that expire soon or just did, the most urgent first.
List<VaultItem> expiringSoon(List<VaultItem> documents, DateTime now) => [
      for (final item in documents)
        if (daysLeft(item, now) case final left?
            when left >= -kExpiredDays && left <= kSoonDays)
          item,
    ]..sort((a, b) => daysLeft(a, now)!.compareTo(daysLeft(b, now)!));

/// "Expires in 12 days", for lists.
String expiryText(int daysLeft) => switch (daysLeft) {
      0 => 'Expires today',
      1 => 'Expires tomorrow',
      -1 => 'Expired yesterday',
      > 1 => 'Expires in $daysLeft days',
      _ => 'Expired ${-daysLeft} days ago',
    };
