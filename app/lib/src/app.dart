import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/entitlements/pro_controller.dart';
import 'package:vault/src/features/reminders/reminders.dart';
import 'package:vault/src/router.dart';
import 'package:vault/src/vault/vault_lifecycle.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

class VaultApp extends ConsumerWidget {
  const VaultApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final router = ref.watch(routerProvider);
    // Decoded vault images live in Flutter's image cache; drop them on lock.
    ref.listen(vaultControllerProvider, (previous, next) {
      if (next is VaultLocked) {
        PaintingBinding.instance.imageCache
          ..clear()
          ..clearLiveImages();
      }
      // Locking sealed the changes for the backup; now they can be uploaded.
      if (previous is VaultUnlocked && next is VaultLocked) {
        unawaited(ref.read(backupServiceProvider).scheduleQuietly());
      }
    });
    // Keeps it running while a vault is open.
    ref
      ..listen(reminderSyncProvider, (previous, next) {})
      // Reads what was bought, and checks it when a vault is opened.
      ..listen(proProvider, (previous, next) {});
    return MaterialApp.router(
      // Android shows it in the list of recent apps.
      title: ref.watch(disguisedProvider) ?? false ? 'Calculator' : 'Vault',
      theme: ThemeData(colorSchemeSeed: Colors.indigo),
      darkTheme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        brightness: Brightness.dark,
      ),
      routerConfig: router,
      builder: (context, child) =>
          VaultLifecycleGuard(child: child ?? const SizedBox.shrink()),
    );
  }
}
