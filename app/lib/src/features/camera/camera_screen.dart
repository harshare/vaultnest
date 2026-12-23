import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/camera/camera_picture.dart';
import 'package:vault/src/features/camera/vault_camera.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/security/keep_awake.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Takes photos and videos that go straight into the vault, optionally into
/// an album.
class CameraScreen extends ConsumerStatefulWidget {
  const CameraScreen({this.albumId, super.key});

  final String? albumId;

  @override
  ConsumerState<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends ConsumerState<CameraScreen> {
  // Read once: they are needed in dispose, and after the vault has locked.
  late final VaultCamera _camera = ref.read(vaultCameraProvider);
  late final VaultRepository _repository = ref.read(vaultRepositoryProvider);
  late final VaultController _controller =
      ref.read(vaultControllerProvider.notifier);

  CameraView? _view;
  CameraFailure? _failure;
  bool _canSwitch = false;

  /// Counts calls to [_open], so that one overtaken by the next is ignored.
  int _opens = 0;
  bool _front = false;
  bool _video = false;
  bool _keepLocation = false;
  Flash _flash = Flash.off;

  /// A photo is being taken, or a recording is starting, running or being
  /// saved.
  bool _capturing = false;

  /// When the recording really started.
  Stopwatch? _recording;
  Timer? _clock;
  String? _lastId;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void dispose() {
    _clock?.cancel();
    unawaited(_camera.close().catchError((Object _) {}));
    super.dispose();
  }

  Future<void> _start() async {
    try {
      final keep = await _repository.cameraKeepsLocation();
      _keepLocation = keep && await _ask(CameraPermission.location);
    } on VaultException {
      return; // locked; this screen is going away
    } on CameraException {
      _keepLocation = false;
    }
    if (mounted) await _open();
  }

  /// Android's question is another screen on top of the app.
  Future<bool> _ask(CameraPermission permission) =>
      _controller.whileAway(() => _camera.request(permission));

  Future<void> _open() async {
    final open = ++_opens;
    bool current() => mounted && open == _opens;
    setState(() {
      _view = null;
      _failure = null;
    });
    try {
      if (!await _ask(CameraPermission.camera)) {
        throw const CameraException(CameraFailure.denied);
      }
      // Without it, videos are silent.
      if (_video) await _ask(CameraPermission.microphone);
      if (!current()) return;
      final canSwitch = await _camera.open(
        front: _front,
        video: _video,
        keepLocation: _keepLocation,
        albumId: widget.albumId,
        onView: (view) {
          if (current()) setState(() => _view = view);
        },
        onFailed: () {
          if (current()) _fail(CameraFailure.unavailable);
        },
      );
      if (current()) setState(() => _canSwitch = canSwitch);
    } on CameraException catch (e) {
      if (current()) _fail(e.reason);
    }
  }

  void _fail(CameraFailure reason) {
    setState(() {
      _view = null;
      _failure = reason;
    });
  }

  void _say(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  /// Runs a capture. If the app goes to the background meanwhile, the vault
  /// locks only once [finish] has completed it.
  Future<void> _capture(
    Future<String> Function() capture, {
    Future<void> Function()? finish,
  }) async {
    setState(() => _capturing = true);
    // Taken before any await: the screen may be gone by the end.
    final container = ProviderScope.containerOf(context, listen: false);
    final saved = capture();
    final done = _controller.finishBeforeLock(() async {
      await finish?.call();
      await saved;
    });
    final allowIdleLock = _controller.holdIdleLock();
    try {
      final id = await saved;
      container.invalidate(vaultItemsProvider);
      if (mounted) setState(() => _lastId = id);
    } on CameraException catch (e) {
      // After a lock, the unlock screen has replaced this one.
      if (mounted && e.reason != CameraFailure.locked) {
        _say("That didn't work. Nothing was saved.");
      }
    } finally {
      done();
      allowIdleLock();
      _clock?.cancel();
      if (mounted) {
        setState(() {
          _capturing = false;
          _recording = null;
        });
      }
    }
  }

  Future<void> _takePhoto() => _capture(() => _camera.takePhoto(_flash));

  Future<void> _record() => _capture(
        () => _camera.record(
          onStarted: () {
            if (!mounted) return;
            setState(() => _recording = Stopwatch()..start());
            _clock = Timer.periodic(
              const Duration(milliseconds: 250),
              (_) => setState(() {}),
            );
          },
        ),
        finish: _camera.stopRecording,
      );

  Future<void> _toggleLocation() async {
    final keep = !_keepLocation;
    try {
      if (keep && !await _ask(CameraPermission.location)) {
        if (mounted) _say('Vault may not use your location.');
        return;
      }
      await _repository.setCameraKeepsLocation(keep: keep);
    } on CameraException {
      return;
    } on VaultException {
      if (mounted) _say("That couldn't be changed.");
      return;
    }
    if (!mounted) return;
    _keepLocation = keep;
    _say(
      keep
          ? 'New photos and videos will include where they were taken.'
          : "New photos and videos won't include where they were taken.",
    );
    await _open();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Back ends a recording first, so that it isn't cut off by accident.
      canPop: !_capturing,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _recording != null) unawaited(_camera.stopRecording());
      },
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
              // The usual arrow alone is easy to miss on a camera.
              leadingWidth: 120,
              leading: _back(),
              title: _recording == null
                  ? null
                  : Text('● ${_time(_recording!.elapsed)}'),
              actions: [
                if (!_video)
                  IconButton(
                    onPressed: () => setState(
                      () => _flash = Flash
                          .values[(_flash.index + 1) % Flash.values.length],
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
                IconButton(
                  onPressed:
                      _capturing || _view == null ? null : _toggleLocation,
                  tooltip:
                      _keepLocation ? 'Location: kept' : 'Location: left out',
                  icon: Icon(
                    _keepLocation
                        ? Icons.location_on_outlined
                        : Icons.location_off_outlined,
                  ),
                ),
              ],
            ),
            body: SafeArea(
              top: false,
              child: MediaQuery.orientationOf(context) == Orientation.landscape
                  ? _sideways()
                  : _upright(),
            ),
          ),
        ),
      ),
    );
  }

  Widget _upright() => Column(
        children: [
          Expanded(child: Center(child: _picture())),
          if (!(_video && _capturing))
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
              child: Row(
                children: [
                  const Spacer(),
                  _modes(),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: _done(),
                    ),
                  ),
                ],
              ),
            ),
          _controls(),
        ],
      );

  /// The controls go beside the picture, which needs all the height there is.
  Widget _sideways() => Row(
        children: [
          Expanded(child: Center(child: _picture())),
          SizedBox(
            width: 240,
            child: Column(
              children: [
                // Takes its space even when empty, so that the button doesn't
                // move from under the finger when a recording starts.
                Expanded(
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: _video && _capturing ? null : _modes(),
                  ),
                ),
                _controls(),
                Expanded(
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: _video && _capturing ? null : _done(),
                  ),
                ),
              ],
            ),
          ),
        ],
      );

  /// Leaves the camera. While recording, it only ends the recording.
  void _leave() => unawaited(Navigator.of(context).maybePop());

  Widget _back() => Align(
        alignment: Alignment.centerLeft,
        child: FittedBox(
          child: TextButton.icon(
            onPressed: _leave,
            style: TextButton.styleFrom(
              foregroundColor: Colors.white,
              textStyle: Theme.of(context).textTheme.titleMedium,
            ),
            icon: const Icon(Icons.arrow_back),
            label: const Text('Vault', semanticsLabel: 'Back to the vault'),
          ),
        ),
      );

  /// The way back once something has been captured, next to the controls just
  /// used.
  Widget? _done() => _lastId == null
      ? null
      : FittedBox(
          fit: BoxFit.scaleDown,
          child: FilledButton(
            onPressed: _capturing ? null : _leave,
            child: const Text('Done'),
          ),
        );

  Widget _modes() => SegmentedButton<bool>(
        showSelectedIcon: false,
        segments: const [
          ButtonSegment(value: false, label: Text('Photo')),
          ButtonSegment(value: true, label: Text('Video')),
        ],
        selected: {_video},
        onSelectionChanged: _capturing
            ? null
            : (selected) {
                _video = selected.single;
                unawaited(_open());
              },
      );

  Widget _picture() => CameraPicture(
        view: _view,
        failure: _failure,
        onRetry: _open,
        onOpenSettings: _camera.openSettings,
      );

  Widget _controls() {
    final ready = _view != null && !_capturing;
    final (label, icon, action) = switch ((_video, _capturing)) {
      (false, _) => ('Take photo', Icons.circle, ready ? _takePhoto : null),
      (true, false) => (
          'Start recording',
          Icons.fiber_manual_record,
          ready ? _record : null,
        ),
      (true, true) => (
          'Stop recording',
          Icons.stop,
          // Only once it runs, and only until it has been stopped.
          _recording == null ? null : _camera.stopRecording,
        ),
    };
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          SizedBox.square(dimension: 56, child: _lastItem()),
          IconButton.filled(
            onPressed: action,
            tooltip: label,
            iconSize: 48,
            style: IconButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: _video ? Colors.red : Colors.black,
              disabledBackgroundColor: Colors.white38,
            ),
            icon: Icon(icon),
          ),
          SizedBox.square(
            dimension: 56,
            child: _canSwitch
                ? IconButton(
                    onPressed: ready
                        ? () {
                            _front = !_front;
                            unawaited(_open());
                          }
                        : null,
                    tooltip: 'Switch camera',
                    icon: const Icon(Icons.cameraswitch_outlined),
                  )
                : null,
          ),
        ],
      ),
    );
  }

  /// The last thing captured, to look at it in the vault.
  Widget? _lastItem() {
    final id = _lastId;
    if (id == null) return null;
    return Semantics(
      button: true,
      label: 'Last capture',
      child: InkWell(
        key: const Key('last-capture'),
        onTap: _capturing ? null : () => context.pushReplacement('/photos/$id'),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Image(
            image: VaultImage.thumbnail(_repository, id),
            fit: BoxFit.cover,
            errorBuilder: (context, error, stack) =>
                const Icon(Icons.photo_library_outlined),
          ),
        ),
      ),
    );
  }

  static String _time(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
}
