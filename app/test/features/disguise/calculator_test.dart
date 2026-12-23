import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/features/disguise/calculator.dart';

/// Presses the keys in [keys]: digits, `. + - * / = % ~ < C`, where `~` is
/// plus or minus and `<` is backspace.
Calculator press(String keys, [Calculator? on]) {
  final calculator = on ?? Calculator();
  for (final key in keys.replaceAll(' ', '').split('')) {
    switch (key) {
      case '.':
        calculator.point();
      case '+':
        calculator.operator(CalculatorOperator.add);
      case '-':
        calculator.operator(CalculatorOperator.subtract);
      case '*':
        calculator.operator(CalculatorOperator.multiply);
      case '/':
        calculator.operator(CalculatorOperator.divide);
      case '=':
        calculator.equals();
      case '%':
        calculator.percent();
      case '~':
        calculator.toggleSign();
      case '<':
        calculator.backspace();
      case 'C':
        calculator.clear();
      default:
        calculator.digit(int.parse(key));
    }
  }
  return calculator;
}

void main() {
  const results = {
    // Arithmetic.
    '1+2=': '3',
    '7-10=': '−3',
    '2+3*4=': '14',
    '2*3+4*5=': '26',
    '20-6/3-1=': '17',
    '2-3-4=': '−5',
    '100/8/5=': '2.5',
    '0.1+0.2=': '0.3',
    '1/3=': '0.333333333333',
    '1/3=*3=': '1',
    '999999999999999*10=': '1e+16',
    '1/1000000000000=': '1e−12',
    '1/8000000=': '0.000000125',
    '123456789*1000=': '123456789000',
    '5=': '5',
    // Typing.
    '': '0',
    '007': '7',
    '1.': '1.',
    '.5+.5=': '1',
    '1..2': '1.2',
    '1.50': '1.50',
    '12<': '1',
    '1<': '0',
    '1234567890123456789': '123456789012345',
    '12+34C': '0',
    // Changing one's mind.
    '6+*7=': '42',
    '6+=': '6',
    '6+': '6',
    '1+2=5': '5',
    '1+2=+4=': '7',
    '1+2=<': '0',
    '5~+8=': '3',
    '1+2=~': '−3',
    '3*~2=': '−6',
    // Percent.
    '50%': '0.5',
    '200+10%=': '220',
    '200-10%=': '180',
    '200*10%=': '20',
    '100+100+10%=': '220',
    // What can't be calculated, and going on after it.
    '1/0=': "Can't calculate that",
    '0/0=': "Can't calculate that",
    '1/0=+2': '2',
    '1/0=7+1=': '8',
    '1/0=C': '0',
  };
  for (final MapEntry(key: keys, value: result) in results.entries) {
    test('"$keys" shows $result', () => expect(press(keys).display, result));
  }

  test('shows the calculation above its result', () {
    expect(press('2+3*').history, '2 + 3 ×');
    expect(press('2+3*4=').history, '2 + 3 × 4 =');
    expect(press('5=').history, '');
  });

  test('recognises what could be a PIN', () {
    expect(press('839201').typedDigits, '839201');
    expect(press('001234').typedDigits, '001234', reason: 'leading zeros');
    expect(press('1+2=839201').typedDigits, '839201');
    expect(press('12345678901234567890').typedDigits, '12345678901234567890');
    expect(press('83920<<01').typedDigits, '83901');
    expect(press('0012<<').typedDigits, '00');
    expect(press('0012<<').display, '0');
    expect(press('5C839201').typedDigits, '839201');
    for (final keys in ['', '839201=', '1+839201', '8392.01', '839201~']) {
      expect(press(keys).typedDigits, isNull, reason: keys);
    }
  });
}
