import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'computer.dart';
import 'text.dart';
import 'types.dart';

/// All computers, what is kept between two starts, and the notifications.
class Hub extends ChangeNotifier with WidgetsBindingObserver {
  final computers = <Computer>[];
  late final SharedPreferences _store;
  final _notes = FlutterLocalNotificationsPlugin();
  static const _native = MethodChannel('nominal/background');

  /// The chat on the screen: it needs no notification
  (Computer, int, String)? visible;

  /// A notification was tapped: which chat to open
  void Function(Computer, int, String)? onOpen;
  bool _shown = true;

  bool get notify => _store.getBool('notify') ?? true;
  bool get stay => Platform.isAndroid && (_store.getBool('stay') ?? true);

  Future<void> load() async {
    _store = await SharedPreferences.getInstance();
    for (final text in _store.getStringList('computers') ?? const <String>[]) {
      _join(Computer(Address.fromJson((jsonDecode(text) as Map).cast())));
    }
    WidgetsBinding.instance.addObserver(this);
    // Started by the service, without a window
    _shown = WidgetsBinding.instance.lifecycleState != AppLifecycleState.detached;
    await _notes.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('ic_note'),
        iOS: DarwinInitializationSettings(requestAlertPermission: false, requestBadgePermission: false, requestSoundPermission: false),
      ),
      onDidReceiveNotificationResponse: (r) => _tapped(r.payload),
    );
    _service();
  }

  /// Tapping a notification started the app
  Future<void> openFromLaunch() async {
    final launch = await _notes.getNotificationAppLaunchDetails();
    if (launch?.didNotificationLaunchApp ?? false) _tapped(launch!.notificationResponse?.payload);
  }

  void _tapped(String? payload) {
    final parts = (payload ?? '').split('\n');
    if (parts.length != 3) return;
    final c = computers.where((c) => c.address.code == parts[0]).firstOrNull;
    if (c != null) onOpen?.call(c, int.tryParse(parts[1]) ?? 0, parts[2]);
  }

  void _join(Computer c) {
    c
      ..onSessions = _sessions
      ..onAsk = _asked
      ..onAskDone = ((c, a) => _notes.cancel(id: _number(c, a.inst, a.session)))
      ..onNamed = ((_) {
        _save();
        _service();
      })
      ..addListener(notifyListeners)
      ..start();
    computers.add(c);
  }

  Future<void> _save() => _store.setStringList('computers', [for (final c in computers) jsonEncode(c.address.toJson())]);

  Future<void> add(Address address) async {
    // The same computer scanned again: its code or address is new
    computers.where((c) => c.address.name == address.name || c.address.code == address.code).toList().forEach(_leave);
    _join(Computer(address));
    await _save();
    notifyListeners();
    await askForNotifications();
    _service();
  }

  void _leave(Computer c) {
    computers.remove(c);
    c
      ..removeListener(notifyListeners)
      ..stop()
      ..dispose();
  }

  Future<void> remove(Computer c) async {
    _leave(c);
    await _save();
    _service();
    notifyListeners();
  }

  Future<void> set({bool? notify, bool? stay}) async {
    if (notify != null) await _store.setBool('notify', notify);
    if (stay != null) await _store.setBool('stay', stay);
    if (notify ?? false) await askForNotifications();
    _service();
    notifyListeners();
  }

  Future<void> askForNotifications() async {
    await _notes.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.requestNotificationsPermission();
    await _notes.resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()?.requestPermissions(alert: true, sound: true);
  }

  void _service() {
    if (!Platform.isAndroid) return;
    final on = stay && computers.isNotEmpty;
    final names = computers.map((c) => c.address.name).join(', ');
    _native.invokeMethod<bool>(on ? 'start' : 'stop', on ? {'text': tr('Bleibt verbunden mit $names', 'Stays connected to $names')} : null).ignore();
  }

  Future<bool> unrestricted() async => !Platform.isAndroid || (await _native.invokeMethod<bool>('unrestricted') ?? true);
  Future<void> askUnrestricted() => _native.invokeMethod<bool>('askUnrestricted');

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final shown = state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;
    if (shown == _shown) return;
    _shown = shown;
    for (final c in computers) {
      c.background = !shown;
      if (shown) c.wake();
    }
    if (shown) _service();
  }

  // ---- Notifications

  int _number(Computer c, int inst, String session) => Object.hash(c.address.code, inst, session) & 0x7fffffff;

  bool _sees(Computer c, int inst, String session) => _shown && visible == (c, inst, session);

  void _sessions(Computer c, List<Session> before, List<Session> after) {
    for (final s in after) {
      final old = before.where((o) => o.id == s.id).firstOrNull;
      if (old != null && old.working && s.status == 'idle') {
        _tell(c, s.inst, s.id, s.title, tr('Fertig', 'Done'), urgent: false);
      }
    }
  }

  void _asked(Computer c, Ask a) {
    final s = c.session(a.inst, a.session);
    final what = a.kind == 'question' ? a.questions.firstOrNull?.question ?? a.title : '${a.title}\n${a.detail}'.trim();
    _tell(c, a.inst, a.session, s?.title ?? folderName(c.instances[a.inst]?.cwd ?? ''), what, urgent: true);
  }

  Future<void> _tell(Computer c, int inst, String session, String title, String text, {required bool urgent}) async {
    if (!notify || _sees(c, inst, session)) return;
    await _notes.show(
      id: _number(c, inst, session),
      title: title,
      body: text,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          urgent ? 'asks' : 'done',
          urgent ? tr('Braucht eine Antwort', 'Needs an answer') : tr('Chat ist fertig', 'Chat is done'),
          importance: urgent ? Importance.high : Importance.defaultImportance,
          priority: urgent ? Priority.high : Priority.defaultPriority,
          styleInformation: BigTextStyleInformation(text),
        ),
        iOS: const DarwinNotificationDetails(),
      ),
      payload: '${c.address.code}\n$inst\n$session',
    );
  }

  /// The chat is on the screen now
  void seen(Computer c, int inst, String session) {
    visible = (c, inst, session);
    _notes.cancel(id: _number(c, inst, session)).ignore();
  }
}
