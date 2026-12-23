import 'package:flutter/foundation.dart';

/// Stops everything that Flutter and this app would print. On Android it ends
/// up in the system log, and an exception's text can quote a file name or what
/// a document says. Debug builds keep it, or nothing could be debugged.
///
/// [report] gets what went wrong instead, for crash reports.
void silenceLogs({void Function(Object error, StackTrace? stack)? report}) {
  debugPrint = (message, {wrapWidth}) {};
  FlutterError.onError =
      (details) => report?.call(details.exception, details.stack);
  PlatformDispatcher.instance.onError = (error, stack) {
    report?.call(error, stack);
    // Handled. Otherwise the engine prints it.
    return true;
  };
}
