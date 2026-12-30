import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/decoy/decoy_screen.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/entitlements/paywall.dart';
import 'package:vault/src/features/reminders/reminder_service.dart';
import 'package:vault/src/features/reminders/reminders.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/on_iphone.dart';
import 'package:vault/src/rust/api/expiry.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Reminders and the widget: what the vault's documents may show while it is
/// locked.
class RemindersScreen extends ConsumerStatefulWidget {
  const RemindersScreen({super.key});

  @override
  ConsumerState<RemindersScreen> createState() => _RemindersScreenState();
}

class _RemindersScreenState extends ConsumerState<RemindersScreen> {
  static const _choices = [180, 90, 60, 30, 14, 7, 1, 0];

  bool _busy = false;

  Future<void> _save(
    ExpirySettings now, {
    bool? remind,
    List<int>? daysBefore,
    ExpiryWidget? widget,
  }) async {
    // What is on can be changed and turned off without Pro.
    final isNew = (remind ?? false) ||
        (now.widget == ExpiryWidget.off &&
            (widget ?? ExpiryWidget.off) != ExpiryWidget.off);
    if (isNew && !await requirePro(context, ProFeature.reminders)) return;
    if (!mounted) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    try {
      if (remind ?? false) {
        // The phone's question puts the app in the background.
        final allowed = await container
            .read(vaultControllerProvider.notifier)
            .whileAway(container.read(reminderServiceProvider).request);
        container.invalidate(remindersAllowedProvider);
        if (!allowed) return;
      }
      await container.read(vaultRepositoryProvider).setExpirySettings(
            ExpirySettings(
              remind: remind ?? now.remind,
              daysBefore: daysBefore == null
                  ? now.daysBefore
                  : Uint16List.fromList(daysBefore),
              widget: widget ?? now.widget,
            ),
          );
      container.invalidate(expirySettingsProvider);
      // The new settings are shown before the switches work again.
      await container.read(expirySettingsProvider.future);
    } on VaultException catch (e) {
      // After a lock the unlock screen is showing, so say nothing.
      if (e.code != VaultError.locked) {
        messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(content: Text("That couldn't be saved.")),
          );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(expirySettingsProvider).value;
    final hasDecoy = ref.watch(hasDecoyProvider).value;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Reminders'),
        actions: const [LockButton()],
      ),
      body: settings == null || hasDecoy == null
          ? const Center(child: CircularProgressIndicator())
          : SafeArea(
              child: ListView(
                padding: const EdgeInsets.symmetric(vertical: 8),
                children: _content(settings, hasDecoy: hasDecoy),
              ),
            ),
    );
  }

  List<Widget> _content(ExpirySettings settings, {required bool hasDecoy}) {
    final enabled = !_busy && !hasDecoy;
    final theme = Theme.of(context).textTheme;
    final days = {...settings.daysBefore};
    return [
      if (hasDecoy)
        _Note(
          'Reminders ${hasExpiryWidget ? 'and the widget ' : ''}are off for '
          'this vault as long as it has a decoy. '
          "They would be about documents that aren't in the decoy, "
          'and give this vault away. You can turn them on in the decoy. '
          'Documents still shows here what expires soon.',
        ),
      if (ref.watch(disguisedProvider) ?? false)
        const _Note(
          'While the app is disguised as a calculator, there are no '
          'notifications and no widget: Android would show them with the '
          "app's real name.",
        ),
      if (ref.watch(remindersAllowedProvider).value == false && !hasDecoy)
        _Note(
          "${onIPhone ? 'iOS' : 'Android'} doesn't let this app show "
          'notifications'
          '${settings.remind ? ', so you get no reminders' : ' yet'}.',
          action: TextButton(
            onPressed: () =>
                unawaited(ref.read(reminderServiceProvider).openSettings()),
            child: const Text('Open settings'),
          ),
        ),
      SwitchListTile(
        value: settings.remind,
        onChanged:
            enabled ? (on) => unawaited(_save(settings, remind: on)) : null,
        title: Row(
          children: [
            const Expanded(child: Text('Remind me before documents expire')),
            // Turning it off is free.
            if (!settings.remind)
              const ProBadge(margin: EdgeInsets.only(left: 8)),
          ],
        ),
        subtitle: Text(
          'A notification says that a document expires, but never which one '
          'or what kind. It comes in the morning'
          '${onIPhone ? '' : ', or later if Android is saving battery'}.',
        ),
      ),
      if (settings.remind)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: Wrap(
            spacing: 8,
            children: [
              for (final day
                  in {..._choices, ...days}.toList()
                    ..sort((a, b) => b.compareTo(a)))
                FilterChip(
                  label: Text(
                    switch (day) {
                      0 => 'On the day',
                      1 => '1 day before',
                      _ => '$day days before',
                    },
                  ),
                  selected: days.contains(day),
                  // Without any day, turn them off with the switch.
                  onSelected:
                      !enabled || (days.length == 1 && days.first == day)
                          ? null
                          : (on) => unawaited(
                                _save(
                                  settings,
                                  daysBefore: [
                                    for (final d in days)
                                      if (d != day) d,
                                    if (on) day,
                                  ],
                                ),
                              ),
                ),
            ],
          ),
        ),
      if (hasExpiryWidget) ..._widgetChoices(settings, enabled: enabled),
      if (!hasDecoy)
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text(_whatIsKept(settings), style: theme.bodySmall),
        ),
    ];
  }

  static String _whatIsKept(ExpirySettings settings) => onIPhone
      ? 'For this, iOS keeps the days on which to remind you outside the '
          'vault, and not encrypted. It gets nothing else: no names, and not '
          'how many documents. With reminders off, they are deleted.'
      : 'For this, the expiry dates '
          '${settings.widget == ExpiryWidget.names ? 'and names ' : ''}are '
          'also kept outside the vault, encrypted with a key that stays on '
          "this phone. That is weaker than the vault's own protection. With "
          'reminders off and the widget on "Nothing", they are deleted.';

  List<Widget> _widgetChoices(
    ExpirySettings settings, {
    required bool enabled,
  }) {
    final theme = Theme.of(context).textTheme;
    return [
      const Divider(),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: Row(
          children: [
            Flexible(
              child: Semantics(
                header: true,
                child: Text('Home screen widget', style: theme.titleMedium),
              ),
            ),
            if (settings.widget == ExpiryWidget.off)
              const ProBadge(margin: EdgeInsets.only(left: 8)),
          ],
        ),
      ),
      const Padding(
        padding: EdgeInsets.symmetric(horizontal: 16),
        child: Text(
          'It shows how many documents expire in the next $kSoonDays days. '
          "Choose what it may show, then add it from your home screen's list "
          'of widgets.',
        ),
      ),
      Padding(
        padding: const EdgeInsets.all(16),
        child: SegmentedButton<ExpiryWidget>(
          segments: const [
            ButtonSegment(value: ExpiryWidget.off, label: Text('Nothing')),
            ButtonSegment(value: ExpiryWidget.count, label: Text('Number')),
            ButtonSegment(value: ExpiryWidget.names, label: Text('Names')),
          ],
          selected: {settings.widget},
          onSelectionChanged: enabled
              ? (chosen) => unawaited(_save(settings, widget: chosen.first))
              : null,
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Text(
          switch (settings.widget) {
            ExpiryWidget.off => 'The widget says nothing about your documents.',
            ExpiryWidget.count =>
              'Anyone who sees your home screen can read the number.',
            ExpiryWidget.names =>
              'Anyone who sees your home screen can read the names of these '
                  'documents, also while the vault is locked.',
          },
        ),
      ),
    ];
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text, {this.action});

  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Card(
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [Text(text), if (action case final action?) action],
          ),
        ),
      );
}
