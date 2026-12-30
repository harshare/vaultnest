import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/files/file_message.dart';
import 'package:vault/src/features/files/file_type.dart';
import 'package:vault/src/features/files/file_view.dart';
import 'package:vault/src/features/files/office_view.dart';
import 'package:vault/src/features/files/pdf_view.dart';
import 'package:vault/src/features/files/text_view.dart';
import 'package:vault/src/features/media/delete_items.dart';
import 'package:vault/src/features/media/export_items.dart';
import 'package:vault/src/features/media/media_providers.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/media/video_view.dart';
import 'package:vault/src/features/media/zoomable_image.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// Bytes that are enough to tell what a file is.
const _startLength = 4096;

/// Shows an imported file, decrypted in memory. If the app can't show it, it
/// says so and offers to export it.
class FileScreen extends ConsumerStatefulWidget {
  const FileScreen({required this.id, super.key});

  final String id;

  @override
  ConsumerState<FileScreen> createState() => _FileScreenState();
}

class _FileScreenState extends ConsumerState<FileScreen> {
  bool _busy = false;

  Future<void> _delete(VaultItem file) async {
    try {
      final deleted = await confirmAndDeleteItems(
        context,
        [
          file,
        ],
        onDeleting: () => setState(() => _busy = true),
      );
      // Not if the user already went back while it was deleting.
      if (deleted && mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
        context.pop();
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final files = ref.watch(itemsProvider(const PlainFiles()));
    final file = files.value?.where((i) => i.id == widget.id).firstOrNull;
    if (file == null) {
      return Scaffold(
        appBar: AppBar(actions: const [LockButton()]),
        body: Center(
          child: files.isLoading || _busy
              ? const CircularProgressIndicator()
              : const Text("This file couldn't be opened."),
        ),
      );
    }
    return FileContent(
      key: ValueKey(file.id),
      load: () async {
        final start = await ref
            .read(vaultRepositoryProvider)
            .readStart(file.id, _startLength);
        return FileType.of(file.name, start);
      },
      loading: _screen(file, const Center(child: CircularProgressIndicator())),
      failed: _screen(
        file,
        const Center(child: Text("This file couldn't be opened.")),
      ),
      builder: (context, type) => switch (type) {
        FileType.pdf => _screen(file, PdfView(file: file), dark: true),
        FileType.image => _screen(
            file,
            ZoomableImage(
              image: VaultImage.photo(
                ref.watch(vaultRepositoryProvider),
                file.id,
              ),
              onZoomed: (_) {},
            ),
            dark: true,
          ),
        FileType.video => _screen(file, VideoView(video: file), dark: true),
        FileType.audio => _screen(
            file,
            VideoView(video: file, soundOnly: true),
            dark: true,
          ),
        FileType.text => _screen(file, TextFileView(file: file)),
        FileType.office => _screen(file, OfficeView(file: file)),
        FileType.lockedOffice => _message(
            file,
            'This file is protected by a password, so it can only be opened '
            'in another app.',
          ),
        FileType.oldOffice => _message(
            file,
            'Word, Excel and PowerPoint files in the format from before 2007 '
            "can't be shown here. Saved as .docx, .xlsx or .pptx, they can.",
          ),
        FileType.other => _message(
            file,
            "This type of file can't be shown here. To open it in another "
            'app, export a copy.',
          ),
      },
    );
  }

  Widget _message(VaultItem file, String text) =>
      _screen(file, FileMessage(file: file, text: text));

  /// Pictures are on black, like photos.
  Widget _screen(VaultItem file, Widget body, {bool dark = false}) => Scaffold(
        backgroundColor: dark ? Colors.black : null,
        appBar: AppBar(
          backgroundColor: dark ? Colors.black : null,
          foregroundColor: dark ? Colors.white : null,
          title: Text(file.name),
          actions: [
            IconButton(
              onPressed:
                  _busy ? null : () => confirmAndExportItems(context, [file]),
              tooltip: 'Export',
              icon: const Icon(Icons.file_upload_outlined),
            ),
            IconButton(
              onPressed: _busy ? null : () => _delete(file),
              tooltip: 'Delete file',
              icon: const Icon(Icons.delete_outline),
            ),
            const LockButton(),
          ],
        ),
        body: dark
            ? DefaultTextStyle.merge(
                style: const TextStyle(color: Colors.white),
                child: body,
              )
            : body,
      );
}
