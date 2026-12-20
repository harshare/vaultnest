import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/photos/photos_providers.dart';
import 'package:vault/src/features/vault/lock_button.dart';

/// Full-screen view of one photo, decrypted into memory.
class PhotoViewerScreen extends ConsumerWidget {
  const PhotoViewerScreen({required this.id, super.key});

  /// The photo's item id.
  final String id;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final photo = ref.watch(photoBytesProvider(id));
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        actions: const [LockButton()],
      ),
      body: Center(
        child: switch (photo) {
          AsyncData(value: final bytes) => InteractiveViewer(
              maxScale: 8,
              child: Image.memory(
                bytes,
                key: const Key('photo'),
                errorBuilder: (context, error, stack) => const _Message(
                  "This photo can't be shown.",
                ),
              ),
            ),
          AsyncError() => const _Message("This photo couldn't be opened."),
          _ => const CircularProgressIndicator(),
        },
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(text, style: const TextStyle(color: Colors.white70));
  }
}
