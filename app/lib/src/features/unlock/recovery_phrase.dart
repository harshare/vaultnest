import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// A new vault's recovery phrase, held in memory only until the user
/// confirms they wrote it down. Cleared on lock. `null` otherwise.
final NotifierProvider<PendingRecoveryPhrase, List<String>?>
    pendingRecoveryPhraseProvider =
    NotifierProvider<PendingRecoveryPhrase, List<String>?>(
  PendingRecoveryPhrase.new,
);

/// Holds the recovery phrase between creating a vault and the user
/// confirming it.
class PendingRecoveryPhrase extends Notifier<List<String>?> {
  @override
  List<String>? build() {
    ref.listen(vaultControllerProvider, (previous, next) {
      if (next is! VaultUnlocked) state = null;
    });
    return null;
  }

  /// Shows [words] on the recovery screen.
  // A method, not a setter, to pair with [dismiss].
  // ignore: use_setters_to_change_properties
  void show(List<String> words) => state = words;

  /// Called once the user has written the phrase down.
  void dismiss() => state = null;
}
