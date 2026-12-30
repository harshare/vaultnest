import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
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
  const ProBadge({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      ref.watch(entitlementsProvider).isPro
          ? const SizedBox.shrink()
          : Text('Pro', style: Theme.of(context).textTheme.labelMedium);
}

/// Menu entry. Without Pro, it also says how much of the limits is used.
class ProTile extends ConsumerWidget {
  const ProTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => ListTile(
        leading: const Icon(Icons.workspace_premium_outlined),
        title: const Text('Pro'),
        subtitle: ref.watch(entitlementsProvider).isPro
            ? const Text('On. No limits, and every feature')
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('No limits, and more ways to protect your vault'),
                  for (final documents in [false, true])
                    if (watchFreeUsage(ref, documents: documents)
                        case final usage?)
                      Text(usageText(usage, documents: documents)),
                ],
              ),
        onTap: () => context.push('/pro'),
      );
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
        '$storeNameFirst handles the payment. It learns that you bought Pro, '
        "and lists it with the app's name in your order history. It learns "
        'nothing about what is in your vault.',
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
                  Text(
                    switch (chosen.plan) {
                      ProPlan.lifetime => '$price, paid once.',
                      final plan =>
                        '${trial == null ? '' : 'Free for $trial, then '}'
                            '$price every '
                            '${plan == ProPlan.monthly ? 'month' : 'year'} '
                            'until you cancel. You can cancel at any time in '
                            '$storeName'
                            '${trial == null ? '' : ', also before the free '
                                'days are over'}.',
                    },
                    style: chosen.plan == ProPlan.lifetime
                        ? theme.titleMedium
                        : theme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  FilledButton(
                    onPressed: _busy ? null : () => _buy(chosen.plan),
                    child: Text(
                      switch (chosen.plan) {
                        ProPlan.lifetime => 'Buy Pro',
                        _ when trial != null => 'Start free trial',
                        _ => 'Subscribe',
                      },
                    ),
                  ),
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
      null => 'Get more from your vault',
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

class _Comparison extends StatelessWidget {
  const _Comparison();

  @override
  Widget build(BuildContext context) {
    final header = Theme.of(context).textTheme.titleSmall;
    final color = Theme.of(context).colorScheme.outlineVariant;
    Widget cell(Widget child, {bool isFirst = false}) => Padding(
          padding: EdgeInsets.fromLTRB(isFirst ? 0 : 8, 8, 0, 8),
          child: isFirst ? child : Center(child: child),
        );
    Widget value(Object value) => switch (value) {
          true => const Icon(Icons.check, size: 20, semanticLabel: 'Yes'),
          false => const Icon(Icons.remove, size: 20, semanticLabel: 'No'),
          _ => Text('$value', textAlign: TextAlign.center),
        };
    return Table(
      columnWidths: const {
        0: FlexColumnWidth(),
        1: FixedColumnWidth(64),
        2: FixedColumnWidth(88),
      },
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      border: TableBorder(horizontalInside: BorderSide(color: color)),
      children: [
        TableRow(
          children: [
            const SizedBox.shrink(),
            cell(Text('Free', style: header)),
            cell(Text('Pro', style: header)),
          ],
        ),
        for (final (label, free, pro) in <(String, Object, Object)>[
          if (hasBackup) ('Encrypted backup and restore', true, true),
          ('Opening and exporting your files', true, true),
          ('Photos, videos and files', _free.mediaLimit!, 'No limit'),
          ('Documents', _free.documentLimit!, 'No limit'),
          ('Camera inside the vault', false, true),
          ('Decoy vault', false, true),
          if (hasDisguise) ('Calculator disguise', false, true),
          ('Search the text in documents', false, true),
          (
            hasExpiryWidget
                ? 'Expiry reminders and widget'
                : 'Expiry reminders',
            false,
            true,
          ),
          ('Safe copies of documents', false, true),
        ])
          TableRow(
            children: [
              cell(Text(label), isFirst: true),
              cell(value(free)),
              cell(value(pro)),
            ],
          ),
      ],
    );
  }
}
