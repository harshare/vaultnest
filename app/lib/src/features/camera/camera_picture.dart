import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/camera/vault_camera.dart';

/// The live picture, or why there is none.
class CameraPicture extends StatelessWidget {
  const CameraPicture({
    required this.view,
    required this.failure,
    required this.onRetry,
    required this.onOpenSettings,
    super.key,
  });

  /// Null while the camera starts.
  final CameraView? view;
  final CameraFailure? failure;
  final VoidCallback onRetry;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    if (failure case final failure?) {
      final denied = failure == CameraFailure.denied;
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              denied
                  ? 'Vaultberry needs your permission to use the camera.'
                  : "The camera isn't available right now.",
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            FilledButton(onPressed: onRetry, child: const Text('Try again')),
            if (denied)
              TextButton(
                onPressed: onOpenSettings,
                child: const Text('Open settings'),
              ),
          ],
        ),
      );
    }
    final view = this.view;
    if (view == null) return const CircularProgressIndicator();
    return Transform.flip(
      flipX: view.mirror,
      child: RotatedBox(
        quarterTurns: view.quarterTurns,
        child: AspectRatio(
          aspectRatio: view.aspectRatio,
          child: Texture(textureId: view.textureId),
        ),
      ),
    );
  }
}
