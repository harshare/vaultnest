import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/media/media_providers.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Runs [change], and says so if it fails. Returns whether it worked.
Future<bool> _tryChange(
  BuildContext context,
  Future<void> Function(VaultRepository) change,
) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  try {
    await change(container.read(vaultRepositoryProvider));
    return true;
  } on VaultException catch (e) {
    // After a lock the unlock screen is showing, so say nothing.
    if (e.code != VaultError.locked) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text("That change couldn't be saved.")),
        );
    }
    return false;
  } finally {
    container
      ..invalidate(albumsProvider)
      ..invalidate(vaultItemsProvider);
  }
}

/// Asks for a name and creates an album. Returns its id.
Future<String?> createAlbum(BuildContext context) async {
  final name = await _askName(context, title: 'New album', action: 'Create');
  if (name == null || !context.mounted) return null;
  String? id;
  await _tryChange(context, (r) async => id = await r.createAlbum(name));
  return id;
}

/// Asks for a new name for [album].
Future<void> renameAlbum(BuildContext context, VaultAlbum album) async {
  final name = await _askName(
    context,
    title: 'Rename album',
    action: 'Rename',
    current: album.name,
  );
  if (name == null || name == album.name || !context.mounted) return;
  await _tryChange(context, (r) => r.renameAlbum(album.id, name));
}

/// Confirms, then deletes [album] but not what is in it. Returns whether it
/// was deleted.
Future<bool> confirmAndDeleteAlbum(
  BuildContext context,
  VaultAlbum album,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Delete album?'),
      content: const Text(
        'Its photos and videos stay in the vault, under Photos & videos.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Delete album'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return false;
  return await _tryChange(context, (r) => r.deleteAlbum(album.id));
}

/// Lets the user pick an album for [items], or none, and moves them there.
/// Returns whether they were moved.
Future<bool> moveItems(BuildContext context, List<VaultItem> items) async {
  final choice = await showDialog<_Target>(
    context: context,
    builder: (context) => const _MoveDialog(),
  );
  if (choice == null || !context.mounted) return false;
  var albumId = choice.albumId;
  if (choice.isNew) {
    albumId = await createAlbum(context);
    if (albumId == null || !context.mounted) return false;
  }
  final messenger = ScaffoldMessenger.of(context);
  final moved = await _tryChange(context, (r) async {
    for (final item in items) {
      await r.setItemAlbum(item.id, albumId);
    }
  });
  if (moved) {
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('${countItems(items)} moved')));
  }
  return moved;
}

class _Target {
  const _Target.album(this.albumId) : isNew = false;
  const _Target.newAlbum()
      : albumId = null,
        isNew = true;

  final String? albumId;
  final bool isNew;
}

class _MoveDialog extends ConsumerWidget {
  const _MoveDialog();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final albums = ref.watch(albumsProvider).value ?? const [];
    Widget option(IconData icon, String label, _Target target) =>
        SimpleDialogOption(
          onPressed: () => Navigator.of(context).pop(target),
          child: Row(
            children: [
              Icon(icon),
              const SizedBox(width: 16),
              Expanded(child: Text(label)),
            ],
          ),
        );
    return SimpleDialog(
      title: const Text('Move to album'),
      children: [
        option(Icons.add, 'New album', const _Target.newAlbum()),
        option(Icons.block, 'No album', const _Target.album(null)),
        for (final album in albums)
          option(
            Icons.photo_album_outlined,
            album.name,
            _Target.album(album.id),
          ),
      ],
    );
  }
}

Future<String?> _askName(
  BuildContext context, {
  required String title,
  required String action,
  String current = '',
}) =>
    showDialog<String>(
      context: context,
      builder: (context) =>
          _NameDialog(title: title, action: action, current: current),
    );

class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.title,
    required this.action,
    required this.current,
  });

  final String title;
  final String action;
  final String current;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _name = TextEditingController(text: widget.current);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (name.isNotEmpty) Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      // An album's name can give away what is in it, so keep the keyboard
      // from learning it.
      content: TextField(
        key: const Key('album-name'),
        controller: _name,
        autofocus: true,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
        autofillHints: null,
        maxLength: 60,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(labelText: 'Name'),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(onPressed: _submit, child: Text(widget.action)),
      ],
    );
  }
}
