import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart' hide Address;

import '../core/computer.dart';
import '../core/hub.dart';
import '../core/text.dart';
import 'look.dart';

/// Scans the code `nominal-remote pair` shows, or takes it typed.
class PairPage extends StatefulWidget {
  const PairPage({super.key, required this.hub});
  final Hub hub;

  @override
  State<PairPage> createState() => _PairPageState();
}

class _PairPageState extends State<PairPage> {
  final _host = TextEditingController(), _port = TextEditingController(text: '7717'), _code = TextEditingController();
  bool _typing = false, _done = false;

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _use(Address address) async {
    if (_done) return;
    _done = true;
    await widget.hub.add(address);
    if (mounted) Navigator.pop(context);
  }

  void _typed() {
    final host = _host.text.trim();
    final port = int.tryParse(_port.text.trim());
    if (host.isEmpty || _code.text.trim().isEmpty || port == null || port < 1 || port > 65535) {
      return tell(context, tr('Adresse, Port und Code fehlen noch.', 'Address, port and code are needed.'));
    }
    _use(Address(name: host, hosts: [host], port: port, code: _code.text.trim()));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(tr('PC verbinden', 'Connect a PC')),
      actions: [
        TextButton(onPressed: () => setState(() => _typing = !_typing), child: Text(_typing ? tr('Scannen', 'Scan') : tr('Eintippen', 'Type it'))),
      ],
    ),
    body: _typing ? _form() : _camera(),
  );

  Widget _camera() => Column(
    children: [
      Expanded(
        child: MobileScanner(
          onDetect: (found) {
            for (final b in found.barcodes) {
              final address = Address.fromLink(b.rawValue ?? '');
              if (address != null) {
                _use(address);
                return;
              }
            }
          },
          errorBuilder: (context, error) => Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Text(tr('Die Kamera geht nicht. Tippe den Code stattdessen ein.', 'The camera does not work. Type the code instead.'), textAlign: TextAlign.center),
            ),
          ),
        ),
      ),
      SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(text: tr('Auf dem PC: ', 'On the PC: ')),
                TextSpan(text: 'nominal-remote pair', style: mono.copyWith(fontSize: 14, color: context.colors.primary)),
              ],
            ),
          ),
        ),
      ),
    ],
  );

  Widget _form() => ListView(
    padding: const EdgeInsets.all(20),
    children: [
      TextField(
        controller: _host,
        autocorrect: false,
        keyboardType: TextInputType.url,
        decoration: InputDecoration(labelText: tr('Adresse', 'Address'), hintText: '192.168.1.20'),
      ),
      const SizedBox(height: 14),
      TextField(controller: _port, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Port')),
      const SizedBox(height: 14),
      TextField(
        controller: _code,
        autocorrect: false,
        enableSuggestions: false,
        textCapitalization: TextCapitalization.characters,
        style: mono.copyWith(fontSize: 16),
        decoration: const InputDecoration(labelText: 'Code', hintText: 'ABCDE-12345'),
        onSubmitted: (_) => _typed(),
      ),
      const SizedBox(height: 22),
      FilledButton(onPressed: _typed, child: Text(tr('Verbinden', 'Connect'))),
    ],
  );
}
