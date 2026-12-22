import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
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
    });
    return MaterialApp.router(
      title: 'Vault',
      theme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        pageTransitionsTheme: _transitions,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        brightness: Brightness.dark,
        pageTransitionsTheme: _transitions,
      ),
      routerConfig: router,
      builder: (context, child) =>
          VaultLifecycleGuard(child: child ?? const SizedBox.shrink()),
    );
  }
}

/// Flutter's own transitions, but without turning pages into pictures first.
///
/// That can crash Flutter 3.50 on OpenGL ES when the app has just come back from
/// the background and has nothing to draw on yet: the engine then sets up its
/// renderer without a GL context (`DlDeferredImageGPUImpeller::ImageWrapper::
/// SnapshotDisplayList`).
final _transitions = PageTransitionsTheme(
  builders: {
    ...const PageTransitionsTheme().builders,
    TargetPlatform.android:
        const PredictiveBackPageTransitionsBuilder(allowSnapshotting: false),
  },
);
