import 'package:material_ui/material_ui.dart';

/// A picture that fills the screen. Pinch or double-tap to zoom.
class ZoomableImage extends StatefulWidget {
  const ZoomableImage({
    required this.image,
    required this.onZoomed,
    this.placeholder,
    super.key,
  });

  final ImageProvider image;

  /// Stands in until [image] is there.
  final ImageProvider? placeholder;

  /// Called when the image becomes, or stops being, larger than the screen,
  /// or a second finger lands to make it so.
  final ValueChanged<bool> onZoomed;

  @override
  State<ZoomableImage> createState() => _ZoomableImageState();
}

class _ZoomableImageState extends State<ZoomableImage> {
  final _transform = TransformationController();
  final _fingers = <int>{};
  Offset _doubleTap = Offset.zero;

  bool get _enlarged => _transform.value.getMaxScaleOnAxis() > 1.01;

  @override
  void initState() {
    super.initState();
    _transform.addListener(_report);
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  void _report() => widget.onZoomed(_enlarged || _fingers.length > 1);

  void _toggleZoom() {
    if (_enlarged) {
      _transform.value = Matrix4.identity();
      return;
    }
    const scale = 3.0;
    // Keeps the tapped point where it is.
    _transform.value = Matrix4.identity()
      ..translateByDouble(
        _doubleTap.dx * (1 - scale),
        _doubleTap.dy * (1 - scale),
        0,
        1,
      )
      ..scaleByDouble(scale, scale, 1, 1);
  }

  @override
  Widget build(BuildContext context) {
    final placeholder = widget.placeholder;
    return Listener(
      onPointerDown: (event) {
        _fingers.add(event.pointer);
        _report();
      },
      onPointerUp: (event) {
        _fingers.remove(event.pointer);
        _report();
      },
      onPointerCancel: (event) {
        _fingers.remove(event.pointer);
        _report();
      },
      child: GestureDetector(
        onDoubleTapDown: (details) => _doubleTap = details.localPosition,
        onDoubleTap: _toggleZoom,
        child: InteractiveViewer(
          transformationController: _transform,
          maxScale: 8,
          minScale: 1,
          child: SizedBox.expand(
            child: Image(
              key: const Key('photo'),
              image: widget.image,
              fit: BoxFit.contain,
              frameBuilder: (context, child, frame, wasSync) => frame != null
                  ? child
                  : placeholder != null
                      ? Image(
                          image: placeholder,
                          fit: BoxFit.contain,
                          errorBuilder: (context, error, stack) =>
                              const SizedBox.shrink(),
                        )
                      : const Center(child: CircularProgressIndicator()),
              errorBuilder: (context, error, stack) => const Center(
                child: Text(
                  "This picture can't be shown.",
                  style: TextStyle(color: Colors.white70),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
