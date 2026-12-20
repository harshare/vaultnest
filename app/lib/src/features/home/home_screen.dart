import 'package:material_ui/material_ui.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Vault')),
      body: ListView(
        children: const [
          ListTile(
            leading: Icon(Icons.photo_library_outlined),
            title: Text('Photos & videos'),
          ),
          ListTile(
            leading: Icon(Icons.description_outlined),
            title: Text('Documents'),
          ),
        ],
      ),
    );
  }
}
