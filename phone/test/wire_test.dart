import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nominal_remote/core/computer.dart';
import 'package:nominal_remote/core/types.dart';
import 'package:nominal_remote/ui/ask_card.dart';
import 'package:nominal_remote/ui/look.dart';

/// Plays the PC: says what it is told to, and keeps what it hears.
class FakePc {
  late final ServerSocket _server;
  final heard = <Json>[];
  Socket? phone;
  Object? Function(Json)? answer;

  int get port => _server.port;

  Future<void> start() async {
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((s) {
      phone = s;
      s.done.ignore();
      s.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen((l) {
        final j = (jsonDecode(l) as Map).cast<String, dynamic>();
        heard.add(j);
        if (j['hello'] == 1) {
          if (j['code'] != 'GOOD') return say({'t': 'denied'});
          say({'t': 'welcome', 'name': 'desk', 'os': 'linux', 'home': '/home/me'});
          say({'t': 'serve', 'on': true});
          say({'t': 'inst', 'inst': 7, 'on': true, 'cwd': '/home/me/x', 'started': 1});
          say({'t': 'hello', 'inst': 7});
          say({'t': 'sessions', 'inst': 7, 'list': [{'id': 's1', 'title': 'One', 'status': 'working'}]});
        } else if (j['id'] != null) {
          say({'t': 're', 'id': j['id'], 'ok': true, 'data': answer?.call(j), 'inst': ?j['inst']});
        }
      }, onError: (_) {});
    });
  }

  void say(Json j) => phone!.write('${jsonEncode(j)}\n');
  Future<void> stop() => _server.close();
}

Future<void> until(bool Function() ok) async {
  for (var i = 0; !ok(); i++) {
    if (i > 300) fail('waited too long');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late FakePc pc;
  late Computer c;

  Future<void> connect({String code = 'GOOD'}) async {
    pc = FakePc();
    await pc.start();
    // The first address leads nowhere, as at home and in the VPN
    c = Computer(Address(name: '127.0.0.1', hosts: ['127.0.0.2', '127.0.0.1'], port: pc.port, code: code))..start();
  }

  tearDown(() async {
    c.dispose();
    await pc.stop();
  });

  test('a chat is watched, written on, and asked for again after a break', () async {
    await connect();
    await until(() => c.instances[7]?.sessions.length == 1);
    expect((c.link, c.address.name), (Link.on, 'desk'));
    pc.answer = (j) => j['do'] == 'history' ? {'items': [{'id': 'm0', 'kind': 'text', 'text': 'Hal'}], 'more': false} : null;
    final chat = c.open(7, 's1');
    await until(() => chat.loaded);
    pc
      ..say({'t': 'delta', 'inst': 7, 's': 's1', 'id': 'm0', 'text': 'lo'})
      ..say({'t': 'delta', 'inst': 7, 's': 'other', 'id': 'm0', 'text': '!!'})
      ..say({'t': 'item', 'inst': 7, 's': 's1', 'item': {'id': 'm1', 'kind': 'user', 'text': 'x'}});
    await until(() => chat.items.length == 2);
    expect(chat.items['m0']!.text, 'Hallo');

    pc.heard.clear();
    pc.phone!.destroy();
    await until(() => c.link != Link.on);
    await until(() => pc.heard.any((j) => j['do'] == 'watch') && pc.heard.any((j) => j['do'] == 'history'));
    await until(() => chat.items.length == 1);

    pc.heard.clear();
    pc.say({'t': 'lost', 'inst': 7});
    await until(() => pc.heard.any((j) => j['do'] == 'history'));
    c.close(chat);
    await until(() => pc.heard.any((j) => j['do'] == 'watch' && j['s'] == null));
  });

  test('a wrong code is said, and not tried again and again', () async {
    await connect(code: 'BAD');
    await until(() => c.link == Link.denied);
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(pc.heard.length, 1);
    expect(c.trouble, isNotNull);
  });

  test('asks come and go, and end with their terminal', () async {
    await connect();
    await until(() => c.instances.containsKey(7));
    final told = <String>[];
    c.onAsk = (_, a) => told.add(a.id);
    pc
      ..say({'t': 'ask', 'inst': 7, 's': 's1', 'id': 'p1', 'kind': 'permission', 'title': 'Allow bash?'})
      ..say({'t': 'ask', 'inst': 7, 's': 's1', 'id': 'p1', 'kind': 'permission', 'title': 'Allow bash?'})
      ..say({'t': 'ask', 'inst': 7, 's': 's1', 'id': 'p2', 'kind': 'permission'})
      ..say({'t': 'ask_done', 'inst': 7, 's': 's1', 'id': 'p1'});
    await until(() => c.asks.length == 1 && told.length == 2);
    expect(told, ['p1', 'p2']);
    pc.say({'t': 'inst', 'inst': 7, 'on': false});
    await until(() => c.asks.isEmpty && c.instances.isEmpty);
  });

  group('cards', () {
    Future<List<Json>> show(WidgetTester t, Json ask) async {
      await t.runAsync(() async {
        await connect();
        await until(() => c.link == Link.on);
        pc.heard.clear();
      });
      await t.pumpWidget(MaterialApp(theme: look(Brightness.dark), home: Scaffold(body: AskCard(computer: c, ask: Ask(7, {'s': 's1', 'id': 'a', ...ask})))));
      return pc.heard;
    }

    Future<Json> sent(WidgetTester t) async {
      await t.runAsync(() => until(() => pc.heard.any((j) => j['do'] == 'answer')));
      await t.pump();
      // The time limit of the request
      await t.pump(const Duration(seconds: 20));
      return pc.heard.firstWhere((j) => j['do'] == 'answer');
    }

    testWidgets('allow', (t) async {
      await show(t, {
        'kind': 'permission', 'title': 'Allow bash?', 'detail': 'rm x',
        'options': [{'key': 'y', 'label': 'Allow'}, {'key': 'a', 'label': 'Always allow (project)', 'danger': true}, {'key': 'n', 'label': 'Deny'}],
      });
      expect(find.text('rm x'), findsOneWidget);
      expect(find.text('Always allow (project)'), findsNothing);
      await t.tap(find.text('Allow'));
      final j = await sent(t);
      expect((j['ask'], j['key'], j['s'], j['inst']), ('a', 'y', 's1', 7));
    });

    testWidgets('one question is answered with one tap', (t) async {
      await show(t, {'kind': 'question', 'title': 'Question', 'options': [{'key': 'dismiss', 'label': 'Dismiss'}], 'questions': [
        {'question': 'Which?', 'multi': false, 'custom': true, 'options': [{'label': 'A'}, {'label': 'B', 'description': 'the other'}]},
      ]});
      await t.tap(find.text('B'));
      expect((await sent(t))['answers'], [['B']]);
    });

    testWidgets('several questions wait for all answers', (t) async {
      await show(t, {'kind': 'question', 'questions': [
        {'question': 'Which?', 'multi': true, 'custom': false, 'options': [{'label': 'A'}, {'label': 'B'}]},
        {'question': 'Name?', 'multi': false, 'custom': true, 'options': []},
      ]});
      await t.tap(find.text('A'));
      await t.tap(find.text('B'));
      await t.pump();
      await t.tap(find.text('Answer'));
      expect(pc.heard, isEmpty);
      await t.enterText(find.byType(TextField), 'me');
      await t.pump();
      await t.tap(find.text('Answer'));
      expect((await sent(t))['answers'], [['A', 'B'], ['me']]);
    });
  });
}
