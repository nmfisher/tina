/// The headless event schema: a projection of the session log.
///
/// The log is the only writer (it is insert-only, sequence-numbered and
/// lease-protected); every event here is derived from exactly one log
/// entry and carries that entry's `seq`. A consumer that disconnects
/// resumes by asking for events after the last `seq` it saw — the same
/// cursor the raw `entry` stream uses — without missing or double-reading
/// anything, because the projection is a pure function of the log: the
/// same log projects to the same events, every time, in either process.
///
/// Kinds, and the log entry each derives from:
///
/// * `turn_started`   — turn_started: the turn, the model, and whether the
///                      model changed since the previous turn
/// * `input`           — input_recorded (the raw words, bounded) and
///                      input_rewritten (`rewritten: true`, naming the plugin)
/// * `reply`           — an assistant message with text and no tool calls
/// * `tool_call`       — an assistant message with tool calls: per call the
///                      id, name, a digest of the arguments and their head
/// * `tool_result`     — a user message of tool results: per result the
///                      call's name (matched by id), outcome, elapsed ms,
///                      the exit code the shell tools report, and the head
/// * `model_response`  — usage_recorded: the attempt's token usage
/// * `turn_ended`      — turn_ended: reason, the recorded detail, stop
/// * `error`           — a turn_ended whose reason is error (the
///                      loud-failure diagnostic), emitted beside turn_ended
/// * `recovery`        — the persistence plugin's `recovery` state: a
///                      reclaimed writer lease or a recovered slice
/// * `goal`, `mode`    — the goals and mode plugins' state
/// * `compaction`, `cut`, `context_cleared` — the derivation directives
/// * `state`           — any other plugin state (plugin, key; value elided)
///
/// Everything a consumer reads is bounded (heads, not bodies): the log
/// stays the place for whole content.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:tina_engine_2/tina_engine_2.dart' show turnDetailLimit;

/// The headless event kinds, as `kinds` filters name them.
const sessionEventKinds = {
  'turn_started',
  'input',
  'reply',
  'tool_call',
  'tool_result',
  'model_response',
  'turn_ended',
  'error',
  'recovery',
  'goal',
  'mode',
  'compaction',
  'cut',
  'context_cleared',
  'state',
};

/// One projected event. [seq] is the source entry's sequence number.
final class SessionEvent {
  const SessionEvent(this.seq, this.kind, this.data);

  final int seq;
  final String kind;

  /// The event's own fields, JSON-ready and bounded.
  final Map<String, Object?> data;

  Map<String, Object?> toJson() =>
      {'seq': seq, 'kind': kind, ...data};

  @override
  String toString() => '#$seq $kind ${jsonEncode(data)}';
}

/// How much of a text or argument body an event carries.
const eventHeadChars = 240;

/// Projects log entries (the JSON the session log serializes) onto
/// [SessionEvent]s. Stateful across the stream only to match tool
/// results to their calls and to notice model changes — never to hold
/// anything the log does not already hold.
final class SessionEventProjector {
  final _toolNames = <String, String>{};
  String? _model;

  /// Projects one entry, in log order. An entry can yield two events
  /// (turn_ended + error for a failed turn) or none (an entry this
  /// schema has no view of).
  List<SessionEvent> project(Map<String, dynamic> entry) {
    final seq = (entry['seq'] as num?)?.toInt() ?? 0;
    final at = entry['at'] as String?;
    final turn = entry['turn_id'] as String?;
    SessionEvent event(String kind, Map<String, Object?> data) =>
        SessionEvent(seq, kind, {
          if (at != null && at.isNotEmpty) 'at': at,
          if (turn != null) 'turn': turn,
          ...data,
        });
    switch (entry['type']) {
      case 'turn_started':
        final model = entry['model'] as String?;
        final changed = _model != null && model != null && model != _model;
        _model = model ?? _model;
        return [
          event('turn_started', {
            if (model != null) 'model': model,
            if (changed) 'model_changed': true,
          })
        ];
      case 'input_recorded':
        return [
          event('input', {
            'text': _head(entry['text'] as String? ?? ''),
            if (entry['human'] == true) 'human': true,
          })
        ];
      case 'input_rewritten':
        return [
          event('input', {
            'rewritten': true,
            'plugin': entry['plugin_id'],
            'text': _head(entry['text'] as String? ?? ''),
          })
        ];
      case 'message_appended':
        return _message(seq, turn, at, entry);
      case 'usage_recorded':
        final usage = entry['usage'];
        return [
          event('model_response', {
            'usage': usage is Map
                ? Map<String, Object?>.from(usage)
                : const <String, Object?>{},
            if ((entry['estimated_tokens'] as num?)?.toInt() case final e?
                when e > 0)
              'estimated_tokens': e,
            if (entry['child'] == true) 'child': true,
          })
        ];
      case 'turn_ended':
        final reason = '${entry['reason']}';
        final detail = entry['detail'] as String?;
        final stop = entry['stop'];
        return [
          event('turn_ended', {
            'reason': reason,
            if (detail != null && detail.isNotEmpty) 'detail': _head(detail, turnDetailLimit),
            if (entry['provider_code'] is String) 'provider_code': entry['provider_code'],
            if (stop is Map) 'stop': Map<String, Object?>.from(stop),
            if (entry['usage'] is Map)
              'usage': Map<String, Object?>.from(entry['usage'] as Map),
          }),
          if (reason == 'error')
            event('error', {
              'detail': _head(detail ?? 'the turn ended in error', turnDetailLimit),
              if (entry['provider_code'] is String) 'provider_code': entry['provider_code'],
              if (stop is Map) 'stop': Map<String, Object?>.from(stop),
            }),
        ];
      case 'plugin_state':
        return _state(seq, at, turn, entry);
      case 'compacted':
        return [
          event('compaction', {
            'replaced_from': entry['replaced_from'],
            'replaced_to': entry['replaced_to'],
            'summary_chars': (entry['summary'] as String? ?? '').length,
          })
        ];
      case 'cut':
        return [
          event('cut', {'to_seq': entry['to_seq']})
        ];
      case 'context_cleared':
        return [event('context_cleared', const {})];
      default:
        return const [];
    }
  }

  List<SessionEvent> _message(
      int seq, String? turn, String? at, Map<String, dynamic> entry) {
    SessionEvent event(String kind, Map<String, Object?> data) =>
        SessionEvent(seq, kind, {
          if (at != null && at.isNotEmpty) 'at': at,
          if (turn != null) 'turn': turn,
          ...data,
        });
    final message = entry['message'];
    if (message is! Map) return const [];
    final blocks = [
      for (final b in (message['content'] as List? ?? const []))
        if (b is Map) b
    ];
    if (message['role'] == 'assistant') {
      final text = blocks
          .where((b) => b['type'] == 'text')
          .map((b) => '${b['text']}')
          .join();
      final calls = blocks.where((b) => b['type'] == 'tool_use').toList();
      if (calls.isEmpty) {
        if (text.trim().isEmpty) return const [];
        return [
          event('reply', {'chars': text.length, 'head': _head(text)})
        ];
      }
      return [
        event('tool_call', {
          'calls': [
            for (final call in calls)
              () {
                final id = '${call['id']}';
                final name = '${call['name']}';
                _toolNames[id] = name;
                return {
                  'id': id,
                  'name': name,
                  'args_digest': _digest(call['input']),
                  'args_head': _head(jsonEncode(call['input'] ?? const {})),
                  if (call['arguments_parse_error'] != null)
                    'arguments_parse_error': true,
                };
              }()
          ],
          if (text.trim().isNotEmpty) 'text_head': _head(text),
        })
      ];
    }
    final results = blocks.where((b) => b['type'] == 'tool_result').toList();
    if (results.isEmpty) return const [];
    return [
      event('tool_result', {
        'results': [
          for (final result in results)
            {
              'id': '${result['tool_use_id']}',
              'name': _toolNames['${result['tool_use_id']}'],
              'is_error': result['is_error'] == true,
              if ((result['elapsed_ms'] as num?) case final ms?)
                'elapsed_ms': ms.toInt(),
              if (_exitCode(result['content'] as String?) case final code?)
                'exit_code': code,
              'head': _head(result['content'] as String? ?? ''),
            }
        ]
      })
    ];
  }

  List<SessionEvent> _state(
      int seq, String? at, String? turn, Map<String, dynamic> entry) {
    final plugin = '${entry['plugin_id']}';
    final key = '${entry['state_key']}';
    final value = entry['value'];
    SessionEvent event(String kind, Map<String, Object?> data) =>
        SessionEvent(seq, kind, {
          if (at != null && at.isNotEmpty) 'at': at,
          if (turn != null) 'turn': turn,
          ...data,
        });
    if (plugin == 'tina/persistence' && key == 'recovery') {
      return [
        event('recovery', {
          if (value is Map) ...Map<String, Object?>.from(value),
        })
      ];
    }
    if (plugin == 'tina/goals' && key == 'goal') {
      return [
        event('goal', {
          if (value is Map)
            for (final k in const ['text', 'verdict', 'evidence'])
              if (value[k] != null) k: _head('${value[k]}', 512),
        })
      ];
    }
    if (plugin == 'tina/mode' && key == 'permission-mode') {
      return [
        event('mode', {if (value is Map) 'mode': value['mode']})
      ];
    }
    return [
      event('state', {'plugin': plugin, 'key': key})
    ];
  }

  static String _head(String text, [int max = eventHeadChars]) =>
      text.length <= max ? text : '${text.substring(0, max - 1)}…';

  /// A stable, short digest of a call's arguments: the same arguments
  /// read the same across runs, and nothing large travels in the event.
  static String _digest(Object? input) => sha256
      .convert(utf8.encode(jsonEncode(input ?? const {})))
      .toString()
      .substring(0, 16);

  /// The exit code the shell tools put on the first line of their report.
  static final _exitLine = RegExp(r'^exit code: (-?\d+)');
  static int? _exitCode(String? content) {
    if (content == null) return null;
    final match = _exitLine.firstMatch(content);
    return match == null ? null : int.parse(match.group(1)!);
  }
}

/// Whether [kinds] (a `kinds` filter) admits [kind]: null or empty means
/// every kind; an unknown kind name is simply never matched.
bool eventKindAdmitted(String kind, Set<String>? kinds) =>
    kinds == null || kinds.isEmpty || kinds.contains(kind);
