import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/features/dates/dates.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/entitlements/pro_controller.dart';
import 'package:vault/src/features/reminders/reminders.dart';
import 'package:vault/src/router.dart';
import 'package:vault/src/vault/vault_lifecycle.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

final _messenger = GlobalKey<ScaffoldMessengerState>();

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
        // A message about the vault must not stay up on the lock screen.
        _messenger.currentState?.clearSnackBars();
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
      scaffoldMessengerKey: _messenger,
      // Android shows it in the list of recent apps.
      title:
          ref.watch(disguisedProvider) ?? false ? 'Calculator' : 'Vaultberry',
      theme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        pageTransitionsTheme: _transitions,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        brightness: Brightness.dark,
        pageTransitionsTheme: _transitions,
      ),
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: supportedLocales,
      localeListResolutionCallback: resolveLocale,
      routerConfig: router,
      builder: (context, child) =>
          VaultLifecycleGuard(child: child ?? const SizedBox.shrink()),
    );
  }
}

/// Flutter's own transitions, but without turning pages into pictures first.
///
/// That crashes Flutter before 3.50.3 on OpenGL ES while the app is in the
/// background (flutter/flutter#197137). It happened on locking with the camera
/// or a video open, because their pictures make Flutter draw even then.
final _transitions = PageTransitionsTheme(
  builders: {
    ...const PageTransitionsTheme().builders,
    TargetPlatform.android:
        const PredictiveBackPageTransitionsBuilder(allowSnapshotting: false),
  },
);
