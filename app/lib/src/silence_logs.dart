import 'package:flutter/foundation.dart';

/// Stops everything that Flutter and this app would print. On Android it ends
/// up in the system log, and an exception's text can quote a file name or what
/// a document says. Debug builds keep it, or nothing could be debugged.
void silenceLogs() {
  debugPrint = (message, {wrapWidth}) {};
  FlutterError.onError = (details) {};
  // True: handled. Otherwise the engine prints it.
  PlatformDispatcher.instance.onError = (error, stack) => true;
}
