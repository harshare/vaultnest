import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/vault/vault_providers.dart';

import 'fake_vault_repository.dart';

void main() {
  testWidgets('shows the home screen', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          vaultRepositoryProvider.overrideWithValue(FakeVaultRepository()),
        ],
        child: const VaultApp(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Vault'), findsOneWidget);
    expect(find.text('Photos & videos'), findsOneWidget);
    expect(find.text('Documents'), findsOneWidget);
  });
}
