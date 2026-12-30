import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/reminders/reminders.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// How long the store's last answer is good for before it is asked again.
const kAskStoreEvery = Duration(days: 1);

/// How long a subscription goes on while the store can't be reached. The
/// store doesn't tell the app when a subscription ends.
const kSubscriptionOffline = Duration(days: 30);

@immutable
class ProStatus {
  const ProStatus({
    this.owned = Owned.nothing,
    this.isActive = false,
    this.isPending = false,
  });

  /// What was bought, as far as known. A subscription that couldn't be
  /// checked for too long is here, but not active.
  final Owned owned;

  /// Whether the paid features are on.
  final bool isActive;

  /// Whether a payment is still on its way.
  final bool isPending;
}

/// Whether the user has Pro. It belongs to the phone and its Google account,
/// not to a vault, so it looks the same in a decoy.
///
/// The store is asked when a vault is first opened after an install, so that
/// Pro comes back by itself, and on the paywall. After that at most once a day
/// while they have Pro, and not at all without it.
final NotifierProvider<ProController, ProStatus> proProvider =
    NotifierProvider<ProController, ProStatus>(ProController.new);

class ProController extends Notifier<ProStatus> {
  ProRecord? _record;

  /// Completes once what was remembered has been read.
  late Future<void> ready;

  ProStore get _store => ref.read(proStoreProvider);
  DateTime get _now => ref.read(clockProvider)();

  @override
  ProStatus build() {
    ref
      ..watch(proStoreProvider).listen(() => unawaited(refresh()))
      ..listen(vaultControllerProvider, (previous, next) {
        if (next is VaultUnlocked) unawaited(_checkIfDue());
      });
    ready = _load();
    return const ProStatus();
  }

  Future<void> _load() async {
    final record = await _store.load();
    // A refresh that was faster knows better.
    if (!ref.mounted || _record != null) return;
    _record = record;
    state = _status();
  }

  Future<void> _checkIfDue() async {
    await ready;
    if (!ref.mounted) return;
    final record = _record;
    // A new install, or the store has never answered. Pro may have been bought
    // before a reinstall or on another phone.
    if (record == null) {
      await refresh();
      return;
    }
    final age = _now.difference(record.confirmedAt);
    final isDue = record.owned != Owned.nothing &&
        // Negative if the phone's clock was set back.
        (age >= kAskStoreEvery || age.isNegative);
    if (isDue || record.askAgain) await refresh();
  }

  /// Asks the store what the user has. Returns false if it can't be reached;
  /// then what was known before goes on for a while.
  Future<bool> refresh() async {
    try {
      final answer = await _store.owned();
      if (!ref.mounted) return true;
      // Right after an install, the store may not know of a purchase yet. So
      // the first "nothing" is checked once more, at the next unlock.
      final isFirstNothing = _record == null && answer.owned == Owned.nothing;
      await _remember(
        ProRecord(
          owned: answer.owned,
          confirmedAt: _now,
          askAgain: !answer.settled || isFirstNothing,
        ),
        isPending: answer.pending,
      );
      return true;
    } on StoreUnavailable {
      if (ref.mounted) state = _status(isPending: state.isPending);
      return false;
    }
  }

  /// Buys [plan] on the store's own screen.
  Future<BuyResult> buy(ProPlan plan) async {
    await ready;
    // If the app is closed before the store answers, the next unlock finds
    // out: a purchase that the app never confirms is refunded after 3 days.
    final before = _record;
    await _remember(
      ProRecord(
        owned: before?.owned ?? Owned.nothing,
        confirmedAt: before?.confirmedAt ?? _now,
        askAgain: true,
      ),
      isPending: state.isPending,
    );
    final result = await ref
        .read(vaultControllerProvider.notifier)
        .whileAway(() => _store.buy(plan));
    if (!ref.mounted) return result;
    switch (result) {
      case BuyResult.bought || BuyResult.pending:
        await refresh();
      case BuyResult.cancelled:
        if (before != null) {
          await _remember(before, isPending: state.isPending);
        }
      case BuyResult.failed:
      // It may have gone through all the same, so keep asking.
    }
    return result;
  }

  Future<void> _remember(ProRecord record, {required bool isPending}) async {
    _record = record;
    state = _status(isPending: isPending);
    await _store.save(record);
  }

  ProStatus _status({bool isPending = false}) {
    final record = _record;
    if (record == null) return const ProStatus();
    return ProStatus(
      owned: record.owned,
      isPending: isPending,
      isActive: switch (record.owned) {
        Owned.nothing => false,
        Owned.lifetime => true,
        Owned.subscription =>
          _now.difference(record.confirmedAt) <= kSubscriptionOffline,
      },
    );
  }
}
