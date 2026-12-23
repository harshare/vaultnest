import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/about/legal_text.dart';
import 'package:vault/src/features/vault/lock_button.dart';

/// The policy is a copy of `docs/privacy-policy.md` that comes with the app,
/// so it can be read without the internet.
final privacyPolicyProvider = FutureProvider<String>(
  (ref) => rootBundle.loadString('assets/privacy-policy.md'),
);

/// Menu entry.
class PrivacyPolicyTile extends StatelessWidget {
  const PrivacyPolicyTile({super.key});

  @override
  Widget build(BuildContext context) => ListTile(
        leading: const Icon(Icons.privacy_tip_outlined),
        title: const Text('Privacy policy'),
        subtitle: const Text('What the app keeps, and what leaves your phone'),
        onTap: () => context.push('/privacy-policy'),
      );
}

class PrivacyPolicyScreen extends ConsumerWidget {
  const PrivacyPolicyScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final policy = ref.watch(privacyPolicyProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Privacy policy'),
        actions: const [LockButton()],
      ),
      body: SafeArea(
        child: switch (policy) {
          AsyncData(:final value) => SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
              child: LegalText(value),
            ),
          AsyncError() =>
            const Center(child: Text("The policy couldn't be opened.")),
          _ => const Center(child: CircularProgressIndicator()),
        },
      ),
    );
  }
}
