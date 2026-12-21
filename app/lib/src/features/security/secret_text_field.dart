import 'package:material_ui/material_ui.dart';

/// Text field for vault secrets (passphrase, PIN, recovery words), per
/// threat model R5:
///
/// - no keyboard learning, suggestions or autocorrect;
/// - no copy, cut or paste, so the secret never reaches the clipboard;
/// - no autofill, so password managers don't save it;
/// - obscured unless [obscureText] is false (for the recovery phrase).
class SecretTextField extends StatelessWidget {
  const SecretTextField({
    required this.controller,
    required this.label,
    this.obscureText = true,
    this.keyboardType = TextInputType.visiblePassword,
    this.onSubmitted,
    this.errorText,
    this.autofocus = false,
    this.enabled = true,
    this.textInputAction = TextInputAction.done,
    super.key,
  });

  final TextEditingController controller;
  final String label;
  final bool obscureText;
  final TextInputType keyboardType;
  final ValueChanged<String>? onSubmitted;
  final String? errorText;
  final bool autofocus;
  final bool enabled;
  final TextInputAction textInputAction;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      enabled: enabled,
      autofocus: autofocus,
      obscureText: obscureText,
      keyboardType: keyboardType,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      smartDashesType: SmartDashesType.disabled,
      smartQuotesType: SmartQuotesType.disabled,
      enableInteractiveSelection: false,
      contextMenuBuilder: null,
      autofillHints: null,
      textInputAction: textInputAction,
      onSubmitted: onSubmitted,
      decoration: InputDecoration(
        labelText: label,
        errorText: errorText,
        border: const OutlineInputBorder(),
      ),
    );
  }
}
