import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/home/home_screen.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/onboarding/setup_screen.dart';
import 'package:vault/src/features/photos/photo_grid_screen.dart';
import 'package:vault/src/features/photos/photo_viewer_screen.dart';
import 'package:vault/src/features/security/change_secret_screen.dart';
import 'package:vault/src/features/unlock/recovery_unlock_screen.dart';
import 'package:vault/src/features/unlock/unlock_screen.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Every vault screen is behind the unlock screen: whenever the vault is not
/// unlocked, the router sends the user to `/unlock`, which also drops the
/// vault screens and the decrypted images they hold.
final routerProvider = Provider<GoRouter>((ref) {
  final refresh = ValueNotifier<int>(0);
  void bump() => refresh.value++;
  ref
    // Setup first, so its state is up to date when the vault's changes.
    ..listen(setupProvider, (previous, next) => bump())
    ..listen(vaultControllerProvider, (previous, next) => bump());

  final router = GoRouter(
    initialLocation: '/unlock',
    refreshListenable: refresh,
    redirect: (context, state) {
      final unlocked = ref.read(vaultControllerProvider) is VaultUnlocked;
      final settingUp = ref.read(setupProvider) != null;
      final location = state.matchedLocation;
      final onUnlock = location == '/unlock' || location == '/unlock/recover';
      final target = switch ((unlocked, settingUp)) {
        (false, _) => onUnlock ? null : '/unlock',
        (true, true) => '/setup',
        (true, false) => onUnlock || location == '/setup' ? '/' : null,
      };
      return target == location ? null : target;
    },
    routes: [
      GoRoute(
        path: '/unlock',
        builder: (context, state) => const UnlockScreen(),
        routes: [
          GoRoute(
            path: 'recover',
            builder: (context, state) => const RecoveryUnlockScreen(),
          ),
        ],
      ),
      GoRoute(
        path: '/setup',
        builder: (context, state) => const SetupScreen(),
      ),
      GoRoute(
        path: '/',
        builder: (context, state) => const HomeScreen(),
      ),
      GoRoute(
        path: '/change-secret',
        builder: (context, state) => const ChangeSecretScreen(),
      ),
      GoRoute(
        path: '/photos',
        builder: (context, state) => const PhotoGridScreen(),
        routes: [
          GoRoute(
            path: ':id',
            builder: (context, state) =>
                PhotoViewerScreen(id: state.pathParameters['id']!),
          ),
        ],
      ),
    ],
  );
  ref.onDispose(() {
    router.dispose();
    refresh.dispose();
  });
  return router;
});
