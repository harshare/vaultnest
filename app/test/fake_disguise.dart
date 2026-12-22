import 'package:vault/src/features/disguise/disguise.dart';

/// Plays `Disguise.kt`. A real switch would also close the app.
class FakeDisguise extends Disguise {
  bool works = true;
  final List<bool> switches = [];

  /// Runs at every switch.
  void Function()? onSet;

  @override
  Future<bool> set({required bool on}) async {
    onSet?.call();
    switches.add(on);
    return works;
  }
}
