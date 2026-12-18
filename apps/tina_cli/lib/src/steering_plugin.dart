/// Steering from a file, for a run nobody can type into: the operator
/// writes `<store>.steer` beside the session store and tina reads it
/// once at each boundary — before every tool call and before every model
/// request, and at the start of every turn — then consumes it.
///
/// Two lines, one directive per line:
///
/// * `steer: <text>` — the text becomes the next user input: queued at
///   the boundary, so the turn in progress ends ("continuing with new
///   input") and the steer runs as its own turn; at a turn's start it is
///   applied to that turn's input directly, as a rewrite the log records.
/// * `stop: <reason>` — the turn ends at the boundary with the reason,
///   recorded in the log as a stop request attributed to this plugin.
///
/// Semantics: a tool call in flight FINISHES; the steer or stop takes
/// effect at the next boundary, never mid-tool. A file holding both
/// stops, and its steer lines are put back for the next run. The file is
/// read once per boundary and consumed — never polled per tick — so a
/// steer written while nothing runs simply waits for the next boundary
/// (a crash between the write and the boundary loses nothing: the next
/// process reads it at its first turn).
///
/// Everything the operator does lands in the log through the loop's own
/// paths — `input_rewritten` by this plugin, an `input_recorded` with
/// `human: true` for a queued steer, a `turn_ended` with the stop request
/// — so the event stream and the status file see it without a second
/// writer.
library;

import 'dart:convert';
import 'dart:io';

import 'package:tina_engine_2/tina_engine_2.dart';

/// Where the steering file for the store at [storePath] lives.
String steeringPath(String storePath) => '$storePath.steer';

/// The stop request's code on the wire (TurnEndedEntry.stop).
const steeringStopCode = 'steering';

/// One consumed steering file: its steer lines, in order, and its stop.
final class SteeringDirectives {
  const SteeringDirectives({this.steers = const [], this.stop});
  final List<String> steers;
  final String? stop;
  bool get isEmpty => steers.isEmpty && stop == null;
}

/// Parses a steering file's content. Blank lines and `#` comments are
/// ignored; a directive's text may be wrapped in matching quotes.
SteeringDirectives parseSteering(String text) {
  final steers = <String>[];
  String? stop;
  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final match = _directive.firstMatch(line);
    if (match == null) continue;
    final verb = match.group(1)!.toLowerCase();
    var body = (match.group(2) ?? '').trim();
    if (body.length >= 2 &&
        ((body.startsWith('"') && body.endsWith('"')) ||
            (body.startsWith("'") && body.endsWith("'")))) {
      body = body.substring(1, body.length - 1).trim();
    }
    if (body.isEmpty) continue;
    if (verb == 'stop') {
      stop ??= body;
    } else {
      steers.add(body);
    }
  }
  return SteeringDirectives(steers: steers, stop: stop);
}

final _directive = RegExp(r'^(steer|stop)\s*:\s*(.*)$');

final class SteeringPlugin extends AgentPlugin {
  SteeringPlugin({required this.file, this.now});

  /// The steering file's path.
  final String file;

  /// The clock steering input ids are stamped with; null means wall time.
  final DateTime Function()? now;

  @override
  String get id => 'tina/steering';

  /// Ahead of the policy and tools plugins, so a stop requested at a
  /// boundary is set before any approval is asked for the call that
  /// boundary guards.
  @override
  int get order => -500;

  AgentLoop? _loop;
  int _steers = 0;

  @override
  void mountOn(AgentLoop loop) => _loop = loop;

  @override
  void closeSession() => _loop = null;

  /// Reads and consumes the file. Null when there was nothing to read.
  SteeringDirectives? _consume() {
    final f = File(file);
    if (!f.existsSync()) return null;
    final String text;
    try {
      text = f.readAsStringSync();
    } on FileSystemException {
      return null;
    }
    try {
      f.deleteSync();
    } on FileSystemException {
      // Could not consume: a later boundary reads the same directives
      // again, which is the safe direction — nothing is lost, only
      // repeated.
    }
    return parseSteering(text);
  }

  void _putBack(SteeringDirectives directives) {
    try {
      File(file).writeAsStringSync(
          [for (final s in directives.steers) 'steer: $s'].join('\n'),
          mode: FileMode.append);
    } on FileSystemException {
      // Nothing more to do: the directives could not be kept.
    }
  }

  /// A turn's start: a steer applies to THIS turn's input, as a rewrite
  /// the log records under this plugin's name; a stop ends the turn
  /// before its first request.
  @override
  void onInput(TurnContext c) {
    final directives = _consume();
    if (directives == null || directives.isEmpty) return;
    final stop = directives.stop;
    if (stop != null) {
      c.requestStop(steeringStopCode, detail: stop);
      if (directives.steers.isNotEmpty) {
        _putBack(SteeringDirectives(steers: directives.steers));
      }
      return;
    }
    final steer = directives.steers.join('\n\n');
    c.input = c.input.withText('$steer\n\n${c.input.text}');
  }

  /// Between tool calls and before model requests: a stop ends the turn
  /// here; a steer is queued as the next input, so this turn yields to
  /// it at its next check and the tool in flight has finished.
  @override
  void beforeToolCall(TurnContext c) => _atBoundary(c);

  @override
  void beforeModelCall(TurnContext c) => _atBoundary(c);

  void _atBoundary(TurnContext c) {
    final directives = _consume();
    if (directives == null || directives.isEmpty) return;
    final stop = directives.stop;
    if (stop != null) {
      c.requestStop(steeringStopCode, detail: stop);
      if (directives.steers.isNotEmpty) {
        _putBack(SteeringDirectives(steers: directives.steers));
      }
      return;
    }
    final loop = _loop;
    if (loop == null) return;
    final refused = <String>[];
    for (final steer in directives.steers) {
      final stamp = (now ?? DateTime.now)().toUtc();
      final accepted = loop.offerInput(Input(steer,
          id: 'steer-${stamp.millisecondsSinceEpoch}-${++_steers}',
          human: true));
      if (!accepted) refused.add(steer);
    }
    // Not accepted (the loop stopped taking input under us): kept, not
    // lost — the next boundary or the next run reads them.
    if (refused.isNotEmpty) _putBack(SteeringDirectives(steers: refused));
  }
}
