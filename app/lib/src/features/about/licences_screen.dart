import 'package:flutter/foundation.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

/// Menu entry.
class LicencesTile extends StatelessWidget {
  const LicencesTile({super.key});

  @override
  Widget build(BuildContext context) => ListTile(
        leading: const Icon(Icons.article_outlined),
        title: const Text('Licences'),
        subtitle: const Text('Work by others that this app uses'),
        onTap: () => context.push('/licences'),
      );
}

/// Flutter's own page. It lists the Dart packages, and what
/// `tool/licences.dart` collected in `licences/libraries.txt`.
class LicencesScreen extends StatelessWidget {
  const LicencesScreen({super.key});

  @override
  Widget build(BuildContext context) => Localizations.override(
        context: context,
        delegates: const [_BritishSpelling()],
        child: const LicensePage(applicationName: 'Vaultberry'),
      );
}

/// Flutter's page spells its title and counts the American way, unlike the
/// rest of the app.
class _BritishSpelling extends LocalizationsDelegate<MaterialLocalizations> {
  const _BritishSpelling();

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<MaterialLocalizations> load(Locale locale) =>
      SynchronousFuture(const _BritishLocalizations());

  @override
  bool shouldReload(_BritishSpelling old) => false;
}

class _BritishLocalizations extends DefaultMaterialLocalizations {
  const _BritishLocalizations();

  @override
  String get licensesPageTitle => 'Licences';

  @override
  String licensesPackageDetailText(int licenseCount) => switch (licenseCount) {
        0 => 'No licences.',
        1 => '1 licence.',
        _ => '$licenseCount licences.',
      };
}
