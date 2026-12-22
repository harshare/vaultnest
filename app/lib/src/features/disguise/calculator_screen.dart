import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/disguise/calculator.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/onboarding/new_secret_form.dart';
import 'package:vault/src/vault/vault_providers.dart';

/// A working calculator, shown instead of the unlock screen while the app is
/// disguised. A PIN followed by "=" opens its vault. Holding "=" shows the
/// real unlock screen.
///
/// Nothing here may look different for a PIN than for any other number, so a
/// wrong one is not reported.
class CalculatorScreen extends ConsumerStatefulWidget {
  const CalculatorScreen({super.key});

  @override
  ConsumerState<CalculatorScreen> createState() => _CalculatorScreenState();
}

class _CalculatorScreenState extends ConsumerState<CalculatorScreen> {
  final _calculator = Calculator();

  void _equals() {
    final digits = _calculator.typedDigits;
    setState(_calculator.equals);
    if (digits != null && digits.length >= minPinLength) {
      unawaited(_tryPin(digits));
    }
  }

  /// Rust refuses it during the wait after wrong attempts, which is only
  /// shown on the real unlock screen.
  Future<void> _tryPin(String digits) async {
    final controller = ref.read(vaultControllerProvider.notifier);
    if (!await ref.read(vaultExistsProvider.future)) return;
    await controller.unlock(digits);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    Widget key(
      String label,
      VoidCallback onTap, {
      String? spoken,
      Color? color,
      VoidCallback? onHold,
    }) =>
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: Material(
              color: color ?? colors.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(24),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: Key('key $label'),
                onTap: onHold == null ? () => setState(onTap) : onTap,
                onLongPress: onHold,
                child: Center(
                  child: Text(
                    label,
                    semanticsLabel: spoken,
                    style: theme.textTheme.headlineSmall,
                  ),
                ),
              ),
            ),
          ),
        );
    Widget digit(int n) => key('$n', () => _calculator.digit(n));
    Widget operator(CalculatorOperator operator, String spoken) => key(
          operator.symbol,
          () => _calculator.operator(operator),
          spoken: spoken,
          color: colors.secondaryContainer,
        );
    final other = colors.surfaceContainerLow;
    final rows = [
      [
        key('AC', _calculator.clear, spoken: 'Clear', color: other),
        key('±', _calculator.toggleSign, spoken: 'Plus or minus', color: other),
        key('%', _calculator.percent, spoken: 'Percent', color: other),
        operator(CalculatorOperator.divide, 'Divide'),
      ],
      [
        for (final n in [7, 8, 9]) digit(n),
        operator(CalculatorOperator.multiply, 'Multiply'),
      ],
      [
        for (final n in [4, 5, 6]) digit(n),
        operator(CalculatorOperator.subtract, 'Minus'),
      ],
      [
        for (final n in [1, 2, 3]) digit(n),
        operator(CalculatorOperator.add, 'Plus'),
      ],
      [
        digit(0),
        key('.', _calculator.point, spoken: 'Point'),
        key('⌫', _calculator.backspace, spoken: 'Delete'),
        key(
          '=',
          _equals,
          spoken: 'Equals',
          color: colors.primaryContainer,
          onHold: ref.read(calculatorCoverProvider.notifier).open,
        ),
      ],
    ];
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    flex: 2,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.end,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          _Line(
                            _calculator.history,
                            key: const Key('history'),
                            style: theme.textTheme.titleMedium,
                          ),
                          _Line(
                            _calculator.display,
                            key: const Key('display'),
                            style: theme.textTheme.displayMedium,
                          ),
                        ],
                      ),
                    ),
                  ),
                  for (final row in rows)
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: row,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One line that shrinks to fit.
class _Line extends StatelessWidget {
  const _Line(this.text, {required this.style, super.key});

  final String text;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => Flexible(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(text, maxLines: 1, style: style),
        ),
      );
}
