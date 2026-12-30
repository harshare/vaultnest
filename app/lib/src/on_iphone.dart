import 'package:flutter/foundation.dart';

/// Whether this is the iOS app, for texts that name what the phone does.
/// Tests choose with `debugDefaultTargetPlatformOverride`.
bool get onIPhone => defaultTargetPlatform == TargetPlatform.iOS;

/// Who sells the app and Pro.
String get storeName => onIPhone ? 'the App Store' : 'Google Play';

/// [storeName] at the start of a sentence.
String get storeNameFirst => onIPhone ? 'The App Store' : 'Google Play';

/// What the iOS app can't do yet (`docs/ios-port.md`), so that it doesn't offer
/// or advertise it. Each one goes once it is written.
bool get hasCamera => !onIPhone;
bool get hasBackup => !onIPhone;
bool get hasExpiryWidget => !onIPhone;
bool get hasDisguise => !onIPhone;
