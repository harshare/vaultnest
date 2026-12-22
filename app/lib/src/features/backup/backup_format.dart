import 'package:material_ui/material_ui.dart';

/// Date and time of a backup, in the phone's own format.
String formatBackupTime(BuildContext context, int unixSeconds) {
  final time = DateTime.fromMillisecondsSinceEpoch(unixSeconds * 1000);
  final date = MaterialLocalizations.of(context).formatMediumDate(time);
  final clock = TimeOfDay.fromDateTime(time).format(context);
  return '$date, ${time.year}, $clock';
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
