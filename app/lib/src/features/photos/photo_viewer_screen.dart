import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/photos/delete_photos.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// Full-screen view of one photo, decrypted into memory.
class PhotoViewerScreen extends ConsumerStatefulWidget {
  const PhotoViewerScreen({required this.id, super.key});

  /// The photo's item id.
  final String id;

  @override
  ConsumerState<PhotoViewerScreen> createState() => _PhotoViewerScreenState();
}

class _PhotoViewerScreenState extends ConsumerState<PhotoViewerScreen> {
  bool _deleting = false;

  Future<void> _delete() async {
    try {
      final deleted = await confirmAndDeletePhotos(
        context,
        {widget.id},
        onDeleting: () => setState(() => _deleting = true),
      );
      // Not if the user already went back while it was deleting.
      if (deleted && mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
        context.pop();
      }
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final photo = ref.watch(vaultImageBytesProvider(widget.id));
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            onPressed: _deleting ? null : _delete,
            tooltip: 'Delete photo',
            icon: const Icon(Icons.delete_outline),
          ),
          const LockButton(),
        ],
      ),
      body: Center(
        child: switch (photo) {
          AsyncData(value: final bytes?) => InteractiveViewer(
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
