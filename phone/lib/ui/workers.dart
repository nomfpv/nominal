import 'dart:async';

import 'package:flutter/material.dart';

import '../core/computer.dart';
import '../core/text.dart';
import '../core/types.dart';
import 'items.dart';
import 'look.dart';

Widget _mark(BuildContext context, Worker w) => SizedBox.square(
  dimension: 18,
  child: switch (w.state) {
    'running' => const Padding(padding: EdgeInsets.all(2), child: CircularProgressIndicator(strokeWidth: 2)),
    'waiting' => Icon(Icons.schedule, size: 18, color: context.shades.dim),
    'done' => Icon(Icons.check, size: 18, color: context.shades.good),
    'failed' => Icon(Icons.close, size: 18, color: context.shades.bad),
    _ => Icon(Icons.stop, size: 18, color: context.shades.dim),
  },
);

String _facts(Worker w) => [
  w.who,
  duration((w.ended ?? DateTime.now()).difference(w.started)),
  if (w.tools > 0) '${w.tools} Tools',
  if (w.tokens > 0) '${bigNumber(w.tokens)} Tokens',
].join('  ·  ');

/// The agents that work for a chat.
class WorkersSheet extends StatefulWidget {
  const WorkersSheet({super.key, required this.computer, required this.chat});
  final Computer computer;
  final Chat chat;

  @override
  State<WorkersSheet> createState() => _WorkersSheetState();
}

class _WorkersSheetState extends State<WorkersSheet> {
  // The running times are counted here
  late final _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));

  @override
  void initState() {
    super.initState();
    _tick.isActive;
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.chat,
    builder: (context, _) {
      final list = widget.chat.workers.reversed.toList();
      if (list.isEmpty) return SizedBox(height: 160, child: Center(child: Text(tr('Keine Worker', 'No workers'))));
      return SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final w in list)
              ListTile(
                leading: _mark(context, w),
                title: Text(w.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text('${_facts(w)}\n${w.says}', maxLines: 3, overflow: TextOverflow.ellipsis),
                isThreeLine: w.says.isNotEmpty,
                onTap: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => WorkerPage(computer: widget.computer, chat: widget.chat, id: w.id))),
              ),
          ],
        ),
      );
    },
  );
}

class WorkerPage extends StatefulWidget {
  const WorkerPage({super.key, required this.computer, required this.chat, required this.id});
  final Computer computer;
  final Chat chat;
  final String id;

  @override
  State<WorkerPage> createState() => _WorkerPageState();
}

class _WorkerPageState extends State<WorkerPage> {
  Json? _data;
  String? _error;
  String _seen = '';
  bool _asking = false;

  @override
  void initState() {
    super.initState();
    widget.chat.addListener(_changed);
    _changed();
  }

  @override
  void dispose() {
    widget.chat.removeListener(_changed);
    super.dispose();
  }

  Worker? get _worker => widget.chat.workers.where((w) => w.id == widget.id).firstOrNull;

  Future<void> _changed() async {
    final w = _worker;
    final now = '${w?.state} ${w?.tools} ${w?.tokens} ${w?.says}';
    if (_asking || now == _seen) return;
    _asking = true;
    _seen = now;
    try {
      final data = await widget.computer.ask('worker', inst: widget.chat.inst, fields: {'s': widget.chat.session, 'worker': widget.id});
      if (mounted && data is Map) setState(() => _data = data.cast());
    } on RemoteError catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      _asking = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final w = _worker;
    final d = _data;
    final steps = d?['steps'] is List ? (d!['steps'] as List).whereType<String>().toList() : const <String>[];
    Widget head(String t) => Padding(
      padding: const EdgeInsets.only(top: 20, bottom: 8),
      child: Text(t, style: TextStyle(color: context.colors.primary, fontWeight: FontWeight.w600)),
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(w?.name ?? 'Worker'),
        actions: [
          if (w != null && w.works && w.canStop)
            IconButton(
              icon: const Icon(Icons.stop_circle_outlined),
              tooltip: tr('Stoppen', 'Stop'),
              onPressed: () => attempt(context, () => widget.computer.ask('worker_stop', inst: widget.chat.inst, fields: {'s': widget.chat.session, 'worker': w.id})),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
        children: [
          if (w != null) Row(children: [_mark(context, w), const SizedBox(width: 10), Expanded(child: Text(_facts(w), style: TextStyle(color: context.shades.dim)))]),
          if (d == null) Padding(padding: const EdgeInsets.all(40), child: Center(child: _error != null ? Text(_error!) : const CircularProgressIndicator())),
          if (str(d?['error']).isNotEmpty) Padding(padding: const EdgeInsets.only(top: 12), child: Text(str(d!['error']), style: TextStyle(color: context.shades.bad))),
          if (str(d?['report']).isNotEmpty) ...[head(tr('Ergebnis', 'Report')), Markdown_(text: str(d!['report']))],
          if (str(d?['task']).isNotEmpty) ...[head(tr('Auftrag', 'Task')), Markdown_(text: str(d!['task']))],
          if (steps.isNotEmpty) ...[
            head(tr('Schritte', 'Steps')),
            for (final s in steps.reversed) Padding(padding: const EdgeInsets.only(bottom: 6), child: Text(s, style: mono, maxLines: 4, overflow: TextOverflow.ellipsis)),
          ],
        ],
      ),
    );
  }
}
