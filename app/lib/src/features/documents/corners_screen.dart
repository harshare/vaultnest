import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Lets the user drag the corners of a scanned page to where they are in the
/// photo.
class CornersScreen extends ConsumerStatefulWidget {
  const CornersScreen({required this.page, super.key});

  /// The page's id in the scan.
  final int page;

  @override
  ConsumerState<CornersScreen> createState() => _CornersScreenState();
}

class _CornersScreenState extends ConsumerState<CornersScreen> {
  static const _names = [
    'Top left',
    'Top right',
    'Bottom right',
    'Bottom left',
  ];

  late final VaultRepository _repository = ref.read(vaultRepositoryProvider);
  late final ScannedPage? _page = _repository
      .scanPages()
      .where((page) => page.id == widget.page)
      .firstOrNull;

  /// From 0 to 1 of the photo.
  late List<Offset> _corners = [
    for (var i = 0; i + 1 < (_page?.corners.length ?? 0); i += 2)
      Offset(_page!.corners[i], _page.corners[i + 1]),
  ];

  /// Whether the user tried to go on with corners that don't form a page.
  bool _invalid = false;

  void _done() {
    try {
      _repository.adjustScanPage(
        widget.page,
        [
          for (final corner in _corners) ...[corner.dx, corner.dy],
        ],
        _page!.quarterTurns,
      );
    } on VaultException catch (e) {
      if (e.code != VaultError.invalidInput) return; // locked
      setState(() => _invalid = true);
      return;
    }
    context.pop();
  }

  @override
  Widget build(BuildContext context) {
    final page = _page;
    final gestures = MediaQuery.systemGestureInsetsOf(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Adjust corners'),
        actions: const [LockButton()],
      ),
      body: page == null
          ? const SizedBox.shrink()
          : SafeArea(
              child: Column(
                children: [
                  Expanded(
                    child: Padding(
                      // Keeps the handles out of the strips where Android
                      // takes a drag as Back.
                      padding: EdgeInsets.only(
                        left: gestures.left,
                        right: gestures.right,
                      ),
                      child: LayoutBuilder(
                        builder: (context, box) => Center(
                          child: _photo(
                            page,
                            applyBoxFit(
                              BoxFit.contain,
                              Size(
                                page.width.toDouble(),
                                page.height.toDouble(),
                              ),
                              // Room for the handles at the edges.
                              const EdgeInsets.all(_Handle.size / 2)
                                  .deflateSize(box.biggest),
                            ).destination,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (_invalid)
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 16),
                      child: Text(
                        "Those corners don't form a page. The lines may not "
                        'cross.',
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        TextButton(
                          onPressed: () => setState(() {
                            _invalid = false;
                            _corners = const [
                              Offset.zero,
                              Offset(1, 0),
                              Offset(1, 1),
                              Offset(0, 1),
                            ];
                          }),
                          child: const Text('Whole photo'),
                        ),
                        FilledButton(
                          onPressed: _done,
                          child: const Text('Done'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
    );
  }

  /// The photo at [size], with half a handle around it: a [Stack] ignores
  /// touches outside its bounds.
  Widget _photo(ScannedPage page, Size size) {
    const margin = _Handle.size / 2;
    final color = Theme.of(context).colorScheme.primary;
    final stack = Stack(
      children: [
        Positioned.fill(
          left: margin,
          top: margin,
          right: margin,
          bottom: margin,
          child: Image(
            image: VaultImage.scanPhoto(_repository, page.id),
            fit: BoxFit.fill,
            errorBuilder: (context, error, stack) =>
                const Icon(Icons.broken_image_outlined),
          ),
        ),
        Positioned.fill(
          left: margin,
          top: margin,
          right: margin,
          bottom: margin,
          child: CustomPaint(painter: _Outline(_corners, color)),
        ),
        for (final (i, corner) in _corners.indexed)
          Positioned(
            left: corner.dx * size.width,
            top: corner.dy * size.height,
            child: _Handle(
              key: Key('corner-$i'),
              label: '${_names[i]} corner',
              color: color,
              onDrag: (delta) => setState(() {
                _invalid = false;
                final moved = _corners[i] +
                    Offset(delta.dx / size.width, delta.dy / size.height);
                _corners = [..._corners]..[i] = Offset(
                    moved.dx.clamp(0, 1),
                    moved.dy.clamp(0, 1),
                  );
              }),
            ),
          ),
      ],
    );
    return SizedBox.fromSize(
      size: const EdgeInsets.all(margin).inflateSize(size),
      child: stack,
    );
  }
}

/// A ring, so that the corner under it stays visible. It can be held
/// anywhere, since only the movement counts.
class _Handle extends StatelessWidget {
  const _Handle({
    required this.label,
    required this.color,
    required this.onDrag,
    super.key,
  });

  static const size = 56.0;

  final String label;
  final Color color;
  final ValueChanged<Offset> onDrag;

  @override
  Widget build(BuildContext context) => Semantics(
        label: label,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onPanUpdate: (details) => onDrag(details.delta),
          child: SizedBox.square(
            dimension: size,
            child: Center(
              child: Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: color, width: 3),
                ),
              ),
            ),
          ),
        ),
      );
}

class _Outline extends CustomPainter {
  const _Outline(this.corners, this.color);

  final List<Offset> corners;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..addPolygon(
        [for (final c in corners) c.scale(size.width, size.height)],
        true,
      );
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_Outline old) =>
      old.corners != corners || old.color != color;
}
