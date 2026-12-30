import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/about/licences_screen.dart';
import 'package:vault/src/features/about/privacy_policy_screen.dart';
import 'package:vault/src/features/backup/allow_backup_pin_screen.dart';
import 'package:vault/src/features/backup/backup_screen.dart';
import 'package:vault/src/features/backup/restore_screen.dart';
import 'package:vault/src/features/camera/camera_screen.dart';
import 'package:vault/src/features/crash_reports/crash_reports_screen.dart';
import 'package:vault/src/features/decoy/decoy_screen.dart';
import 'package:vault/src/features/disguise/calculator_screen.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/disguise/disguise_screen.dart';
import 'package:vault/src/features/documents/corners_screen.dart';
import 'package:vault/src/features/documents/document_screen.dart';
import 'package:vault/src/features/documents/documents_screen.dart';
import 'package:vault/src/features/documents/edit_document_screen.dart';
import 'package:vault/src/features/documents/new_document_screen.dart';
import 'package:vault/src/features/documents/scan_screen.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/entitlements/paywall.dart';
import 'package:vault/src/features/files/file_screen.dart';
import 'package:vault/src/features/home/home_screen.dart';
import 'package:vault/src/features/home/menu_screen.dart';
import 'package:vault/src/features/media/albums_screen.dart';
import 'package:vault/src/features/media/items_screen.dart';
import 'package:vault/src/features/media/media_providers.dart';
import 'package:vault/src/features/media/viewer_screen.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/onboarding/setup_screen.dart';
import 'package:vault/src/features/reminders/reminders_screen.dart';
import 'package:vault/src/features/safe_copy/safe_copy_screen.dart';
import 'package:vault/src/features/security/change_secret_screen.dart';
import 'package:vault/src/features/security/enable_biometrics_screen.dart';
import 'package:vault/src/features/security/new_recovery_phrase_screen.dart';
import 'package:vault/src/features/unlock/recovery_unlock_screen.dart';
import 'package:vault/src/features/unlock/unlock_screen.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Every vault screen is behind the unlock screen: whenever the vault is not
/// unlocked, the router sends the user to `/unlock`, which also drops the
/// vault screens and the decrypted images they hold. While the app is
/// disguised, the calculator takes the place of `/unlock`.
final routerProvider = Provider<GoRouter>((ref) {
  final refresh = ValueNotifier<int>(0);
  void bump() => refresh.value++;
  ref
    // Setup first, so its state is up to date when the vault's changes.
    ..listen(setupProvider, (previous, next) => bump())
    ..listen(vaultControllerProvider, (previous, next) => bump())
    ..listen(calculatorCoverProvider, (previous, next) => bump());

  final router = GoRouter(
    initialLocation: '/unlock',
    refreshListenable: refresh,
    redirect: (context, state) {
      final unlocked = ref.read(vaultControllerProvider) is VaultUnlocked;
      final settingUp = ref.read(setupProvider) != null;
      final location = state.matchedLocation;
      final onUnlock = location == '/unlock' || location.startsWith('/unlock/');
      final target = switch ((unlocked, settingUp)) {
        (false, _) when ref.read(calculatorCoverProvider) => '/calculator',
        (false, _) => onUnlock ? null : '/unlock',
        (true, true) => '/setup',
        (true, false) =>
          onUnlock || location == '/setup' || location == '/calculator'
              ? '/'
              : null,
      };
      return target == location ? null : target;
    },
    routes: [
      GoRoute(
        path: '/unlock',
        // Without a transition, which would still show the vault screen for a
        // moment when the app is opened again after locking.
        pageBuilder: (context, state) =>
            NoTransitionPage(key: state.pageKey, child: const UnlockScreen()),
        routes: [
          GoRoute(
            path: 'recover',
            builder: (context, state) => const RecoveryUnlockScreen(),
          ),
          GoRoute(
            path: 'restore',
            builder: (context, state) => const RestoreScreen(),
          ),
        ],
      ),
      GoRoute(
        path: '/calculator',
        // Without a transition, which would still show the vault screen for a
        // moment when the app is opened again after locking.
        pageBuilder: (context, state) => NoTransitionPage(
          key: state.pageKey,
          child: const CalculatorScreen(),
        ),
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
        path: '/menu',
        builder: (context, state) => const MenuScreen(),
      ),
      GoRoute(
        path: '/camera',
        builder: (context, state) =>
            CameraScreen(albumId: state.uri.queryParameters['album']),
      ),
      GoRoute(
        path: '/backup',
        builder: (context, state) => const BackupScreen(),
      ),
      GoRoute(
        path: '/crash-reports',
        builder: (context, state) => const CrashReportsScreen(),
      ),
      GoRoute(
        path: '/privacy-policy',
        builder: (context, state) => const PrivacyPolicyScreen(),
      ),
      GoRoute(
        path: '/licences',
        builder: (context, state) => const LicencesScreen(),
      ),
      GoRoute(
        path: '/decoy',
        builder: (context, state) => const DecoyScreen(),
      ),
      GoRoute(
        path: '/disguise',
        builder: (context, state) => const DisguiseScreen(),
      ),
      GoRoute(
        path: '/pro',
        builder: (context, state) => PaywallScreen(
          feature:
              ProFeature.values.asNameMap()[state.uri.queryParameters['for']],
        ),
      ),
      GoRoute(
        path: '/change-secret',
        builder: (context, state) => const ChangeSecretScreen(),
      ),
      GoRoute(
        path: '/new-recovery-words',
        builder: (context, state) => const NewRecoveryPhraseScreen(),
      ),
      GoRoute(
        path: '/biometrics',
        builder: (context, state) => const EnableBiometricsScreen(),
      ),
      GoRoute(
        path: '/backup-pin',
        builder: (context, state) => const AllowBackupPinScreen(),
      ),
      GoRoute(
        path: '/photos',
        builder: (context, state) => const ItemsScreen(),
        routes: [
          GoRoute(
            path: ':id',
            builder: (context, state) =>
                ViewerScreen(id: state.pathParameters['id']!),
          ),
        ],
      ),
      GoRoute(
        path: '/documents',
        builder: (context, state) => const DocumentsScreen(),
        routes: [
          GoRoute(
            path: 'reminders',
            builder: (context, state) => const RemindersScreen(),
          ),
          GoRoute(
            path: 'scan',
            builder: (context, state) => const ScanScreen(),
          ),
          GoRoute(
            path: 'new',
            builder: (context, state) => const NewDocumentScreen(),
            routes: [
              GoRoute(
                path: ':page',
                builder: (context, state) => CornersScreen(
                  page: int.tryParse(state.pathParameters['page']!) ?? -1,
                ),
              ),
            ],
          ),
          GoRoute(
            path: 'item/:id',
            builder: (context, state) =>
                DocumentScreen(id: state.pathParameters['id']!),
            routes: [
              GoRoute(
                path: 'edit',
                builder: (context, state) =>
                    EditDocumentScreen(id: state.pathParameters['id']!),
              ),
              GoRoute(
                path: 'share',
                builder: (context, state) =>
                    SafeCopyScreen(id: state.pathParameters['id']!),
              ),
              GoRoute(
                path: 'page/:page',
                builder: (context, state) => DocumentPagesScreen(
                  id: state.pathParameters['id']!,
                  page: int.tryParse(state.pathParameters['page']!) ?? 0,
                ),
              ),
            ],
          ),
        ],
      ),
      GoRoute(
        path: '/files',
        builder: (context, state) => const ItemsScreen(source: PlainFiles()),
        routes: [
          GoRoute(
            path: ':id',
            builder: (context, state) =>
                FileScreen(id: state.pathParameters['id']!),
          ),
        ],
      ),
      GoRoute(
        path: '/albums',
        builder: (context, state) => const AlbumsScreen(),
        routes: [
          GoRoute(
            path: ':album',
            builder: (context, state) =>
                ItemsScreen(source: InAlbum(state.pathParameters['album']!)),
            routes: [
              GoRoute(
                path: ':id',
                builder: (context, state) => ViewerScreen(
                  id: state.pathParameters['id']!,
                  source: InAlbum(state.pathParameters['album']!),
                ),
              ),
            ],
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
