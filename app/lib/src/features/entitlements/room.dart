import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/entitlements/pro_controller.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// How many of [items] count towards the limit for [documents], or else for
/// photos, videos and files.
int countItems(List<VaultItem> items, {required bool documents}) =>
    items.where((i) => (i.kind == ItemKind.document) == documents).length;

/// How many more [documents], or else photos, videos and files, the open
/// vault may get. Null if there is no limit, 0 if the vault is locked. A vault
/// can hold more than the limit, such as after a restore.
Future<int?> roomFor(
  ProviderContainer container, {
  required bool documents,
}) async {
  await container.read(proProvider.notifier).ready;
  final entitlements = container.read(entitlementsProvider);
  final limit =
      documents ? entitlements.documentLimit : entitlements.mediaLimit;
  if (limit == null) return null;
  final List<VaultItem> items;
  try {
    // Counted in the vault, since the list on screen could be out of date.
    items = await container.read(vaultRepositoryProvider).list();
  } on VaultException {
    return 0;
  }
  final count = countItems(items, documents: documents);
  return count < limit ? limit - count : 0;
}
