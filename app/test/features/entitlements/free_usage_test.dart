import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';
import 'package:vault/src/features/entitlements/paywall.dart';
import 'package:vault/src/rust/api/vault.dart';

import '../../fake_biometrics.dart';
import '../../fake_media.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

void main() {
  late FakeVaultRepository repo;
  late DemoStore store;

  setUp(() {
    repo = FakeVaultRepository(passphrase: '839201')..unlockNatively();
    store = DemoStore();
  });

  /// Opens a vault with [media] photos and files, and [documents].
  Future<void> open(
    WidgetTester tester, {
    int media = 0,
    int documents = 0,
  }) async {
    for (var i = 0; i < media; i++) {
      await repo.importBytes(
        tinyPng,
        ImportOptions(
          name: '$i',
          kind: i == 0 ? ItemKind.file : ItemKind.photo,
          createdAt: 0,
        ),
      );
    }
    for (var i = 0; i < documents; i++) {
      repo.addDocument('document $i');
    }
    await pumpVaultApp(
      tester,
      repo,
      FakeBiometrics()..repository = repo,
      store: store,
    );
    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Unlock');
  }

  Future<void> back(WidgetTester tester) async {
    await tester.pageBack();
    await tester.pumpAndSettle();
  }

  testWidgets('the lists and the menu say how much is used', (tester) async {
    await open(tester, media: 12, documents: 1);
    const media = '12 of 75 photos, videos and files used';
    const documents = '1 of 2 documents used';

    await tapText(tester, 'Photos & videos');
    expect(find.text(media), findsOneWidget);
    expect(find.byIcon(Icons.info_outline), findsNothing);
    await tapText(tester, media);
    expect(find.byType(PaywallScreen), findsOneWidget);
    await back(tester);
    await back(tester);

    await tapText(tester, 'Albums & files');
    expect(find.text(media), findsOneWidget);
    await tapText(tester, 'Files');
    expect(find.text(media), findsOneWidget);
    await back(tester);
    await back(tester);

    await tapText(tester, 'Documents');
    expect(find.text(documents), findsOneWidget);
    expect(find.byIcon(Icons.info_outline), findsNothing);
    await back(tester);

    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    expect(find.text(media), findsOneWidget);
    expect(find.text(documents), findsOneWidget);
  });

  for (final (media, documents, title, isNearlyFull) in [
    (12, 1, '12 of 75 items · 1 of 2 documents', false),
    (65, 0, '65 of 75 items · 0 of 2 documents', true),
    (0, 2, '0 of 75 items · 2 of 2 documents', true),
    (78, 3, '78 items · 3 documents', true),
  ]) {
    testWidgets('home says it in one line: $title', (tester) async {
      await open(tester, media: media, documents: documents);
      expect(find.text(title), findsOneWidget);
      expect(
        find.byIcon(Icons.info_outline),
        isNearlyFull ? findsOneWidget : findsNothing,
      );
      // First once little is left, last until then.
      final y = tester.getCenter(find.text(title)).dy;
      expect(
        y < tester.getCenter(find.text('Photos & videos')).dy,
        isNearlyFull,
      );
      expect(y > tester.getCenter(find.text('Documents')).dy, !isNearlyFull);
      await tapText(tester, title);
      expect(find.byType(PaywallScreen), findsOneWidget);
    });
  }

  testWidgets('an empty vault shows the limits too', (tester) async {
    await open(tester);
    await tapText(tester, 'Photos & videos');
    expect(find.text('0 of 75 photos, videos and files used'), findsOneWidget);
    expect(find.text('No photos or videos yet'), findsOneWidget);
    await back(tester);
    await tapText(tester, 'Documents');
    expect(find.text('0 of 2 documents used'), findsOneWidget);
  });

  for (final (count, title, notice) in [
    (64, '64 of 75 photos, videos and files used', null),
    (65, '65 of 75 photos, videos and files used', '10 left in the free'),
    (75, '75 of 75 photos, videos and files used', 'To add more, delete'),
    (78, '78 photos, videos and files', 'The free version holds 75'),
  ]) {
    testWidgets('the notice at $count photos', (tester) async {
      await open(tester, media: count);
      await tapText(tester, 'Photos & videos');
      expect(find.text(title), findsOneWidget);
      expect(
        find.byIcon(Icons.info_outline),
        notice == null ? findsNothing : findsOneWidget,
      );
      if (notice != null) expect(find.textContaining(notice), findsOneWidget);
    });
  }

  testWidgets('the count follows what is added and deleted', (tester) async {
    await open(tester, documents: 2);
    await tapText(tester, 'Documents');
    expect(find.text('2 of 2 documents used'), findsOneWidget);
    expect(find.textContaining('To add more, delete some'), findsOneWidget);
    await tapText(tester, 'document 1');
    await tester.tap(find.byTooltip('Delete document'));
    await tester.pumpAndSettle();
    await tapText(tester, 'Delete');
    expect(find.text('1 of 2 documents used'), findsOneWidget);
    expect(find.textContaining('To add more, delete some'), findsNothing);
  });

  testWidgets('with Pro there is nothing of it', (tester) async {
    store = DemoStore.pro();
    await open(tester, media: 75, documents: 2);
    expect(find.textContaining(' of '), findsNothing);
    expect(find.textContaining('Get Pro'), findsNothing);
    await tapText(tester, 'Photos & videos');
    expect(find.byType(ListTile), findsNothing);
    await back(tester);
    await tapText(tester, 'Documents');
    expect(find.textContaining(' used'), findsNothing);
    await back(tester);
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    expect(find.textContaining(' used'), findsNothing);
  });

  testWidgets('a decoy counts only what is in it', (tester) async {
    repo.decoyPassphrase = '471082';
    await open(tester, media: 70, documents: 2);
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
    await enter(tester, 'passphrase', '471082');
    await tapText(tester, 'Unlock');
    expect(find.text('0 of 75 items · 0 of 2 documents'), findsOneWidget);
    await tapText(tester, 'Photos & videos');
    expect(find.text('0 of 75 photos, videos and files used'), findsOneWidget);
  });
}
