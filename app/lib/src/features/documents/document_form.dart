import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/dates/dates.dart';
import 'package:vault/src/features/documents/document_type.dart';

/// Text field for what is written on a document. The keyboard doesn't learn
/// it.
class DocumentTextField extends StatelessWidget {
  const DocumentTextField({
    required this.controller,
    required this.label,
    this.capitalization = TextCapitalization.words,
    this.hint,
    this.enabled = true,
    this.maxLength,
    super.key,
  });

  final TextEditingController controller;
  final String label;
  final String? hint;
  final TextCapitalization capitalization;
  final bool enabled;
  final int? maxLength;

  @override
  Widget build(BuildContext context) => TextField(
        controller: controller,
        enabled: enabled,
        maxLength: maxLength,
        textCapitalization: capitalization,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
        autofillHints: null,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          border: const OutlineInputBorder(),
        ),
      );
}

/// Lets the user choose what kind of document it is, or leave that to text
/// recognition.
class DocumentTypeField extends StatelessWidget {
  const DocumentTypeField({
    required this.type,
    required this.canBeUnknown,
    required this.onChanged,
    super.key,
  });

  /// Null if the document's text decides.
  final DocumentType? type;

  /// Whether null can be chosen: only until the text has been read.
  final bool canBeUnknown;

  /// Null while it can't be changed.
  final ValueChanged<DocumentType?>? onChanged;

  @override
  Widget build(BuildContext context) => DropdownButtonFormField<DocumentType?>(
        key: const Key('document-type'),
        initialValue: type,
        isExpanded: true,
        decoration: const InputDecoration(
          labelText: 'Type',
          border: OutlineInputBorder(),
        ),
        items: [
          if (canBeUnknown)
            const DropdownMenuItem(child: Text('Recognise automatically')),
          for (final type in DocumentType.values)
            DropdownMenuItem(value: type, child: Text(type.label)),
        ],
        onChanged: onChanged,
      );
}

/// Stands in for a page that is being decrypted or straightened.
class PagePlaceholder extends StatelessWidget {
  const PagePlaceholder({super.key});

  @override
  Widget build(BuildContext context) => AspectRatio(
        aspectRatio: 1 / 1.41,
        child: ColoredBox(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
        ),
      );
}

/// A day as the vault stores it: Unix seconds at midnight UTC, whatever time
/// zone the phone is in.
int dayToSeconds(DateTime day) =>
    DateTime.utc(day.year, day.month, day.day).millisecondsSinceEpoch ~/ 1000;

/// The opposite, as a local date for the calendar.
DateTime secondsToDay(int seconds) {
  final utc = DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
  return DateTime(utc.year, utc.month, utc.day);
}

/// A stored day for people; see [formatDate].
String formatDay(BuildContext context, int seconds) =>
    formatDate(context, secondsToDay(seconds));
