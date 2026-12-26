import 'package:flutter/material.dart';

import 'core/hub.dart';
import 'ui/chat_page.dart';
import 'ui/home_page.dart';
import 'ui/look.dart';

final hub = Hub();
final _navigator = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await hub.load();
  hub.onOpen = (computer, inst, session) {
    _navigator.currentState
      ?..popUntil((r) => r.isFirst)
      ..push(MaterialPageRoute<void>(builder: (_) => ChatPage(hub: hub, computer: computer, inst: inst, session: session)));
  };
  runApp(const NominalApp());
  WidgetsBinding.instance.addPostFrameCallback((_) => hub.openFromLaunch());
}

class NominalApp extends StatelessWidget {
  const NominalApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'nominal',
    navigatorKey: _navigator,
    debugShowCheckedModeBanner: false,
    theme: look(Brightness.light),
    darkTheme: look(Brightness.dark),
    home: HomePage(hub: hub),
  );
}
