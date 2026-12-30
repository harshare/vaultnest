import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/media/vault_player.dart';
import 'package:vault/src/features/security/keep_awake.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// Shows a video's thumbnail, and plays the video when tapped. Also plays
/// sound files. The screen stays on while it is open, and the idle lock waits
/// while it plays.
class VideoView extends ConsumerStatefulWidget {
  const VideoView({required this.video, this.soundOnly = false, super.key});

  final VaultItem video;

  /// Whether it is a sound file, which has no picture.
  final bool soundOnly;

  @override
  ConsumerState<VideoView> createState() => _VideoViewState();
}

class _VideoViewState extends ConsumerState<VideoView> {
  OpenVideo? _video;
  bool _opening = false;
  bool _playing = false;
  bool _failed = false;

  /// While the user drags the slider, playback doesn't move it.
  bool _dragging = false;
  Duration _position = Duration.zero;
  Timer? _ticker;

  /// Lets the idle lock run again.
  VoidCallback? _allowIdleLock;

  @override
  void dispose() {
    _stopTicking();
    if (_video case final video?) {
      video.ended.removeListener(_onEnded);
      unawaited(video.close());
    }
    super.dispose();
  }

  Future<void> _open() async {
    setState(() => _opening = true);
    try {
      final video = await ref.read(vaultPlayerProvider).open(widget.video);
      if (!mounted) {
        await video.close();
        return;
      }
      video.ended.addListener(_onEnded);
      setState(() {
        _video = video;
        _opening = false;
      });
      await _play();
    } on VideoException {
      if (mounted) {
        setState(() {
          _opening = false;
          _failed = true;
        });
      }
    }
  }

  Future<void> _play() async {
    final video = _video!;
    setState(() => _playing = true);
    _allowIdleLock ??=
        ref.read(vaultControllerProvider.notifier).holdIdleLock();
    _ticker ??= Timer.periodic(const Duration(milliseconds: 250), (_) async {
      final position = await video.position();
      if (mounted && _playing && !_dragging) {
        setState(() => _position = position);
      }
    });
    await video.play();
  }

  Future<void> _pause() async {
    _stopTicking();
    setState(() => _playing = false);
    await _video!.pause();
  }

  void _stopTicking() {
    _ticker?.cancel();
    _ticker = null;
    _allowIdleLock?.call();
    _allowIdleLock = null;
  }

  void _onEnded() {
    final end = _video?.ended.value;
    if (end == null) return;
    _stopTicking();
    setState(() {
      _playing = false;
      if (end == VideoEnd.completed) {
        _position = _video!.duration;
      } else {
        _failed = true;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) {
      return Center(
        child: Text(
          widget.soundOnly
              ? "This file can't be played."
              : "This video can't be played.",
          style: const TextStyle(color: Colors.white70),
        ),
      );
    }
    final video = _video;
    if (video == null) return _preview();
    return KeepAwake(
      child: Column(
        children: [
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _playing ? _pause : _play,
              child: Center(
                child: widget.soundOnly
                    ? const Icon(
                        Icons.music_note,
                        size: 96,
                        color: Colors.white70,
                      )
                    : AspectRatio(
                        aspectRatio: video.aspectRatio,
                        child: RotatedBox(
                          quarterTurns: video.quarterTurns,
                          child: Texture(textureId: video.textureId),
                        ),
                      ),
              ),
            ),
          ),
          SafeArea(top: false, child: _controls(video)),
        ],
      ),
    );
  }

  Widget _preview() => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _opening ? null : _open,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (widget.video.hasThumbnail)
              Image(
                image: VaultImage.thumbnail(
                  ref.watch(vaultRepositoryProvider),
                  widget.video.id,
                ),
                fit: BoxFit.contain,
                errorBuilder: (context, error, stack) =>
                    const SizedBox.shrink(),
              ),
            Center(
              child: _opening
                  ? const CircularProgressIndicator()
                  : IconButton(
                      onPressed: _open,
                      tooltip: widget.soundOnly ? 'Play' : 'Play video',
                      iconSize: 72,
                      color: Colors.white,
                      icon: const Icon(
                        Icons.play_circle_outline,
                        shadows: [Shadow(blurRadius: 8)],
                      ),
                    ),
            ),
          ],
        ),
      );

  Widget _controls(OpenVideo video) {
    final end = video.duration.inMilliseconds.toDouble();
    return Row(
      children: [
        IconButton(
          onPressed: _playing ? _pause : _play,
          tooltip: _playing ? 'Pause' : 'Play',
          color: Colors.white,
          icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
        ),
        Expanded(
          child: Slider(
            max: end,
            value: _position.inMilliseconds.toDouble().clamp(0, end),
            onChanged: end == 0
                ? null
                : (value) => setState(
                      () => _position = Duration(milliseconds: value.round()),
                    ),
            onChangeStart: (_) => _dragging = true,
            onChangeEnd: (value) async {
              await video.seek(Duration(milliseconds: value.round()));
              _dragging = false;
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(right: 16),
          child: Text(
            '${_clock(_position)} / ${_clock(video.duration)}',
            style: const TextStyle(color: Colors.white),
          ),
        ),
      ],
    );
  }

  static String _clock(Duration d) {
    final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
    if (d.inHours == 0) return '${d.inMinutes}:$seconds';
    final minutes = (d.inMinutes % 60).toString().padLeft(2, '0');
    return '${d.inHours}:$minutes:$seconds';
  }
}
