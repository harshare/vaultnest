import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/camera/camera_picture.dart';
import 'package:vault/src/features/camera/vault_camera.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/security/keep_awake.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Photographs the pages of a document. They wait in memory, and the next
/// screen lets the user check and save them.
class ScanScreen extends ConsumerStatefulWidget {
  const ScanScreen({super.key});

  @override
  ConsumerState<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends ConsumerState<ScanScreen> {
  // Read once: they are needed in dispose, and after the vault has locked.
  late final VaultCamera _camera = ref.read(vaultCameraProvider);
  late final VaultRepository _repository = ref.read(vaultRepositoryProvider);
  late final VaultController _controller =
      ref.read(vaultControllerProvider.notifier);

  late List<ScannedPage> _pages = _repository.scanPages();
  CameraView? _view;
  CameraFailure? _failure;
  Flash _flash = Flash.off;
  bool _capturing = false;

  /// Whether the last page couldn't be taken.
  bool _failed = false;

  bool get _full => _pages.length >= _repository.maxScanPages;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  @override
  void dispose() {
    unawaited(_camera.close().catchError((Object _) {}));
    super.dispose();
  }

  Future<void> _open() async {
    setState(() {
      _view = null;
      _failure = null;
    });
    try {
      final allowed = await _controller.whileAway(
        () => _camera.request(CameraPermission.camera),
      );
      if (!allowed) throw const CameraException(CameraFailure.denied);
      if (!mounted) return;
      await _camera.open(
        front: false,
        video: false,
        keepLocation: false,
        onView: (view) {
          if (mounted) setState(() => _view = view);
        },
        onFailed: () => _fail(CameraFailure.unavailable),
      );
    } on CameraException catch (e) {
      _fail(e.reason);
    }
  }

  void _fail(CameraFailure reason) {
    if (!mounted) return;
    setState(() {
      _view = null;
      _failure = reason;
    });
  }

  Future<void> _scan() async {
    setState(() {
      _capturing = true;
      _failed = false;
    });
    try {
      await _controller.whileBusy(() => _camera.scanPage(_flash));
      if (mounted) setState(() => _pages = _repository.scanPages());
    } on CameraException catch (e) {
      // After a lock, the unlock screen has replaced this one.
      if (mounted && e.reason != CameraFailure.locked) {
        setState(() => _failed = true);
      }
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final picture = Expanded(
      child: Center(
        child: CameraPicture(
          view: _view,
          failure: _failure,
          onRetry: _open,
          onOpenSettings: _camera.openSettings,
        ),
      ),
    );
    final controls = [_hint(), const SizedBox(height: 16), _controls()];
    return PopScope(
      // The page being taken would still be added afterwards.
      canPop: !_capturing,
      child: KeepAwake(
        child: Theme(
          data: ThemeData(
            colorSchemeSeed: Colors.indigo,
            brightness: Brightness.dark,
          ),
          child: Scaffold(
            backgroundColor: Colors.black,
            appBar: AppBar(
              backgroundColor: Colors.black,
              title: const Text('Scan'),
              actions: [
                IconButton(
                  onPressed: () => setState(
                    () => _flash =
                        Flash.values[(_flash.index + 1) % Flash.values.length],
                  ),
                  tooltip: 'Flash: ${_flash.name}',
                  icon: Icon(
                    switch (_flash) {
                      Flash.off => Icons.flash_off,
                      Flash.auto => Icons.flash_auto,
                      Flash.on => Icons.flash_on,
                    },
                  ),
                ),
              ],
            ),
            body: SafeArea(
              top: false,
              child: landscape
                  ? Row(
                      children: [
                        picture,
                        SizedBox(
                          width: 280,
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: controls,
                          ),
                        ),
                      ],
                    )
                  : Column(
                      children: [
                        picture,
                        const SizedBox(height: 16),
                        ...controls,
                      ],
                    ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _hint() => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Text(
          switch ((_failed, _full)) {
            (true, _) => "That didn't work. Try again.",
            (_, true) =>
              'A document can have up to ${_repository.maxScanPages} pages.',
            _ => 'Lay the page on a darker surface and fit all of it in.',
          },
          textAlign: TextAlign.center,
        ),
      );

  Widget _controls() {
    final ready = _view != null && !_capturing && !_full;
    final last = _pages.lastOrNull;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          SizedBox(
            width: 72,
            height: 72,
            child: last == null
                ? null
                : Image(
                    image: VaultImage.scanPreview(_repository, last),
                    semanticLabel: 'Last page',
                    errorBuilder: (context, error, stack) =>
                        const Icon(Icons.description_outlined),
                  ),
          ),
          if (_capturing)
            const SizedBox.square(
              dimension: 64,
              child: CircularProgressIndicator(),
            )
          else
            IconButton.filled(
              onPressed: ready ? _scan : null,
              tooltip: 'Scan page',
              iconSize: 48,
              style: IconButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: Colors.black,
                disabledBackgroundColor: Colors.white38,
              ),
              icon: const Icon(Icons.circle),
            ),
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 72),
            child: TextButton(
              onPressed: _pages.isEmpty || _capturing ? null : context.pop,
              child: Text(
                _pages.isEmpty ? 'Done' : 'Done (${_pages.length})',
              ),
            ),
          ),
        ],
      ),
    );
  }
}
