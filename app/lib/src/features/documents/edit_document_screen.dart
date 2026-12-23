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

/// Changes a document's name, type and other fields.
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
  late final _nationality =
      TextEditingController(text: widget.details.nationality);
  late DocumentType? _type = _typeOf(widget.details);
  late int? _born = widget.details.birthDate;
  late int? _issued = widget.details.issueDate;
  late int? _expires = widget.details.expiryDate;
  bool _saving = false;

  /// Null if it still has to be recognised.
  static DocumentType? _typeOf(DocumentDetails details) =>
      details.docType == DocumentType.unknown
          ? null
          : DocumentType.of(details.docType);

  /// The document's text may be read while this is open. What it says goes
  /// into the fields that the user hasn't changed.
  @override
  void didUpdateWidget(_Form old) {
    super.didUpdateWidget(old);
    if (widget.item.name != old.item.name && _name.text == old.item.name) {
      _name.text = widget.item.name;
    }
    if (widget.details == old.details) return;
    final now = _edited(old.details)(widget.details);
    _type = _typeOf(now);
    _born = now.birthDate;
    _issued = now.issueDate;
    _expires = now.expiryDate;
    for (final (controller, text) in [
      (_holder, now.holder),
      (_number, now.number),
      (_nationality, now.nationality),
    ]) {
      // Setting it would move the cursor.
      if (controller.text != (text ?? '')) controller.text = text ?? '';
    }
  }

  /// What the user has changed since [before], to be applied to other
  /// details.
  DocumentDetails Function(DocumentDetails) _edited(DocumentDetails before) {
    T Function(T) change<T>(T old, T mine) =>
        (latest) => mine == old ? latest : mine;
    String? Function(String?) text(String? old, String mine) =>
        change(old, mine == (old ?? '') ? old : mine);

    // Keeps a type that a newer version of the app stored.
    final mine = _type == _typeOf(before)
        ? before.docType
        : _type?.stored ?? DocumentType.unknown;
    final type = change(before.docType, mine);
    final holder = text(before.holder, _holder.text);
    final number = text(before.number, _number.text);
    final nationality = text(before.nationality, _nationality.text);
    final born = change(before.birthDate, _born);
    final issued = change(before.issueDate, _issued);
    final expires = change(before.expiryDate, _expires);
    return (latest) => DocumentDetails(
          docType: type(latest.docType),
          holder: holder(latest.holder),
          number: number(latest.number),
          nationality: nationality(latest.nationality),
          birthDate: born(latest.birthDate),
          issueDate: issued(latest.issueDate),
          expiryDate: expires(latest.expiryDate),
          // The vault drops those that have an answer now.
          dateQuestions: latest.dateQuestions,
        );
  }

  @override
  void dispose() {
    _nationality.dispose();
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
    final type = _type?.label ?? widget.item.name;
    final edited = _edited(widget.details);
    final repository = container.read(vaultRepositoryProvider);
    try {
      // Its text may have been read just now.
      final latest = await repository.documentDetails(id);
      await repository.updateDocument(
        id,
        name.isEmpty ? type : name,
        edited(latest),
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
    final isPersonal = _type?.isPersonal ?? false;
    final fields = [
      DocumentTextField(
        key: const Key('document-name'),
        controller: _name,
        label: 'Name',
        hint: _type?.label,
        capitalization: TextCapitalization.sentences,
        enabled: !_saving,
      ),
      DocumentTypeField(
        type: _type,
        canBeUnknown: _typeOf(widget.details) == null,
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
      if (isPersonal || _nationality.text.isNotEmpty)
        DocumentTextField(
          key: const Key('document-nationality'),
          controller: _nationality,
          label: 'Nationality',
          enabled: !_saving,
        ),
      if (isPersonal || _born != null)
        _DayField(
          label: 'Born',
          day: _born,
          onChanged: _saving ? null : (day) => setState(() => _born = day),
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
