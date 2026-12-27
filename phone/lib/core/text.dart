import 'dart:ui';

/// The texts of the app are in German and English, side by side where they are used.
bool get german => PlatformDispatcher.instance.locale.languageCode == 'de';

String tr(String de, String en) => german ? de : en;

/// The last part of a path, of Windows or not.
String folderName(String path) {
  final parts = path.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty);
  return parts.isEmpty ? path : parts.last;
}

/// A path as people write it: the home folder is ~.
String shortPath(String path, String home) =>
    home.isNotEmpty && (path == home || path.startsWith('$home/') || path.startsWith('$home\\')) ? '~${path.substring(home.length)}' : path;

String modelName(String id) => id.split('/').last.replaceFirst('claude-', '');

String bigNumber(int n) => n >= 1000000
    ? '${(n / 1000000).toStringAsFixed(1)}M'
    : n >= 1000
    ? '${(n / 1000).round()}k'
    : '$n';

String duration(Duration d) {
  final s = d.inSeconds < 0 ? 0 : d.inSeconds;
  if (s < 60) return '${s}s';
  if (s < 3600) return '${s ~/ 60}m ${s % 60}s';
  return '${s ~/ 3600}h ${s ~/ 60 % 60}m';
}

String ago(DateTime t) {
  final d = DateTime.now().difference(t);
  if (d.inSeconds < 60) return tr('gerade eben', 'just now');
  if (d.inMinutes < 60) return tr('vor ${d.inMinutes} min', '${d.inMinutes} min ago');
  if (d.inHours < 24) return tr('vor ${d.inHours} h', '${d.inHours} h ago');
  return tr('vor ${d.inDays} d', '${d.inDays} d ago');
}
