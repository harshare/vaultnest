import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/secret_text_field.dart';

const _wordCount = 24;

/// A field for the 24 recovery words.
class RecoveryPhraseForm extends StatefulWidget {
  const RecoveryPhraseForm({
    required this.message,
    required this.submitLabel,
    required this.busy,
    required this.onSubmit,
    super.key,
  });

  /// Shown above the field.
  final String message;
  final String submitLabel;
  final bool busy;

  /// Tries the words, separated by single spaces. Returns why they failed,
  /// or `null` if they were right.
  final Future<String?> Function(String words) onSubmit;

  @override
  State<RecoveryPhraseForm> createState() => _RecoveryPhraseFormState();
}

class _RecoveryPhraseFormState extends State<RecoveryPhraseForm> {
  final _phrase = TextEditingController();
  int _count = 0;
  String? _error;

  @override
  void dispose() {
    _phrase
      ..clear()
      ..dispose();
    super.dispose();
  }

  static List<String> _words(String text) =>
      text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();

  Future<void> _submit() async {
    setState(() => _error = null);
    // The text stays in the field on failure: retyping 24 words because of
    // one typo would be cruel.
    final error = await widget.onSubmit(_words(_phrase.text).join(' '));
    if (mounted) setState(() => _error = error);
  }

  @override
  Widget build(BuildContext context) {
    final busy = widget.busy;
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(widget.message),
        const SizedBox(height: 24),
        SecretTextField(
          key: const Key('recovery'),
          controller: _phrase,
          label: 'Recovery phrase',
          obscureText: false,
          maxLines: 6,
          enabled: !busy,
          onChanged: (text) => setState(() {
            _count = _words(text).length;
            _error = null;
          }),
        ),
        const SizedBox(height: 8),
        Text(
          '$_count of $_wordCount words',
          style: theme.textTheme.bodySmall,
        ),
        if (_error case final error?) ...[
          const SizedBox(height: 12),
          Text(error, style: TextStyle(color: theme.colorScheme.error)),
        ],
        const SizedBox(height: 24),
        FilledButton(
          onPressed: busy || _count != _wordCount ? null : _submit,
          child: busy
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(widget.submitLabel),
        ),
      ],
    );
  }
}
