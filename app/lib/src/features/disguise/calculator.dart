/// Operators of the [Calculator].
enum CalculatorOperator {
  add('+'),
  subtract('−'),
  multiply('×'),
  divide('÷');

  const CalculatorOperator(this.symbol);

  final String symbol;

  double _apply(double a, double b) => switch (this) {
        add => a + b,
        subtract => a - b,
        multiply => a * b,
        divide => a / b,
      };

  bool get _bindsTightly => this == multiply || this == divide;
}

/// A pocket calculator: what each key does, and what the display shows.
/// Multiplies and divides before it adds and subtracts.
class Calculator {
  static const _maxDigits = 15;

  /// Numbers and the operators after each of them.
  final List<(double, CalculatorOperator)> _pending = [];

  /// The number being typed or just calculated; null right after an operator.
  String? _entry = '0';

  /// The exact value of [_entry] if it was calculated, not typed.
  double? _exact;

  /// The calculation whose result is shown.
  String? _finished;
  bool _failed = false;
  String? _typed = '';

  /// The big line.
  String get display {
    if (_failed) return "Can't calculate that";
    if (_entry case final entry?) return _pretty(entry);
    return _format(_pending.last.$1);
  }

  /// The small line above it.
  String get history => _finished ?? _expression(withEntry: false);

  /// The digits typed since the calculator was cleared or gave a result, with
  /// leading zeros, if nothing else was. This is how a PIN looks.
  String? get typedDigits => (_typed?.isEmpty ?? true) ? null : _typed;

  void digit(int digit) {
    _startEntry();
    _typed = _typed == null ? null : '$_typed$digit';
    final entry = _entry!;
    if (entry.replaceAll(RegExp('[^0-9]'), '').length >= _maxDigits) return;
    _entry = switch (entry) {
      '0' => '$digit',
      '-0' => '-$digit',
      _ => '$entry$digit',
    };
  }

  void point() {
    _startEntry();
    _typed = null;
    if (!_entry!.contains('.')) _entry = '$_entry.';
  }

  void toggleSign() {
    if (_failed) return;
    _typed = null;
    final entry = _entry;
    if (entry == null) {
      _entry = '-0';
    } else {
      _entry = entry.startsWith('-') ? entry.substring(1) : '-$entry';
      if (_exact case final exact?) _exact = -exact;
    }
    _finished = null;
  }

  /// A percentage of what it is added to or subtracted from: 200 + 10 % is
  /// 220. Otherwise a hundredth.
  void percent() {
    if (_failed || _entry == null) return;
    _typed = null;
    var value = _value / 100;
    if (_pending.isNotEmpty && !_pending.last.$2._bindsTightly) {
      final before = [for (final (number, _) in _pending) number];
      final operators = [for (final (_, operator) in _pending) operator]
        ..removeLast();
      value *= _evaluate(before, operators);
    }
    _show(value);
    _finished = null;
  }

  void operator(CalculatorOperator operator) {
    if (_failed) return;
    _typed = null;
    _finished = null;
    if (_entry == null) {
      _pending.add((_pending.removeLast().$1, operator));
    } else {
      _pending.add((_value, operator));
      _entry = null;
      _exact = null;
    }
  }

  void equals() {
    if (_failed) return;
    _typed = '';
    if (_pending.isEmpty) {
      _show(_value);
      _finished ??= '';
      return;
    }
    final numbers = [for (final (number, _) in _pending) number];
    final operators = [for (final (_, operator) in _pending) operator];
    if (_entry == null) {
      operators.removeLast();
    } else {
      numbers.add(_value);
    }
    final finished = '${_expression(withEntry: _entry != null)} =';
    _pending.clear();
    _show(_evaluate(numbers, operators));
    _finished = finished;
  }

  void backspace() {
    if (_failed || _finished != null) {
      clear();
      return;
    }
    final entry = _entry;
    if (entry == null) return;
    if (_typed case final typed? when typed.isNotEmpty) {
      _typed = typed.substring(0, typed.length - 1);
    }
    // A leading zero that isn't shown was removed.
    final digits = _typed;
    if (digits != null && digits.isNotEmpty) {
      final shown = digits.replaceFirst(RegExp('^0+(?=.)'), '');
      _entry =
          shown.length > _maxDigits ? shown.substring(0, _maxDigits) : shown;
      return;
    }
    _exact = null;
    final rest = entry.substring(0, entry.length - 1);
    _entry = rest.isEmpty || rest == '-' || rest.contains('e') ? '0' : rest;
  }

  void clear() {
    _pending.clear();
    _entry = '0';
    _exact = null;
    _finished = null;
    _failed = false;
    _typed = '';
  }

  double get _value => _exact ?? double.parse(_entry!);

  /// Makes [_entry] ready for typing.
  void _startEntry() {
    if (_failed || _finished != null) clear();
    if (_entry == null || _exact != null) {
      _entry = '0';
      _exact = null;
    }
  }

  void _show(double value) {
    _failed = !value.isFinite;
    _exact = value;
    _entry = _failed ? '0' : _format(value);
  }

  String _expression({required bool withEntry}) => [
        for (final (number, operator) in _pending) ...[
          _pretty(_format(number)),
          operator.symbol,
        ],
        if (withEntry) _pretty(_format(_value)),
      ].join(' ');

  static double _evaluate(
    List<double> numbers,
    List<CalculatorOperator> operators,
  ) {
    // Sums of products: `sums` waits while `last` collects a product.
    double? sum;
    CalculatorOperator? join;
    var last = numbers.first;
    for (final (i, operator) in operators.indexed) {
      final next = numbers[i + 1];
      if (operator._bindsTightly) {
        last = operator._apply(last, next);
      } else {
        sum = join == null ? last : join._apply(sum!, last);
        join = operator;
        last = next;
      }
    }
    return join == null ? last : join._apply(sum!, last);
  }

  /// Twelve digits, which hides that 0.1 + 0.2 isn't quite 0.3 in binary.
  static String _format(double value) {
    if (value == 0) return '0';
    final rounded = double.parse(value.toStringAsPrecision(12));
    final size = rounded.abs();
    final text = size >= 1e15 || size < 1e-9
        ? rounded.toStringAsExponential()
        : rounded.toStringAsFixed(20 - size.toStringAsFixed(0).length);
    if (text.contains('e') || !text.contains('.')) return text;
    // More decimals than a double holds are noise, so take its own shortest
    // form where that isn't exponential.
    final shortest = '$rounded';
    final plain = shortest.contains('e') ? text : shortest;
    return plain
        .replaceFirst(RegExp(r'0+$'), '')
        .replaceFirst(RegExp(r'\.$'), '');
  }

  static String _pretty(String number) => number.replaceFirst('-', '−');
}
