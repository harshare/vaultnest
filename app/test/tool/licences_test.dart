import 'package:flutter_test/flutter_test.dart';

import '../../tool/licences.dart';

void main() {
  test('takes the MIT licence where a crate offers a choice', () {
    const choice = 'MIT OR Apache-2.0';
    expect(isNeededLicence('LICENSE-MIT', choice), isTrue);
    expect(isNeededLicence('license-mit.md', 'Zlib/MIT'), isTrue);
    expect(isNeededLicence('LICENSE-APACHE', choice), isFalse);
    expect(isNeededLicence('NOTICE', choice), isTrue);
    expect(isNeededLicence('README.md', choice), isFalse);
  });

  test('takes every licence where there is no choice', () {
    expect(isNeededLicence('LICENSE', 'MIT'), isTrue);
    expect(isNeededLicence('LICENSE', null), isTrue);
    expect(isNeededLicence('COPYING', 'BSD-3-Clause'), isTrue);
    expect(
      isNeededLicence('LICENSE-UNICODE', '(MIT OR Apache-2.0) AND Unicode-3.0'),
      isTrue,
    );
  });

  test('writes each text once, in the format that Flutter reads', () {
    final licences = Licences()
      ..add('b', 'Same  \r\ntext\n')
      ..add('a', 'Same\ntext')
      ..add('c', 'Other');
    expect(
      licences.toString(),
      'a\nb\n\nSame\ntext\n${'-' * 80}\nc\n\nOther\n',
    );
    expect(() => licences.add('d', ' \n'), throwsFormatException);
    expect(
      () => licences.add('d', 'a\n${'-' * 80}\nb'),
      throwsFormatException,
    );
  });
}
