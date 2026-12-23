import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What this install may use. Checked on the phone, like everything else.
///
/// Limits only stop new things from being added. What is in the vault can
/// always be opened, changed, exported and backed up.
abstract interface class Entitlements {
  /// Most documents one vault can have, or null for no limit.
  int? get documentLimit;
}

/// The free version. Until the paid one exists, everyone has it.
class FreeEntitlements implements Entitlements {
  const FreeEntitlements();

  @override
  int? get documentLimit => 5;
}

final entitlementsProvider = Provider<Entitlements>(
  (ref) => const FreeEntitlements(),
);
