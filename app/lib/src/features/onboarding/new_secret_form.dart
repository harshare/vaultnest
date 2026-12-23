import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/pattern_pad.dart';
import 'package:vault/src/features/security/secret_text_field.dart';
import 'package:vault/src/features/unlock/pattern_preference.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// Fewest digits in a PIN. Matches `MIN_PIN_LEN` in `vault_core`.
const minPinLength = 6;

/// Fewest characters in a passphrase. Matches `MIN_PASSPHRASE_LEN`.
const minPassphraseLength = 8;

/// Fewest dots in a pattern. Matches `MIN_PATTERN_DOTS`.
const minPatternDots = 6;

enum _Kind { pin, pattern, passphrase }

/// Chooses a new PIN, pattern or passphrase, entered twice, with a
/// strength check.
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
  _Kind _kind = _Kind.pin;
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
    return switch (_kind) {
      _Kind.pin => repository.checkPin(bytes),
      _Kind.pattern => repository.checkPattern(bytes),
      _Kind.passphrase => repository.checkPassphrase(bytes),
    };
  }

  void _onChanged(String secret) => setState(() {
        _error = null;
        _strength = secret.isEmpty ? null : _rate(secret);
      });

  void _setKind(_Kind kind) => setState(() {
        _kind = kind;
        _clear();
        _error = null;
      });

  void _clear() {
    _secret.clear();
    _confirm.clear();
    _strength = null;
  }

  /// First drawing sets the pattern, the second confirms it.
  void _onDrawn(String pattern) {
    if (_secret.text.isEmpty) {
      final strength = _rate(pattern);
      setState(() {
        _error = _problem(strength) ??
            (PatternGrid.fiveByFive.hasLongSlant(pattern)
                ? 'Long slanted lines are hard to draw the same way twice. '
                    'Use shorter ones, or go straight along a row, column '
                    'or diagonal.'
                : null);
        if (_error == null) {
          _secret.text = pattern;
          _strength = strength;
        }
      });
    } else {
      setState(() {
        final matches = pattern == _secret.text;
        _confirm.text = matches ? pattern : '';
        _error = matches ? null : "The patterns don't match. Draw it again.";
      });
    }
  }

  String? _problem(SecretStrength strength) => switch ((strength, _kind)) {
        (SecretStrength.tooShort, _Kind.pin) =>
          'Use at least $minPinLength digits.',
        (SecretStrength.tooShort, _Kind.pattern) =>
          'Connect at least $minPatternDots dots.',
        (SecretStrength.tooShort, _Kind.passphrase) =>
          'Use at least $minPassphraseLength characters.',
        (SecretStrength.weak, _Kind.pin) =>
          'That PIN is easy to guess. Avoid repeats and sequences.',
        (SecretStrength.weak, _Kind.pattern) =>
          'That pattern is easy to guess. Avoid letters and simple shapes.',
        (SecretStrength.weak, _Kind.passphrase) =>
          'That passphrase is easy to guess. Try four or more random words.',
        _ => null,
      };

  void _submit() {
    final secret = _secret.text;
    final error = _problem(_rate(secret)) ??
        (secret == _confirm.text
            ? null
            : _kind == _Kind.pin
                ? "The PINs don't match."
                : "The passphrases don't match.");
    setState(() => _error = error);
    if (error != null) return;
    setState(_clear);
    ref.read(patternPreferenceProvider.notifier).set(_kind == _Kind.pattern);
    widget.onSubmit(secret);
  }

  /// A pattern has nothing to submit until it was drawn twice.
  bool get _ready => _kind != _Kind.pattern || _confirm.text.isNotEmpty;

  List<Widget> _patternInput() {
    final drawn = _secret.text.isNotEmpty;
    return [
      Text(
        _confirm.text.isNotEmpty
            ? 'Pattern confirmed.'
            : drawn
                ? 'Draw it again to confirm.'
                : 'Connect at least $minPatternDots dots.',
        textAlign: TextAlign.center,
      ),
      const SizedBox(height: 8),
      Center(
        child: PatternPad(
          key: const Key('pattern'),
          enabled: !widget.busy && _confirm.text.isEmpty,
          onDrawn: _onDrawn,
        ),
      ),
      if (drawn)
        TextButton(
          onPressed: widget.busy ? null : () => _setKind(_Kind.pattern),
          child: const Text('Start over'),
        ),
    ];
  }

  List<Widget> _textInput() {
    final pin = _kind == _Kind.pin;
    final keyboard = pin ? TextInputType.number : TextInputType.visiblePassword;
    final formatters = [if (pin) FilteringTextInputFormatter.digitsOnly];
    return [
      SecretTextField(
        key: const Key('passphrase'),
        controller: _secret,
        label: pin ? 'PIN ($minPinLength or more digits)' : 'Passphrase',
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
        label: pin ? 'Confirm PIN' : 'Confirm passphrase',
        keyboardType: keyboard,
        inputFormatters: formatters,
        enabled: !widget.busy,
        onSubmitted: (_) => _submit(),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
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
        SegmentedButton<_Kind>(
          showSelectedIcon: false,
          segments: const [
            ButtonSegment(value: _Kind.pin, label: Text('PIN')),
            ButtonSegment(value: _Kind.pattern, label: Text('Pattern')),
            ButtonSegment(value: _Kind.passphrase, label: Text('Passphrase')),
          ],
          selected: {_kind},
          onSelectionChanged: widget.busy ? null : (s) => _setKind(s.single),
        ),
        const SizedBox(height: 12),
        Text(
          switch (_kind) {
            _Kind.pin =>
              "Quick to type. Don't reuse your phone's PIN. If someone "
                  'copies the files off this phone, a passphrase protects '
                  'you far better.',
            _Kind.pattern =>
              'Quick to draw, but the easiest of the three to guess or to '
                  "see over your shoulder. Don't reuse your phone's pattern. "
                  'A passphrase protects you far better.',
            _Kind.passphrase =>
              'The strongest protection. Four or more random words work '
                  'well.',
          },
          style: theme.textTheme.bodySmall,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 16),
        if (_kind == _Kind.pattern) ..._patternInput() else ..._textInput(),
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
          onPressed: widget.busy || !_ready ? null : _submit,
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
