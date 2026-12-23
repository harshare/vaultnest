import 'dart:async';

import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/entitlements/paywall.dart';

/// Opens the camera, for an album if one is given. Needs Pro.
Future<void> openCamera(BuildContext context, {String? albumId}) async {
  if (!await requirePro(context, ProFeature.camera) || !context.mounted) return;
  unawaited(
    context.push(albumId == null ? '/camera' : '/camera?album=$albumId'),
  );
}
