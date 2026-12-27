import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/computer.dart';
import '../core/text.dart';
import '../core/types.dart';
import 'look.dart';

/// The terminal itself, as it looks on the computer, with keys.
class ScreenPage extends StatefulWidget {
  const ScreenPage({super.key, required this.computer, required this.inst});
  final Computer computer;
  final int inst;

  @override
  State<ScreenPage> createState() => _ScreenPageState();
}

class _ScreenPageState extends State<ScreenPage> {
  late final ScreenView _view = widget.computer.openScreen(widget.inst);
  final _text = TextEditingController();
  final _zoom = TransformationController();
  String _held = ''; // ctrl or alt, for the next letter
  Size? _placed;

  @override
  void dispose() {
    widget.computer.closeScreen(widget.inst);
    _text.dispose();
    _zoom.dispose();
    super.dispose();
  }

  void _key(String key) {
    HapticFeedback.selectionClick();
    attempt(context, () => widget.computer.ask('key', inst: widget.inst, fields: {'key': key}));
  }

  void _send() {
    final text = _text.text;
    if (text.isEmpty) return _key('enter');
    _text.clear();
    if (_held.isNotEmpty) {
      _key('$_held+${text[0].toLowerCase()}');
      setState(() => _held = '');
      return;
    }
    attempt(context, () => widget.computer.ask('paste', inst: widget.inst, fields: {'text': text}));
  }

  static const _cell = Size(7.2, 15);

  /// At first the height fits, from the left edge; from there it can be moved and zoomed.
  void _place(Size room, Size picture) {
    if (_placed == picture) return;
    _placed = picture;
    final scale = max(room.height / picture.height, room.width / picture.width).clamp(.3, 1.6);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _zoom.value = Matrix4.diagonal3Values(scale, scale, 1);
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: const Color(0xFF0E0E10),
    appBar: AppBar(
      title: ListenableBuilder(listenable: widget.computer, builder: (_, _) => Text(folderName(widget.computer.instances[widget.inst]?.cwd ?? ''))),
    ),
    body: Column(
      children: [
        ListenableBuilder(listenable: widget.computer, builder: (_, _) => LinkBanner(computer: widget.computer)),
        Expanded(
          child: ListenableBuilder(
            listenable: Listenable.merge([_view, widget.computer]),
            builder: (context, _) {
              final screen = _view.screen;
              if (!widget.computer.instances.containsKey(widget.inst)) return Center(child: Text(tr('Dieses nominal wurde beendet.', 'This nominal has ended.')));
              if (screen.cols == 0) return const Center(child: CircularProgressIndicator());
              final size = Size(screen.cols * _cell.width, screen.rows * _cell.height);
              return LayoutBuilder(
                builder: (context, box) {
                  _place(box.biggest, size);
                  return InteractiveViewer(
                    transformationController: _zoom,
                    constrained: false,
                    minScale: .1,
                    maxScale: 4,
                    boundaryMargin: const EdgeInsets.all(40),
                    child: RepaintBoundary(
                      child: CustomPaint(size: size, painter: _Painter(screen, screen.version, _cell)),
                    ),
                  );
                },
              );
            },
          ),
        ),
        _keys(),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _text,
                    autocorrect: false,
                    style: mono.copyWith(fontSize: 14),
                    decoration: InputDecoration(isDense: true, hintText: _held.isEmpty ? tr('Text ins Terminal', 'Text for the terminal') : '$_held + …'),
                    onChanged: (v) {
                      if (_held.isNotEmpty && v.isNotEmpty) _send();
                    },
                    onSubmitted: (_) => _send(),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(onPressed: _send, icon: const Icon(Icons.keyboard_return), tooltip: 'Enter'),
              ],
            ),
          ),
        ),
      ],
    ),
  );

  Widget _keys() {
    Widget key(String label, VoidCallback on, {bool held = false}) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Material(
        color: held ? context.colors.primary : context.colors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: on,
          child: Container(
            constraints: const BoxConstraints(minWidth: 42),
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Text(label, style: mono.copyWith(color: held ? context.colors.onPrimary : null)),
          ),
        ),
      ),
    );
    void hold(String k) => setState(() => _held = _held == k ? '' : k);
    return SizedBox(
      height: 56,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
        children: [
          key('esc', () => _key('esc')),
          key('←', () => _key('left')),
          key('↑', () => _key('up')),
          key('↓', () => _key('down')),
          key('→', () => _key('right')),
          key('⏎', () => _key('enter')),
          key('tab', () => _key('tab')),
          key('⇧tab', () => _key('shift+tab')),
          key('ctrl', () => hold('ctrl'), held: _held == 'ctrl'),
          key('alt', () => hold('alt'), held: _held == 'alt'),
          key('⌫', () => _key('backspace')),
          key('pgup', () => _key('pgup')),
          key('pgdn', () => _key('pgdn')),
          key('F1', () => _key('f1')),
        ],
      ),
    );
  }
}

/// How many cells a character takes
int cellsOf(int c) {
  if (c < 0x300) return 1;
  if (c <= 0x36F || c == 0x200D || (c >= 0xFE00 && c <= 0xFE0F) || (c >= 0x200B && c <= 0x200F)) return 0;
  final wide =
      (c >= 0x1100 && c <= 0x115F) ||
      (c >= 0x2E80 && c <= 0xA4CF && c != 0x303F) ||
      (c >= 0xAC00 && c <= 0xD7A3) ||
      (c >= 0xF900 && c <= 0xFAFF) ||
      (c >= 0xFE30 && c <= 0xFE6F) ||
      (c >= 0xFF00 && c <= 0xFF60) ||
      (c >= 0xFFE0 && c <= 0xFFE6) ||
      (c >= 0x1F300 && c <= 0x1F64F) ||
      (c >= 0x1F680 && c <= 0x1F6FF) ||
      (c >= 0x1F900 && c <= 0x1FAFF) ||
      (c >= 0x20000 && c <= 0x3FFFD);
  return wide ? 2 : 1;
}

class _Painter extends CustomPainter {
  _Painter(this.screen, this.version, this.cell);
  final Screen screen;
  final int version;
  final Size cell;
  static const _back = Color(0xFF0E0E10), _text = Color(0xFFEDEDF2);

  /// Lines that did not change need not be laid out again
  static final _cache = <(String, int, int), TextPainter>{};

  TextPainter _layout(String text, Color colour, int attr) {
    final key = (text, colour.toARGB32(), attr);
    final had = _cache.remove(key);
    if (had != null) return _cache[key] = had;
    if (_cache.length > 4000) {
      for (final k in _cache.keys.take(1000).toList()) {
        _cache.remove(k)?.dispose();
      }
    }
    return _cache[key] = TextPainter(
      textDirection: TextDirection.ltr,
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontFamily: 'Mono',
          fontFamilyFallback: const ['NominalIcons'],
          // JetBrains Mono is 0.6 of its size wide
          fontSize: cell.width / .6,
          height: 1.25,
          color: colour,
          fontWeight: attr & 1 != 0 ? FontWeight.w700 : FontWeight.w400,
          fontStyle: attr & 4 != 0 ? FontStyle.italic : FontStyle.normal,
          decoration: attr & 8 != 0 ? TextDecoration.underline : null,
        ),
      ),
    )..layout();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = _back;
    canvas.drawRect(Offset.zero & size, paint);
    for (var y = 0; y < screen.lines.length; y++) {
      var x = 0;
      for (final run in screen.lines[y]) {
        var fg = run.fg == null ? _text : Color(run.fg!);
        var bg = run.bg == null ? _back : Color(run.bg!);
        if (run.attr & 16 != 0) (fg, bg) = (bg, fg);
        if (run.attr & 2 != 0) fg = Color.lerp(fg, bg, .4)!;
        final cells = run.text.runes.fold(0, (n, c) => n + cellsOf(c));
        if (bg != _back) {
          // A hair more, against lines between the cells
          canvas.drawRect(Rect.fromLTWH(x * cell.width, y * cell.height, cells * cell.width + .3, cell.height + .3), paint..color = bg);
        }
        // Plain text in one go. Anything else goes cell by cell: another font may have other widths.
        if (run.text.runes.every((c) => c < 0x250 || (c >= 0x2500 && c < 0x2580))) {
          if (run.text.trim().isNotEmpty) _layout(run.text, fg, run.attr).paint(canvas, Offset(x * cell.width, y * cell.height));
          x += cells;
        } else {
          for (final c in run.text.characters) {
            if (c.trim().isNotEmpty) _layout(c, fg, run.attr).paint(canvas, Offset(x * cell.width, y * cell.height));
            x += c.runes.fold(0, (n, r) => n + cellsOf(r));
          }
        }
      }
    }
    final at = screen.cursor;
    if (at != null) {
      canvas.drawRect(Rect.fromLTWH(at.$1 * cell.width, at.$2 * cell.height, cell.width, cell.height), Paint()..color = const Color(0x99A4BCFF));
    }
  }

  @override
  bool shouldRepaint(_Painter old) => old.version != version || old.screen != screen;
}
