import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/secret_text_field.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// Fewest digits in a PIN. Matches `MIN_PIN_LEN` in `vault_core`.
const minPinLength = 6;

/// Fewest characters in a passphrase. Matches `MIN_PASSPHRASE_LEN`.
const minPassphraseLength = 8;

/// Chooses a new PIN or passphrase, typed twice, with a strength check.
class NewSecretForm extends ConsumerStatefulWidget {
  const NewSecretForm({
    required this.title,
    required this.message,
    required this.submitLabel,
    required this.busy,
    required this.onSubmit,
    this.error,
    super.key,
  });

  final String title;
  final String message;
  final String submitLabel;
  final bool busy;

  /// Called with an accepted secret.
  final ValueChanged<String> onSubmit;

  /// Failure of the last submit, if any.
  final String? error;

  @override
  ConsumerState<NewSecretForm> createState() => _NewSecretFormState();
}

class _NewSecretFormState extends ConsumerState<NewSecretForm> {
  final _secret = TextEditingController();
  final _confirm = TextEditingController();
  bool _pin = true;
  SecretStrength? _strength;
  String? _error;

  @override
  void dispose() {
    _secret
      ..clear()
      ..dispose();
    _confirm
      ..clear()
      ..dispose();
    super.dispose();
  }

  SecretStrength _rate(String secret) {
    final repository = ref.read(vaultRepositoryProvider);
    final bytes = Uint8List.fromList(utf8.encode(secret));
    return _pin
        ? repository.checkPin(bytes)
        : repository.checkPassphrase(bytes);
  }

  void _onChanged(String secret) => setState(() {
        _error = null;
        _strength = secret.isEmpty ? null : _rate(secret);
      });

  void _setKind({required bool pin}) => setState(() {
        _pin = pin;
        _secret.clear();
        _confirm.clear();
        _strength = null;
        _error = null;
      });

  void _submit() {
    final secret = _secret.text;
    final error = switch (_rate(secret)) {
      SecretStrength.tooShort => _pin
          ? 'Use at least $minPinLength digits.'
          : 'Use at least $minPassphraseLength characters.',
      SecretStrength.weak => _pin
          ? 'That PIN is easy to guess. Avoid repeats and sequences.'
          : 'That passphrase is easy to guess. Try four or more random words.',
      _ when secret != _confirm.text =>
        _pin ? "The PINs don't match." : "The passphrases don't match.",
      _ => null,
    };
    setState(() => _error = error);
    if (error != null) return;
    _secret.clear();
    _confirm.clear();
    setState(() => _strength = null);
    widget.onSubmit(secret);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final kind = _pin ? 'PIN' : 'passphrase';
    final keyboard =
        _pin ? TextInputType.number : TextInputType.visiblePassword;
    final formatters = [if (_pin) FilteringTextInputFormatter.digitsOnly];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(Icons.lock_outline, size: 48, color: theme.colorScheme.primary),
        const SizedBox(height: 16),
        Text(
          widget.title,
          style: theme.textTheme.headlineSmall,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        Text(widget.message, textAlign: TextAlign.center),
        const SizedBox(height: 24),
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: true, label: Text('PIN')),
            ButtonSegment(value: false, label: Text('Passphrase')),
          ],
          selected: {_pin},
          onSelectionChanged:
              widget.busy ? null : (s) => _setKind(pin: s.single),
        ),
        const SizedBox(height: 12),
        Text(
          _pin
              ? "Quick to type. Don't reuse your phone's PIN. If someone "
                  'copies the files off this phone, a passphrase protects '
                  'you far better.'
              : 'The strongest protection. Four or more random words work '
                  'well.',
          style: theme.textTheme.bodySmall,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 16),
        SecretTextField(
          key: const Key('passphrase'),
          controller: _secret,
          label: _pin ? 'PIN ($minPinLength or more digits)' : 'Passphrase',
          keyboardType: keyboard,
          inputFormatters: formatters,
          enabled: !widget.busy,
          textInputAction: TextInputAction.next,
          onChanged: _onChanged,
        ),
        if (_strength case final strength?) ...[
          const SizedBox(height: 8),
          _StrengthMeter(strength),
        ],
        const SizedBox(height: 12),
        SecretTextField(
          key: const Key('confirm'),
          controller: _confirm,
          label: 'Confirm $kind',
          keyboardType: keyboard,
          inputFormatters: formatters,
          enabled: !widget.busy,
          onSubmitted: (_) => _submit(),
        ),
        if (_error ?? widget.error case final error?) ...[
          const SizedBox(height: 12),
          Text(
            error,
            style: TextStyle(color: theme.colorScheme.error),
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: 24),
        FilledButton(
          onPressed: widget.busy ? null : _submit,
          child: widget.busy
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(widget.submitLabel),
        ),
      ],
    );
  }
}

class _StrengthMeter extends StatelessWidget {
  const _StrengthMeter(this.strength);

  final SecretStrength strength;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (value, label, color) = switch (strength) {
      SecretStrength.tooShort => (0.1, 'Too short', scheme.error),
      SecretStrength.weak => (0.25, 'Easy to guess', scheme.error),
      SecretStrength.fair => (0.5, 'OK', scheme.tertiary),
      SecretStrength.good => (0.75, 'Good', scheme.primary),
      SecretStrength.strong => (1.0, 'Strong', scheme.primary),
    };
    return Row(
      children: [
        Expanded(child: LinearProgressIndicator(value: value, color: color)),
        const SizedBox(width: 12),
        Text(label, key: const Key('strength')),
      ],
    );
  }
}
