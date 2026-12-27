/// What nominal's remote protocol sends (docs/REMOTE.md of nominal). Missing fields are empty, unknown ones ignored.
library;

typedef Json = Map<String, dynamic>;

String str(Object? v) => v is String ? v : '';
int integer(Object? v) => v is num ? v.toInt() : 0;
List<Json> objects(Object? v) => v is List ? v.whereType<Map>().map((m) => m.cast<String, dynamic>()).toList() : const [];

class Session {
  Session(this.inst, Json j)
    : id = str(j['id']),
      title = str(j['title']),
      status = str(j['status']),
      focused = j['focused'] == true,
      model = str(j['model']),
      plan = j['mode'] == 'plan',
      thinking = str(j['thinking']),
      cwd = str(j['cwd']),
      updated = DateTime.fromMillisecondsSinceEpoch(integer(j['updated_at']) * 1000),
      context = integer(j['context']),
      contextWindow = integer(j['context_window']),
      cost = j['cost'] is num ? (j['cost'] as num).toDouble() : null,
      queue = integer(j['queue']),
      workersRunning = j['workers'] is Map ? integer(j['workers']['works']) : 0,
      workersAll = j['workers'] is Map ? integer(j['workers']['all']) : 0;

  final int inst;
  final String id, title, status, model, thinking, cwd;
  final bool focused, plan;
  final DateTime updated;
  final int context, contextWindow, queue, workersRunning, workersAll;
  final double? cost;

  bool get working => status == 'working';
  bool get needsInput => status == 'needs_input';
}

class Instance {
  Instance(this.inst);
  final int inst;
  String cwd = '';
  DateTime started = DateTime.now();
  List<Session> sessions = const [];
}

class Tool {
  const Tool({required this.name, required this.title, required this.status, this.input = '', this.output = '', this.diff = const [], this.parts = const []});

  factory Tool.of(Json j) => Tool(
    name: str(j['name']),
    title: str(j['title']),
    status: str(j['status']),
    input: str(j['input']),
    output: str(j['output']),
    diff: j['diff'] is List ? [for (final l in j['diff']) if (l is List && l.length > 1) (str(l[0]), str(l[1]))] : const [],
    parts: [for (final p in objects(j['parts'])) (str(p['name']), str(p['title']), str(p['status']))],
  );

  final String name, title, status, input, output;

  /// The sign (" ", "+", "-") and the line
  final List<(String, String)> diff;
  final List<(String, String, String)> parts;

  Tool withOutput(String output) => Tool(name: name, title: title, status: status, input: input, output: output, diff: diff, parts: parts);
}

/// Never changed, only replaced: a list of them can be kept as it was.
class Item {
  const Item({required this.id, required this.kind, this.text = '', this.tool});

  factory Item.of(Json j) => Item(
    id: str(j['id']),
    kind: str(j['kind']),
    text: str(j['text']),
    tool: j['tool'] is Map ? Tool.of((j['tool'] as Map).cast()) : null,
  );

  /// user, text, thinking, tool, note or error
  final String id, kind, text;
  final Tool? tool;

  Item appended(String more) {
    final t = tool;
    if (t == null) return Item(id: id, kind: kind, text: text + more);
    final all = t.output + more;
    return Item(id: id, kind: kind, text: text, tool: t.withOutput(all.length > 20480 ? all.substring(all.length - 20480) : all));
  }
}

class AskOption {
  AskOption(Json j) : key = str(j['key']), label = str(j['label']), danger = j['danger'] == true;
  final String key, label;
  final bool danger;
}

class Question {
  Question(Json j)
    : header = str(j['header']),
      question = str(j['question']),
      multi = j['multi'] == true,
      custom = j['custom'] == true,
      options = [for (final o in objects(j['options'])) (str(o['label']), str(o['description']))];
  final String header, question;
  final bool multi, custom;
  final List<(String, String)> options;
}

class Ask {
  Ask(this.inst, Json j)
    : session = str(j['s']),
      id = str(j['id']),
      kind = str(j['kind']),
      title = str(j['title']),
      detail = str(j['detail']).trim(),
      options = objects(j['options']).map(AskOption.new).toList(),
      questions = objects(j['questions']).map(Question.new).toList();
  final int inst;

  /// permission, question or plan
  final String session, id, kind, title, detail;
  final List<AskOption> options;
  final List<Question> questions;
}

class Worker {
  Worker(Json j, Duration clock)
    : id = str(j['id']),
      name = str(j['name']),
      who = str(j['who']),
      state = str(j['state']),
      started = DateTime.fromMillisecondsSinceEpoch(integer(j['started'])).add(clock),
      ended = j['ended'] is num ? DateTime.fromMillisecondsSinceEpoch(integer(j['ended'])).add(clock) : null,
      tools = integer(j['tools']),
      tokens = integer(j['tokens']),
      says = str(j['says']),
      canStop = j['stop'] == true;
  final String id, name, who, state, says;
  final DateTime started;
  final DateTime? ended;
  final int tools, tokens;
  final bool canStop;

  bool get works => state == 'waiting' || state == 'running';
}

/// One stretch of a terminal line in one look. Colours are 0xAARRGGBB; attr: 1 bold, 2 dim, 4 italic, 8 underline, 16 reversed.
class Run {
  const Run(this.text, this.fg, this.bg, this.attr);
  final String text;
  final int? fg, bg;
  final int attr;
}

int? _colour(Object? v) {
  if (v is! String || v.length != 7) return null;
  final n = int.tryParse(v.substring(1), radix: 16);
  return n == null ? null : 0xFF000000 | n;
}

/// The picture of a terminal, kept up to date by frames.
class Screen {
  int cols = 0, rows = 0, version = 0;
  List<List<Run>> lines = [];
  (int, int)? cursor;

  void apply(Json frame) {
    cols = integer(frame['cols']).clamp(1, 1000);
    rows = integer(frame['rows']).clamp(1, 1000);
    if (frame['full'] == true || lines.length != rows) lines = List.filled(rows, const [], growable: true);
    if (frame['lines'] is List) {
      for (final line in frame['lines'] as List) {
        if (line is! List || line.length < 2 || line[1] is! List) continue;
        final y = integer(line[0]);
        if (y < 0 || y >= rows) continue;
        lines[y] = [
          for (final r in line[1] as List)
            if (r is List && r.length > 3) Run(str(r[0]), _colour(r[1]), _colour(r[2]), integer(r[3])),
        ];
      }
    }
    final c = frame['cursor'];
    cursor = c is List && c.length == 2 ? (integer(c[0]), integer(c[1])) : null;
    version++;
  }
}
