import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/security/keep_awake.dart';

/// How a run of [showProgressSheet] went.
class ProgressResult {
  const ProgressResult({required this.failed, required this.stopped});

  /// Items that failed. The others were still tried.
  final int failed;

  /// Whether the user stopped it before the end.
  final bool stopped;
}

/// Runs [step] for each of [count] items behind a sheet that shows how far
/// it is. The screen stays on, and the sheet can't be swiped away.
///
/// [step] throws [TransferException] if an item fails. [onStop] is called
/// when the user taps Stop, to cut the current item short.
///
/// Returns null if the vault locked meanwhile.
Future<ProgressResult?> showProgressSheet(
  BuildContext context, {
  required String title,
  required int count,
  required Future<void> Function(int index, void Function(double) onProgress)
      step,
  Future<void> Function()? onStop,
}) =>
    showModalBottomSheet<ProgressResult>(
      context: context,
      isDismissible: false,
      enableDrag: false,
      builder: (context) => _ProgressSheet(
        title: title,
        count: count,
        step: step,
        onStop: onStop,
      ),
    );

class _ProgressSheet extends StatefulWidget {
  const _ProgressSheet({
    required this.title,
    required this.count,
    required this.step,
    required this.onStop,
  });

  final String title;
  final int count;
  final Future<void> Function(int, void Function(double)) step;
  final Future<void> Function()? onStop;

  @override
  State<_ProgressSheet> createState() => _ProgressSheetState();
}

class _ProgressSheetState extends State<_ProgressSheet> {
  int _index = 0;
  double _fraction = 0;
  bool _stopping = false;

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  Future<void> _run() async {
    var failed = 0;
    for (var i = 0; i < widget.count && !_stopping; i++) {
      if (!mounted) return;
      setState(() {
        _index = i;
        _fraction = 0;
      });
      try {
        await widget.step(i, (fraction) {
          if (mounted) setState(() => _fraction = fraction);
        });
      } on TransferException catch (e) {
        if (e.reason == TransferFailure.locked) {
          // The unlock screen has replaced this one, or is about to.
          _close(null);
          return;
        }
        if (e.reason == TransferFailure.cancelled) break;
        failed++;
      }
    }
    _close(ProgressResult(failed: failed, stopped: _stopping));
  }

  /// Closes this sheet, unless a lock is already removing it. Popping then
  /// would hit the unlock screen.
  void _close(ProgressResult? result) {
    if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
      Navigator.of(context).pop(result);
    }
  }

  void _stop() {
    setState(() => _stopping = true);
    unawaited(widget.onStop?.call());
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return PopScope(
      canPop: false,
      child: KeepAwake(
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(widget.title, style: textTheme.titleLarge),
                const SizedBox(height: 16),
                LinearProgressIndicator(
                  value: (_index + _fraction) / widget.count,
                ),
                const SizedBox(height: 8),
                Text('${_index + 1} of ${widget.count}'),
                const SizedBox(height: 16),
                Text(
                  'Keep the app open. Leaving it locks the vault and stops '
                  'this.',
                  style: textTheme.bodySmall,
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: _stopping ? null : _stop,
                    child: Text(_stopping ? 'Stopping…' : 'Stop'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
