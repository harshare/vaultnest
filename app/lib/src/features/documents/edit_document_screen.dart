import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/documents/document_form.dart';
import 'package:vault/src/features/documents/document_providers.dart';
import 'package:vault/src/features/documents/document_type.dart';
import 'package:vault/src/features/vault/lock_button.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Changes a document's name, type, holder, number and dates.
class EditDocumentScreen extends ConsumerWidget {
  const EditDocumentScreen({required this.id, super.key});

  final String id;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final details = ref.watch(documentDetailsProvider(id));
    final item = (ref.watch(documentsProvider).value ?? const [])
        .where((item) => item.id == id)
        .firstOrNull;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Edit document'),
        actions: const [LockButton()],
      ),
      body: switch ((item, details)) {
        (final item?, AsyncValue(value: final details?)) =>
          _Form(item: item, details: details),
        (_, AsyncError()) =>
          const Center(child: Text("This document couldn't be opened.")),
        _ => const Center(child: CircularProgressIndicator()),
      },
    );
  }
}

class _Form extends ConsumerStatefulWidget {
  const _Form({required this.item, required this.details});

  final VaultItem item;
  final DocumentDetails details;

  @override
  ConsumerState<_Form> createState() => _FormState();
}

class _FormState extends ConsumerState<_Form> {
  late final _name = TextEditingController(text: widget.item.name);
  late final _holder = TextEditingController(text: widget.details.holder);
  late final _number = TextEditingController(text: widget.details.number);
  late DocumentType _type = DocumentType.of(widget.details.docType);
  late int? _issued = widget.details.issueDate;
  late int? _expires = widget.details.expiryDate;
  bool _saving = false;

  @override
  void dispose() {
    _name.dispose();
    _holder.dispose();
    _number.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    void say(String message) => messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));

    if ((_issued, _expires) case (final issued?, final expires?)
        when expires < issued) {
      say('It expires before it was issued. Check the dates.');
      return;
    }
    setState(() => _saving = true);
    final id = widget.item.id;
    final name = _name.text.trim();
    // Keeps a type that a newer version of the app stored.
    final sameType = _type == DocumentType.of(widget.details.docType);
    try {
      await container.read(vaultRepositoryProvider).updateDocument(
            id,
            name.isEmpty ? _type.label : name,
            DocumentDetails(
              docType: sameType ? widget.details.docType : _type.stored,
              holder: _holder.text,
              number: _number.text,
              issueDate: _issued,
              expiryDate: _expires,
            ),
          );
      container
        ..invalidate(vaultItemsProvider)
        ..invalidate(documentDetailsProvider(id));
      if (mounted) context.pop();
    } on VaultException catch (e) {
      // After a lock the unlock screen is showing, so say nothing.
      if (e.code != VaultError.locked) say("The changes couldn't be saved.");
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final fields = [
      DocumentTextField(
        key: const Key('document-name'),
        controller: _name,
        label: 'Name',
        hint: _type.label,
        capitalization: TextCapitalization.sentences,
        enabled: !_saving,
      ),
      DocumentTypeField(
        type: _type,
        onChanged: _saving ? null : (type) => setState(() => _type = type),
      ),
      DocumentTextField(
        key: const Key('document-holder'),
        controller: _holder,
        label: 'Holder',
        enabled: !_saving,
      ),
      DocumentTextField(
        key: const Key('document-number'),
        controller: _number,
        label: 'Number',
        capitalization: TextCapitalization.characters,
        enabled: !_saving,
      ),
      _DayField(
        label: 'Issued',
        day: _issued,
        onChanged: _saving ? null : (day) => setState(() => _issued = day),
      ),
      _DayField(
        label: 'Expires',
        day: _expires,
        onChanged: _saving ? null : (day) => setState(() => _expires = day),
      ),
      FilledButton(
        onPressed: _saving ? null : _save,
        child: const Text('Save'),
      ),
    ];
    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: fields.length,
      separatorBuilder: (context, i) => const SizedBox(height: 16),
      itemBuilder: (context, i) => fields[i],
    );
  }
}

/// A date that can be left out.
class _DayField extends StatelessWidget {
  const _DayField({
    required this.label,
    required this.day,
    required this.onChanged,
  });

  final String label;

  /// As the vault stores it; see [dayToSeconds].
  final int? day;

  /// Null while it can't be changed.
  final ValueChanged<int?>? onChanged;

  Future<void> _choose(BuildContext context) async {
    final chosen = await showDatePicker(
      context: context,
      initialDate: day == null ? null : secondsToDay(day!),
      firstDate: DateTime(1900),
      lastDate: DateTime(2200),
      helpText: label,
    );
    if (chosen != null) onChanged?.call(dayToSeconds(chosen));
  }

  @override
  Widget build(BuildContext context) => InkWell(
        key: Key('day-$label'),
        onTap: onChanged == null ? null : () => _choose(context),
        child: InputDecorator(
          isEmpty: day == null,
          decoration: InputDecoration(
            labelText: label,
            border: const OutlineInputBorder(),
            suffixIcon: day == null
                ? const Icon(Icons.calendar_today_outlined)
                : IconButton(
                    onPressed:
                        onChanged == null ? null : () => onChanged!(null),
                    tooltip: 'Remove ${label.toLowerCase()} date',
                    icon: const Icon(Icons.clear),
                  ),
          ),
          child: day == null ? null : Text(formatDay(context, day!)),
        ),
      );
}
