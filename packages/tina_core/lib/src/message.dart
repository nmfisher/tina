/// Provider-neutral messages, content blocks and transcript helpers.
/// JSON keys remain compatible with historical messages used by the importer.
library;

/// Who authored a message.
enum Role { user, assistant }

sealed class ContentBlock {
  const ContentBlock();

  /// Anthropic-shaped JSON. The wire format already covers our three
  /// block types, so persisted sessions stay legible by hand.
  Map<String, dynamic> toJson();

  static ContentBlock fromJson(Map<String, dynamic> j) {
    final type = j['type'] as String?;
    switch (type) {
      case 'text':
        return TextBlock(j['text'] as String);
      case 'image':
        final source = j['source'] as Map;
        return ImageBlock(
          data: source['data'] as String,
          mimeType: source['media_type'] as String,
        );
      case 'tool_use':
        return ToolUseBlock(
          id: j['id'] as String,
          name: j['name'] as String,
          input: Map<String, dynamic>.from(j['input'] as Map),
          argumentsParseError: j['arguments_parse_error'] as String?,
        );
      case 'tool_result':
        return ToolResultBlock(
          toolUseId: j['tool_use_id'] as String,
          content: j['content'] as String,
          isError: (j['is_error'] as bool?) ?? false,
          loadedTools: List<String>.from(j['loaded_tools'] as List? ?? const []),
          images: [
            for (final image in (j['images'] as List? ?? const []))
              ContentBlock.fromJson(Map<String, dynamic>.from(image as Map))
                  as ImageBlock,
          ],
          elapsedMs: (j['elapsed_ms'] as num?)?.toInt(),
          guardMs: (j['guard_ms'] as num?)?.toInt(),
          executionMs: (j['execution_ms'] as num?)?.toInt(),
          resultHookMs: (j['result_hook_ms'] as num?)?.toInt(),
          timingsMs: (j['timings_ms'] as Map?)?.cast<String, int>() ?? const {},
        );
      default:
        throw FormatException('Unknown content block type: $type');
    }
  }
}

class TextBlock extends ContentBlock {
  final String text;
  const TextBlock(this.text);

  @override
  Map<String, dynamic> toJson() => {'type': 'text', 'text': text};
}

/// A provider-neutral inline image. The JSON shape preserves existing logs.
class ImageBlock extends ContentBlock {
  const ImageBlock({required this.data, required this.mimeType});
  final String data;
  final String mimeType;
  @override
  Map<String, dynamic> toJson() => {
        'type': 'image',
        'source': {'type': 'base64', 'media_type': mimeType, 'data': data},
      };
}

class ToolUseBlock extends ContentBlock {
  final String id;
  final String name;
  final Map<String, dynamic> input;

  /// Set when the model's tool-call arguments were not valid JSON (tin-p2sq:
  /// a quote-heavy shell one-liner the model failed to escape). [input] is
  /// then empty; the agent turns this into an error tool result so the model
  /// can re-emit the call with correct escaping instead of losing the turn.
  final String? argumentsParseError;
  const ToolUseBlock({
    required this.id,
    required this.name,
    required this.input,
    this.argumentsParseError,
  });

  @override
  Map<String, dynamic> toJson() => {
        'type': 'tool_use',
        'id': id,
        'name': name,
        'input': input,
        if (argumentsParseError != null)
          'arguments_parse_error': argumentsParseError,
      };
}

class ToolResultBlock extends ContentBlock {
  final String toolUseId;
  final String content;
  final bool isError;
  final List<ImageBlock> images;

  /// Tool names activated by this result, retained for provider replay.
  final List<String> loadedTools;

  /// How long the tool took, in milliseconds, when the tool measured it.
  /// Recorded so the log alone tells a reader what a tool cost — a status
  /// view or an event consumer reads it without timing the live stream.
  /// Absent on results recorded before the field, and for results the tool
  /// did not time.
  final int? elapsedMs;
  final int? guardMs;
  final int? executionMs;
  final int? resultHookMs;
  final Map<String, int> timingsMs;

  const ToolResultBlock({
    required this.toolUseId,
    required this.content,
    this.isError = false,
    this.images = const [],
    this.loadedTools = const [],
    this.elapsedMs,
    this.guardMs,
    this.executionMs,
    this.resultHookMs,
    this.timingsMs = const {},
  });

  @override
  Map<String, dynamic> toJson() => {
        'type': 'tool_result',
        'tool_use_id': toolUseId,
        'content': content,
        if (isError) 'is_error': true,
        if (images.isNotEmpty)
          'images': [for (final image in images) image.toJson()],
        if (loadedTools.isNotEmpty) 'loaded_tools': loadedTools,
        if (elapsedMs != null) 'elapsed_ms': elapsedMs,
        if (guardMs != null) 'guard_ms': guardMs,
        if (executionMs != null) 'execution_ms': executionMs,
        if (resultHookMs != null) 'result_hook_ms': resultHookMs,
        if (timingsMs.isNotEmpty) 'timings_ms': timingsMs,
      };
}

/// Local transcript data, deliberately separate from model-visible content.
/// Keeping the text here lets a future transcript UI expand the collapsed row.
class ReasoningBlock {
  final String text;
  final bool complete;

  /// The provider's signature over this thinking block (Anthropic wire:
  /// `signature_delta`). Providers that require a signature need it to
  /// survive replay. Null when the provider did not sign the block.
  final String? signature;

  const ReasoningBlock(this.text, {this.complete = true, this.signature});

  Map<String, dynamic> toJson() => {
        'text': text,
        'complete': complete,
        if (signature != null) 'signature': signature,
      };

  factory ReasoningBlock.fromJson(Map<String, dynamic> json) =>
      ReasoningBlock(json['text'] as String,
          complete: json['complete'] as bool? ?? true,
          signature: json['signature'] as String?);
}

class Message {
  final Role role;
  final List<ContentBlock> content;
  final List<ReasoningBlock> reasoning;

  /// True when this user-role message was composed by the SYSTEM (budget
  /// notices, mode announcements, compaction summaries) rather than typed by
  /// the operator. Both travel as user-role text — that is what the model
  /// must see — but only operator prompts belong in the input editor's ↑/↓
  /// recall history (tin-hist: "Runtime permission mode: ..." used to resurface
  /// in the text field when the user pressed up arrow). Defaults to false so
  /// plain user messages need no change; nothing else keys off it.
  final bool isSynthetic;

  /// Source of a retained session-context update, when this synthetic user
  /// message describes state owned by a plugin.
  final String? contextSource;

  /// Activations inherited by a checkpoint from the summarized messages.
  final List<String> checkpointTools;

  const Message({
    required this.role,
    required this.content,
    this.reasoning = const [],
    this.isSynthetic = false,
    this.contextSource,
    this.checkpointTools = const [],
  });

  /// A transcript entry that must never become an empty API message.
  bool get isReasoningOnly => content.isEmpty && reasoning.isNotEmpty;

  Map<String, dynamic> toJson() => {
        'role': role.name,
        'content': content.map((b) => b.toJson()).toList(),
        if (reasoning.isNotEmpty)
          'reasoning': reasoning.map((b) => b.toJson()).toList(),
        if (isSynthetic) 'synthetic': true,
        if (contextSource != null) 'context_source': contextSource,
        if (checkpointTools.isNotEmpty) 'checkpoint_tools': checkpointTools,
      };

  factory Message.fromJson(Map<String, dynamic> j) => Message(
        role: Role.values.byName(j['role'] as String),
        content: (j['content'] as List)
            .map((b) =>
                ContentBlock.fromJson(Map<String, dynamic>.from(b as Map)))
            .toList(),
        reasoning: (j['reasoning'] as List? ?? const [])
            .map((b) =>
                ReasoningBlock.fromJson(Map<String, dynamic>.from(b as Map)))
            .toList(),
        // Absent on legacy journal lines: old sessions had no synthetic
        // marker, and restoring one must not erase typed prompts from recall.
        isSynthetic: j['synthetic'] as bool? ?? false,
        contextSource: j['context_source'] as String?,
        checkpointTools:
            List<String>.from(j['checkpoint_tools'] as List? ?? const []),
      );
}

/// A summary keeps tool activations at the checkpoint where it replaces them.
Message conversationCheckpoint(String summary, Iterable<Message> replaced) =>
    Message(
        role: Role.user,
        content: [TextBlock(summary)],
        isSynthetic: true,
        checkpointTools: {
          for (final message in replaced) ...[
            ...message.checkpointTools,
            for (final result in message.content.whereType<ToolResultBlock>())
              if (!result.isError) ...result.loadedTools,
          ],
        }.toList());

/// Journal writes save tool results individually, while provider history keeps
/// all results of an assistant's batch in one user message.
List<Message> coalesceToolResults(List<Message> messages) {
  bool isResults(Message m) =>
      m.role == Role.user &&
      m.reasoning.isEmpty &&
      m.content.isNotEmpty &&
      m.content.every((b) => b is ToolResultBlock);
  final out = <Message>[];
  for (final m in messages) {
    if (out.isNotEmpty && isResults(out.last) && isResults(m)) {
      out[out.length - 1] = Message(
          role: Role.user, content: [...out.last.content, ...m.content]);
    } else {
      out.add(m);
    }
  }
  return out;
}

/// A stopped process may have executed a call without saving its result. Fill
/// missing results before the next user turn so providers receive valid tool
/// exchanges, without claiming the command failed or automatically replaying it.
bool recoverInterruptedToolCalls(List<Message> history) {
  var changed = false;
  for (var i = 0; i < history.length; i++) {
    final m = history[i];
    if (m.role != Role.assistant) continue;
    final calls = m.content.whereType<ToolUseBlock>().toList();
    if (calls.isEmpty) continue;
    final next = i + 1 < history.length ? history[i + 1] : null;
    final hasResults = next != null &&
        next.role == Role.user &&
        next.content.isNotEmpty &&
        next.content.every((b) => b is ToolResultBlock);
    final results = hasResults ? next.content : const <ContentBlock>[];
    final ids =
        results.whereType<ToolResultBlock>().map((b) => b.toolUseId).toSet();
    final missing = calls.where((call) => !ids.contains(call.id)).toList();
    if (missing.isEmpty) continue;
    final repaired = Message(role: Role.user, content: [
      ...results,
      for (final call in missing)
        ToolResultBlock(
            toolUseId: call.id,
            isError: true,
            content: 'No result was recorded before this turn stopped. '
                'Execution status is unknown; this call may have changed files '
                'or external state. Check its effects before considering a retry.'),
    ]);
    if (hasResults) {
      history[i + 1] = repaired;
    } else {
      history.insert(i + 1, repaired);
    }
    changed = true;
  }
  return changed;
}
