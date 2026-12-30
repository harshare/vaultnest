import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/files/file_message.dart';
import 'package:vault/src/features/files/file_type.dart';
import 'package:vault/src/features/files/file_view.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// How much of a text file is shown.
const int kMaxTextBytes = 2 * 1024 * 1024;

/// A text file, as plain text. Can't be selected: what is copied would leave
/// the vault through the clipboard.
class TextFileView extends ConsumerWidget {
  const TextFileView({required this.file, super.key});

  final VaultItem file;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repository = ref.watch(vaultRepositoryProvider);
    final isCut = file.size > kMaxTextBytes;
    return FileContent(
      load: () async {
        final bytes = await repository.readStart(file.id, kMaxTextBytes);
        // As it is in memory anyway, but no longer than needed.
        final lines = splitLines(decodeText(bytes, isCut: isCut));
        bytes.fillRange(0, bytes.length, 0);
        return lines;
      },
      failed: FileMessage(file: file, text: "This file can't be shown."),
      builder: (context, lines) => Column(
        children: [
          if (isCut)
            const FileNote(
              'Only the start of this file is shown. Export it to see all '
              'of it.',
            ),
          Expanded(
            child: lines.isEmpty
                ? const Center(child: Text('This file is empty.'))
                : Scrollbar(
                    child: ListView.builder(
                      padding: const EdgeInsets.all(16),
                      itemCount: lines.length,
                      itemBuilder: (context, i) => Text(lines[i]),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}
