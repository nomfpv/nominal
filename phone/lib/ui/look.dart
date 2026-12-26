import 'package:flutter/material.dart';

import '../core/computer.dart';
import '../core/text.dart';

/// The colours of nominal's terminal
class Shades extends ThemeExtension<Shades> {
  const Shades({required this.dim, required this.line, required this.good, required this.bad, required this.wait});
  final Color dim, line, good, bad, wait;

  static const dark = Shades(dim: Color(0xFF9A9AA6), line: Color(0xFF2C2C33), good: Color(0xFF7FD6A4), bad: Color(0xFFFF8A8A), wait: Color(0xFFFFC777));
  static const light = Shades(dim: Color(0xFF666672), line: Color(0xFFE1E1E8), good: Color(0xFF1C8A4F), bad: Color(0xFFC93434), wait: Color(0xFFA86400));

  @override
  Shades copyWith() => this;
  @override
  Shades lerp(Shades? other, double t) => t < 0.5 ? this : other ?? this;
}

extension Looks on BuildContext {
  ColorScheme get colors => Theme.of(this).colorScheme;
  Shades get shades => Theme.of(this).extension<Shades>()!;
}

const mono = TextStyle(fontFamily: 'Mono', fontFamilyFallback: ['NominalIcons'], fontSize: 12.5, height: 1.4);

ThemeData look(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final accent = dark ? const Color(0xFFA4BCFF) : const Color(0xFF3F5FC4);
  final back = dark ? const Color(0xFF0E0E10) : const Color(0xFFF8F8FA);
  final panel = dark ? const Color(0xFF1A1A1E) : const Color(0xFFFFFFFF);
  final shades = dark ? Shades.dark : Shades.light;
  final scheme = ColorScheme.fromSeed(seedColor: const Color(0xFFA4BCFF), brightness: brightness).copyWith(
    primary: accent,
    onPrimary: dark ? const Color(0xFF0E0E10) : Colors.white,
    surface: back,
    onSurface: dark ? const Color(0xFFEDEDF2) : const Color(0xFF17171B),
    surfaceContainerLow: panel,
    surfaceContainer: panel,
    surfaceContainerHigh: dark ? const Color(0xFF232328) : const Color(0xFFEFEFF4),
    outlineVariant: shades.line,
    error: shades.bad,
  );
  final round = RoundedRectangleBorder(borderRadius: BorderRadius.circular(14));
  return ThemeData(
    colorScheme: scheme,
    scaffoldBackgroundColor: back,
    extensions: [shades],
    splashFactory: InkSparkle.splashFactory,
    appBarTheme: AppBarTheme(backgroundColor: back, surfaceTintColor: Colors.transparent, scrolledUnderElevation: 0, centerTitle: false),
    cardTheme: CardThemeData(color: panel, elevation: 0, margin: EdgeInsets.zero, clipBehavior: Clip.antiAlias, shape: round.copyWith(side: BorderSide(color: shades.line))),
    dividerTheme: DividerThemeData(color: shades.line, space: 1, thickness: 1),
    bottomSheetTheme: BottomSheetThemeData(backgroundColor: panel, surfaceTintColor: Colors.transparent, showDragHandle: true),
    floatingActionButtonTheme: FloatingActionButtonThemeData(backgroundColor: accent, foregroundColor: scheme.onPrimary, elevation: 0, highlightElevation: 0),
    popupMenuTheme: PopupMenuThemeData(color: scheme.surfaceContainerHigh, elevation: 2, shape: round),
    snackBarTheme: SnackBarThemeData(behavior: SnackBarBehavior.floating, shape: round),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: panel,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: shades.line)),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: shades.line)),
      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: accent)),
    ),
  );
}

void tell(BuildContext context, String text) => ScaffoldMessenger.of(context)
  ..clearSnackBars()
  ..showSnackBar(SnackBar(content: Text(text)));

/// Runs a request; what goes wrong is shown. Gives whether it went well.
Future<bool> attempt(BuildContext context, Future<dynamic> Function() what) async {
  try {
    await what();
    return true;
  } on RemoteError catch (e) {
    if (context.mounted) tell(context, e.message);
    return false;
  }
}

Future<String?> askText(BuildContext context, {required String title, String text = '', required String ok}) {
  final field = TextEditingController(text: text)..selection = TextSelection(baseOffset: 0, extentOffset: text.length);
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(controller: field, autofocus: true, onSubmitted: (v) => Navigator.pop(context, v)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Abbrechen', 'Cancel'))),
        FilledButton(onPressed: () => Navigator.pop(context, field.text), child: Text(ok)),
      ],
    ),
  );
}

Future<bool> confirm(BuildContext context, {required String title, required String text, required String ok}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(text),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr('Abbrechen', 'Cancel'))),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(ok)),
        ],
      ),
    ) ??
    false;

/// What a chat is doing: a turning ring, a mark that it asks something, or a quiet dot.
class StatusMark extends StatelessWidget {
  const StatusMark({super.key, required this.status});
  final String status;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 20,
    child: Center(
      child: switch (status) {
        'working' => const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)),
        'needs_input' => Icon(Icons.error, size: 20, color: context.shades.wait),
        _ => Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(shape: BoxShape.circle, color: context.shades.dim.withValues(alpha: .6)),
        ),
      },
    ),
  );
}

/// Says that the connection is gone, on top of a page.
class LinkBanner extends StatelessWidget {
  const LinkBanner({super.key, required this.computer});
  final Computer computer;

  @override
  Widget build(BuildContext context) {
    final c = computer;
    if (c.link == Link.on && !c.remoteOff) return const SizedBox.shrink();
    final text = c.remoteOff && c.link == Link.on
        ? tr('nominal remote ist auf dem PC aus: nominal remote on', 'nominal remote is off on the PC: nominal remote on')
        : c.trouble ?? tr('Verbinde …', 'Connecting …');
    return Material(
      color: context.shades.wait.withValues(alpha: .14),
      child: InkWell(
        onTap: c.wake,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            children: [
              Icon(Icons.cloud_off_outlined, size: 18, color: context.shades.wait),
              const SizedBox(width: 12),
              Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
              const SizedBox(width: 8),
              Icon(Icons.refresh, size: 18, color: context.shades.dim),
            ],
          ),
        ),
      ),
    );
  }
}
