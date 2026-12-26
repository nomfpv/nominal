import 'package:flutter/material.dart';

import '../core/computer.dart';
import '../core/text.dart';
import '../core/types.dart';
import 'look.dart';

/// Something the chat waits for: a permission, a question, or what to do with a plan.
class AskCard extends StatefulWidget {
  const AskCard({super.key, required this.computer, required this.ask});
  final Computer computer;
  final Ask ask;

  @override
  State<AskCard> createState() => _AskCardState();
}

class _AskCardState extends State<AskCard> {
  late final _picked = [for (final _ in widget.ask.questions) <String>{}];
  late final _own = [for (final _ in widget.ask.questions) TextEditingController()];
  final _guidance = TextEditingController();
  bool _sending = false, _more = false;

  @override
  void dispose() {
    for (final c in _own) {
      c.dispose();
    }
    _guidance.dispose();
    super.dispose();
  }

  Future<void> _answer({String? key, String? text, List<List<String>>? answers}) async {
    if (_sending) return;
    setState(() => _sending = true);
    final a = widget.ask;
    await attempt(
      context,
      () => widget.computer.ask('answer', inst: a.inst, fields: {'s': a.session, 'ask': a.id, 'key': ?key, 'text': ?text, 'answers': ?answers}),
    );
    if (mounted) setState(() => _sending = false);
  }

  List<List<String>> get _answers => [
    for (var i = 0; i < _picked.length; i++) [..._picked[i], if (_own[i].text.trim().isNotEmpty) _own[i].text.trim()],
  ];

  static String _label(AskOption o, String kind) {
    if (!german) return o.label;
    if (kind == 'permission') {
      return switch (o.key) {
        'y' => 'Erlauben',
        's' => 'Für diese Sitzung erlauben',
        'a' => 'Immer erlauben (Projekt)',
        'A' => 'Immer erlauben (alle Projekte)',
        'n' => 'Ablehnen',
        'd' => 'Immer ablehnen (Projekt)',
        'D' => 'Immer ablehnen (alle Projekte)',
        _ => o.label,
      };
    }
    return o.label == 'Dismiss' ? 'Schließen' : o.label;
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.ask;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 6),
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .5),
      decoration: BoxDecoration(
        color: context.colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: context.shades.wait.withValues(alpha: .7)),
      ),
      clipBehavior: Clip.antiAlias,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: a.kind == 'question' ? _question(a) : _options(a),
        ),
      ),
    );
  }

  List<Widget> _options(Ask a) {
    final permission = a.kind == 'permission';
    AskOption? option(String key) => a.options.where((o) => o.key == key).firstOrNull;
    final allow = option('y'), deny = option('n');
    final quick = permission && allow != null && deny != null;
    final rest = quick ? a.options.where((o) => o != allow && o != deny).toList() : a.options;
    return [
      Text(a.title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
      if (a.detail.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: SelectableText(a.detail, style: mono)),
      const SizedBox(height: 12),
      if (quick)
        Row(
          children: [
            Expanded(child: OutlinedButton(onPressed: _sending ? null : () => _answer(key: 'n', text: _guidance.text.trim().isEmpty ? null : _guidance.text), child: Text(_label(deny, a.kind)))),
            const SizedBox(width: 10),
            Expanded(child: FilledButton(onPressed: _sending ? null : () => _answer(key: 'y'), child: Text(_label(allow, a.kind)))),
          ],
        ),
      if (quick && !_more)
        TextButton(onPressed: () => setState(() => _more = true), child: Text(tr('Mehr …', 'More …')))
      else ...[
        if (quick) ...[
          const SizedBox(height: 10),
          TextField(
            controller: _guidance,
            decoration: InputDecoration(isDense: true, hintText: tr('Beim Ablehnen: was stattdessen?', 'When denying: what instead?')),
          ),
        ],
        for (final o in rest)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(foregroundColor: o.danger ? context.shades.wait : null),
              onPressed: _sending ? null : () => _answer(key: o.key),
              child: Text(_label(o, a.kind)),
            ),
          ),
      ],
    ];
  }

  List<Widget> _question(Ask a) => [
    for (final (i, q) in a.questions.indexed) ...[
      if (i > 0) const Divider(height: 26),
      if (q.header.isNotEmpty) Text(q.header, style: TextStyle(color: context.colors.primary, fontSize: 12.5, fontWeight: FontWeight.w600)),
      Text(q.question, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15.5)),
      const SizedBox(height: 8),
      for (final (label, description) in q.options)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Material(
            color: _picked[i].contains(label) ? context.colors.primary.withValues(alpha: .2) : context.colors.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: _sending
                  ? null
                  : () {
                      setState(() {
                        final had = _picked[i].contains(label);
                        if (!q.multi) {
                          _picked[i].clear();
                          _own[i].clear();
                        }
                        had ? _picked[i].remove(label) : _picked[i].add(label);
                      });
                      // One question with one answer needs no second tap
                      if (a.questions.length == 1 && !q.multi && _picked[i].isNotEmpty) _answer(answers: _answers);
                    },
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label),
                    if (description.isNotEmpty) Text(description, style: TextStyle(color: context.shades.dim, fontSize: 12.5)),
                  ],
                ),
              ),
            ),
          ),
        ),
      if (q.custom)
        TextField(
          controller: _own[i],
          onChanged: (_) => setState(() {
            if (!q.multi) _picked[i].clear();
          }),
          decoration: InputDecoration(isDense: true, hintText: tr('Eigene Antwort', 'Your own answer')),
        ),
    ],
    const SizedBox(height: 12),
    Row(
      children: [
        for (final o in a.options)
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(right: 10),
              child: OutlinedButton(onPressed: _sending ? null : () => _answer(key: o.key), child: Text(_label(o, a.kind))),
            ),
          ),
        Expanded(
          child: FilledButton(
            onPressed: _sending || _answers.any((x) => x.isEmpty) ? null : () => _answer(answers: _answers),
            child: Text(tr('Antworten', 'Answer')),
          ),
        ),
      ],
    ),
  ];
}
