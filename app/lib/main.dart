import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/crash_reports/crash_reports.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/rust/frb_generated.dart';
import 'package:vault/src/silence_logs.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kDebugMode) silenceLogs(report: CrashReports().record);
  await RustLib.init();

  // App-private storage, for the encrypted vaults.
  final support = await getApplicationSupportDirectory();
  final repository = await BridgeVaultRepository.open(
    root: Directory('${support.path}/vaultnest'),
  );

  final disguised = await Disguise().isOn();

  runApp(
    ProviderScope(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
        disguisedProvider.overrideWithValue(disguised),
      ],
      child: const VaultApp(),
    ),
  );
}
