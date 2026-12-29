import 'package:flutter/foundation.dart';

/// Whether this is the iOS app, for texts that name what the phone does.
/// Tests choose with `debugDefaultTargetPlatformOverride`.
bool get onIPhone => defaultTargetPlatform == TargetPlatform.iOS;
