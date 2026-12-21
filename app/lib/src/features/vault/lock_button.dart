import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// App bar action that shows the vault is unlocked and locks it on tap.
class LockButton extends ConsumerWidget {
  const LockButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return IconButton(
      icon: const Icon(Icons.lock_open),
      tooltip: 'Lock vault',
      onPressed: () => ref.read(vaultControllerProvider.notifier).lock(),
    );
  }
}
