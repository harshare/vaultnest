import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/files/file_type.dart';
import 'package:vault/src/features/media/export_items.dart';
import 'package:vault/src/rust/api/vault.dart';

/// Says why a file isn't shown, and offers to export it.
class FileMessage extends StatelessWidget {
  const FileMessage({required this.file, required this.text, super.key});

  final VaultItem file;
  final String text;

  @override
  Widget build(BuildContext context) {
    final color = DefaultTextStyle.of(context).style.color;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(FileType.ofName(file.name).icon, size: 64, color: color),
            const SizedBox(height: 16),
            Text(text, textAlign: TextAlign.center),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: () => confirmAndExportItems(context, [file]),
              icon: const Icon(Icons.file_upload_outlined),
              label: const Text('Export a copy'),
            ),
          ],
        ),
      ),
    );
  }
}
