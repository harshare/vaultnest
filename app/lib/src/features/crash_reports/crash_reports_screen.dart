import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/crash_reports/crash_reports.dart';
import 'package:vault/src/features/vault/lock_button.dart';

/// Menu entry. Hidden where there are no reports.
class CrashReportsTile extends ConsumerWidget {
  const CrashReportsTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(crashReportsOnProvider).value;
    if (on == null) return const SizedBox.shrink();
    return ListTile(
      leading: const Icon(Icons.bug_report_outlined),
      title: const Text('Crash reports'),
      subtitle: Text(
        '${on ? 'On' : 'Off'}. Notes where the app went wrong, and stays on '
        'this phone',
      ),
      onTap: () => context.push('/crash-reports'),
    );
  }
}

/// Switches crash reports and shows them in full, so that the user knows what
/// they would share.
class CrashReportsScreen extends ConsumerWidget {
  const CrashReportsScreen({super.key});

  Future<void> _change(WidgetRef ref, Future<void> Function() change) async {
    final container = ProviderScope.containerOf(ref.context, listen: false);
    await change();
    container
      ..invalidate(crashReportsOnProvider)
      ..invalidate(crashReportListProvider);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final service = ref.watch(crashReportsProvider);
    final on = ref.watch(crashReportsOnProvider).value ?? false;
    final reports = ref.watch(crashReportListProvider).value ?? const [];
    final theme = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Crash reports'),
        actions: const [LockButton()],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            SwitchListTile(
              value: on,
              onChanged: (on) =>
                  unawaited(_change(ref, () => service.set(on: on))),
              title: const Text('Keep crash reports on this phone'),
              subtitle: const Text(
                'If something goes wrong in the app, it notes where in its '
                'code that was. Turning this off deletes the reports.',
              ),
            ),
            const _Note(
              'A report has the date, the versions of the app and of Android, '
              'the kind of error and places in the code. It never has names, '
              'text, photos or anything else from a vault, and not what an '
              'error said.',
            ),
            const _Note(
              'The app never sends them. You can read them here and share '
              'them yourself, for example by email with the address in the '
              'app store.',
            ),
            const _Note(
              'Android also has crash reports of its own. They go to Google if '
              "you allowed that in the phone's settings, whatever you choose "
              'here. This app keeps what its errors say out of those too.',
            ),
            if (on) ...[
              const Divider(),
              if (reports.isEmpty) const _Note('No reports so far.'),
              for (final report in reports.reversed)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Text(
                    report,
                    style: theme.bodySmall?.copyWith(fontFamily: 'monospace'),
                  ),
                ),
              if (reports.isNotEmpty) ...[
                const _Note('The vault locks when you leave this app.'),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Wrap(
                    spacing: 12,
                    children: [
                      FilledButton(
                        onPressed: () => unawaited(service.share()),
                        child: const Text('Share reports'),
                      ),
                      TextButton(
                        onPressed: () => unawaited(_change(ref, service.clear)),
                        child: const Text('Delete reports'),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Text(text),
      );
}
