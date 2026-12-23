import 'package:vault/src/features/reminders/reminder_service.dart';
import 'package:vault/src/rust/api/expiry.dart';

/// Plays `Expiry.kt`, up to what it was asked to plan.
class FakeReminderService extends ReminderService {
  /// Null on a phone that can't have reminders.
  bool? allowed = false;

  /// The user's answer to Android's question.
  bool agrees = true;
  int requests = 0;
  int openedSettings = 0;

  /// What is planned; null if nothing.
  ({List<int> daysBefore, ExpiryWidget widget, List<Expiring> documents})? plan;
  int clears = 0;

  /// Whether auto-lock was suspended while Android asked.
  bool Function()? autoLockSuspended;
  bool? suspendedWhileAsking;

  @override
  Future<bool?> isAllowed() async => allowed;

  @override
  Future<bool> request() async {
    requests++;
    suspendedWhileAsking = autoLockSuspended?.call();
    allowed = (allowed ?? false) || agrees;
    return allowed!;
  }

  @override
  Future<void> openSettings() async => openedSettings++;

  @override
  Future<void> update(
    ExpirySettings settings,
    List<Expiring> documents,
  ) async =>
      plan = (
        daysBefore: settings.remind ? [...settings.daysBefore] : [],
        widget: settings.widget,
        documents: documents,
      );

  @override
  Future<void> clear() async {
    clears++;
    plan = null;
  }
}
