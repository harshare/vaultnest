import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/rust/api/expiry.dart';

/// A document that expires on `day`, counted from 1970-01-01. `name` is only
/// given if the user wants names on the widget.
typedef Expiring = ({int day, String? name});

/// Reminders and the home screen widget (`Expiry.kt`; on iOS only reminders,
/// `Reminders.swift`). They work while the vault is locked, so they get what
/// they need while it is open.
class ReminderService {
  static const _channel = MethodChannel('vaultberry/reminders');

  /// Whether the app may show notifications, or null if this phone can't have
  /// reminders.
  Future<bool?> isAllowed() async {
    try {
      return await _channel.invokeMethod<bool>('isAllowed');
    } on MissingPluginException {
      return null; // tests
    } on PlatformException {
      return null;
    }
  }

  /// Asks the user to allow notifications, unless they did before. The
  /// phone may not ask again after a refusal; then only [openSettings] helps.
  Future<bool> request() async {
    try {
      return await _channel.invokeMethod<bool>('request') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Opens the app's notifications in the phone's settings.
  Future<void> openSettings() => _call('openSettings');

  /// Replaces what is planned with the open vault's.
  Future<void> update(ExpirySettings settings, List<Expiring> documents) =>
      _call('update', {
        'daysBefore': settings.remind ? [...settings.daysBefore] : <int>[],
        'widget': settings.widget.name,
        'days': [for (final document in documents) document.day],
        if (settings.widget == ExpiryWidget.names)
          'names': [for (final document in documents) document.name ?? ''],
      });

  /// Forgets everything, and takes back notifications that are showing.
  Future<void> clear() => _call('clear');

  /// If it fails, the next unlock tries again.
  Future<void> _call(String method, [Object? arguments]) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }
}

/// Tests override it with a fake.
final reminderServiceProvider = Provider<ReminderService>(
  (ref) => ReminderService(),
);
