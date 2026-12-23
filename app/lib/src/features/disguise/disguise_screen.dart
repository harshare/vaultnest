import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/entitlements/paywall.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// Menu entry. Hidden where the icon can't be changed. The disguise
/// belongs to the phone, so every vault shows the same.
class DisguiseTile extends ConsumerWidget {
  const DisguiseTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(disguisedProvider);
    if (on == null) return const SizedBox.shrink();
    return ListTile(
      leading: const Icon(Icons.calculate_outlined),
      title: const Text('Calculator disguise'),
      subtitle: Text(
        '${on ? 'On' : 'Off'}. Makes the app look like a calculator',
      ),
      trailing: on ? null : const ProBadge(),
      onTap: () => context.push('/disguise'),
    );
  }
}

/// Explains the disguise and switches it.
class DisguiseScreen extends ConsumerStatefulWidget {
  const DisguiseScreen({super.key});

  @override
  ConsumerState<DisguiseScreen> createState() => _DisguiseScreenState();
}

class _DisguiseScreenState extends ConsumerState<DisguiseScreen> {
  bool _busy = false;

  Future<void> _set({required bool on}) async {
    // Turning it off is always free.
    if (on && !await requirePro(context, ProFeature.disguise)) return;
    if (!mounted) return;
    setState(() => _busy = true);
    final disguise = ref.read(disguiseProvider);
    final messenger = ScaffoldMessenger.of(context);
    // First, because the app may close before it could lock by itself. This
    // screen is gone after it.
    await ref.read(vaultControllerProvider.notifier).lock();
    if (await disguise.set(on: on)) return;
    messenger.showSnackBar(
      const SnackBar(content: Text("The icon couldn't be changed.")),
    );
  }

  @override
  Widget build(BuildContext context) {
    final on = ref.watch(disguisedProvider) ?? false;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Calculator disguise'),
        actions: const [LockButton()],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const Text(
              'The app gets a calculator icon, is called "Calculator" and '
              'opens as a calculator that works.',
            ),
            const SizedBox(height: 16),
            const _Step(
              Icons.dialpad,
              'To open the vault, type your PIN and then =.',
            ),
            const _Step(
              Icons.touch_app_outlined,
              'Press and hold = for the usual unlock screen. You need it for '
              'a pattern, a passphrase, biometrics or your recovery phrase, '
              'and after too many wrong PINs.',
            ),
            const SizedBox(height: 16),
            const Text(
              'It only fools a quick look. Your PIN is readable while you '
              "type it. The phone's app settings and the app store still show "
              'the real name. So does the menu you get by tapping the '
              "calculator's icon in recent apps, and a screen reader says it "
              'there. Screenshots of the calculator stay black.',
            ),
            const SizedBox(height: 16),
            const Text(
              'While it is on, you get no reminders about documents that '
              'expire, and the widget is taken off your home screen: Android '
              "would show both with the app's real name.",
            ),
            const SizedBox(height: 24),
            Text(
              on
                  ? 'The app closes. Open it again from its usual icon.'
                  : 'The app closes. Open it again from the calculator icon, '
                      'which can take a few seconds to appear and may be '
                      'in a different place.',
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _busy ? null : () => _set(on: !on),
              child: Text(on ? 'Turn off' : 'Turn on'),
            ),
          ],
        ),
      ),
    );
  }
}

class _Step extends StatelessWidget {
  const _Step(this.icon, this.text);

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(icon),
        title: Text(text),
      );
}
