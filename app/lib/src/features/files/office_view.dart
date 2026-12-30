import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/files/file_message.dart';
import 'package:vault/src/features/files/file_view.dart';
import 'package:vault/src/rust/api/files.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// What a Word, PowerPoint or Excel file says. Can't be selected, like any
/// text from the vault.
class OfficeView extends ConsumerWidget {
  const OfficeView({required this.file, super.key});

  final VaultItem file;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repository = ref.watch(vaultRepositoryProvider);
    return FileContent(
      load: () => repository.readOffice(file.id),
      failed: FileMessage(
        file: file,
        text: "This file can't be shown. It may be damaged or too large.",
      ),
      builder: (context, office) => Column(
        children: [
          FileNote(
            [
              switch (office.kind) {
                OfficeKind.sheets =>
                  'Shows the cells only, without charts and pictures.',
                _ => 'Shows the text only, without layout and pictures.',
              },
              if (office.truncated) 'Some of it is left out.',
              'Export it to see it as it was made.',
            ].join(' '),
          ),
          Expanded(
            child: switch (office) {
              _ when office.sections.every((s) => s.lines.isEmpty) =>
                const Center(child: Text('There is no text in this file.')),
              OfficeText(kind: OfficeKind.sheets) => _Sheets(office.sections),
              _ => _Pages(office),
            },
          ),
        ],
      ),
    );
  }
}

/// A Word document, or slides one below the other.
class _Pages extends StatelessWidget {
  _Pages(OfficeText office)
      : _lines = [
          for (final (i, section) in office.sections.indexed) ...[
            if (office.kind == OfficeKind.slides) 'Slide ${i + 1}',
            ...section.lines,
          ],
        ];

  /// Lines, and a `String` where a slide starts.
  final List<Object> _lines;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scrollbar(
      child: ListView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: _lines.length,
        itemBuilder: (context, i) => switch (_lines[i]) {
          final OfficeLine line when line.kind == OfficeLineKind.row => _row(
              theme,
              line.cells,
            ),
          final OfficeLine line => Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                line.cells.join(),
                style: line.kind == OfficeLineKind.heading
                    ? theme.textTheme.titleLarge
                    : theme.textTheme.bodyLarge,
              ),
            ),
          final slide => Padding(
              padding: EdgeInsets.only(top: i == 0 ? 0 : 16, bottom: 8),
              child: Text(
                '$slide',
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
        },
      ),
    );
  }

  Widget _row(ThemeData theme, List<String> cells) => DecoratedBox(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: theme.dividerColor)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final cell in cells)
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Text(cell),
                ),
              ),
          ],
        ),
      );
}

/// The sheets of a workbook, one at a time.
class _Sheets extends StatefulWidget {
  const _Sheets(this.sheets);

  final List<OfficeSection> sheets;

  @override
  State<_Sheets> createState() => _SheetsState();
}

class _SheetsState extends State<_Sheets> {
  int _sheet = 0;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.sheets.length > 1)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Row(
                children: [
                  for (final (i, sheet) in widget.sheets.indexed)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: ChoiceChip(
                        label: Text(sheet.name ?? 'Sheet ${i + 1}'),
                        selected: i == _sheet,
                        onSelected: (_) => setState(() => _sheet = i),
                      ),
                    ),
                ],
              ),
            ),
          Expanded(
            child: widget.sheets[_sheet].lines.isEmpty
                ? const Center(child: Text('This sheet is empty.'))
                : _Grid(
                    key: ValueKey(_sheet),
                    rows: widget.sheets[_sheet].lines,
                  ),
          ),
        ],
      );
}

/// Scrolls both ways, and builds only the rows on screen.
class _Grid extends StatefulWidget {
  const _Grid({required this.rows, super.key});

  final List<OfficeLine> rows;

  @override
  State<_Grid> createState() => _GridState();
}

class _GridState extends State<_Grid> {
  final _across = ScrollController();

  /// The longest text in each column, in characters, within limits. Longer
  /// texts wrap.
  late final List<int> _lengths = () {
    final lengths = <int>[];
    // Enough to see what a column holds.
    for (final row in widget.rows.take(500)) {
      for (final (i, cell) in row.cells.indexed) {
        if (i == lengths.length) lengths.add(4);
        lengths[i] = math.max(lengths[i], math.min(cell.length, 28));
      }
    }
    // Rows further down can have more.
    final columns = widget.rows.fold(
      0,
      (n, row) => math.max(n, row.cells.length),
    );
    return [...lengths, for (var i = lengths.length; i < columns; i++) 12];
  }();

  @override
  void dispose() {
    _across.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodyMedium!;
    final character = MediaQuery.textScalerOf(context).scale(style.fontSize!);
    double width(int length) => length * character * 0.6 + 17;
    final side = BorderSide(color: Theme.of(context).dividerColor);
    return Scrollbar(
      controller: _across,
      child: SingleChildScrollView(
        controller: _across,
        scrollDirection: Axis.horizontal,
        child: SizedBox(
          width: _lengths.fold<double>(0, (sum, n) => sum + width(n)),
          child: ListView.builder(
            padding: EdgeInsets.only(
              bottom: MediaQuery.paddingOf(context).bottom,
            ),
            itemCount: widget.rows.length,
            itemBuilder: (context, i) => DecoratedBox(
              decoration: BoxDecoration(border: Border(bottom: side)),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // An empty row has a height too.
                  if (widget.rows[i].cells.isEmpty) const SizedBox(height: 24),
                  for (final (column, cell) in widget.rows[i].cells.indexed)
                    SizedBox(
                      width: width(_lengths[column]),
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: Text(cell, style: style),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
