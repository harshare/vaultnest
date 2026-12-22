import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:vault/src/features/reminders/reminder_service.dart';
import 'package:vault/src/rust/api/expiry.dart';

/// What reminders and the widget store, with the phone's real Keystore.
/// Android only. Whether they show is checked by hand.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the plan is stored encrypted, and deleted when off', (
    tester,
  ) async {
    // Made up as the test runs: debug builds keep the compiled test in the
    // same folder, with every constant in it.
    final name = 'Card ${DateTime.now().microsecondsSinceEpoch}';
    final service = ReminderService();
    final data = (await getApplicationSupportDirectory()).parent;
    final file = File('${data.path}/no_backup/expiry.v1');
    addTearDown(service.clear);

    expect(await service.isAllowed(), isNotNull);
    await service.update(
      ExpirySettings(
        remind: true,
        daysBefore: Uint16List.fromList([30, 0]),
        widget: ExpiryWidget.names,
      ),
      [(day: 40000, name: name)],
    );
    expect(file.existsSync(), isTrue);

    // Neither there nor in anything else that the app or Android wrote, such
    // as preferences and WorkManager's database.
    for (final entry in data.listSync(recursive: true, followLinks: false)) {
      if (entry is! File || entry.path.contains('/code_cache/')) continue;
      final Uint8List bytes;
      try {
        bytes = entry.readAsBytesSync();
      } on FileSystemException {
        continue; // deleted meanwhile
      }
      expect(
        latin1.decode(bytes).contains(name),
        isFalse,
        reason: entry.uri.pathSegments.last,
      );
    }

    await service.clear();
    expect(file.existsSync(), isFalse);
  });
}
