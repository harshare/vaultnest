import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_screen.dart';
import 'package:vault/src/features/camera/open_camera.dart';
import 'package:vault/src/features/entitlements/paywall.dart';
import 'package:vault/src/features/home/failed_attempts_notice.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/on_iphone.dart';

/// What the vault holds. Everything else is in the menu (`MenuScreen`).
class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.menu),
          tooltip: 'Menu',
          onPressed: () => context.push('/menu'),
        ),
        title: const Text('Vault'),
        actions: const [LockButton()],
      ),
      body: ListView(
        children: [
          const FailedAttemptsNotice(),
          const BackupProblemNotice(),
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('Photos & videos'),
            subtitle: const Text('All your photos and videos in one place'),
            onTap: () => context.push('/photos'),
          ),
          ListTile(
            leading: const Icon(Icons.photo_album_outlined),
            title: const Text('Albums & files'),
            subtitle: const Text(
              'Sort photos and videos into albums, and store any other file '
              'as it is',
            ),
            onTap: () => context.push('/albums'),
          ),
          if (hasCamera)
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
            subtitle: Text(
              'Passports, IDs and other papers. '
              '${hasCamera ? 'Scan or add' : 'Add'} them, and see when they '
              'expire',
            ),
            onTap: () => context.push('/documents'),
          ),
        ],
      ),
    );
  }
}
