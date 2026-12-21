import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/features/vault/photo_picker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('vaultnest/photo_picker');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger
      ..setMockMethodCallHandler(channel, null)
      ..setMockMessageHandler(channel.name, null);
  });

  test('returns writable bytes even when the reply is read-only', () async {
    // On Android the reply's buffer is read-only, so decoded bytes are
    // unmodifiable views. A plain mock reply decodes to writable bytes and
    // would hide that, so hand back the encoded reply as a read-only view.
    messenger.setMockMessageHandler(channel.name, (message) async {
      final call = channel.codec.decodeMethodCall(message);
      expect(call.method, 'pickPhoto');
      final reply = channel.codec.encodeSuccessEnvelope({
        'name': 'beach.png',
        'bytes': Uint8List.fromList([1, 2, 3]),
      });
      return reply.asUnmodifiableView();
    });

    final picked = await const PlatformPhotoPicker().pickPhoto();

    expect(picked!.name, 'beach.png');
    expect(picked.bytes, [1, 2, 3]);
    picked.bytes.fillRange(0, picked.bytes.length, 0); // must not throw
    expect(picked.bytes, [0, 0, 0]);
  });

  test('a cancelled pick returns null', () async {
    messenger.setMockMethodCallHandler(channel, (call) async => null);
    expect(await const PlatformPhotoPicker().pickPhoto(), isNull);
  });

  test('platform errors map to PhotoPickException', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'too_large');
    });
    await expectLater(
      const PlatformPhotoPicker().pickPhoto(),
      throwsA(
        isA<PhotoPickException>().having(
          (e) => e.reason,
          'reason',
          PhotoPickFailure.tooLarge,
        ),
      ),
    );
  });
}
