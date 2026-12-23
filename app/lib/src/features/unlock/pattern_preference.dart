import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/features/security/pattern_pad.dart';

/// The pattern grid the unlock screen opens on, or `null` for the text
/// field. Kept in memory only: written to disk it would tell an attacker
/// what to guess, so after a restart the user switches with a tap or two.
final NotifierProvider<PatternPreference, PatternGrid?>
    patternPreferenceProvider =
    NotifierProvider<PatternPreference, PatternGrid?>(PatternPreference.new);

class PatternPreference extends Notifier<PatternGrid?> {
  @override
  PatternGrid? build() => null;

  // A method reads better than a setter at the call sites.
  // ignore: use_setters_to_change_properties
  void set(PatternGrid? grid) => state = grid;
}
