/// Claude's work comes as one long Markdown text, the tools in it as lines "▸ Bash `ls`  ✓ 0.4s  73 lines" with their output
/// fenced below. Cut into blocks, only what is on the screen is laid out, and tools can be shown as such.
library;

sealed class Block {
  const Block();
}

class TextBlock extends Block {
  const TextBlock(this.text);
  final String text;
}

/// What the user said while it was working
class SaidBlock extends Block {
  const SaidBlock(this.text);
  final String text;
}

class ToolBlock extends Block {
  const ToolBlock(this.name, this.argument, this.result, this.body, this.language);
  final String name, argument, result, body, language;

  bool get failed => result.startsWith('✗');
  bool get done => result.isNotEmpty;
}

final _tool = RegExp(r'^▸ (\S+)(?: `(.*?)`)?\s*(.*)$');
/// Tools that ran side by side get their results further below: "`ls`  ✓ 0.4s", or the name of one without an argument
final _late = RegExp(r'^(?:`(.*)`|(\S+))  ([✓✗↗] .*)$');
final _fence = RegExp(r'^ {0,3}(`{3,}|~{3,})\s*(\S*)');
final _goesOn = RegExp(r'^(\s|[-*+] |\d+[.)] |\||>)');

List<Block> cutIntoBlocks(String text) {
  final out = <Block>[];
  final lines = text.split('\n');
  final held = <String>[];
  void flush() {
    while (held.isNotEmpty && held.last.trim().isEmpty) {
      held.removeLast();
    }
    if (held.isNotEmpty) out.add(TextBlock(held.join('\n')));
    held.clear();
  }

  /// The index after the fence that opens at [i]
  int past(int i, String mark) {
    for (i++; i < lines.length; i++) {
      final l = lines[i].trim();
      if (l.startsWith(mark) && l.replaceAll(mark[0], '').isEmpty) return i + 1;
    }
    return lines.length;
  }

  var i = 0;
  while (i < lines.length) {
    final line = lines[i];
    final tool = line.startsWith('▸ ') ? _tool.firstMatch(line) : null;
    final late = tool == null ? _late.firstMatch(line) : null;
    final owner = late == null ? -1 : _owner(out, late[1], late[2]);
    if (tool != null || owner >= 0) {
      flush();
      i++;
      final result = (tool?[3] ?? late![3]!).trim();
      var next = i;
      while (next < lines.length && lines[next].trim().isEmpty) {
        next++;
      }
      var body = '', language = '';
      final fence = result.isNotEmpty && next < lines.length ? _fence.firstMatch(lines[next]) : null;
      if (fence != null && RegExp('^(output|diff)').hasMatch(fence[2]!)) {
        final end = past(next, fence[1]!);
        final closed = end - 1 > next && lines[end - 1].trim().startsWith(fence[1]!);
        body = lines.sublist(next + 1, closed ? end - 1 : end).join('\n');
        language = fence[2]!;
        i = end;
      }
      if (tool != null) {
        out.add(ToolBlock(tool[1]!, tool[2] ?? '', result, body, language));
      } else {
        final had = out[owner] as ToolBlock;
        out[owner] = ToolBlock(had.name, had.argument, result, body, language);
      }
      continue;
    }
    if (line.startsWith('> **you** ')) {
      flush();
      final said = [line.substring(10)];
      for (i++; i < lines.length && lines[i].startsWith('>'); i++) {
        said.add(lines[i].replaceFirst(RegExp('^> ?'), ''));
      }
      out.add(SaidBlock(said.join('\n')));
      continue;
    }
    final fence = _fence.firstMatch(line);
    if (fence != null) {
      final end = past(i, fence[1]!);
      held.addAll(lines.sublist(i, end));
      i = end;
      continue;
    }
    if (line.trim().isEmpty) {
      // A list or a quote goes on after an empty line
      final next = i + 1 < lines.length ? lines[i + 1] : '';
      if (next.trim().isNotEmpty && !_goesOn.hasMatch(next)) {
        flush();
      } else if (held.isNotEmpty) {
        held.add(line);
      }
    } else {
      held.add(line);
    }
    i++;
  }
  flush();
  return out;
}

/// Which of the tools that have no result yet a late one belongs to
int _owner(List<Block> blocks, String? argument, String? name) {
  final begin = argument?.replaceFirst(RegExp(r'…$'), '');
  return blocks.indexWhere(
    (b) => b is ToolBlock && !b.done && (begin != null ? b.argument.startsWith(begin) || begin.startsWith(b.argument.replaceFirst(RegExp(r'…$'), '')) && b.argument.isNotEmpty : b.argument.isEmpty && b.name == name),
  );
}
