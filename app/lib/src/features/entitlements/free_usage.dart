import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/entitlements/room.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// How much of a free limit the open vault uses.
typedef FreeUsage = ({int used, int limit});

/// The [FreeUsage] of documents, or else of photos, videos and files. Null
/// with Pro, or while the items are loading.
FreeUsage? watchFreeUsage(WidgetRef ref, {required bool documents}) {
  final entitlements = ref.watch(entitlementsProvider);
  final limit =
      documents ? entitlements.documentLimit : entitlements.mediaLimit;
  final items = ref.watch(vaultItemsProvider).value;
  if (limit == null || items == null) return null;
  return (used: countItems(items, documents: documents), limit: limit);
}

/// Such as "12 of 75 documents used".
String usageText(FreeUsage usage, {required bool documents}) {
  final what = documents ? 'documents' : 'photos, videos and files';
  // A restored vault can hold more than the limit.
  return usage.used > usage.limit
      ? '${usage.used} $what'
      : '${usage.used} of ${usage.limit} $what used';
}

/// Whether little is left: the last 10 photos. Documents have so few that only
/// the end counts.
bool isNearlyFull(FreeUsage usage) =>
    usage.limit - usage.used <= usage.limit ~/ 7;

/// Whether the open vault has little left of either limit.
bool watchNearlyFull(WidgetRef ref) => [
      for (final documents in [false, true])
        watchFreeUsage(ref, documents: documents),
    ].nonNulls.any(isNearlyFull);

/// Above a list, for those without Pro: how much of the limit is used. It
/// says more once the vault is nearly full.
class FreeUsageBar extends ConsumerWidget {
  const FreeUsageBar({required this.documents, super.key});

  /// Whether it is about documents, or else about photos, videos and files.
  final bool documents;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final usage = watchFreeUsage(ref, documents: documents);
    if (usage == null) return const SizedBox.shrink();
    final (:used, :limit) = usage;
    final left = limit - used;
    final nearlyFull = isNearlyFull(usage);
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: nearlyFull ? colors.secondaryContainer : colors.surface,
      child: ListTile(
        dense: true,
        leading: nearlyFull ? const Icon(Icons.info_outline) : null,
        title: Text(usageText(usage, documents: documents)),
        subtitle: nearlyFull
            ? Text(
                left > 0
                    ? '$left left in the free version'
                    : 'The free version holds $limit. Everything here stays. '
                        'To add more, delete some or get Pro.',
              )
            : null,
        trailing: Text(
          'Get Pro',
          style: Theme.of(context)
              .textTheme
              .labelLarge
              ?.copyWith(color: colors.primary),
        ),
        onTap: () => unawaited(context.push('/pro')),
      ),
    );
  }
}
