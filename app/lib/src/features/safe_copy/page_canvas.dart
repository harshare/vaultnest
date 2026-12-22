import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/documents/document_form.dart';
import 'package:vault/src/features/safe_copy/redactions.dart';
import 'package:vault/src/rust/api/documents.dart';

/// A page to black out parts of.
///
/// One finger draws a box, two move and zoom the page. A tap takes a
/// suggestion, or takes a box away again.
class PageCanvas extends StatefulWidget {
  const PageCanvas({
    required this.page,
    required this.image,
    required this.redactions,
    required this.suggestions,
    required this.onChanged,
    super.key,
  });

  /// Counted from 0.
  final int page;
  final ImageProvider image;
  final Redactions redactions;

  /// For the whole document.
  final List<SensitiveArea> suggestions;
  final ValueChanged<Redactions> onChanged;

  @override
  State<PageCanvas> createState() => _PageCanvasState();
}

class _PageCanvasState extends State<PageCanvas> {
  static const _maxZoom = 8.0;

  /// How far off a tap may be.
  static const _reach = 12.0;

  /// A box is at least this wide and tall on the screen, so that a line drawn
  /// through a text covers it.
  static const _smallest = 14.0;

  ImageStream? _stream;
  late final _listener = ImageStreamListener(
    (info, _) {
      final size = Size(
        info.image.width.toDouble(),
        info.image.height.toDouble(),
      );
      info.dispose();
      if (mounted) setState(() => _picture = size);
    },
    onError: (error, stack) {
      if (mounted) setState(() => _failed = true);
    },
  );

  /// Size of the page's picture, once it is there.
  Size? _picture;
  bool _failed = false;

  double _zoom = 1;
  Offset _offset = Offset.zero;

  /// Where the first finger landed, and the box from there, on the screen.
  Offset? _start;
  Rect? _drawing;

  /// Set once a second finger landed: then this gesture draws nothing.
  bool _moving = false;
  double _zoomBefore = 1;
  Offset _held = Offset.zero;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _load();
  }

  @override
  void didUpdateWidget(PageCanvas old) {
    super.didUpdateWidget(old);
    if (old.image != widget.image) {
      _picture = null;
      _failed = false;
      _zoom = 1;
      _offset = Offset.zero;
      _load();
    }
  }

  void _load() {
    final stream = widget.image.resolve(createLocalImageConfiguration(context));
    if (stream.key == _stream?.key) return;
    _stream?.removeListener(_listener);
    _stream = stream..addListener(_listener);
  }

  @override
  void dispose() {
    _stream?.removeListener(_listener);
    super.dispose();
  }

  /// Where the page is while not zoomed.
  Rect _pageIn(Size view) {
    final fitted = applyBoxFit(BoxFit.contain, _picture!, view).destination;
    return Alignment.center.inscribe(fitted, Offset.zero & view);
  }

  /// A place on the screen as a place on the page, from 0 to 1.
  Offset _onPage(Offset point, Rect page) {
    final at = (point - _offset) / _zoom - page.topLeft;
    return Offset(at.dx / page.width, at.dy / page.height);
  }

  void _onScaleStart(ScaleStartDetails details) {
    _moving = details.pointerCount > 1;
    _zoomBefore = _zoom;
    _held = (details.localFocalPoint - _offset) / _zoom;
  }

  void _onScaleUpdate(ScaleUpdateDetails details, Size view) {
    final at = details.localFocalPoint;
    setState(() {
      if (details.pointerCount > 1 && !_moving) {
        _moving = true;
        _zoomBefore = _zoom / details.scale;
        _held = (at - _offset) / _zoom;
      }
      if (!_moving) {
        final start = _start;
        if (start != null) _drawing = Rect.fromPoints(start, at);
        return;
      }
      _drawing = null;
      if (details.pointerCount < 2) return;
      _zoom = (_zoomBefore * details.scale).clamp(1, _maxZoom);
      final offset = at - _held * _zoom;
      // The page can't be pushed off the screen.
      _offset = Offset(
        offset.dx.clamp(view.width * (1 - _zoom), 0),
        offset.dy.clamp(view.height * (1 - _zoom), 0),
      );
    });
  }

  void _onScaleEnd(Rect page) {
    final drawing = _drawing;
    setState(() => _drawing = null);
    if (drawing == null || _moving) return;
    if (drawing.longestSide < _smallest) return;
    final box = Rect.fromCenter(
      center: drawing.center,
      width: math.max(drawing.width, _smallest),
      height: math.max(drawing.height, _smallest),
    );
    final rect = Rect.fromPoints(
      _onPage(box.topLeft, page),
      _onPage(box.bottomRight, page),
    ).intersect(const Rect.fromLTWH(0, 0, 1, 1));
    if (rect.width <= 0 || rect.height <= 0) return;
    widget.onChanged(widget.redactions.draw(DrawnBox(widget.page, rect)));
  }

  void _onTap(Offset point, Rect page) {
    final at = _onPage(point, page);
    final near =
        Size(_reach / _zoom / page.width, _reach / _zoom / page.height);
    _Mark? best;
    for (final mark in _marks()) {
      final rect = mark.rect;
      final reach = Rect.fromLTRB(
        rect.left - near.width,
        rect.top - near.height,
        rect.right + near.width,
        rect.bottom + near.height,
      );
      if (!reach.contains(at)) continue;
      final size = rect.width * rect.height;
      // The smallest one: it may lie on a larger one.
      if (best == null || size < best.rect.width * best.rect.height) {
        best = mark;
      }
    }
    if (best != null) widget.onChanged(best.tapped);
  }

  /// Everything on this page that can be tapped.
  List<_Mark> _marks() {
    final redactions = widget.redactions;
    final accepted = redactions.accepted;
    return [
      for (final area in {...widget.suggestions, ...accepted})
        if (area.page == widget.page)
          if (accepted.contains(area))
            _Mark(
              area.rect,
              isBlack: true,
              label: '${area.kind.label}, blacked out',
              tapped: redactions.dismiss([area]),
            )
          else
            _Mark(
              area.rect,
              isBlack: false,
              label: 'Black out ${area.kind.label.toLowerCase()}',
              tapped: redactions.accept([area]),
            ),
      for (final box in redactions.drawn)
        if (box.page == widget.page)
          _Mark(
            box.rect,
            isBlack: true,
            label: 'Black box',
            tapped: redactions.erase(box),
          ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) return const Center(child: Text("This page can't be shown."));
    if (_picture == null) return const Center(child: PagePlaceholder());
    return LayoutBuilder(
      builder: (context, box) {
        final view = box.biggest;
        final page = _pageIn(view);
        return Listener(
          onPointerDown: (event) => _start = event.localPosition,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) => _onTap(details.localPosition, page),
            onScaleStart: _onScaleStart,
            onScaleUpdate: (details) => _onScaleUpdate(details, view),
            onScaleEnd: (_) => _onScaleEnd(page),
            child: ClipRect(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: Transform(
                      transform: Matrix4.identity()
                        ..translateByDouble(_offset.dx, _offset.dy, 0, 1)
                        ..scaleByDouble(_zoom, _zoom, 1, 1),
                      child: Stack(
                        children: [
                          Positioned.fromRect(
                            rect: page,
                            child: Image(
                              image: widget.image,
                              fit: BoxFit.fill,
                              semanticLabel: 'Page ${widget.page + 1}',
                              errorBuilder: (context, error, stack) =>
                                  const SizedBox.shrink(),
                            ),
                          ),
                          for (final mark in _marks()) _mark(mark, page),
                        ],
                      ),
                    ),
                  ),
                  if (_drawing case final drawing?)
                    Positioned.fromRect(
                      rect: drawing,
                      child: const ColoredBox(color: Color(0xB3000000)),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _mark(_Mark mark, Rect page) {
    final rect = mark.rect;
    return Positioned(
      left: page.left + rect.left * page.width,
      top: page.top + rect.top * page.height,
      width: rect.width * page.width,
      height: rect.height * page.height,
      child: Semantics(
        button: true,
        label: mark.label,
        onTap: () => widget.onChanged(mark.tapped),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: mark.isBlack ? Colors.black : const Color(0x40FFB300),
            border: Border.all(
              // Visible on paper and on dark parts of it.
              color: mark.isBlack ? Colors.white70 : const Color(0xFFE65100),
              width: (mark.isBlack ? 0.5 : 2) / _zoom,
            ),
          ),
        ),
      ),
    );
  }
}

/// A black box or a suggestion on the page.
class _Mark {
  const _Mark(
    this.rect, {
    required this.isBlack,
    required this.label,
    required this.tapped,
  });

  final Rect rect;
  final bool isBlack;
  final String label;

  /// What a tap on it leads to.
  final Redactions tapped;
}
