import 'package:flutter/material.dart';

import '../core/computer.dart';
import '../core/hub.dart';
import '../core/text.dart';
import '../core/types.dart';
import 'chat_page.dart';
import 'look.dart';

/// Picks a folder on the computer and starts nominal in it.
class NewPage extends StatefulWidget {
  const NewPage({super.key, required this.hub, required this.computer});
  final Hub hub;
  final Computer computer;

  @override
  State<NewPage> createState() => _NewPageState();
}

class _NewPageState extends State<NewPage> {
  final _prompt = TextEditingController(), _filter = TextEditingController();
  List<String> _recent = const [];
  Json? _here;
  bool _hidden = false, _starting = false, _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadRecent();
    _open('~');
  }

  @override
  void dispose() {
    _prompt.dispose();
    _filter.dispose();
    super.dispose();
  }

  Future<void> _loadRecent() async {
    try {
      final data = await widget.computer.ask('recent');
      if (mounted && data is List) setState(() => _recent = data.whereType<String>().toList());
    } on RemoteError {
      // The folders below are enough
    }
  }

  Future<void> _open(String path) async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final data = await widget.computer.ask('ls', pc: true, fields: {'path': path});
      if (!mounted) return;
      setState(() {
        _here = (data as Map).cast();
        _error = null;
        _filter.clear();
      });
    } on RemoteError catch (e) {
      if (!mounted) return;
      _here == null ? setState(() => _error = e.message) : tell(context, e.message);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _make() async {
    final name = await askText(context, title: tr('Neuer Ordner', 'New folder'), ok: tr('Anlegen', 'Create'));
    if (name == null || name.trim().isEmpty || !mounted) return;
    Object? made;
    final ok = await attempt(context, () async {
      made = await widget.computer.ask('mkdir', pc: true, fields: {'path': _here!['path'], 'name': name});
    });
    if (ok && made is Map) await _open(str((made! as Map)['path']));
  }

  Future<void> _start(String cwd) async {
    if (_starting) return;
    FocusScope.of(context).unfocus();
    setState(() => _starting = true);
    final computer = widget.computer;
    Session? session;
    final ok = await attempt(context, () async => session = await computer.spawn(cwd));
    if (!mounted) return;
    final s = session;
    if (!ok) return setState(() => _starting = false);
    if (s == null) {
      tell(context, tr('Das Fenster ging auf, aber nominal meldet sich nicht. Schau am PC nach.', 'The window opened, but nominal does not answer. Have a look at the PC.'));
      return Navigator.pop(context);
    }
    final text = _prompt.text.trim();
    if (text.isNotEmpty) await attempt(context, () => computer.ask('prompt', inst: s.inst, fields: {'s': s.id, 'text': text}));
    if (!mounted) return;
    await Navigator.pushReplacement(
      context,
      MaterialPageRoute<void>(builder: (_) => ChatPage(hub: widget.hub, computer: computer, inst: s.inst, session: s.id)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final here = _here;
    final path = str(here?['path']);
    final home = widget.computer.home;
    final filter = _filter.text.toLowerCase();
    final dirs = objects(here?['dirs']).where((d) => (_hidden || d['hidden'] != true) && str(d['name']).toLowerCase().contains(filter)).toList();
    final dim = context.shades.dim;
    return PopScope(
      canPop: !_starting,
      child: Scaffold(
        appBar: AppBar(
          title: Text(tr('nominal starten', 'Start nominal')),
          actions: [
            IconButton(icon: const Icon(Icons.create_new_folder_outlined), tooltip: tr('Neuer Ordner', 'New folder'), onPressed: here == null ? null : _make),
            IconButton(
              icon: Icon(_hidden ? Icons.visibility : Icons.visibility_off_outlined),
              tooltip: tr('Versteckte Ordner', 'Hidden folders'),
              onPressed: () => setState(() => _hidden = !_hidden),
            ),
          ],
          bottom: PreferredSize(preferredSize: const Size.fromHeight(2), child: _loading ? const LinearProgressIndicator(minHeight: 2) : const SizedBox(height: 2)),
        ),
        body: Column(
          children: [
            Expanded(
              child: ListView(
                children: [
                  if (_recent.isNotEmpty) ...[
                    Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 6), child: Text(tr('Zuletzt benutzt', 'Used lately'), style: TextStyle(color: dim, fontSize: 13))),
                    SizedBox(
                      height: 40,
                      child: ListView.separated(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        scrollDirection: Axis.horizontal,
                        itemCount: _recent.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 8),
                        itemBuilder: (_, i) => ActionChip(
                          avatar: const Icon(Icons.history, size: 16),
                          label: Text(folderName(_recent[i])),
                          tooltip: _recent[i],
                          onPressed: () => _open(_recent[i]),
                        ),
                      ),
                    ),
                  ],
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                    child: TextField(
                      controller: _filter,
                      onChanged: (_) => setState(() {}),
                      // A whole path typed in is opened
                      onSubmitted: (v) => v.contains('/') || v.contains(r'\') || v == '~' ? _open(v.trim()) : (dirs.length == 1 ? _open(str(dirs.first['path'])) : null),
                      autocorrect: false,
                      decoration: InputDecoration(isDense: true, prefixIcon: const Icon(Icons.search, size: 20), hintText: tr('Filtern oder Pfad eingeben', 'Filter, or type a path')),
                    ),
                  ),
                  if (_error != null) Padding(padding: const EdgeInsets.all(16), child: Text(_error!)),
                  if (here?['parent'] != null)
                    ListTile(dense: true, leading: Icon(Icons.arrow_upward, color: dim), title: const Text('..'), onTap: () => _open(str(here!['parent']))),
                  for (final d in dirs)
                    ListTile(
                      dense: true,
                      leading: Icon(d['git'] == true ? Icons.folder_special_outlined : Icons.folder_outlined, color: d['git'] == true ? context.colors.primary : dim),
                      title: Text(str(d['name']), style: const TextStyle(fontSize: 15)),
                      trailing: d['git'] == true ? Text('git', style: TextStyle(color: dim, fontSize: 12)) : null,
                      onTap: () => _open(str(d['path'])),
                    ),
                ],
              ),
            ),
            const Divider(),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: _prompt,
                      minLines: 1,
                      maxLines: 4,
                      textCapitalization: TextCapitalization.sentences,
                      decoration: InputDecoration(isDense: true, hintText: tr('Erster Auftrag (optional)', 'First prompt (optional)')),
                    ),
                    const SizedBox(height: 10),
                    FilledButton.icon(
                      onPressed: here == null || _starting || path == '/' && widget.computer.system == 'windows' ? null : () => _start(path),
                      icon: _starting ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.play_arrow),
                      label: Text(
                        _starting ? tr('Startet …', 'Starting …') : tr('In ${shortPath(path, home)} starten', 'Start in ${shortPath(path, home)}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
