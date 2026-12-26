import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:url_launcher/url_launcher.dart';

import '../core/blocks.dart';
import '../core/text.dart';
import '../core/types.dart';
import 'look.dart';

/// Rows of a chat: one item, or one block of a long one. [key] stays the same while the row is the same.
class Entry {
  const Entry(this.key, this.item, [this.block]);
  final String key;
  final Item item;
  final Block? block;
}

/// Cuts the items into rows, and keeps what was cut for the items that did not change.
class Rows {
  final _had = <String, (Item, List<Entry>)>{};

  List<Entry> of(Iterable<Item> items) {
    final out = <Entry>[];
    final ids = <String>{};
    for (final item in items) {
      ids.add(item.id);
      final had = _had[item.id];
      if (had != null && identical(had.$1, item)) {
        out.addAll(had.$2);
        continue;
      }
      final entries = item.kind != 'text'
          ? [Entry(item.id, item)]
          : [for (final (i, b) in cutIntoBlocks(item.text).indexed) Entry('${item.id}/$i', item, b)];
      _had[item.id] = (item, entries);
      out.addAll(entries);
    }
    _had.removeWhere((id, _) => !ids.contains(id));
    return out;
  }
}

class EntryView extends StatelessWidget {
  const EntryView({super.key, required this.entry, required this.openTools, required this.working});
  final Entry entry;

  /// Which tools are unfolded; kept by the page, as rows come and go while scrolling
  final Set<String> openTools;

  /// The chat is at work on this item: a tool in it without a result is running, else it was stopped
  final bool working;

  @override
  Widget build(BuildContext context) {
    final item = entry.item;
    return switch (entry.block) {
      final TextBlock b => _pad(Markdown_(text: b.text)),
      final SaidBlock b => _User(text: b.text),
      final ToolBlock b => ToolCard(
        id: entry.key,
        open: openTools,
        name: b.name,
        title: b.argument,
        status: b.failed ? 'error' : b.result.startsWith('✓') ? 'done' : b.done ? 'background' : working ? 'running' : 'stopped',
        note: b.result.replaceFirst(RegExp(r'^[✓✗↗]\s*'), ''),
        body: b.language.startsWith('diff') ? '' : b.body,
        diff: b.language.startsWith('diff') ? diffLines(b.body) : const [],
      ),
      null => switch (item.kind) {
        'user' => _User(text: item.text),
        'thinking' => _Thinking(id: item.id, text: item.text, open: openTools),
        'tool' => ToolCard(
          id: item.id,
          open: openTools,
          name: item.tool?.name ?? '',
          title: item.tool?.title ?? item.text,
          status: item.tool?.status ?? '',
          note: '',
          input: item.tool?.input ?? '',
          body: item.tool?.output ?? '',
          diff: item.tool?.diff ?? const [],
          parts: item.tool?.parts ?? const [],
        ),
        'error' => _pad(
          DecoratedBox(
            decoration: BoxDecoration(color: context.shades.bad.withValues(alpha: .12), borderRadius: BorderRadius.circular(12)),
            child: Padding(padding: const EdgeInsets.all(12), child: SelectableText(item.text, style: TextStyle(color: context.shades.bad))),
          ),
        ),
        'text' => const SizedBox.shrink(),
        _ => _pad(Text(item.text, style: TextStyle(color: context.shades.dim, fontSize: 12.5))),
      },
    };
  }

  static Widget _pad(Widget child) => Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6), child: child);
}

List<(String, String)> diffLines(String text) => [
  for (final l in text.split('\n'))
    if (l.startsWith('@@')) ('@', l) else (l.isEmpty ? ' ' : l[0], l.isEmpty ? '' : l.substring(1)),
];

// ignore: camel_case_types
class Markdown_ extends StatelessWidget {
  const Markdown_({super.key, required this.text});
  final String text;

  @override
  Widget build(BuildContext context) {
    final body = Theme.of(context).textTheme.bodyMedium!.copyWith(fontSize: 15, height: 1.45);
    return MarkdownBody(
      data: text,
      selectable: true,
      extensionSet: md.ExtensionSet.gitHubFlavored,
      onTapLink: (_, href, _) {
        final uri = Uri.tryParse(href ?? '');
        if (uri != null && (uri.scheme == 'https' || uri.scheme == 'http')) launchUrl(uri, mode: LaunchMode.externalApplication).ignore();
      },
      // Pictures would be files of the computer, or loaded from the internet unasked
      imageBuilder: (uri, _, alt) => Text('🖼 ${alt ?? uri}', style: TextStyle(color: context.shades.dim)),
      builders: {'pre': _Code()},
      styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(
        p: body,
        listBullet: body,
        h1: body.copyWith(fontSize: 21, fontWeight: FontWeight.w700),
        h2: body.copyWith(fontSize: 18.5, fontWeight: FontWeight.w700),
        h3: body.copyWith(fontSize: 16.5, fontWeight: FontWeight.w700),
        a: TextStyle(color: context.colors.primary),
        code: mono.copyWith(backgroundColor: context.colors.surfaceContainerHigh, color: context.colors.onSurface, fontSize: 13),
        codeblockPadding: EdgeInsets.zero,
        codeblockDecoration: const BoxDecoration(),
        blockquoteDecoration: BoxDecoration(border: Border(left: BorderSide(color: context.colors.primary, width: 3))),
        blockquotePadding: const EdgeInsets.fromLTRB(12, 2, 0, 2),
        tableBorder: TableBorder.all(color: context.shades.line),
        tableColumnWidth: const IntrinsicColumnWidth(),
        tableCellsPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        horizontalRuleDecoration: BoxDecoration(border: Border(top: BorderSide(color: context.shades.line))),
      ),
    );
  }
}

class _Code extends MarkdownElementBuilder {
  @override
  bool isBlockElement() => true;

  @override
  Widget? visitElementAfterWithContext(BuildContext context, md.Element element, TextStyle? preferredStyle, TextStyle? parentStyle) =>
      CodeBox(text: element.textContent.trimRight());
}

/// Code that scrolls sideways, and is copied with a tap on the corner.
class CodeBox extends StatelessWidget {
  const CodeBox({super.key, required this.text, this.maxHeight});
  final String text;
  final double? maxHeight;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    constraints: BoxConstraints(maxHeight: maxHeight ?? double.infinity),
    decoration: BoxDecoration(color: context.colors.surfaceContainerHigh, borderRadius: BorderRadius.circular(10)),
    child: Stack(
      children: [
        SingleChildScrollView(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(12, 10, 44, 10),
            child: SelectableText(text, style: mono),
          ),
        ),
        Positioned(
          top: 0,
          right: 0,
          child: IconButton(
            iconSize: 16,
            visualDensity: VisualDensity.compact,
            color: context.shades.dim,
            icon: const Icon(Icons.copy),
            tooltip: tr('Kopieren', 'Copy'),
            onPressed: () => copy(context, text),
          ),
        ),
      ],
    ),
  );
}

void copy(BuildContext context, String text) {
  Clipboard.setData(ClipboardData(text: text));
  tell(context, tr('Kopiert', 'Copied'));
}

class _User extends StatelessWidget {
  const _User({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(48, 14, 16, 10),
    child: Align(
      alignment: Alignment.centerRight,
      child: DecoratedBox(
        decoration: BoxDecoration(color: context.colors.primary.withValues(alpha: .16), borderRadius: BorderRadius.circular(16)),
        child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10), child: SelectableText(text, style: const TextStyle(fontSize: 15, height: 1.4))),
      ),
    ),
  );
}

class _Thinking extends StatefulWidget {
  const _Thinking({required this.id, required this.text, required this.open});
  final String id, text;
  final Set<String> open;

  @override
  State<_Thinking> createState() => _ThinkingState();
}

class _ThinkingState extends State<_Thinking> {
  @override
  Widget build(BuildContext context) {
    if (widget.text.trim().isEmpty) return const SizedBox.shrink();
    final open = widget.open.contains(widget.id);
    return InkWell(
      onTap: () => setState(() => open ? widget.open.remove(widget.id) : widget.open.add(widget.id)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Text(
          widget.text.trim(),
          maxLines: open ? null : 2,
          overflow: open ? null : TextOverflow.ellipsis,
          style: TextStyle(color: context.shades.dim, fontStyle: FontStyle.italic, fontSize: 13, height: 1.4),
        ),
      ),
    );
  }
}

/// A tool in one line; a tap shows what it was given and what came out.
class ToolCard extends StatefulWidget {
  const ToolCard({
    super.key,
    required this.id,
    required this.open,
    required this.name,
    required this.title,
    required this.status,
    required this.note,
    this.input = '',
    this.body = '',
    this.diff = const [],
    this.parts = const [],
  });
  final String id, name, title, status, note, input, body;
  final Set<String> open;
  final List<(String, String)> diff;
  final List<(String, String, String)> parts;

  @override
  State<ToolCard> createState() => _ToolCardState();
}

class _ToolCardState extends State<ToolCard> {
  @override
  Widget build(BuildContext context) {
    final w = widget;
    final open = w.open.contains(w.id);
    final shades = context.shades;
    final added = w.diff.where((l) => l.$1 == '+').length, removed = w.diff.where((l) => l.$1 == '-').length;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      child: Material(
        color: context.colors.surfaceContainerLow,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: shades.line)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => setState(() => open ? w.open.remove(w.id) : w.open.add(w.id)),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(padding: const EdgeInsets.only(top: 1), child: _mark(context, w.status)),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(text: w.name, style: const TextStyle(fontWeight: FontWeight.w700)),
                            if (w.title.isNotEmpty && w.title != w.name) TextSpan(text: '  ${w.title}', style: TextStyle(color: shades.dim)),
                          ],
                        ),
                        style: mono,
                        maxLines: open ? null : 1,
                        overflow: open ? null : TextOverflow.ellipsis,
                      ),
                    ),
                    if (added + removed > 0) ...[
                      const SizedBox(width: 8),
                      Text('+$added', style: mono.copyWith(color: shades.good)),
                      const SizedBox(width: 5),
                      Text('−$removed', style: mono.copyWith(color: shades.bad)),
                    ],
                  ],
                ),
                if (open) ...[
                  if (w.note.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 6), child: Text(w.note, style: TextStyle(color: shades.dim, fontSize: 12))),
                  for (final p in w.parts)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Row(
                        children: [
                          _mark(context, p.$3),
                          const SizedBox(width: 8),
                          Expanded(child: Text('${p.$1}  ${p.$2}', style: mono, maxLines: 1, overflow: TextOverflow.ellipsis)),
                        ],
                      ),
                    ),
                  if (w.diff.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: DiffBox(lines: w.diff)),
                  if (w.input.isNotEmpty && w.diff.isEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: CodeBox(text: w.input, maxHeight: 160)),
                  if (w.body.trim().isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: CodeBox(text: w.body.trimRight(), maxHeight: 320)),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  static Widget _mark(BuildContext context, String status) => SizedBox.square(
    dimension: 15,
    child: switch (status) {
      'running' || 'pending' => const Padding(padding: EdgeInsets.all(2), child: CircularProgressIndicator(strokeWidth: 1.6)),
      'error' => Icon(Icons.close, size: 15, color: context.shades.bad),
      'stopped' => Icon(Icons.remove, size: 15, color: context.shades.dim),
      'background' => Icon(Icons.north_east, size: 14, color: context.shades.dim),
      _ => Icon(Icons.check, size: 15, color: context.shades.good),
    },
  );
}

class DiffBox extends StatelessWidget {
  const DiffBox({super.key, required this.lines});
  final List<(String, String)> lines;

  @override
  Widget build(BuildContext context) {
    final shades = context.shades;
    return Container(
      constraints: const BoxConstraints(maxHeight: 360),
      decoration: BoxDecoration(color: context.colors.surfaceContainerHigh, borderRadius: BorderRadius.circular(10)),
      child: SingleChildScrollView(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.all(10),
          child: Text.rich(
            TextSpan(
              children: [
                for (final (mark, line) in lines)
                  TextSpan(
                    text: mark == '@' ? '$line\n' : '$mark $line\n',
                    style: TextStyle(
                      color: switch (mark) {
                        '+' => shades.good,
                        '-' => shades.bad,
                        '@' => context.colors.primary,
                        _ => null,
                      },
                      backgroundColor: switch (mark) {
                        '+' => shades.good.withValues(alpha: .1),
                        '-' => shades.bad.withValues(alpha: .1),
                        _ => null,
                      },
                    ),
                  ),
              ],
            ),
            style: mono,
          ),
        ),
      ),
    );
  }
}
