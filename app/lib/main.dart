import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/rust/frb_generated.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();

  // App-private storage. The support directory holds the encrypted vaults;
  // the cache directory (excluded from backups) holds plaintext playback
  // files, which never outlive a session.
  final support = await getApplicationSupportDirectory();
  final cache = await getApplicationCacheDirectory();
  final repository = await BridgeVaultRepository.open(
    root: Directory('${support.path}/vaultnest'),
    playbackDir: Directory('${cache.path}/playback'),
  );
  // Next-launch cleanup: the previous run may have been killed before it
  // could wipe playback files.
  await repository.wipePlaybackFiles();

  runApp(
    ProviderScope(
      overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
      child: const VaultApp(),
    ),
  );
}
