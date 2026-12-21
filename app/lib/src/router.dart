import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/home/home_screen.dart';
import 'package:vault/src/features/photos/photo_grid_screen.dart';
import 'package:vault/src/features/photos/photo_viewer_screen.dart';
import 'package:vault/src/features/unlock/recovery_phrase.dart';
import 'package:vault/src/features/unlock/recovery_phrase_screen.dart';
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
    ..listen(vaultControllerProvider, (previous, next) => bump())
    ..listen(pendingRecoveryPhraseProvider, (previous, next) => bump());

  final router = GoRouter(
    initialLocation: '/unlock',
    refreshListenable: refresh,
    redirect: (context, state) {
      final unlocked = ref.read(vaultControllerProvider) is VaultUnlocked;
      final hasPhrase = ref.read(pendingRecoveryPhraseProvider) != null;
      final target = switch ((unlocked, hasPhrase)) {
        (false, _) => '/unlock',
        (true, true) => '/recovery',
        (true, false) => state.matchedLocation == '/unlock' ||
                state.matchedLocation == '/recovery'
            ? '/'
            : null,
      };
      return target == state.matchedLocation ? null : target;
    },
    routes: [
      GoRoute(
        path: '/unlock',
        builder: (context, state) => const UnlockScreen(),
      ),
      GoRoute(
        path: '/recovery',
        builder: (context, state) => const RecoveryPhraseScreen(),
      ),
      GoRoute(
        path: '/',
        builder: (context, state) => const HomeScreen(),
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
