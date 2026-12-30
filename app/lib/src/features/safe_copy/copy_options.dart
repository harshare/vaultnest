import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/dates/dates.dart';
import 'package:vault/src/features/documents/document_form.dart';
import 'package:vault/src/features/safe_copy/stamp.dart';

/// How a copy is made.
@immutable
class CopyOptions {
  const CopyOptions({this.purpose = '', this.asPdf = true});

  /// What the copy is for. Empty prints nothing.
  final String purpose;

  /// Otherwise as a picture.
  final bool asPdf;
}

/// Asks what a copy is for and, if it [canBePicture], in which format it
/// should be. Returns null if the user goes back.
Future<CopyOptions?> showCopyOptions(
  BuildContext context, {
  required CopyOptions options,
  required bool canBePicture,
  required DateTime today,
}) =>
    showModalBottomSheet<CopyOptions>(
      context: context,
      isScrollControlled: true,
      builder: (context) => _OptionsSheet(
        options: options,
        canBePicture: canBePicture,
        today: today,
      ),
    );

class _OptionsSheet extends StatefulWidget {
  const _OptionsSheet({
    required this.options,
    required this.canBePicture,
    required this.today,
  });

  final CopyOptions options;
  final bool canBePicture;
  final DateTime today;

  @override
  State<_OptionsSheet> createState() => _OptionsSheetState();
}

class _OptionsSheetState extends State<_OptionsSheet> {
  /// Longer texts would be printed too small to read.
  static const _longest = 60;

  late final _purpose = TextEditingController(text: widget.options.purpose);
  late bool _asPdf = widget.options.asPdf;

  @override
  void dispose() {
    _purpose.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24) +
            EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('What is this copy for?', style: textTheme.titleLarge),
            const SizedBox(height: 8),
            const Text(
              'It is printed across every page, so that the copy is of little '
              'use for anything else. Leave it empty to print nothing.',
            ),
            const SizedBox(height: 16),
            DocumentTextField(
              key: const Key('copy-purpose'),
              controller: _purpose,
              label: 'Purpose',
              hint: 'tenancy application',
              capitalization: TextCapitalization.none,
              maxLength: _longest,
            ),
            const SizedBox(height: 8),
            ListenableBuilder(
              listenable: _purpose,
              builder: (context, _) => Text(
                stampText(_purpose.text, formatDate(context, widget.today)) ??
                    'Nothing is printed',
                style: textTheme.titleMedium,
              ),
            ),
            if (widget.canBePicture) ...[
              const SizedBox(height: 16),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: true, label: Text('PDF')),
                  ButtonSegment(value: false, label: Text('Picture')),
                ],
                selected: {_asPdf},
                onSelectionChanged: (chosen) =>
                    setState(() => _asPdf = chosen.single),
              ),
            ],
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: () => Navigator.of(context).pop(
                  CopyOptions(purpose: _purpose.text.trim(), asPdf: _asPdf),
                ),
                child: const Text('Make the copy'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
