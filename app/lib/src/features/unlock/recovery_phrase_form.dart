import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/secret_text_field.dart';
import 'package:vault/src/vault/vault_providers.dart';

const _wordCount = 24;

/// How many wrong words a message names.
const _maxNamed = 5;

/// The words in [text], in lower case. Everything that isn't a letter only
/// separates them, so numbers, dots and commas do no harm: "1.Apple, 2) pear."
/// is two words. Some keyboards type a dot for two spaces.
List<String> recoveryWords(String text) => text
    // Invisible characters, which would split a word.
    .replaceAll(RegExp(r'\p{Cf}', unicode: true), '')
    .toLowerCase()
    .split(RegExp(r'[^\p{L}\p{M}]+', unicode: true))
    .where((word) => word.isNotEmpty)
    .toList();

/// Names the words at [positions] (counted from 0), such as
/// `word 3 ("aple")`. Only for the screen that already shows them.
String _name(List<String> words, List<int> positions) {
  final named = [
    for (final i in positions.take(_maxNamed)) '${i + 1} ("${words[i]}")',
  ];
  final more = positions.length - named.length;
  if (more > 0) named.add('$more more');
  final list = named.length == 1
      ? named.single
      : '${named.sublist(0, named.length - 1).join(', ')} and ${named.last}';
  return positions.length == 1 ? 'Word $list' : 'Words $list';
}

/// For typed [words] that are not on the list of words a phrase can have.
String unknownWordsMessage(List<String> words, List<int> positions) =>
    positions.length == 1
        ? "${_name(words, positions)} isn't a word we use. Check its spelling "
            'against your paper.'
        : "${_name(words, positions)} aren't words we use. Check their "
            'spelling against your paper.';

/// For typed [words] that differ from the phrase just shown.
String differentWordsMessage(List<String> words, List<int> positions) =>
    positions.length == 1
        ? "${_name(words, positions)} isn't the word we showed you. If your "
            'paper says the same, correct it there too.'
        : "${_name(words, positions)} aren't the words we showed you. If your "
            'paper says the same, correct it there too.';

/// A field for the 24 recovery words.
class RecoveryPhraseForm extends ConsumerStatefulWidget {
  const RecoveryPhraseForm({
    required this.message,
    required this.submitLabel,
    required this.busy,
    required this.onSubmit,
    this.initialText = '',
    this.onChanged,
    this.checkList = true,
    super.key,
  });

  /// Shown above the field.
  final String message;
  final String submitLabel;
  final bool busy;

  /// Tries the 24 words, in lower case and separated by single spaces.
  /// Returns why they failed, or `null` if they were right.
  final Future<String?> Function(String words) onSubmit;

  final String initialText;
  final ValueChanged<String>? onChanged;

  /// Whether to name words that no phrase can have, before [onSubmit].
  final bool checkList;

  @override
  ConsumerState<RecoveryPhraseForm> createState() => _RecoveryPhraseFormState();
}

class _RecoveryPhraseFormState extends ConsumerState<RecoveryPhraseForm> {
  late final _phrase = TextEditingController(text: widget.initialText);
  late int _count = recoveryWords(widget.initialText).length;
  String? _error;

  @override
  void dispose() {
    _phrase
      ..clear()
      ..dispose();
    super.dispose();
  }

  /// Why [words] can't be right, before trying them.
  String? _problem(List<String> words) {
    final unknown = widget.checkList
        ? ref
            .read(vaultRepositoryProvider)
            .unknownRecoveryWords(words.join(' '))
        : const <int>[];
    final count = words.length;
    final lines = [
      if (count < _wordCount) _tooFew(count),
      if (count > _wordCount) _tooMany(count),
      if (unknown.isNotEmpty) unknownWordsMessage(words, unknown),
    ];
    return lines.isEmpty ? null : lines.join('\n');
  }

  static String _tooFew(int count) => 'Type all $_wordCount words. '
      '${count == 1 ? 'This is 1.' : 'These are $count.'}';

  static String _tooMany(int count) =>
      'These are $count words, but there should be $_wordCount. Look for one '
      'that is split in two or typed twice.';

  Future<void> _submit() async {
    final words = recoveryWords(_phrase.text);
    final problem = _problem(words);
    setState(() => _error = problem);
    if (problem != null) return;
    // The text stays in the field on failure: retyping 24 words because of
    // one typo would be cruel.
    final error = await widget.onSubmit(words.join(' '));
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
          onChanged: (text) {
            widget.onChanged?.call(text);
            setState(() {
              _count = recoveryWords(text).length;
              _error = null;
            });
          },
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
          // Also with too few words: tapping it says what is missing.
          onPressed: busy ? null : _submit,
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
