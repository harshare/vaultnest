import 'package:material_ui/material_ui.dart';

/// Languages that Flutter's own texts and dates are shown in. The app itself
/// is in British English only.
const supportedLocales = [Locale('en', 'GB'), Locale('en', 'US')];

/// Dates follow the region that the phone is set to: month first in the US,
/// day first everywhere else.
///
/// Only the first of the phone's languages counts. Flutter's own choice also
/// looks at the others, and would show an Australian who added US English the
/// month first.
Locale resolveLocale(List<Locale>? phone, Iterable<Locale> supported) =>
    phone?.firstOrNull?.countryCode == 'US'
        ? supportedLocales.last
        : supportedLocales.first;

/// A date for people, such as "22 Dec 2026", or "Dec 22, 2026" in the US.
/// The month is a word, so that it can't be read in two ways.
String formatDate(BuildContext context, DateTime date) =>
    MaterialLocalizations.of(context).formatShortDate(date);
