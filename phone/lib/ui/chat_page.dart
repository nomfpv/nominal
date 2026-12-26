import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../core/computer.dart';
import '../core/hub.dart';
import '../core/text.dart';
import '../core/types.dart';
import 'ask_card.dart';
import 'items.dart';
import 'look.dart';
import 'screen_page.dart';
import 'workers.dart';

/// One chat: what was said and done, and the field to say more.
class ChatPage extends StatefulWidget {
  const ChatPage({super.key, required this.hub, required this.computer, required this.inst, required this.session});
  final Hub hub;
  final Computer computer;
  final int inst;
  final String session;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  /// What was typed and not sent, by chat
  static final _drafts = <String, String>{};

  late final Chat _chat = _pc.open(widget.inst, widget.session);
  final _scroll = ScrollController();
  final _field = TextEditingController();
  final _focus = FocusNode();
  final _rows = Rows();
  final _openTools = <String>{};
  final _pictures = <(String, Uint8List)>[];
  List<(String, String)> _commands = const [];
  bool _sending = false;

  /// While reading further up the rows stay as they were: news below must not move what is being read
  List<Entry>? _frozen;
  int _frozenItems = 0;

  Computer get _pc => widget.computer;
  Session? get _session => _pc.session(widget.inst, widget.session);

  @override
  void initState() {
    super.initState();
    _field
      ..text = _drafts[widget.session] ?? ''
      ..addListener(_typed);
    _scroll.addListener(_scrolled);
    widget.hub.seen(_pc, widget.inst, widget.session);
    _chat.addListener(_changed);
    _loadCommands();
  }

  @override
  void dispose() {
    if (widget.hub.visible == (_pc, widget.inst, widget.session)) widget.hub.visible = null;
    _chat.removeListener(_changed);
    _pc.close(_chat);
    _field.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _loadCommands() async {
    try {
      final data = await _pc.ask('commands', inst: widget.inst, fields: {'s': widget.session});
      if (mounted) setState(() => _commands = [for (final c in objects(data)) (str(c['name']), str(c['description']))]);
    } on RemoteError {
      // Then there are no suggestions
    }
  }

  void _typed() {
    _drafts[widget.session] = _field.text;
    setState(() {});
  }

  void _scrolled() {
    if (!_scroll.hasClients) return;
    final p = _scroll.position;
    if (p.pixels > 80 && _frozen == null) {
      _frozen = _rows.of(_chat.items.values);
      _frozenItems = _chat.items.length;
      setState(() {});
    } else if (p.pixels < 20 && _frozen != null) {
      setState(() => _frozen = null);
    }
    if (p.pixels > p.maxScrollExtent - 600 && _chat.more && !_chat.loadingOlder) _older();
  }

  Future<void> _older() async {
    final first = _chat.items.keys.firstOrNull;
    await _pc.older(_chat);
    if (!mounted || _frozen == null) return;
    final added = _chat.items.values.takeWhile((i) => i.id != first).toList();
    if (added.isNotEmpty) setState(() => _frozen = [...Rows().of(added), ..._frozen!]);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _down() {
    setState(() => _frozen = null);
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<void> _ask(String what, [Json fields = const {}]) => attempt(context, () => _pc.ask(what, inst: widget.inst, fields: {'s': widget.session, ...fields}));

  Future<void> _send() async {
    final text = _field.text.trim();
    if (_sending || (text.isEmpty && _pictures.isEmpty)) return;
    setState(() => _sending = true);
    final images = [for (final (mime, data) in _pictures) {'mime': mime, 'base64': base64Encode(data)}];
    final ok = await attempt(
      context,
      () => _pc.ask('prompt', inst: widget.inst, wait: const Duration(seconds: 40), fields: {'s': widget.session, 'text': text, if (images.isNotEmpty) 'images': images}),
    );
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (ok) {
        _field.clear();
        _pictures.clear();
      }
    });
    if (ok) _down();
  }

  Future<void> _attach(ImageSource from) async {
    try {
      final picker = ImagePicker();
      final files = from == ImageSource.camera
          ? [?await picker.pickImage(source: from, maxWidth: 1568, maxHeight: 1568, imageQuality: 80)]
          : await picker.pickMultiImage(maxWidth: 1568, maxHeight: 1568, imageQuality: 80, limit: 5);
      for (final f in files) {
        final data = await f.readAsBytes();
        final mime = _mime(data);
        if (mime == null) {
          if (mounted) tell(context, tr('Dieses Bildformat geht nicht.', 'This kind of picture does not work.'));
          continue;
        }
        // A line to nominal is at most 4 MB, and base64 makes a third more
        if (_pictures.fold(data.length, (n, p) => n + p.$2.length) > 2800000) {
          if (mounted) tell(context, tr('Zusammen sind die Bilder zu groß.', 'Together the pictures are too large.'));
          break;
        }
        _pictures.add((mime, data));
      }
      if (mounted) setState(() {});
    } on PlatformException catch (e) {
      if (mounted) tell(context, e.message ?? e.code);
    }
  }

  static String? _mime(Uint8List d) => d.length < 12
      ? null
      : d[0] == 0xFF && d[1] == 0xD8
      ? 'image/jpeg'
      : d[0] == 0x89 && d[1] == 0x50
      ? 'image/png'
      : d[0] == 0x47 && d[1] == 0x49
      ? 'image/gif'
      : d[8] == 0x57 && d[9] == 0x45
      ? 'image/webp'
      : null;

  // ---- What can be chosen

  Future<T?> _pick<T>(String title, List<(T, String, String)> options, T? now) => showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    builder: (context) => ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .75),
      child: SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 8), child: Text(title, style: Theme.of(context).textTheme.titleMedium)),
            for (final (value, name, more) in options)
              ListTile(
                title: Text(name),
                subtitle: more.isEmpty ? null : Text(more),
                trailing: value == now ? Icon(Icons.check, color: context.colors.primary) : null,
                onTap: () => Navigator.pop(context, value),
              ),
          ],
        ),
      ),
    ),
  );

  Future<void> _model() async {
    Object? data;
    if (!await attempt(context, () async => data = await _pc.ask('models', inst: widget.inst)) || !mounted) return;
    final model = await _pick(tr('Modell', 'Model'), [for (final m in objects(data)) (str(m['id']), str(m['name']), str(m['provider']))], _session?.model);
    if (model != null && mounted) await _ask('model', {'model': model});
  }

  Future<void> _thinking() async {
    final now = _session?.thinking;
    final level = await _pick(tr('Nachdenken', 'Thinking'), [for (final l in ['off', 'low', 'medium', 'high', 'xhigh', 'max']) (l, l == 'off' ? tr('aus', 'off') : l, '')], now);
    if (level != null && mounted) await _ask('thinking', {'level': level});
  }

  Future<void> _menu(String what) async {
    switch (what) {
      case 'rename':
        final title = await askText(context, title: tr('Chat umbenennen', 'Rename the chat'), text: _session?.title ?? '', ok: tr('Umbenennen', 'Rename'));
        if (title != null && title.trim().isNotEmpty && mounted) await _ask('rename', {'title': title.trim()});
      case 'new':
        final before = {for (final s in _pc.instances[widget.inst]?.sessions ?? const <Session>[]) s.id};
        if (!await attempt(context, () => _pc.ask('new', inst: widget.inst))) return;
        for (var i = 0; i < 25; i++) {
          final fresh = _pc.instances[widget.inst]?.sessions.where((s) => !before.contains(s.id)).firstOrNull;
          if (!mounted) return;
          if (fresh != null) {
            await Navigator.pushReplacement(
              context,
              MaterialPageRoute<void>(builder: (_) => ChatPage(hub: widget.hub, computer: _pc, inst: widget.inst, session: fresh.id)),
            );
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
      case 'terminal':
        // The terminal shows the chat in front: this one should be it
        await _ask('focus');
        if (!mounted) return;
        await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => ScreenPage(computer: _pc, inst: widget.inst)));
      case 'background':
        await _ask('background');
      case 'close':
        final yes = await confirm(
          context,
          title: tr('Chat schließen?', 'Close the chat?'),
          text: tr('Der Chat wird im Terminal geschlossen und eine laufende Arbeit beendet. Gespeichert bleibt er.', 'The chat is closed in the terminal, and running work ends. It stays saved.'),
          ok: tr('Schließen', 'Close'),
        );
        if (!yes || !mounted) return;
        if (await attempt(context, () => _pc.ask('close', inst: widget.inst, fields: {'s': widget.session})) && mounted) Navigator.pop(context);
      case 'exit':
        final yes = await confirm(
          context,
          title: tr('nominal beenden?', 'Quit nominal?'),
          text: tr('Dieses Terminal auf dem PC wird mit allen Chats darin beendet.', 'This terminal on the PC ends, with all chats in it.'),
          ok: tr('Beenden', 'Quit'),
        );
        if (!yes || !mounted) return;
        if (await attempt(context, () => _pc.ask('prompt', inst: widget.inst, fields: {'s': widget.session, 'text': '/exit'})) && mounted) Navigator.pop(context);
    }
  }

  void _workers() => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .8),
    builder: (_) => WorkersSheet(computer: _pc, chat: _chat),
  );

  // ---- The page

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _pc,
    builder: (context, _) {
      final s = _session;
      final gone = _pc.link == Link.on && s == null && _chat.loaded;
      final asks = _pc.asksOf(widget.inst, widget.session);
      return Scaffold(
        appBar: AppBar(
          titleSpacing: 0,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(s?.title ?? 'Chat', style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis),
              Text(folderName(s?.cwd ?? ''), style: TextStyle(fontSize: 12.5, color: context.shades.dim), overflow: TextOverflow.ellipsis),
            ],
          ),
          actions: [
            if ((s?.workersAll ?? 0) > 0)
              TextButton.icon(
                onPressed: _workers,
                icon: const Icon(Icons.groups_outlined, size: 20),
                label: Text(s!.workersRunning > 0 ? '${s.workersRunning}/${s.workersAll}' : '${s.workersAll}'),
              ),
            PopupMenuButton<String>(
              onSelected: _menu,
              itemBuilder: (_) => [
                for (final (key, icon, text) in [
                  ('terminal', Icons.terminal, tr('Terminal ansehen', 'Show the terminal')),
                  ('new', Icons.add_comment_outlined, tr('Neuer Chat hier', 'New chat here')),
                  ('rename', Icons.edit_outlined, tr('Umbenennen', 'Rename')),
                  if (s?.working ?? false) ('background', Icons.move_down, tr('Befehl in den Hintergrund', 'Command to the background')),
                  ('close', Icons.close, tr('Chat schließen', 'Close the chat')),
                  ('exit', Icons.power_settings_new, tr('nominal beenden', 'Quit nominal')),
                ])
                  PopupMenuItem(value: key, child: Row(children: [Icon(icon, size: 20), const SizedBox(width: 14), Text(text)])),
              ],
            ),
          ],
        ),
        body: Column(
          children: [
            LinkBanner(computer: _pc),
            Expanded(child: _list()),
            if (gone)
              Padding(padding: const EdgeInsets.all(20), child: Text(tr('Dieser Chat ist nicht mehr offen.', 'This chat is not open any more.'), style: TextStyle(color: context.shades.dim)))
            else ...[
              if (asks.isNotEmpty) Flexible(flex: 0, child: AskCard(key: ValueKey(asks.first.id), computer: _pc, ask: asks.first)),
              if (_suggestions.isNotEmpty) _suggested(),
              _composer(s),
            ],
          ],
        ),
      );
    },
  );

  Widget _list() {
    if (!_chat.loaded) {
      return Center(child: _chat.error == null ? const CircularProgressIndicator() : Padding(padding: const EdgeInsets.all(24), child: Text(_chat.error!, textAlign: TextAlign.center)));
    }
    final live = _rows.of(_chat.items.values);
    final rows = _frozen ?? live;
    if (rows.isEmpty) return Center(child: Text(tr('Noch nichts gesagt.', 'Nothing said yet.'), style: TextStyle(color: context.shades.dim)));
    final news = _frozen != null && (_chat.items.length > _frozenItems || live.length > rows.length || !identical(live.last, rows.last));
    return Stack(
      children: [
        ListView.builder(
          controller: _scroll,
          reverse: true,
          padding: const EdgeInsets.symmetric(vertical: 10),
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          itemCount: rows.length + (_chat.more ? 1 : 0),
          itemBuilder: (context, i) {
            if (i == rows.length) return const Padding(padding: EdgeInsets.all(20), child: Center(child: SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))));
            final e = rows[rows.length - 1 - i];
            return EntryView(key: ValueKey(e.key), entry: e, openTools: _openTools, working: (_session?.working ?? false) && e.item.id == _chat.items.keys.lastOrNull);
          },
        ),
        if (_frozen != null)
          Positioned(
            right: 14,
            bottom: 10,
            child: FloatingActionButton.small(
              heroTag: null,
              onPressed: _down,
              backgroundColor: news ? context.colors.primary : context.colors.surfaceContainerHigh,
              foregroundColor: news ? context.colors.onPrimary : context.colors.onSurface,
              child: const Icon(Icons.arrow_downward),
            ),
          ),
      ],
    );
  }

  List<(String, String)> get _suggestions {
    final t = _field.text;
    if (!t.startsWith('/') || t.contains(RegExp(r'\s'))) return const [];
    final begin = _commands.where((c) => c.$1.startsWith(t)).toList();
    return begin.length == 1 && begin.first.$1 == t ? const [] : begin;
  }

  Widget _suggested() => Container(
    constraints: const BoxConstraints(maxHeight: 210),
    decoration: BoxDecoration(border: Border(top: BorderSide(color: context.shades.line))),
    child: ListView(
      shrinkWrap: true,
      padding: EdgeInsets.zero,
      children: [
        for (final (name, description) in _suggestions)
          ListTile(
            dense: true,
            visualDensity: VisualDensity.compact,
            title: Text(name, style: mono.copyWith(color: context.colors.primary, fontSize: 13.5)),
            subtitle: Text(description, maxLines: 1, overflow: TextOverflow.ellipsis),
            onTap: () => _field.value = TextEditingValue(text: name, selection: TextSelection.collapsed(offset: name.length)),
          ),
      ],
    ),
  );

  Widget _chip(IconData icon, String text, VoidCallback? on, {Color? colour}) => InkWell(
    borderRadius: BorderRadius.circular(8),
    onTap: on,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: colour ?? context.shades.dim),
          const SizedBox(width: 5),
          Text(text, style: TextStyle(fontSize: 12.5, color: colour ?? context.shades.dim)),
        ],
      ),
    ),
  );

  Widget _composer(Session? s) {
    final busy = s != null && s.status != 'idle';
    final canSend = !_sending && _pc.link == Link.on && (_field.text.trim().isNotEmpty || _pictures.isNotEmpty);
    return DecoratedBox(
      decoration: BoxDecoration(border: Border(top: BorderSide(color: context.shades.line))),
      child: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (s != null)
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
                child: Row(
                  children: [
                    if (s.working) const Padding(padding: EdgeInsets.fromLTRB(8, 0, 4, 0), child: SizedBox.square(dimension: 12, child: CircularProgressIndicator(strokeWidth: 1.8))),
                    _chip(Icons.memory, modelName(s.model), _model),
                    _chip(Icons.psychology_outlined, s.thinking.isEmpty ? tr('Nachdenken', 'Thinking') : s.thinking, _thinking),
                    _chip(
                      s.plan ? Icons.map_outlined : Icons.construction,
                      s.plan ? 'Plan' : 'Build',
                      () => _ask('mode', {'mode': s.plan ? 'build' : 'plan'}),
                      colour: s.plan ? context.colors.primary : null,
                    ),
                    if (s.context > 0 && s.contextWindow > 0) _chip(Icons.data_usage, '${(s.context * 100 / s.contextWindow).round()}%', null),
                    if (s.queue > 0) _chip(Icons.queue, tr('${s.queue} wartet', '${s.queue} queued'), null),
                  ],
                ),
              ),
            if (_pictures.isNotEmpty)
              SizedBox(
                height: 72,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                  children: [
                    for (final p in _pictures)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: GestureDetector(
                          onTap: () => setState(() => _pictures.remove(p)),
                          child: Stack(
                            children: [
                              ClipRRect(borderRadius: BorderRadius.circular(10), child: Image.memory(p.$2, width: 64, height: 64, fit: BoxFit.cover, cacheWidth: 200)),
                              const Positioned(right: 2, top: 2, child: Icon(Icons.cancel, size: 18, color: Colors.white)),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 10, 10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  IconButton(
                    icon: Icon(Icons.image_outlined, color: context.shades.dim),
                    tooltip: tr('Bild aus der Galerie', 'Picture from the gallery'),
                    onPressed: () => _attach(ImageSource.gallery),
                  ),
                  Expanded(
                    child: TextField(
                      controller: _field,
                      focusNode: _focus,
                      minLines: 1,
                      maxLines: 7,
                      textCapitalization: TextCapitalization.sentences,
                      keyboardType: TextInputType.multiline,
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: busy ? tr('Noch etwas dazu …', 'Something to add …') : tr('Nachricht oder /befehl', 'Message or /command'),
                        suffixIcon: IconButton(
                          icon: Icon(Icons.photo_camera_outlined, color: context.colors.primary),
                          tooltip: tr('Foto machen', 'Take a photo'),
                          onPressed: () => _attach(ImageSource.camera),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (busy)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: IconButton.outlined(
                        onPressed: () {
                          HapticFeedback.mediumImpact();
                          _ask('stop');
                        },
                        icon: Icon(Icons.stop, color: context.shades.bad),
                        tooltip: tr('Stoppen', 'Stop'),
                      ),
                    ),
                  IconButton.filled(
                    onPressed: canSend ? _send : null,
                    icon: _sending ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.arrow_upward),
                    tooltip: tr('Senden', 'Send'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
