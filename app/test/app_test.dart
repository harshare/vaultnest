import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/app.dart';

void main() {
  testWidgets('shows the home screen', (tester) async {
    await tester.pumpWidget(const ProviderScope(child: VaultApp()));
    await tester.pumpAndSettle();

    expect(find.text('Vault'), findsOneWidget);
    expect(find.text('Photos & videos'), findsOneWidget);
    expect(find.text('Documents'), findsOneWidget);
  });
}
