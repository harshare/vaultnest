import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Whether the unlock screen opens on the pattern grid. Kept in memory
/// only: written to disk it would tell an attacker what to guess, so after
/// a restart the user switches to the grid with one tap.
final NotifierProvider<PatternPreference, bool> patternPreferenceProvider =
    NotifierProvider<PatternPreference, bool>(PatternPreference.new);

class PatternPreference extends Notifier<bool> {
  @override
  bool build() => false;

  // A method reads better than a setter at the call sites.
  // ignore: use_setters_to_change_properties
  void set(bool pattern) => state = pattern;
}
