import 'package:flutter/material.dart';

import '../core/computer.dart';
import '../core/hub.dart';
import '../core/text.dart';
import '../core/types.dart';
import 'chat_page.dart';
import 'look.dart';
import 'new_page.dart';
import 'pair_page.dart';
import 'screen_page.dart';
import 'settings_page.dart';

/// Every running nominal of every computer, with its chats.
class HomePage extends StatelessWidget {
  const HomePage({super.key, required this.hub});
  final Hub hub;

  void _go(BuildContext context, Widget page) => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => page));

  Future<void> _new(BuildContext context) async {
    final there = hub.computers.where((c) => c.link == Link.on).toList();
    if (there.isEmpty) return tell(context, tr('Kein PC verbunden.', 'No PC is connected.'));
    var computer = there.first;
    if (there.length > 1) {
      final picked = await showModalBottomSheet<Computer>(
        context: context,
        builder: (context) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final c in there) ListTile(leading: const Icon(Icons.computer), title: Text(c.address.name), onTap: () => Navigator.pop(context, c)),
            ],
          ),
        ),
      );
      if (picked == null) return;
      computer = picked;
    }
    if (context.mounted) _go(context, NewPage(hub: hub, computer: computer));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: hub,
    builder: (context, _) => Scaffold(
      appBar: AppBar(
        title: const Text('nominal', style: TextStyle(fontFamily: 'Mono', fontWeight: FontWeight.w700)),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_outlined),
            tooltip: tr('Einstellungen', 'Settings'),
            onPressed: () => _go(context, SettingsPage(hub: hub)),
          ),
        ],
      ),
      floatingActionButton: hub.computers.isEmpty
          ? null
          : FloatingActionButton.extended(onPressed: () => _new(context), icon: const Icon(Icons.add), label: Text(tr('Neu', 'New'))),
      body: hub.computers.isEmpty
          ? _Welcome(onPair: () => _go(context, PairPage(hub: hub)))
          : RefreshIndicator(
              onRefresh: () async {
                for (final c in hub.computers) {
                  c.wake();
                }
                await Future<void>.delayed(const Duration(milliseconds: 600));
              },
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.only(bottom: 110),
                children: [for (final c in hub.computers) ..._computer(context, c)],
              ),
            ),
    ),
  );

  List<Widget> _computer(BuildContext context, Computer c) {
    // Those that ask something first, then those that work, then the newest
    int rank(Instance i) => i.sessions.any((s) => s.needsInput) ? 0 : i.sessions.any((s) => s.working) ? 1 : 2;
    final list = c.instances.values.toList()
      ..sort((a, b) {
        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : b.started.compareTo(a.started);
      });
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
        child: Row(
          children: [
            Icon(Icons.computer, size: 16, color: context.shades.dim),
            const SizedBox(width: 8),
            Expanded(
              child: Text(c.address.name, style: TextStyle(color: context.shades.dim, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis),
            ),
            if (c.link == Link.on) Icon(Icons.circle, size: 8, color: context.shades.good),
          ],
        ),
      ),
      LinkBanner(computer: c),
      if (c.link == Link.on && list.isEmpty && !c.remoteOff)
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 32, 20, 32),
          child: Text(
            tr('Hier läuft gerade kein nominal.\nTippe auf „Neu“, um eins in einem Ordner zu starten.', 'No nominal is running here.\nTap "New" to start one in a folder.'),
            textAlign: TextAlign.center,
            style: TextStyle(color: context.shades.dim),
          ),
        ),
      for (final i in list)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Opacity(opacity: c.link == Link.on ? 1 : .5, child: _InstanceCard(hub: hub, computer: c, instance: i)),
        ),
    ];
  }
}

class _InstanceCard extends StatelessWidget {
  const _InstanceCard({required this.hub, required this.computer, required this.instance});
  final Hub hub;
  final Computer computer;
  final Instance instance;

  @override
  Widget build(BuildContext context) => Card(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 4, 0),
          child: Row(
            children: [
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(text: folderName(instance.cwd), style: const TextStyle(fontWeight: FontWeight.w700)),
                      TextSpan(text: '   ${shortPath(instance.cwd, computer.home)}', style: TextStyle(color: context.shades.dim, fontSize: 12)),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                icon: const Icon(Icons.terminal, size: 20),
                tooltip: 'Terminal',
                color: context.shades.dim,
                onPressed: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => ScreenPage(computer: computer, inst: instance.inst))),
              ),
            ],
          ),
        ),
        for (final s in instance.sessions)
          InkWell(
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute<void>(builder: (_) => ChatPage(hub: hub, computer: computer, inst: instance.inst, session: s.id)),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  StatusMark(status: s.status),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(s.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                        const SizedBox(height: 3),
                        Text(
                          [
                            if (s.needsInput) tr('braucht eine Antwort', 'needs an answer') else if (s.working) tr('arbeitet', 'working') else ago(s.updated),
                            modelName(s.model),
                            if (s.workersRunning > 0) tr('${s.workersRunning} Worker', '${s.workersRunning} workers'),
                          ].join('  ·  '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12.5, color: s.needsInput ? context.shades.wait : context.shades.dim),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    ),
  );
}

class _Welcome extends StatelessWidget {
  const _Welcome({required this.onPair});
  final VoidCallback onPair;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(28),
      child: Column(
        children: [
          Text('❯_', style: mono.copyWith(fontSize: 56, color: context.colors.primary, fontWeight: FontWeight.w700)),
          const SizedBox(height: 20),
          Text(tr('PC verbinden', 'Connect a PC'), style: Theme.of(context).textTheme.headlineSmall),
          const SizedBox(height: 12),
          Text(tr('Führe auf dem PC aus:', 'Run this on the PC:'), style: TextStyle(color: context.shades.dim)),
          const SizedBox(height: 12),
          Card(
            child: Padding(padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12), child: SelectableText('nominal-remote install', style: mono.copyWith(fontSize: 14))),
          ),
          const SizedBox(height: 24),
          FilledButton.icon(onPressed: onPair, icon: const Icon(Icons.qr_code_scanner), label: Text(tr('Code scannen', 'Scan the code'))),
        ],
      ),
    ),
  );
}
