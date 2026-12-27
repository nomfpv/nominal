import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'text.dart';
import 'types.dart';

/// How a computer is reached: what the scanned code says.
class Address {
  Address({required this.name, required this.hosts, required this.port, required this.code});

  factory Address.fromJson(Json j) =>
      Address(name: str(j['name']), hosts: [for (final h in j['hosts'] as List) str(h)], port: integer(j['port']), code: str(j['code']));

  /// nominal://pair?h=10.0.0.2,100.64.0.3&p=7717&c=CODE&n=name
  static Address? fromLink(String link) {
    final uri = Uri.tryParse(link.trim());
    if (uri == null || uri.scheme != 'nominal' || uri.host != 'pair') return null;
    final q = uri.queryParameters;
    final hosts = (q['h'] ?? '').split(',').where((h) => h.isNotEmpty).toList();
    final port = int.tryParse(q['p'] ?? '') ?? 7717;
    if (hosts.isEmpty || (q['c'] ?? '').isEmpty || port < 1 || port > 65535) return null;
    return Address(name: q['n'] ?? hosts.first, hosts: hosts, port: port, code: q['c']!);
  }

  String name;
  final List<String> hosts;
  final int port;
  final String code;

  Json toJson() => {'name': name, 'hosts': hosts, 'port': port, 'code': code};
}

class RemoteError implements Exception {
  RemoteError(this.message);
  final String message;
  @override
  String toString() => message;
}

enum Link { off, connecting, on, denied }

/// The chat that is open, as it is now.
class Chat extends ChangeNotifier {
  Chat(this.inst, this.session);
  final int inst;
  final String session;
  final items = <String, Item>{};
  List<Worker> workers = const [];
  bool more = false, loaded = false, loadingOlder = false;
  String? error;
  Timer? _soon;

  /// Text comes in small pieces, up to 40 a second: the page is drawn anew at most 12 times.
  void changed({bool now = false}) {
    if (now) {
      _soon?.cancel();
      _soon = null;
      notifyListeners();
    } else {
      _soon ??= Timer(const Duration(milliseconds: 80), () {
        _soon = null;
        notifyListeners();
      });
    }
  }

  @override
  void dispose() {
    _soon?.cancel();
    super.dispose();
  }
}

/// The picture of one terminal, while its page is open.
class ScreenView extends ChangeNotifier {
  final screen = Screen();
  void apply(Json frame) {
    screen.apply(frame);
    notifyListeners();
  }
}

/// One computer: its connection, and everything known of the nominals on it.
class Computer extends ChangeNotifier {
  Computer(this.address);

  final Address address;
  Link link = Link.off;

  /// Why there is no connection
  String? trouble;

  /// `nominal remote off` on the computer
  bool remoteOff = false;
  String system = '', home = '';
  final instances = SplayTreeMap<int, Instance>();
  final asks = <(int, String), Ask>{};
  final _chats = <(int, String), Chat>{};
  final _screens = <int, ScreenView>{};

  /// Called when a session's list was replaced, and when something asks: for the notifications.
  void Function(Computer, List<Session> before, List<Session> after)? onSessions;
  void Function(Computer, Ask)? onAsk;
  void Function(Computer, Ask)? onAskDone;

  /// Typed in by its address, and now its name is known
  void Function(Computer)? onNamed;

  Socket? _socket;
  final _pending = <int, Completer<dynamic>>{};
  int _nextId = 0;
  int _attempt = 0;
  bool _wanted = false;
  Timer? _again, _heart;
  DateTime _heard = DateTime.now();
  bool background = false;

  void start() {
    if (_wanted) return;
    _wanted = true;
    _connect();
  }

  void stop() {
    _wanted = false;
    _again?.cancel();
    _close(null);
    link = Link.off;
    notifyListeners();
  }

  /// The app is on the screen again, or the user is impatient. A connection that is still good answers at once.
  void wake() {
    if (!_wanted) return start();
    if (link != Link.on) {
      if (link == Link.connecting && _socket != null) return;
      _again?.cancel();
      _connect();
      return;
    }
    final asked = DateTime.now();
    _send({'pc': true, 'do': 'ping'});
    Timer(const Duration(seconds: 3), () {
      if (link == Link.on && _heard.isBefore(asked)) _lost(null);
    });
  }

  /// All addresses at once; the first that answers is used.
  Future<Socket> _reach() {
    final done = Completer<Socket>();
    var left = address.hosts.length;
    for (final host in address.hosts) {
      Socket.connect(host, address.port, timeout: const Duration(seconds: 5)).then((s) {
        done.isCompleted ? s.destroy() : done.complete(s);
      }, onError: (Object e) {
        if (--left == 0 && !done.isCompleted) done.completeError(e);
      });
    }
    return done.future;
  }

  Future<void> _connect() async {
    final attempt = ++_attempt;
    link = Link.connecting;
    notifyListeners();
    Socket socket;
    try {
      socket = await _reach();
    } catch (_) {
      if (attempt == _attempt) {
        _lost(tr('Nicht erreichbar. Läuft nominal-remote auf dem PC, und bist du im selben Netz oder VPN?',
            'Not reachable. Is nominal-remote running on the PC, and are you in the same network or VPN?'));
      }
      return;
    }
    if (attempt != _attempt || !_wanted) return socket.destroy();
    _socket = socket;
    socket.setOption(SocketOption.tcpNoDelay, true);
    socket.done.ignore();
    _heard = DateTime.now();
    final lines = LineCutter((line) {
      if (attempt == _attempt) _line(line);
    });
    socket.listen(lines.add, onError: (_) => _end(attempt), onDone: () => _end(attempt), cancelOnError: true);
    _send({'hello': 1, 'code': address.code});
    _heart = Timer.periodic(const Duration(seconds: 5), (_) {
      final silent = DateTime.now().difference(_heard);
      if (silent > Duration(seconds: background ? 80 : 20)) return _lost(null);
      if (silent > Duration(seconds: background ? 30 : 7)) _send({'pc': true, 'do': 'ping'});
    });
  }

  void _end(int attempt) {
    if (attempt == _attempt) _lost(null);
  }

  void _close(String? why) {
    _attempt++;
    _heart?.cancel();
    _socket?.destroy();
    _socket = null;
    final waiting = _pending.values.toList();
    _pending.clear();
    for (final c in waiting) {
      c.completeError(RemoteError(why ?? tr('Die Verbindung ist weg.', 'The connection is gone.')));
    }
  }

  int _failures = 0;

  void _lost(String? why) {
    _close(why);
    if (link == Link.denied) return notifyListeners();
    if (why != null) trouble = why;
    link = Link.connecting;
    if (_wanted) {
      final wait = Duration(milliseconds: (400 << _failures.clamp(0, 5)).clamp(400, background ? 30000 : 6000));
      _failures++;
      _again?.cancel();
      _again = Timer(wait, _connect);
    }
    notifyListeners();
  }

  void _send(Json line) => _socket?.add(utf8.encode('${jsonEncode(line)}\n'));

  /// [inst] is the terminal it goes to; without one the PC's own service answers.
  Future<dynamic> ask(String what, {int? inst, Json fields = const {}, bool pc = false, Duration wait = const Duration(seconds: 15)}) {
    if (link != Link.on) return Future.error(RemoteError(tr('Keine Verbindung zum PC.', 'No connection to the PC.')));
    final id = ++_nextId;
    final done = Completer<dynamic>();
    _pending[id] = done;
    _send({...fields, 'id': id, 'do': what, 'inst': ?inst, if (pc) 'pc': true});
    return done.future.timeout(wait, onTimeout: () {
      _pending.remove(id);
      throw RemoteError(tr('Der PC antwortet nicht.', 'The PC does not answer.'));
    });
  }

  void _line(Uint8List bytes) {
    _heard = DateTime.now();
    final Object? value;
    try {
      value = jsonDecode(utf8.decode(bytes, allowMalformed: true));
    } on FormatException {
      return;
    }
    if (value is! Map) return;
    final j = value.cast<String, dynamic>();
    final inst = integer(j['inst']);
    switch (j['t']) {
      case 'welcome':
        system = str(j['os']);
        home = str(j['home']);
        if (address.hosts.contains(address.name) && str(j['name']).isNotEmpty) {
          address.name = str(j['name']);
          onNamed?.call(this);
        }
        // What was known may be old; `serve` tells everything anew
        instances.clear();
        asks.clear();
      case 'denied':
        link = Link.denied;
        trouble = tr('Der Code stimmt nicht mehr. Scanne den neuen: nominal-remote pair', 'The code is not right any more. Scan the new one: nominal-remote pair');
        _lost(null);
      case 'trouble':
        trouble = str(j['error']);
        notifyListeners();
      case 'serve':
        link = Link.on;
        trouble = null;
        _failures = 0;
        remoteOff = j['on'] != true;
        notifyListeners();
      case 'inst':
        if (j['on'] == true) {
          instances.putIfAbsent(inst, () => Instance(inst))
            ..cwd = str(j['cwd'])
            ..started = DateTime.fromMillisecondsSinceEpoch(integer(j['started']));
        } else {
          instances.remove(inst);
          asks.removeWhere((k, _) => k.$1 == inst);
          for (final c in _chats.values.where((c) => c.inst == inst)) {
            c.changed(now: true);
          }
        }
        notifyListeners();
      case 'hello':
        // A new connection to this terminal: nothing is watched yet
        for (final c in _chats.values.where((c) => c.inst == inst)) {
          _watch(c);
        }
        if (_screens.containsKey(inst)) _screenOn(inst, true);
      case 'sessions':
        final i = instances.putIfAbsent(inst, () => Instance(inst));
        final before = i.sessions;
        i.sessions = [for (final s in objects(j['list'])) Session(inst, s)];
        onSessions?.call(this, before, i.sessions);
        notifyListeners();
      case 'item':
        final c = _chats[(inst, str(j['s']))];
        if (c == null || j['item'] is! Map) return;
        final item = Item.of((j['item'] as Map).cast());
        c.items[item.id] = item;
        c.changed();
      case 'delta':
        final c = _chats[(inst, str(j['s']))];
        final item = c?.items[str(j['id'])];
        if (c == null || item == null) return;
        c.items[item.id] = item.appended(str(j['text']));
        c.changed();
      case 'gone':
        final c = _chats[(inst, str(j['s']))];
        if (c == null || j['ids'] is! List) return;
        for (final id in j['ids'] as List) {
          c.items.remove(id);
        }
        c.changed();
      case 'ask':
        final a = Ask(inst, j);
        final isNew = !asks.containsKey((inst, a.id));
        asks[(inst, a.id)] = a;
        if (isNew) onAsk?.call(this, a);
        notifyListeners();
      case 'ask_done':
        final a = asks.remove((inst, str(j['id'])));
        if (a != null) onAskDone?.call(this, a);
        notifyListeners();
      case 'workers':
        final c = _chats[(inst, str(j['s']))];
        if (c == null) return;
        final now = integer(j['now']);
        final clock = now == 0 ? Duration.zero : DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(now));
        c.workers = [for (final w in objects(j['list'])) Worker(w, clock)];
        c.changed();
      case 'frame':
        _screens[inst]?.apply(j);
      case 'lost':
        for (final c in _chats.values.where((c) => c.inst == inst)) {
          _watch(c);
        }
        if (_screens.containsKey(inst)) _screenOn(inst, true);
      case 're':
        final done = _pending.remove(j['id']);
        if (done == null || done.isCompleted) return;
        j['ok'] == true ? done.complete(j['data']) : done.completeError(RemoteError(str(j['error'])));
    }
  }

  Session? session(int inst, String id) => instances[inst]?.sessions.where((s) => s.id == id).firstOrNull;

  /// The questions of one chat, the oldest first
  List<Ask> asksOf(int inst, String session) => asks.values.where((a) => a.inst == inst && a.session == session).toList();

  // ---- The open chat. A terminal tells the news of one chat at a time.

  Chat open(int inst, String session) {
    final chat = _chats.putIfAbsent((inst, session), () => Chat(inst, session));
    if (link == Link.on) _watch(chat);
    return chat;
  }

  void close(Chat chat) {
    if (_chats.remove((chat.inst, chat.session)) == null) return;
    // Another chat of the same terminal may have been opened meanwhile
    final other = _chats.values.where((c) => c.inst == chat.inst).lastOrNull;
    if (link == Link.on && instances.containsKey(chat.inst)) {
      other != null ? _watch(other) : ask('watch', inst: chat.inst, fields: {'s': null}).ignore();
    }
    chat.dispose();
  }

  Future<void> _watch(Chat chat) async {
    try {
      ask('watch', inst: chat.inst, fields: {'s': chat.session}).ignore();
      final data = await ask('history', inst: chat.inst, fields: {'s': chat.session, 'limit': 100});
      if (_chats[(chat.inst, chat.session)] != chat || data is! Map) return;
      chat.items.clear();
      for (final i in objects(data['items'])) {
        final item = Item.of(i);
        chat.items[item.id] = item;
      }
      chat
        ..more = data['more'] == true
        ..loaded = true
        ..error = null
        ..changed(now: true);
    } on RemoteError catch (e) {
      if (_chats[(chat.inst, chat.session)] != chat) return;
      chat
        ..error = e.message
        ..changed(now: true);
    }
  }

  Future<void> older(Chat chat) async {
    if (!chat.more || chat.loadingOlder || chat.items.isEmpty) return;
    chat.loadingOlder = true;
    try {
      final data = await ask('history', inst: chat.inst, fields: {'s': chat.session, 'before': chat.items.keys.first, 'limit': 100});
      if (_chats[(chat.inst, chat.session)] != chat || data is! Map) return;
      final now = Map.of(chat.items);
      chat.items.clear();
      for (final i in objects(data['items'])) {
        final item = Item.of(i);
        chat.items[item.id] = item;
      }
      chat.items.addAll(now);
      chat.more = data['more'] == true && objects(data['items']).isNotEmpty;
    } on RemoteError {
      // Scrolling up again asks again
    } finally {
      chat.loadingOlder = false;
    }
    if (_chats[(chat.inst, chat.session)] == chat) chat.changed(now: true);
  }

  // ---- The picture of a terminal

  ScreenView openScreen(int inst) {
    final view = _screens.putIfAbsent(inst, ScreenView.new);
    _screenOn(inst, true);
    return view;
  }

  void closeScreen(int inst) {
    _screenOn(inst, false);
    _screens.remove(inst)?.dispose();
  }

  void _screenOn(int inst, bool on) => ask('screen', inst: inst, fields: {'on': on, 'fps': 12}).ignore();

  /// Opens a new nominal in a folder, and gives its first chat once it is there.
  Future<Session?> spawn(String cwd) async {
    final before = instances.keys.toSet();
    await ask('spawn', fields: {'cwd': cwd}, wait: const Duration(seconds: 35));
    for (var i = 0; i < 100; i++) {
      final fresh = instances.values.where((n) => !before.contains(n.inst) && n.sessions.isNotEmpty);
      // Another one may be started at the PC at the same moment
      final here = fresh.where((n) => n.cwd == cwd).firstOrNull ?? (i > 40 ? fresh.firstOrNull : null);
      if (here != null) return here.sessions.where((s) => s.focused).firstOrNull ?? here.sessions.first;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return null;
  }

  @override
  void dispose() {
    _wanted = false;
    _again?.cancel();
    _close(null);
    super.dispose();
  }
}

/// Cuts what comes from a socket into lines, without copying more than needed.
class LineCutter {
  LineCutter(this.each);
  final void Function(Uint8List) each;
  final _held = BytesBuilder(copy: false);

  void add(Uint8List data) {
    var from = 0;
    while (true) {
      final end = data.indexOf(10, from);
      if (end < 0) break;
      final part = Uint8List.sublistView(data, from, end);
      if (_held.isEmpty) {
        each(part);
      } else {
        _held.add(part);
        each(_held.takeBytes());
      }
      from = end + 1;
    }
    if (from < data.length) _held.add(Uint8List.sublistView(data, from));
  }
}
