import 'dart:io';

import 'package:flutter/material.dart';

import '../core/computer.dart';
import '../core/hub.dart';
import '../core/text.dart';
import 'look.dart';
import 'pair_page.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.hub});
  final Hub hub;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> with WidgetsBindingObserver {
  bool _unrestricted = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _look();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _look();
  }

  Future<void> _look() async {
    final v = await widget.hub.unrestricted();
    if (mounted) setState(() => _unrestricted = v);
  }

  Widget _head(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 22, 16, 6),
    child: Text(text, style: TextStyle(color: context.colors.primary, fontWeight: FontWeight.w600, fontSize: 13)),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.hub,
    builder: (context, _) {
      final hub = widget.hub;
      return Scaffold(
        appBar: AppBar(title: Text(tr('Einstellungen', 'Settings'))),
        body: ListView(
          children: [
            _head('PCs'),
            for (final c in hub.computers)
              ListTile(
                leading: const Icon(Icons.computer),
                title: Text(c.address.name),
                subtitle: Text(c.link == Link.on ? tr('verbunden', 'connected') : c.trouble ?? tr('verbinde …', 'connecting …')),
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  tooltip: tr('Entfernen', 'Remove'),
                  onPressed: () async {
                    final yes = await confirm(
                      context,
                      title: tr('${c.address.name} entfernen?', 'Remove ${c.address.name}?'),
                      text: tr('Auf dem PC ändert sich nichts. Zum Verbinden brauchst du den Code wieder.', 'Nothing changes on the PC. To connect again you need the code.'),
                      ok: tr('Entfernen', 'Remove'),
                    );
                    if (yes) await hub.remove(c);
                  },
                ),
              ),
            ListTile(
              leading: const Icon(Icons.add),
              title: Text(tr('PC verbinden', 'Connect a PC')),
              onTap: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => PairPage(hub: hub))),
            ),
            _head(tr('Mitteilungen', 'Notifications')),
            SwitchListTile(
              title: Text(tr('Mitteilungen', 'Notifications')),
              subtitle: Text(tr('Wenn ein Chat etwas fragt oder fertig ist', 'When a chat asks something or is done')),
              value: hub.notify,
              onChanged: (v) => hub.set(notify: v),
            ),
            if (Platform.isAndroid)
              SwitchListTile(
                title: Text(tr('Im Hintergrund verbunden bleiben', 'Stay connected in the background')),
                subtitle: Text(tr('Sonst kommen Mitteilungen nur, solange die App offen ist', 'Without it, notifications only come while the app is open')),
                value: hub.stay,
                onChanged: (v) => hub.set(stay: v),
              ),
            if (Platform.isAndroid && hub.stay && !_unrestricted)
              ListTile(
                leading: Icon(Icons.battery_alert_outlined, color: context.shades.wait),
                title: Text(tr('Akku-Optimierung ausnehmen', 'Exempt from battery optimisation')),
                subtitle: Text(tr('Sonst trennt Android die Verbindung, wenn das Handy länger liegt', 'Otherwise Android cuts the connection when the phone rests for a while')),
                onTap: hub.askUnrestricted,
              ),
            if (Platform.isIOS)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                child: Text(
                  tr('iOS trennt Verbindungen kurz nachdem die App verlassen wird. Danach kommen keine Mitteilungen mehr, bis du sie wieder öffnest.',
                      'iOS cuts connections shortly after you leave the app. After that no notifications come until you open it again.'),
                  style: TextStyle(color: context.shades.dim, fontSize: 13),
                ),
              ),
          ],
        ),
      );
    },
  );
}
