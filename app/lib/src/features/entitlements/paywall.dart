import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/entitlements/free_usage.dart';
import 'package:vault/src/features/entitlements/pro_controller.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/on_iphone.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Whether the user may use [feature]. If not, shows the paywall first, and
/// returns whether they have Pro after it.
///
/// Only call it when something new is about to start, never to open, export,
/// back up or restore what is there, or to turn something off.
Future<bool> requirePro(BuildContext context, ProFeature feature) async {
  final container = ProviderScope.containerOf(context, listen: false);
  await container.read(proProvider.notifier).ready;
  if (container.read(entitlementsProvider).isPro) return true;
  // After a lock, this screen is on its way out.
  if (container.read(vaultControllerProvider) is! VaultUnlocked) return false;
  if (!context.mounted) return false;
  return await context.push<bool>('/pro?for=${feature.name}') ?? false;
}

/// What the store sells. Asked for each time the paywall opens.
final FutureProvider<List<ProOffer>> proOffersProvider =
    FutureProvider.autoDispose<List<ProOffer>>(
  (ref) => ref.watch(proStoreProvider).offers(ref.watch(proPlansProvider)),
  retry: (retryCount, error) => null,
);

/// Marks what needs Pro. Nothing for those who have it.
class ProBadge extends ConsumerWidget {
  const ProBadge({this.margin = EdgeInsets.zero, super.key});

  /// Space around it, which goes away with it.
  final EdgeInsets margin;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(entitlementsProvider).isPro) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Padding(
      padding: margin,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: theme.colorScheme.primaryContainer,
          shape: const StadiumBorder(),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          child: Text(
            'Pro',
            style: theme.textTheme.labelMedium
                ?.copyWith(color: theme.colorScheme.onPrimaryContainer),
          ),
        ),
      ),
    );
  }
}

/// Leads to the paywall, and says how much of the free limits is used. For
/// those without Pro only.
class ProCard extends ConsumerWidget {
  const ProCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(entitlementsProvider).isPro) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    return Card.filled(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      color: colors.primaryContainer,
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        iconColor: colors.onPrimaryContainer,
        textColor: colors.onPrimaryContainer,
        leading: const Icon(Icons.workspace_premium_outlined),
        title: const Text('Get Pro'),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('No limits, and more ways to protect your vault'),
            for (final documents in [false, true])
              if (watchFreeUsage(ref, documents: documents) case final usage?)
                Text(usageText(usage, documents: documents)),
          ],
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => context.push('/pro'),
      ),
    );
  }
}

/// On the home screen, for those without Pro: what the open vault uses of the
/// free limits, in one line. Quiet until little is left.
class HomeProCard extends ConsumerWidget {
  const HomeProCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(entitlementsProvider).isPro) return const SizedBox.shrink();
    final media = watchFreeUsage(ref, documents: false);
    final documents = watchFreeUsage(ref, documents: true);
    final nearlyFull = watchNearlyFull(ref);
    final colors = Theme.of(context).colorScheme;
    // A restored vault can hold more than the limit.
    String count(FreeUsage usage) => usage.used > usage.limit
        ? '${usage.used}'
        : '${usage.used} of ${usage.limit}';
    return Card.filled(
      margin: const EdgeInsets.all(16),
      color:
          nearlyFull ? colors.secondaryContainer : colors.surfaceContainerHigh,
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        dense: true,
        leading: Icon(
          nearlyFull ? Icons.info_outline : Icons.workspace_premium_outlined,
        ),
        title: Text(
          media == null || documents == null
              ? 'Free version'
              : '${count(media)} items · '
                  '${count(documents)} documents',
        ),
        subtitle: Text(
          nearlyFull
              ? 'Get Pro to add as many as you like'
              : 'Get Pro for no limits and more protection',
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => context.push('/pro'),
      ),
    );
  }
}

/// Menu entry: the [ProCard], or that Pro is on.
class ProTile extends ConsumerWidget {
  const ProTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      ref.watch(entitlementsProvider).isPro
          ? ListTile(
              leading: const Icon(Icons.workspace_premium_outlined),
              title: const Text('Pro'),
              subtitle: const Text('On. No limits, and every feature'),
              onTap: () => context.push('/pro'),
            )
          : const ProCard();
}

/// Compares the free version with Pro and sells it. Pops with true once the
/// user has Pro, if it was opened by [requirePro].
class PaywallScreen extends ConsumerStatefulWidget {
  const PaywallScreen({this.feature, super.key});

  /// What the user wanted to do; null if they opened it themselves.
  final ProFeature? feature;

  @override
  ConsumerState<PaywallScreen> createState() => _PaywallScreenState();
}

class _PaywallScreenState extends ConsumerState<PaywallScreen> {
  ProPlan _plan = ProPlan.yearly;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // Finds what was bought before, on another phone or before a reinstall.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(ref.read(proProvider.notifier).refresh());
    });
  }

  void _say(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Future<void> _buy(ProPlan plan) async {
    setState(() => _busy = true);
    try {
      final result = await ref.read(proProvider.notifier).buy(plan);
      // Once it is bought, this screen says so or is gone.
      if (!mounted || ref.read(entitlementsProvider).isPro) return;
      switch (result) {
        case BuyResult.bought:
          _say(
            "$storeNameFirst hasn't confirmed your purchase yet. Tap Restore "
            'purchases in a moment.',
          );
        case BuyResult.failed:
          _say("That didn't work. $storeNameFirst did not confirm a purchase.");
        // The screen says that it is pending.
        case BuyResult.pending || BuyResult.cancelled:
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restore() async {
    setState(() => _busy = true);
    try {
      final reached = await ref.read(proProvider.notifier).restore();
      if (!mounted) return;
      ref.invalidate(proOffersProvider);
      if (!reached) {
        _say("$storeNameFirst can't be reached right now.");
      } else if (!ref.read(entitlementsProvider).isPro &&
          !ref.read(proProvider).isPending) {
        _say('There is no Pro purchase in the '
            '${onIPhone ? 'Apple' : 'Google'} account of this phone.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _manage() async {
    if (!await ref.read(proStoreProvider).manage() && mounted) {
      _say("$storeNameFirst couldn't be opened.");
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(entitlementsProvider, (previous, next) {
      if (!next.isPro || (previous?.isPro ?? false)) return;
      // On with what the user wanted to do.
      if (widget.feature != null &&
          (ModalRoute.of(context)?.isCurrent ?? false)) {
        context.pop(true);
      }
    });
    final isPro = ref.watch(entitlementsProvider).isPro;
    final offers = ref.watch(proOffersProvider).value ?? const [];
    final canBuy =
        !isPro && !ref.watch(proProvider).isPending && offers.isNotEmpty;
    return Scaffold(
      bottomNavigationBar: canBuy ? _buyBar(_chosen(offers)) : null,
      appBar: AppBar(title: const Text('Pro'), actions: const [LockButton()]),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: isPro ? _owned() : _forSale(),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _owned() {
    final isLifetime = ref.watch(proProvider).owned == Owned.lifetime;
    return [
      Text(
        'You have Pro',
        style: Theme.of(context).textTheme.headlineSmall,
      ),
      const SizedBox(height: 8),
      Text(
        isLifetime
            ? 'You bought it once, and it stays.'
            : 'It goes on until you cancel it in $storeName.',
      ),
      const SizedBox(height: 24),
      const _Comparison(),
      if (!isLifetime) ...[
        const SizedBox(height: 24),
        const Text(_afterwards),
        const SizedBox(height: 16),
        OutlinedButton(
          onPressed: _manage,
          child: Text('Manage in $storeName'),
        ),
      ],
    ];
  }

  static const _afterwards =
      'If a subscription ends, nothing is taken away: everything in your '
      'vault can still be opened, exported and backed up. A decoy vault, the '
      'calculator and reminders that are on stay on. Only new things need '
      'Pro again.';

  List<Widget> _forSale() {
    final status = ref.watch(proProvider);
    final offers = ref.watch(proOffersProvider);
    final theme = Theme.of(context).textTheme;
    final hasSubscriptions = status.owned == Owned.subscription ||
        ref.watch(proPlansProvider).any((plan) => plan != ProPlan.lifetime);
    return [
      Text(_title(widget.feature), style: theme.headlineSmall),
      if (_explanation(widget.feature) case final text?) ...[
        const SizedBox(height: 8),
        Text(text),
      ],
      if (!hasSubscriptions) ...[
        const SizedBox(height: 8),
        Text(
          'Pay once. No subscription.',
          style: theme.titleMedium
              ?.copyWith(color: Theme.of(context).colorScheme.primary),
        ),
      ],
      const _Usage(),
      if (status.owned == Owned.subscription) ...[
        const SizedBox(height: 16),
        const Text(
          'Your subscription has not been checked for a long time. Go online '
          'and tap Restore purchases.',
        ),
      ],
      const SizedBox(height: 24),
      const _Comparison(),
      const SizedBox(height: 24),
      if (status.isPending)
        Text(
          '$storeNameFirst is waiting for your payment. Pro turns on when it '
          'arrives.',
        )
      else
        ...switch (offers) {
          // With only one, the bar below says all there is to say.
          AsyncData(value: final offers) when offers.isNotEmpty => [
              if (offers.length > 1) _plans(offers),
            ],
          AsyncLoading() => const [
              Center(child: CircularProgressIndicator()),
            ],
          _ => [
              Text(
                "$storeNameFirst can't be reached right now, so there are no "
                'prices to show. Everything that is free works without it.',
              ),
              TextButton(
                onPressed: () => ref.invalidate(proOffersProvider),
                child: const Text('Try again'),
              ),
            ],
        },
      const SizedBox(height: 8),
      TextButton(
        onPressed: _busy ? null : _restore,
        child: const Text('Restore purchases'),
      ),
      const SizedBox(height: 16),
      if (hasSubscriptions) ...[
        Text(_afterwards, style: theme.bodySmall),
        const SizedBox(height: 8),
      ],
      Text(
        "$storeNameFirst handles the payment and can't see what's in your "
        "vault. Your order history there shows the app's name.",
        style: theme.bodySmall,
      ),
    ];
  }

  Widget _plans(List<ProOffer> offers) => RadioGroup<ProPlan>(
        groupValue: _chosen(offers).plan,
        onChanged: (plan) {
          if (plan != null && !_busy) setState(() => _plan = plan);
        },
        child: Column(
          children: [
            for (final offer in offers)
              RadioListTile(
                contentPadding: EdgeInsets.zero,
                value: offer.plan,
                title: Text(
                  switch (offer.plan) {
                    ProPlan.monthly => '${offer.price} a month',
                    ProPlan.yearly => '${offer.price} a year',
                    ProPlan.lifetime => '${offer.price} once',
                  },
                ),
                subtitle: switch (offer) {
                  ProOffer(plan: ProPlan.lifetime) =>
                    const Text('Yours for good, no subscription'),
                  ProOffer(:final trial?) => Text('First $trial free'),
                  _ => null,
                },
              ),
          ],
        ),
      );

  ProOffer _chosen(List<ProOffer> offers) =>
      offers.where((offer) => offer.plan == _plan).firstOrNull ?? offers.first;

  /// Always in view, with what the chosen plan costs. The list above it is
  /// longer than most screens.
  Widget _buyBar(ProOffer chosen) {
    final trial = chosen.trial;
    final price = chosen.price;
    final theme = Theme.of(context).textTheme;
    return Material(
      elevation: 3,
      child: SafeArea(
        top: false,
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (chosen.plan != ProPlan.lifetime) ...[
                    Text(
                      '${trial == null ? '' : 'Free for $trial, then '}'
                      '$price every '
                      '${chosen.plan == ProPlan.monthly ? 'month' : 'year'} '
                      'until you cancel. You can cancel at any time in '
                      '$storeName'
                      '${trial == null ? '' : ', also before the free '
                          'days are over'}.',
                      style: theme.bodySmall,
                    ),
                    const SizedBox(height: 8),
                  ],
                  FilledButton(
                    onPressed: _busy ? null : () => _buy(chosen.plan),
                    child: Text(
                      switch (chosen.plan) {
                        ProPlan.lifetime => 'Unlock Pro for $price',
                        _ when trial != null => 'Start free trial',
                        _ => 'Subscribe',
                      },
                      textAlign: TextAlign.center,
                    ),
                  ),
                  if (chosen.plan == ProPlan.lifetime) ...[
                    const SizedBox(height: 8),
                    Text(
                      'One payment, yours to keep',
                      textAlign: TextAlign.center,
                      style: theme.bodySmall,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

const _free = Entitlements(isPro: false);

String _title(ProFeature? feature) => switch (feature) {
      null => 'Keep everything in your vault',
      ProFeature.media => 'Your vault is full',
      // No count: a restored vault can hold more than the limit.
      ProFeature.documents => 'You have reached the free limit',
      ProFeature.camera => 'The camera is part of Pro',
      ProFeature.decoy => 'The decoy vault is part of Pro',
      ProFeature.disguise => 'The calculator disguise is part of Pro',
      ProFeature.textSearch => 'Searching the text is part of Pro',
      ProFeature.reminders => 'Reminders are part of Pro',
      ProFeature.safeCopy => 'Safe copies are part of Pro',
    };

/// What it is for, and what the user can do without Pro.
String? _explanation(ProFeature? feature) => switch (feature) {
      null => null,
      ProFeature.media =>
        'The free version holds ${_free.mediaLimit} photos, videos and files. '
            'To add more, get Pro or delete some until you have fewer than '
            '${_free.mediaLimit}.',
      ProFeature.documents =>
        'The free version holds ${_free.documentLimit} documents. To add '
            'another, get Pro or delete some until you have fewer than '
            '${_free.documentLimit}.',
      ProFeature.camera =>
        'It puts photos and videos straight into the vault, so they are never '
            "in the gallery. For free, use your phone's camera and import "
            'them.',
      ProFeature.decoy =>
        'A second vault with its own PIN, to open when someone makes you '
            'unlock the app.',
      ProFeature.disguise =>
        'The app looks and works like a calculator until you type your PIN.',
      ProFeature.textSearch =>
        'It finds a document by any word on its pages. Searching by name is '
            'free.',
      ProFeature.reminders => 'A notification before a document expires'
          '${hasExpiryWidget ? ', and a widget for your home screen' : ''}. '
          '"Expiring soon" at the top of your documents is free.',
      ProFeature.safeCopy =>
        'Black out parts of the pages, and print on the copy what it is '
            'for. Exporting the document as it is stays free.',
    };

/// How much of each free limit the open vault uses.
class _Usage extends ConsumerWidget {
  const _Usage();

  @override
  Widget build(BuildContext context, WidgetRef ref) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final documents in [false, true])
            if (watchFreeUsage(ref, documents: documents) case final usage?)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(usageText(usage, documents: documents)),
                    const SizedBox(height: 6),
                    // The text says it already.
                    ExcludeSemantics(
                      child: LinearProgressIndicator(
                        value: (usage.used / usage.limit).clamp(0, 1),
                        minHeight: 6,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ],
                ),
              ),
        ],
      );
}

/// What Pro adds, next to the free version.
class _Comparison extends ConsumerWidget {
  const _Comparison();

  static const double _proWidth = 76;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    // Null on phones that can't have it.
    final hasDisguise = ref.watch(disguisedProvider) != null;
    Widget value(Object value, {bool isPro = false}) {
      final color = isPro ? colors.onPrimaryContainer : colors.onSurfaceVariant;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
        child: Center(
          child: switch (value) {
            true => Icon(Icons.check, color: color, semanticLabel: 'Yes'),
            false => Icon(Icons.remove, color: color, semanticLabel: 'No'),
            // Smaller rather than broken in two when text is set large.
            _ => FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  '$value',
                  style: theme.textTheme.titleSmall?.copyWith(color: color),
                ),
              ),
          },
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Stack(
          children: [
            // Behind the whole Pro column.
            PositionedDirectional(
              top: 0,
              bottom: 0,
              end: 0,
              width: _proWidth,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.primaryContainer,
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
            ),
            Table(
              columnWidths: const {
                0: FlexColumnWidth(),
                1: FixedColumnWidth(48),
                2: FixedColumnWidth(_proWidth),
              },
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
              border: TableBorder(
                horizontalInside: BorderSide(color: colors.outlineVariant),
              ),
              children: [
                TableRow(
                  children: [
                    const SizedBox.shrink(),
                    value('Free'),
                    value('Pro', isPro: true),
                  ],
                ),
                for (final (icon, title, text, free) in [
                  (
                    Icons.photo_library_outlined,
                    'Photos, videos and files',
                    null,
                    _free.mediaLimit!,
                  ),
                  (
                    Icons.description_outlined,
                    'Documents',
                    null,
                    _free.documentLimit!,
                  ),
                  (
                    Icons.theater_comedy_outlined,
                    'Decoy vault',
                    'A second PIN opens a separate vault',
                    false,
                  ),
                  if (hasDisguise)
                    (
                      Icons.calculate_outlined,
                      'Calculator disguise',
                      'The app looks and works like a calculator',
                      false,
                    ),
                  (
                    Icons.photo_camera_outlined,
                    'Camera inside the vault',
                    'Photos and videos skip the gallery',
                    false,
                  ),
                  (
                    Icons.ios_share,
                    'Safe copies',
                    'Black out private details before you share a document',
                    false,
                  ),
                  (
                    Icons.notifications_outlined,
                    hasExpiryWidget
                        ? 'Expiry reminders and widget'
                        : 'Expiry reminders',
                    'Know before your passport runs out',
                    false,
                  ),
                  (
                    Icons.manage_search,
                    'Search the text in documents',
                    'Find one by any word on its pages',
                    false,
                  ),
                ])
                  TableRow(
                    children: [
                      _Benefit(icon, title, text),
                      value(free),
                      value(free is int ? 'No limit' : true, isPro: true),
                    ],
                  ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 16),
        const Text('Backup, restore and export are always free.'),
        const SizedBox(height: 8),
        Text(
          'Reminders ${hasExpiryWidget ? 'and the widget ' : ''}are off in a '
          'vault that has a decoy'
          '${hasDisguise ? ', and while the app is disguised' : ''}.',
          style: theme.textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _Benefit extends StatelessWidget {
  const _Benefit(this.icon, this.title, this.text);

  final IconData icon;
  final String title;
  final String? text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          Icon(icon, color: theme.colorScheme.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.titleSmall),
                if (text case final text?)
                  Text(
                    text,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
