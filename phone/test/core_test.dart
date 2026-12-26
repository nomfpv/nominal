import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nominal_remote/core/blocks.dart';
import 'package:nominal_remote/core/computer.dart';
import 'package:nominal_remote/core/types.dart';
import 'package:nominal_remote/ui/items.dart';
import 'package:nominal_remote/ui/screen_page.dart';

void main() {
  test('tools are cut out of the text, with their output', () {
    final b = cutIntoBlocks('''
Ich schaue nach.

▸ Bash `ls -la`  ✓ 0.4s  73 lines

```output
a

b
```

▸ Read `x.rs`  ✗ failed
▸ Bash `sleep 9`

Fertig:

1. eins

2. zwei

```sh
▸ kein Tool

ende
```

Letzter Absatz.''');
    expect(b.map((x) => x.runtimeType), [TextBlock, ToolBlock, ToolBlock, ToolBlock, TextBlock, TextBlock, TextBlock]);
    final ls = b[1] as ToolBlock;
    expect((ls.name, ls.argument, ls.result, ls.body), ('Bash', 'ls -la', '✓ 0.4s  73 lines', 'a\n\nb'));
    expect((b[2] as ToolBlock).failed, true);
    expect((b[3] as ToolBlock).done, false);
    expect((b[4] as TextBlock).text, 'Fertig:\n\n1. eins\n\n2. zwei');
    expect((b[5] as TextBlock).text, contains('▸ kein Tool\n\nende\n```'));
  });

  test('results of tools that ran side by side find their tool', () {
    final long = 'x' * 58;
    final b = cutIntoBlocks('''
▸ Bash `${long}abcdefgh…`
▸ Bash `ls`
▸ TodoWrite
▸ Bash `ls`

`$long…`  ✓ 4.1s  2 lines

```output
eins
```

`ls`  ✗ failed 0.1s
TodoWrite  ✓ 0.0s

> **you** und noch
> das

`ls`  ist ein Befehl''');
    expect(b.map((x) => x.runtimeType), [ToolBlock, ToolBlock, ToolBlock, ToolBlock, SaidBlock, TextBlock]);
    expect([for (final t in b.take(4)) (t as ToolBlock).result], ['✓ 4.1s  2 lines', '✗ failed 0.1s', '✓ 0.0s', '']);
    expect((b[0] as ToolBlock).body, 'eins');
    expect((b[4] as SaidBlock).text, 'und noch\ndas');
  });

  test('a text that is still being written is cut too', () {
    final b = cutIntoBlocks('▸ Edit `a`  ✓ 0.1s\n\n```diff:rs\n+neu');
    expect((b.single as ToolBlock).body, '+neu');
    expect(cutIntoBlocks(''), isEmpty);
    expect((cutIntoBlocks('```\nx').single as TextBlock).text, '```\nx');
  });

  test('lines are put together from any pieces', () {
    final got = <String>[];
    final cutter = LineCutter((l) => got.add(utf8.decode(l)));
    for (final byte in utf8.encode('äh\nzwei\n\ndrei\nrest')) {
      cutter.add(Uint8List.fromList([byte]));
    }
    cutter.add(utf8.encode(' davon\n'));
    expect(got, ['äh', 'zwei', '', 'drei', 'rest davon']);
  });

  test('a scanned code is read, and anything else is not', () {
    final a = Address.fromLink('nominal://pair?h=10.0.0.2,100.64.0.3&p=7800&c=ABCDE12345&n=mein%20PC')!;
    expect((a.name, a.port, a.code), ('mein PC', 7800, 'ABCDE12345'));
    expect(a.hosts, ['10.0.0.2', '100.64.0.3']);
    expect(Address.fromJson(jsonDecode(jsonEncode(a.toJson())) as Map<String, dynamic>).hosts, a.hosts);
    for (final bad in ['https://example.com', 'nominal://pair?h=&c=X', 'nominal://pair?h=1.2.3.4', 'WIFI:S:x;;']) {
      expect(Address.fromLink(bad), isNull);
    }
  });

  test('a frame changes only the lines it names', () {
    final s = Screen()
      ..apply({
        'cols': 5, 'rows': 2, 'full': true, 'cursor': [1, 0],
        'lines': [[0, [['ab', '#ff0000', null, 1]]], [1, [['cd', null, null, 0]]]],
      })
      ..apply({'cols': 5, 'rows': 2, 'full': false, 'cursor': null, 'lines': [[1, [['x', null, '#000001', 16]]], [9, []]]});
    expect((s.lines[0][0].text, s.lines[0][0].fg), ('ab', 0xFFFF0000));
    expect((s.lines[1][0].text, s.lines[1][0].bg), ('x', 0xFF000001));
    expect(s.cursor, isNull);
    expect('a❯漢🙂'.runes.map(cellsOf), [1, 1, 2, 2]);
  });

  test('rows of an unchanged item are kept', () {
    const a = Item(id: 'a', kind: 'text', text: 'eins\n\nzwei'), b = Item(id: 'b', kind: 'user', text: 'x');
    final rows = Rows();
    final first = rows.of([a, b]);
    expect(first.map((e) => e.key), ['a/0', 'a/1', 'b']);
    final second = rows.of([a.appended('!'), b]);
    expect(identical(first[2], second[2]), true);
    expect((second[1].block! as TextBlock).text, 'zwei!');
  });
}
