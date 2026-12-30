import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/files/file_message.dart';
import 'package:vault/src/features/files/pdf_reader.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/media/zoomable_image.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Longest side of a page in pixels. Sharp until about twice the width of a
/// phone's screen.
const _pageSide = 3000;

/// The pages of a PDF. Swipe or use the slider to move between them, pinch or
/// double-tap to zoom.
class PdfView extends ConsumerStatefulWidget {
  const PdfView({required this.file, super.key});

  final VaultItem file;

  @override
  ConsumerState<PdfView> createState() => _PdfViewState();
}

class _PdfViewState extends ConsumerState<PdfView> {
  final _pages = PageController();
  OpenPdf? _pdf;
  PdfFailure? _failure;
  bool _closed = false;
  int _page = 0;
  bool _zoomed = false;

  /// Where the slider is while the user drags it.
  double? _dragged;

  @override
  void initState() {
    super.initState();
    // In the background nothing is drawn, so this widget would stay until the
    // app is opened again, and the PDF with it.
    ref.listenManual(vaultControllerProvider, (previous, next) {
      if (next is! VaultUnlocked) _close();
    });
    unawaited(_open());
  }

  @override
  void dispose() {
    _close();
    _pages.dispose();
    super.dispose();
  }

  void _close() {
    _closed = true;
    final pdf = _pdf;
    _pdf = null;
    if (pdf != null) unawaited(pdf.close());
  }

  Future<void> _open() async {
    try {
      final pdf = await ref.read(pdfReaderProvider).open(widget.file.id);
      if (_closed) return await pdf.close();
      setState(() => _pdf = pdf);
    } on PdfException catch (e) {
      if (mounted) setState(() => _failure = e.reason);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_failure case final failure?) {
      return FileMessage(
        file: widget.file,
        text: switch (failure) {
          PdfFailure.password =>
            'This PDF is protected by a password, so it can only be opened in '
                'another app.',
          PdfFailure.unsupported => "This phone can't show PDFs here.",
          PdfFailure.unreadable =>
            "This PDF can't be shown. It may be damaged.",
        },
      );
    }
    final pdf = _pdf;
    if (pdf == null) return const Center(child: CircularProgressIndicator());
    return Column(
      children: [
        Expanded(
          child: PageView.builder(
            controller: _pages,
            // The next page is drawn before it is swiped to.
            allowImplicitScrolling: true,
            // While zoomed in, dragging moves around the page instead.
            physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
            onPageChanged: (page) => setState(() {
              _page = page;
              _zoomed = false;
            }),
            itemCount: pdf.pageCount,
            itemBuilder: (context, i) => Semantics(
              label: 'Page ${i + 1} of ${pdf.pageCount}',
              child: ZoomableImage(
                key: ValueKey(i),
                image: VaultImage.pdfPage(pdf, i, side: _pageSide),
                onZoomed: (zoomed) {
                  if (zoomed != _zoomed && i == _page) {
                    setState(() => _zoomed = zoomed);
                  }
                },
              ),
            ),
          ),
        ),
        if (pdf.pageCount > 1)
          SafeArea(top: false, child: _slider(pdf.pageCount)),
      ],
    );
  }

  Widget _slider(int count) {
    final page = _dragged?.round() ?? _page;
    return Row(
      children: [
        Expanded(
          child: Slider(
            max: count - 1,
            value: _dragged ?? _page.toDouble(),
            semanticFormatterCallback: (value) => 'Page ${value.round() + 1}',
            onChanged: (value) => setState(() => _dragged = value),
            // Only now, so that the pages in between aren't drawn.
            onChangeEnd: (value) {
              setState(() => _dragged = null);
              _pages.jumpToPage(value.round());
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(right: 16),
          child: Text(
            '${page + 1} / $count',
            style: const TextStyle(color: Colors.white),
          ),
        ),
      ],
    );
  }
}
