import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/about/licences_screen.dart';
import 'package:vault/src/features/about/privacy_policy_screen.dart';
import 'package:vault/src/features/backup/backup_screen.dart';
import 'package:vault/src/features/crash_reports/crash_reports_screen.dart';
import 'package:vault/src/features/decoy/decoy_screen.dart';
import 'package:vault/src/features/disguise/disguise_screen.dart';
import 'package:vault/src/features/entitlements/paywall.dart';
import 'package:vault/src/features/security/biometric_widgets.dart';
import 'package:vault/src/features/vault/lock_button.dart';

/// Settings and everything else that isn't the vault's content. It must look
/// the same in every vault, as a decoy may not stand out.
class MenuScreen extends StatelessWidget {
  const MenuScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Menu'),
        actions: const [LockButton()],
      ),
      body: ListView(
        // Clear of the phone's navigation bar.
        padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
        children: [
          // First, so that the free limits are easy to find.
          const ProTile(),
          const _Header('Backup and security'),
          const BackupTile(),
          // Hidden on devices without strong biometrics.
          const BiometricSettingTile(),
          ListTile(
            leading: const Icon(Icons.password),
            title: const Text('Change PIN, pattern or passphrase'),
            subtitle: const Text('Choose a new way to open the vault'),
            onTap: () => context.push('/change-secret'),
          ),
          ListTile(
            leading: const Icon(Icons.key_outlined),
            title: const Text('Get new recovery words'),
            subtitle: const Text(
              '24 new words that open the vault if you forget your PIN. The '
              'old ones stop working',
            ),
            onTap: () => context.push('/new-recovery-words'),
          ),
          const DecoyTile(),
          const DisguiseTile(),
          const _Header('About the app'),
          const CrashReportsTile(),
          const PrivacyPolicyTile(),
          const LicencesTile(),
        ],
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        child: Semantics(
          header: true,
          child: Text(text, style: Theme.of(context).textTheme.titleSmall),
        ),
      );
}
