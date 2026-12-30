import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/items_screen.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

import '../../fake_media.dart';
import '../../fake_vault_repository.dart';

/// Keeps the grid's work per frame independent of how much is in the vault.
void main() {
  testWidgets('5,000 photos: builds and decrypts only what is on screen', (
    tester,
  ) async {
    final repository = FakeVaultRepository(thumbnail: tinyPng);
    final container = ProviderContainer(
      overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
    );
    addTearDown(container.dispose);
    await container
        .read(vaultControllerProvider.notifier)
        .unlock('correct horse');
    for (var i = 0; i < 5000; i++) {
      await repository.importBytes(
        tinyPng,
        ImportOptions(name: '$i.jpg', kind: ItemKind.photo, createdAt: 0),
      );
    }
    // A phone with a navigation bar.
    final bar = FakeViewPadding(bottom: 48 * tester.view.devicePixelRatio);
    tester.view
      ..padding = bar
      ..viewPadding = bar;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: ItemsScreen()),
      ),
    );
    await tester.pumpAndSettle();
    final onScreen = find.byType(InkWell).evaluate().length;
    expect(onScreen, lessThan(100));
    expect(repository.thumbnailReads, lessThan(100));

    // A hard fling passes hundreds of photos, and decrypts few of them.
    final before = repository.thumbnailReads;
    await tester.fling(find.byType(GridView), const Offset(0, -500), 20000);
    await tester.pumpAndSettle();
    final offset = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .pixels;
    final passed = offset / 128 * 7;
    expect(passed, greaterThan(300), reason: 'the fling went far');
    printOnFailure('passed $passed');
    expect(repository.thumbnailReads - before, lessThan(passed / 2));

    // The Import button doesn't cover the last row.
    final position =
        tester.state<ScrollableState>(find.byType(Scrollable).first).position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(
      tester
          .getBottomLeft(
            find
                .descendant(
                  of: find.byType(GridView),
                  matching: find.byType(InkWell),
                )
                .last,
          )
          .dy,
      lessThanOrEqualTo(
        tester.getTopLeft(find.byType(FloatingActionButton)).dy,
      ),
    );

    // Selecting only repaints what is on screen.
    await tester.longPress(
      find
          .descendant(
            of: find.byType(GridView),
            matching: find.byType(InkWell),
          )
          .hitTestable()
          .at(5),
    );
    await tester.pumpAndSettle();
    expect(find.text('1 selected'), findsOneWidget);
    expect(find.byType(InkWell).evaluate().length, lessThan(100));
  });
}
