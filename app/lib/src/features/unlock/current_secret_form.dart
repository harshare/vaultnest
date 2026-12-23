import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/onboarding/new_secret_form.dart';
import 'package:vault/src/features/security/pattern_pad.dart';
import 'package:vault/src/features/security/secret_text_field.dart';
import 'package:vault/src/features/unlock/pattern_preference.dart';
import 'package:vault/src/features/unlock/vault_error_message.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Asks for the PIN, pattern or passphrase in use now, and counts down the
/// wait after too many wrong ones.
class CurrentSecretForm extends ConsumerStatefulWidget {
  const CurrentSecretForm({
    required this.icon,
    required this.title,
    required this.typeMessage,
    required this.drawMessage,
    required this.submitLabel,
    required this.onSubmit,
    this.busy = false,
    this.footer = const [],
    super.key,
  });

  final IconData icon;
  final String title;

  /// Shown above the text field.
  final String typeMessage;

  /// Shown above the pattern grid.
  final String drawMessage;
  final String submitLabel;

  /// Tries the secret. Returns why it failed, or `null` if it was right.
  final Future<VaultError?> Function(String secret) onSubmit;

  /// Whether something else keeps the form from being used.
  final bool busy;
  final List<Widget> footer;

  @override
  ConsumerState<CurrentSecretForm> createState() => _CurrentSecretFormState();
}

class _CurrentSecretFormState extends ConsumerState<CurrentSecretForm> {
  final _secret = TextEditingController();
  late final AppLifecycleListener _lifecycle;
  Timer? _ticker;
  bool _numberPad = false;
  bool _submitting = false;

  /// Whether to draw a pattern from before the grid had 5x5 dots. Not kept
  /// any longer than the form.
  bool _oldGrid = false;

  /// Seconds left before another attempt is allowed. Rust enforces it; this
  /// only drives the countdown.
  int _wait = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    // Timers don't run reliably in the background, so ask again on return.
    _lifecycle = AppLifecycleListener(onResume: _loadDelay);
    unawaited(_loadDelay());
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _lifecycle.dispose();
    _secret
      ..clear()
      ..dispose();
    super.dispose();
  }

  Future<void> _loadDelay() async {
    var delay = Duration.zero;
    try {
      delay = await ref.read(vaultRepositoryProvider).unlockDelay();
    } on VaultException {
      // Rust still enforces the delay if there is one.
    }
    if (!mounted) return;
    _ticker?.cancel();
    setState(() => _wait = delay.inSeconds);
    if (_wait == 0) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      setState(() => _wait--);
      if (_wait > 0) return;
      _ticker?.cancel();
      _error = null;
      unawaited(_loadDelay());
    });
  }

  Future<void> _submitText() async {
    final secret = _secret.text;
    if (secret.isEmpty) {
      setState(() => _error = 'Enter your PIN or passphrase.');
      return;
    }
    _secret.clear();
    await _submit(secret);
  }

  Future<void> _submitPattern(String pattern) async {
    // Too short to be right, so don't count it as a wrong attempt.
    if (patternLength(pattern) < minPatternDots) {
      setState(() => _error = 'Connect at least $minPatternDots dots.');
      return;
    }
    await _submit(pattern);
  }

  Future<void> _submit(String secret) async {
    if (_wait > 0 || _submitting) return;
    setState(() {
      _error = null;
      _submitting = true;
    });
    final error = await widget.onSubmit(secret);
    if (!mounted) return;
    setState(() {
      _submitting = false;
      _error = error == null ? null : vaultErrorMessage(error);
    });
    if (error != null) await _loadDelay();
  }

  void _setDrawing({required bool drawing}) {
    _secret.clear();
    setState(() {
      _error = null;
      _oldGrid = false;
    });
    ref.read(patternPreferenceProvider.notifier).set(drawing);
  }

  static String _format(int seconds) {
    final minutes = seconds ~/ 60;
    return '$minutes:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final busy = widget.busy || _submitting;
    final theme = Theme.of(context);
    final drawing = ref.watch(patternPreferenceProvider);
    final canTry = !busy && _wait == 0;
    final error = _wait > 0
        ? 'Too many wrong attempts. Try again in ${_format(_wait)}.'
        : _error;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(widget.icon, size: 48, color: theme.colorScheme.primary),
        const SizedBox(height: 16),
        Text(
          widget.title,
          style: theme.textTheme.headlineSmall,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        Text(
          drawing ? widget.drawMessage : widget.typeMessage,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 24),
        // Which kind this vault uses is not stored, because that would tell
        // an attacker what to guess. The default keyboard types a PIN or a
        // passphrase; the pattern grid is one tap away.
        if (drawing)
          Center(
            child: PatternPad(
              key: const Key('pattern'),
              grid:
                  _oldGrid ? PatternGrid.threeByThree : PatternGrid.fiveByFive,
              enabled: canTry,
              onDrawn: _submitPattern,
            ),
          )
        else
          SecretTextField(
            key: const Key('passphrase'),
            controller: _secret,
            label: 'PIN or passphrase',
            keyboardType: _numberPad
                ? TextInputType.number
                : TextInputType.visiblePassword,
            suffixIcon: IconButton(
              icon: Icon(_numberPad ? Icons.keyboard : Icons.dialpad),
              tooltip: _numberPad ? 'Use full keyboard' : 'Use number pad',
              onPressed: () => setState(() => _numberPad = !_numberPad),
            ),
            enabled: canTry,
            onSubmitted: (_) => _submitText(),
          ),
        if (error != null) ...[
          const SizedBox(height: 12),
          Text(
            error,
            style: TextStyle(color: theme.colorScheme.error),
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: 24),
        if (busy)
          const Center(
            child: SizedBox.square(
              dimension: 40,
              child: CircularProgressIndicator(),
            ),
          )
        else if (!drawing)
          FilledButton(
            onPressed: canTry ? _submitText : null,
            child: Text(widget.submitLabel),
          ),
        const SizedBox(height: 12),
        TextButton.icon(
          onPressed: busy ? null : () => _setDrawing(drawing: !drawing),
          icon: Icon(drawing ? Icons.keyboard : Icons.pattern),
          label: Text(drawing ? 'Use PIN or passphrase' : 'Use pattern'),
        ),
        // Patterns from before the grid had 5x5 dots still open their vault.
        // Which grid it was is not remembered, not even in memory: with a
        // decoy, two grids would show that there are two vaults.
        if (drawing)
          TextButton.icon(
            onPressed: busy
                ? null
                : () => setState(() {
                      _error = null;
                      _oldGrid = !_oldGrid;
                    }),
            icon: const Icon(Icons.grid_view),
            label: Text(
              _oldGrid ? 'Use the 5 x 5 grid' : 'Use an older 3 x 3 pattern',
            ),
          ),
        ...widget.footer,
      ],
    );
  }
}
