import 'package:material_ui/material_ui.dart';

/// Loads something of a file once, and shows it.
class FileContent<T> extends StatefulWidget {
  const FileContent({
    required this.load,
    required this.builder,
    required this.failed,
    this.loading = const Center(child: CircularProgressIndicator()),
    super.key,
  });

  final Future<T> Function() load;
  final Widget Function(BuildContext context, T content) builder;

  /// Shown if [load] fails.
  final Widget failed;

  /// Shown until then.
  final Widget loading;

  @override
  State<FileContent<T>> createState() => _FileContentState<T>();
}

class _FileContentState<T> extends State<FileContent<T>> {
  late final Future<T> _content = widget.load();

  @override
  Widget build(BuildContext context) => FutureBuilder(
        future: _content,
        builder: (context, content) => content.hasError
            ? widget.failed
            : content.hasData
                ? widget.builder(context, content.requireData)
                : widget.loading,
      );
}

/// A line above a file, about how it is shown.
class FileNote extends StatelessWidget {
  const FileNote(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              const Icon(Icons.info_outline, size: 20),
              const SizedBox(width: 12),
              Expanded(
                child: Text(text, style: Theme.of(context).textTheme.bodySmall),
              ),
            ],
          ),
        ),
      );
}
