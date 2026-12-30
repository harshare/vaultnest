import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/camera/open_camera.dart';
import 'package:vault/src/features/entitlements/free_usage.dart';
import 'package:vault/src/features/media/album_dialogs.dart';
import 'package:vault/src/features/media/delete_items.dart';
import 'package:vault/src/features/media/export_items.dart';
import 'package:vault/src/features/media/import_items.dart';
import 'package:vault/src/features/media/media_providers.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/media/vault_image.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// All photos and videos, one album, or the Files album. Long-press an item,
/// or tap Select, to pick items to move, export or delete.
class ItemsScreen extends ConsumerStatefulWidget {
  const ItemsScreen({this.source = const AllMedia(), super.key});

  final ItemSource source;

  @override
  ConsumerState<ItemsScreen> createState() => _ItemsScreenState();
}

class _ItemsScreenState extends ConsumerState<ItemsScreen> {
  bool _importing = false;
  bool _selecting = false;
  bool _deleting = false;
  final Set<String> _selected = {};

  bool get _files => widget.source is PlainFiles;

  void _startSelecting([String? id]) {
    if (_deleting) return;
    setState(() {
      _selecting = true;
      if (id != null) _selected.add(id);
    });
  }

  void _stopSelecting() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  void _toggle(String id) {
    if (_deleting) return;
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  List<VaultItem> _selectedItems() => [
        for (final item in ref.read(itemsProvider(widget.source)).value ??
            const <VaultItem>[])
          if (_selected.contains(item.id)) item,
      ];

  Future<void> _delete(List<VaultItem> items) async {
    try {
      final deleted = await confirmAndDeleteItems(
        context,
        items,
        onDeleting: () => setState(() => _deleting = true),
      );
      if (deleted && mounted) _stopSelecting();
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  Future<void> _export(List<VaultItem> items) async {
    if (await confirmAndExportItems(context, items) && mounted) {
      _stopSelecting();
    }
  }

  Future<void> _move() async {
    if (await moveItems(context, _selectedItems()) && mounted) {
      _stopSelecting();
    }
  }

  Future<void> _import() async {
    setState(() => _importing = true);
    try {
      await importItems(
        context,
        _files ? PickKind.files : PickKind.media,
        albumId: switch (widget.source) {
          InAlbum(:final albumId) => albumId,
          _ => null,
        },
      );
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _deleteAlbum(VaultAlbum album) async {
    if (await confirmAndDeleteAlbum(context, album) && mounted) context.pop();
  }

  void _open(VaultItem item) {
    if (_files) {
      showModalBottomSheet<void>(
        context: context,
        builder: (sheet) => _FileSheet(
          file: item,
          onExport: () {
            Navigator.of(sheet).pop();
            unawaited(_export([item]));
          },
          onDelete: () {
            Navigator.of(sheet).pop();
            unawaited(_delete([item]));
          },
        ),
      );
      return;
    }
    unawaited(
      context.push(
        switch (widget.source) {
          InAlbum(:final albumId) => '/albums/$albumId/${item.id}',
          _ => '/photos/${item.id}',
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final items = ref.watch(itemsProvider(widget.source));
    // After a partly failed delete, only items that still exist count.
    ref.listen(itemsProvider(widget.source), (previous, next) {
      if (next case AsyncData(value: final items) when _selected.isNotEmpty) {
        final ids = {for (final item in items) item.id};
        if (!ids.containsAll(_selected)) {
          setState(() => _selected.retainAll(ids));
        }
      }
    });
    final scaffold = Scaffold(
      appBar: _selecting ? _selectionBar() : _titleBar(items.value ?? const []),
      floatingActionButton: _selecting
          ? null
          : FloatingActionButton.extended(
              onPressed: _importing ? null : _import,
              icon: Icon(
                _files
                    ? Icons.note_add_outlined
                    : Icons.add_photo_alternate_outlined,
              ),
              label: const Text('Import'),
            ),
      body: Column(
        children: [
          const FreeUsageBar(documents: false),
          Expanded(
            child: switch (items) {
              AsyncValue(value: final items?) when items.isEmpty => Center(
                  child:
                      Text(_files ? 'No files yet' : 'No photos or videos yet'),
                ),
              AsyncValue(value: final items?) =>
                _files ? _list(items) : _grid(items),
              AsyncError() =>
                const Center(child: Text("Couldn't load your items.")),
              _ => const Center(child: CircularProgressIndicator()),
            },
          ),
        ],
      ),
    );
    // Back leaves selection first, then the screen.
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && !_deleting) _stopSelecting();
      },
      child: scaffold,
    );
  }

  AppBar _titleBar(List<VaultItem> items) {
    final album = switch (widget.source) {
      InAlbum(:final albumId) => (ref.watch(albumsProvider).value ?? const [])
          .where((a) => a.id == albumId)
          .firstOrNull,
      _ => null,
    };
    return AppBar(
      title: Text(
        switch (widget.source) {
          AllMedia() => 'Photos & videos',
          InAlbum() => album?.name ?? '',
          PlainFiles() => 'Files',
        },
      ),
      actions: [
        if (!_files)
          IconButton(
            onPressed: () => openCamera(
              context,
              albumId: switch (widget.source) {
                InAlbum(:final albumId) => albumId,
                _ => null,
              },
            ),
            tooltip: 'Camera',
            icon: const Icon(Icons.photo_camera_outlined),
          ),
        if (items.isNotEmpty)
          TextButton(
            onPressed: _startSelecting,
            child: const Text('Select'),
          ),
        const LockButton(),
        if (album != null)
          PopupMenuButton<void Function()>(
            tooltip: 'Album options',
            onSelected: (action) => action(),
            itemBuilder: (_) => [
              PopupMenuItem(
                value: () => unawaited(renameAlbum(context, album)),
                child: const Text('Rename album'),
              ),
              PopupMenuItem(
                value: () => unawaited(_deleteAlbum(album)),
                child: const Text('Delete album'),
              ),
            ],
          ),
      ],
    );
  }

  AppBar _selectionBar() {
    final idle = _selected.isNotEmpty && !_deleting;
    return AppBar(
      leading: IconButton(
        onPressed: _deleting ? null : _stopSelecting,
        tooltip: 'Cancel selection',
        icon: const Icon(Icons.close),
      ),
      title: Text('${_selected.length} selected'),
      actions: [
        if (!_files)
          IconButton(
            onPressed: idle ? _move : null,
            tooltip: 'Move selected',
            icon: const Icon(Icons.drive_file_move_outline),
          ),
        IconButton(
          onPressed: idle ? () => _export(_selectedItems()) : null,
          tooltip: 'Export selected',
          icon: const Icon(Icons.file_upload_outlined),
        ),
        IconButton(
          onPressed: idle ? () => _delete(_selectedItems()) : null,
          tooltip: 'Delete selected',
          icon: _deleting
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.delete_outline),
        ),
        const LockButton(),
      ],
    );
  }

  Widget _grid(List<VaultItem> items) => GridView.builder(
        // Room for the button below the last row.
        padding: EdgeInsets.fromLTRB(
          2,
          2,
          2,
          88 + MediaQuery.paddingOf(context).bottom,
        ),
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 128,
          mainAxisSpacing: 2,
          crossAxisSpacing: 2,
        ),
        itemCount: items.length,
        itemBuilder: (context, i) {
          final item = items[i];
          return _MediaTile(
            key: ValueKey(item.id),
            item: item,
            selected: _selecting ? _selected.contains(item.id) : null,
            onTap: () => _selecting ? _toggle(item.id) : _open(item),
            onLongPress: () =>
                _selecting ? _toggle(item.id) : _startSelecting(item.id),
          );
        },
      );

  Widget _list(List<VaultItem> items) => ListView.builder(
        // Room for the button below the last file.
        padding:
            EdgeInsets.only(bottom: 88 + MediaQuery.paddingOf(context).bottom),
        itemCount: items.length,
        itemBuilder: (context, i) {
          final item = items[i];
          final selected = _selecting && _selected.contains(item.id);
          return ListTile(
            key: Key('tile-${item.id}'),
            selected: selected,
            leading: Icon(
              switch ((_selecting, selected)) {
                (false, _) => Icons.insert_drive_file_outlined,
                (true, true) => Icons.check_circle,
                (true, false) => Icons.radio_button_unchecked,
              },
            ),
            title: Text(
              item.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(formatSize(item.size)),
            onTap: () => _selecting ? _toggle(item.id) : _open(item),
            onLongPress: () =>
                _selecting ? _toggle(item.id) : _startSelecting(item.id),
          );
        },
      );
}

/// A file size for people, such as "1.4 MB".
String formatSize(int bytes) {
  if (bytes < 1000) return '$bytes B';
  var value = bytes / 1000;
  for (final unit in ['kB', 'MB']) {
    if (value < 999.5) {
      return '${value.toStringAsFixed(value < 9.95 ? 1 : 0)} $unit';
    }
    value /= 1000;
  }
  return '${value.toStringAsFixed(1)} GB';
}

class _FileSheet extends StatelessWidget {
  const _FileSheet({
    required this.file,
    required this.onExport,
    required this.onDelete,
  });

  final VaultItem file;
  final VoidCallback onExport;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            title: Text(file.name),
            subtitle: Text(formatSize(file.size)),
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.file_upload_outlined),
            title: const Text('Export'),
            onTap: onExport,
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: const Text('Delete'),
            onTap: onDelete,
          ),
        ],
      ),
    );
  }
}

class _MediaTile extends ConsumerWidget {
  const _MediaTile({
    required this.item,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    super.key,
  });

  final VaultItem item;

  /// Whether the item is selected, or `null` when not selecting.
  final bool? selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = Theme.of(context).colorScheme;
    final video = item.kind == ItemKind.video;
    final placeholder = ColoredBox(
      color: colors.surfaceContainerHighest,
      child: Icon(
        video ? Icons.movie_outlined : Icons.photo_outlined,
        color: colors.onSurfaceVariant,
      ),
    );
    return Semantics(
      button: true,
      label: video ? 'Video' : 'Photo',
      selected: selected,
      child: InkWell(
        key: Key('tile-${item.id}'),
        onTap: onTap,
        onLongPress: onLongPress,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (item.hasThumbnail)
              Image(
                image: VaultImage.thumbnail(
                  ref.watch(vaultRepositoryProvider),
                  item.id,
                ),
                fit: BoxFit.cover,
                frameBuilder: (context, child, frame, wasSync) =>
                    frame == null ? placeholder : child,
                errorBuilder: (context, error, stack) => placeholder,
              )
            else
              placeholder,
            if (video)
              const Align(
                alignment: Alignment.bottomLeft,
                child: Padding(
                  padding: EdgeInsets.all(4),
                  child: Icon(
                    Icons.play_circle_outline,
                    color: Colors.white,
                    shadows: [Shadow(blurRadius: 4)],
                  ),
                ),
              ),
            if (selected case final selected?) ...[
              if (selected)
                ColoredBox(color: colors.primary.withValues(alpha: 0.4)),
              Align(
                alignment: Alignment.topRight,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    selected
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    color: Colors.white,
                    shadows: const [Shadow(blurRadius: 4)],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
