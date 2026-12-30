import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/dates/dates.dart';

/// Date and time of a backup, in the format of the phone's region.
String formatBackupTime(BuildContext context, int unixSeconds) {
  final time = DateTime.fromMillisecondsSinceEpoch(unixSeconds * 1000);
  final clock = TimeOfDay.fromDateTime(time).format(context);
  return '${formatDate(context, time)}, $clock';
}

/// A size such as "1.4 GB".
String formatSize(int bytes) {
  const units = ['kB', 'MB', 'GB', 'TB'];
  var value = bytes / 1000;
  var unit = 0;
  while (value >= 999.95 && unit < units.length - 1) {
    value /= 1000;
    unit++;
  }
  return '${value.toStringAsFixed(value < 10 ? 1 : 0)} ${units[unit]}';
}
