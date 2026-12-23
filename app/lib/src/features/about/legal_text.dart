import 'package:material_ui/material_ui.dart';

/// Shows the few kinds of Markdown that the documents in `docs/` use:
/// headings, paragraphs, lists, quotes, tables, bold text, code and links.
/// Anything else appears as it was typed, so no word of a text can go missing.
///
/// Links show their address and can't be tapped, because the app opens
/// nothing outside of itself. The text can be selected and copied.
class LegalText extends StatelessWidget {
  const LegalText(this.markdown, {super.key});

  final String markdown;

  @override
  Widget build(BuildContext context) => SelectionArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final block in markdown.trim().split(RegExp(r'\n\s*\n')))
              ..._block(Theme.of(context), block.split('\n')),
          ],
        ),
      );

  static final _heading = RegExp(r'^(#{1,6}) (.*)$');
  static final _item = RegExp(r'^\s*([-*]|\d+\.) (.*)$');

  Iterable<Widget> _block(ThemeData theme, List<String> lines) sync* {
    if (lines.length > 1 && lines.every((line) => line.startsWith('|'))) {
      yield* _table(theme, lines);
      return;
    }
    // Lines that belong together, until something of another kind starts.
    final paragraph = <String>[];
    Iterable<Widget> finish() sync* {
      if (paragraph.isEmpty) return;
      yield _Paragraph(paragraph.join(' '));
      paragraph.clear();
    }

    for (final line in lines) {
      final heading = _heading.firstMatch(line);
      final item = _item.firstMatch(line);
      if (heading != null) {
        yield* finish();
        yield Padding(
          padding: const EdgeInsets.only(top: 16),
          child: Semantics(
            header: true,
            child: _Paragraph(
              heading[2]!,
              style: heading[1]!.length == 1
                  ? theme.textTheme.headlineSmall
                  : theme.textTheme.titleLarge,
            ),
          ),
        );
      } else if (item != null) {
        yield* finish();
        final mark = item[1]!;
        paragraph.add('${mark.endsWith('.') ? mark : '•'} ${item[2]}');
      } else {
        paragraph.add(line.replaceFirst(RegExp('^> ?'), '').trim());
      }
    }
    yield* finish();
  }

  /// A phone is too narrow for columns. Each row becomes a paragraph for its
  /// first cell, and one for each of the others under its column's heading.
  Iterable<Widget> _table(ThemeData theme, List<String> lines) sync* {
    List<String> cells(String line) => [
          for (final cell in line
              .trim()
              .replaceFirst(RegExp(r'^\|'), '')
              .replaceFirst(RegExp(r'\|$'), '')
              .split('|'))
            cell.trim(),
        ];
    final headings = cells(lines.first);
    final rows =
        lines.skip(1).where((line) => line.contains(RegExp('[^-| :]')));
    for (final row in rows) {
      final [first, ...others] = cells(row);
      yield _Paragraph(first, style: theme.textTheme.titleSmall);
      for (final (i, cell) in others.indexed) {
        final heading = headings.elementAtOrNull(i + 1) ?? '';
        yield Padding(
          padding: const EdgeInsetsDirectional.only(start: 16),
          child: _Paragraph(heading.isEmpty ? cell : '**$heading:** $cell'),
        );
      }
    }
  }
}

class _Paragraph extends StatelessWidget {
  const _Paragraph(this.text, {this.style});

  final String text;
  final TextStyle? style;

  static final _marked = RegExp(
    r'\*\*(?<bold>.+?)\*\*|`(?<code>[^`]+)`'
    r'|\[(?<label>[^\]]+)\]\((?<address>[^)\s]+)\)',
  );

  static List<InlineSpan> _spans(String text) {
    final spans = <InlineSpan>[];
    var end = 0;
    for (final match in _marked.allMatches(text)) {
      spans.add(TextSpan(text: text.substring(end, match.start)));
      end = match.end;
      final bold = match.namedGroup('bold');
      final label = match.namedGroup('label');
      spans.add(
        bold != null
            ? TextSpan(
                children: _spans(bold),
                style: const TextStyle(fontWeight: FontWeight.bold),
              )
            : TextSpan(
                text: label == null
                    ? match.namedGroup('code')
                    : '$label (${match.namedGroup('address')})',
              ),
      );
    }
    return spans..add(TextSpan(text: text.substring(end)));
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Text.rich(TextSpan(children: _spans(text)), style: style),
      );
}
