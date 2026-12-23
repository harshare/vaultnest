import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/about/licences_screen.dart';
import 'package:vault/src/features/about/privacy_policy_screen.dart';
import 'package:vault/src/features/backup/backup_screen.dart';
import 'package:vault/src/features/camera/open_camera.dart';
import 'package:vault/src/features/crash_reports/crash_reports_screen.dart';
import 'package:vault/src/features/decoy/decoy_screen.dart';
import 'package:vault/src/features/disguise/disguise_screen.dart';
import 'package:vault/src/features/entitlements/paywall.dart';
import 'package:vault/src/features/home/failed_attempts_notice.dart';
import 'package:vault/src/features/security/biometric_widgets.dart';
import 'package:vault/src/features/vault/lock_button.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Vault'),
        actions: const [LockButton()],
      ),
      body: ListView(
        children: [
          const FailedAttemptsNotice(),
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('Photos & videos'),
            onTap: () => context.push('/photos'),
          ),
          ListTile(
            leading: const Icon(Icons.photo_album_outlined),
            title: const Text('Albums & files'),
            onTap: () => context.push('/albums'),
          ),
          ListTile(
            leading: const Icon(Icons.photo_camera_outlined),
            title: const Text('Camera'),
            subtitle: const Text('Straight into the vault, not the gallery'),
            trailing: const ProBadge(),
            onTap: () => openCamera(context),
          ),
          ListTile(
            leading: const Icon(Icons.description_outlined),
            title: const Text('Documents'),
            onTap: () => context.push('/documents'),
          ),
          const Divider(),
          const BackupTile(),
          // Hidden on devices without strong biometrics.
          const BiometricSettingTile(),
          ListTile(
            leading: const Icon(Icons.password),
            title: const Text('Change PIN, pattern or passphrase'),
            onTap: () => context.push('/change-secret'),
          ),
          ListTile(
            leading: const Icon(Icons.key_outlined),
            title: const Text('Get new recovery words'),
            onTap: () => context.push('/new-recovery-words'),
          ),
          const DecoyTile(),
          const DisguiseTile(),
          const ProTile(),
          const CrashReportsTile(),
          const PrivacyPolicyTile(),
          const LicencesTile(),
        ],
      ),
    );
  }
}
