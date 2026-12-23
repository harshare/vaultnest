import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

/// Home screen entry.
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
  Widget build(BuildContext context) =>
      const LicensePage(applicationName: 'Vaultnest');
}
