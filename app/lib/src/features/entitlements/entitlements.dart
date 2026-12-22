import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/features/entitlements/pro_controller.dart';

/// What this install may do. Checked on the phone, like everything else, and
/// the same in every vault.
///
/// Limits only stop new things: what is in the vault can always be opened,
/// changed, exported and backed up, and unlocking and restoring are free.
class Entitlements {
  const Entitlements({required this.isPro});

  /// Whether the paid features are on; see [ProFeature].
  final bool isPro;

  /// Most photos, videos and files one vault can get, or null for no limit.
  int? get mediaLimit => isPro ? null : 500;

  /// Most documents one vault can get, or null for no limit.
  int? get documentLimit => isPro ? null : 5;
}

final entitlementsProvider = Provider<Entitlements>(
  (ref) => Entitlements(isPro: ref.watch(proProvider).isActive),
);

/// What needs Pro. The paywall says why it was opened.
enum ProFeature {
  media,
  documents,
  camera,
  decoy,
  disguise,
  textSearch,
  reminders,
  safeCopy,
}
