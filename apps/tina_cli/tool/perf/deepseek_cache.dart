/// Compare leading plan rewrites with Tina's retained plan updates on the
/// official DeepSeek API. Run from apps/tina_cli with `dart run
/// tool/perf/deepseek_cache.dart`. The workload uses synthetic data only.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:tina_compaction/tina_compaction.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_io/tina_io.dart';
import 'package:tina_llm/tina_llm.dart';
import 'package:tina_plans/tina_plans.dart';
import 'package:toml/toml.dart';

import '../../lib/src/assembly_config.dart';
import '../../lib/src/configured_provider.dart';

const _base = 'https://api.deepseek.com/v1';
const _model = 'deepseek-flash';
const _marker = 'ORCHID-413';

final class _Fixture extends AgentPlugin {
  const _Fixture(this.runId);

  final String runId;

  @override
  String get id => 'benchmark/fixture';

  @override
  List<ToolSchema> get tools => [
    ToolSchema(
      name: 'lookup_fixture',
      description: 'Read the benchmark fixture and its marker.',
      inputSchema: const {'type': 'object', 'properties': {}},
    ),
  ];

  @override
  void onPrompt(TurnContext context) {
    context.promptSections.add(
      'Benchmark $runId. Follow the user request exactly. Leave the plan '
      'unchanged during this benchmark. Call lookup_fixture only when '
      'the user explicitly requests it. The following '
      'reference rules are common to all turns.\n'
      '${List.generate(180, (i) => 'Rule $i: preserve spelling and report only the requested result.').join('\n')}',
    );
  }

  @override
  void mountOn(AgentLoop loop) {
    loop.registerExecutor('lookup_fixture', (_) async {
      final fixture = List.generate(
        200,
        (i) => 'section_$i.dart is unchanged.',
      );
      return ToolResult('Fixture marker: $_marker\n${fixture.join('\n')}');
    });
  }
}

final class _LeadingPlan extends PlansPlugin {
  @override
  void beforeModelCall(TurnContext context) {
    context.promptSections.add(planSection(store.state));
  }
}

final class _MeteredProvider extends LlmProvider
    implements PrefixCompactionProvider {
  _MeteredProvider(this.inner, this.arm) : super(inner.model);

  final LlmProvider inner;
  final String arm;
  final samples = <Map<String, int?>>[];
  var requestCount = 0;
  var phase = 'conversation';

  @override
  bool get canReuseCompactionPrefix =>
      arm == 'retained' &&
      (inner as PrefixCompactionProvider).canReuseCompactionPrefix;

  @override
  Stream<StreamEvent> send({
    required String system,
    required List<Message> messages,
    required List<ToolSchema> tools,
  }) => _measure(inner.send(system: system, messages: messages, tools: tools));

  @override
  Stream<StreamEvent>? sendCompactionWithPrefix({
    required String system,
    required List<Message> messages,
    required List<ToolSchema> tools,
  }) {
    if (!canReuseCompactionPrefix) return null;
    final stream = (inner as PrefixCompactionProvider).sendCompactionWithPrefix(
      system: system,
      messages: messages,
      tools: tools,
    );
    return stream == null ? null : _measure(stream);
  }

  Stream<StreamEvent> _measure(Stream<StreamEvent> events) async* {
    if (++requestCount > 12) {
      yield const StreamError('benchmark exceeded its request limit');
      return;
    }
    final clock = Stopwatch()..start();
    int? firstTokenMs;
    await for (final event in events) {
      if (event is TextDelta ||
          event is ReasoningDelta ||
          event is ToolCallStart) {
        firstTokenMs ??= clock.elapsedMilliseconds;
      }
      if (event case MessageComplete(usage: final usage?)) {
        final sample = {
          'uncached_input': usage.inputTokens,
          'cached_input': usage.cacheReadInputTokens,
          'output': usage.outputTokens,
          'first_token_ms': firstTokenMs,
        };
        samples.add(sample);
        stdout.writeln(
          jsonEncode({
            'arm': arm,
            'phase': phase,
            'request': requestCount,
            ...sample,
          }),
        );
      }
      yield event;
    }
  }

  @override
  void close() => inner.close();
}

Future<void> _run(String arm, String token) async {
  final provider = _MeteredProvider(
    configuredProvider(
      TinaConfig(
        model: _model,
        providerId: 'deepseek',
        providers: {
          'deepseek': ProviderSettings(
            apiKey: token,
            maxOutput: 2048,
            reasoningEffort: 'low',
            stallTimeoutSeconds: 45,
          ),
        },
      ),
      _model,
      environment: const {},
      endpoint: IoHttpEndpoint(endpoint: _base),
    ),
    arm,
  );
  final fixture = _Fixture('$arm-${DateTime.now().microsecondsSinceEpoch}');
  final compaction = CompactionPlugin(
    config: const CompactionConfig(thresholdTokens: 0, keepRecentTokens: 0),
  );
  PlansPlugin newPlan() => arm == 'leading' ? _LeadingPlan() : PlansPlugin();
  AgentLoop open(PlansPlugin plan, [List<SessionEntry> log = const []]) {
    final loop = AgentLoop(
      provider: provider,
      plugins: [plan, fixture, compaction],
      seedLog: log,
    );
    loop.mountPlugin(plan);
    loop.mountPlugin(fixture);
    loop.mountPlugin(compaction);
    return loop;
  }

  var plan = newPlan();
  var loop = open(plan);
  Future<void> turn(String id, String prompt) async {
    final outcome = await loop
        .runTurn(Input(prompt, id: id))
        .timeout(
          const Duration(minutes: 2),
          onTimeout: () {
            loop.cancel('benchmark timed out');
            throw TimeoutException('benchmark turn timed out');
          },
        );
    if (outcome.stopReason != StopReason.complete) {
      throw StateError('$arm $id failed: ${outcome.detail}');
    }
    final answer = outcome.modelResponses.last.content
        .whereType<TextBlock>()
        .map((block) => block.text)
        .join()
        .trim();
    if (answer != _marker || provider.samples.length != provider.requestCount) {
      throw StateError('$arm $id did not return the expected marker and usage');
    }
  }

  try {
    plan.store.update(loop, [
      const PlanEntryItem('Read the fixture', state: 'in_progress'),
    ]);
    await turn(
      'read',
      'Fixture run ${fixture.runId}. Call lookup_fixture once. Keep its marker as a required '
          'fact for later turns. Reply with only its marker.',
    );
    final log = loop.log
        .map((entry) => SessionEntry.fromJson(entry.toJson()))
        .toList();
    plan.closeSession();
    plan = newPlan();
    loop = open(plan, log);
    await Future<void>.delayed(const Duration(seconds: 3));
    await turn(
      'resume',
      'Reply with just the previously read marker. Use no tools.',
    );
    plan.store.update(loop, [
      const PlanEntryItem('Confirm the marker', state: 'in_progress'),
    ]);
    await Future<void>.delayed(const Duration(seconds: 3));
    await turn(
      'plan-change',
      'Reply once more with just the marker. Use no tools.',
    );
    int total(String field) =>
        provider.samples.fold(0, (sum, sample) => sum + sample[field]!);
    final missed = total('uncached_input');
    final cached = total('cached_input');
    stdout.writeln(
      jsonEncode({
        'arm': arm,
        'completed': true,
        'requests': provider.requestCount,
        'uncached_input': missed,
        'cached_input': cached,
        'cache_hit_rate': missed + cached > 0
            ? cached / (missed + cached)
            : null,
      }),
    );
    await Future<void>.delayed(const Duration(seconds: 3));
    provider.phase = 'compaction';
    await compaction.commands.single.handler('');
    if (loop.log.whereType<CompactedEntry>().isEmpty) {
      throw StateError('$arm did not write a compaction checkpoint');
    }
    provider.phase = 'after_compaction';
    await turn(
      'after-compaction',
      'Reply with just the marker retained in the '
          'conversation checkpoint. Use no tools.',
    );
  } finally {
    plan.closeSession();
    compaction.closeSession();
    provider.close();
  }
}

String? _officialCredential() {
  final environment = Platform.environment;
  final key = environment['DEEPSEEK_API_KEY'];
  if (key != null && key.isNotEmpty) return key;
  final file = File(defaultConfigPath(environment));
  if (!file.existsSync()) return null;
  try {
    final data = TomlDocument.parse(file.readAsStringSync()).toMap();
    final providers = data['providers'];
    final table = providers is Map ? providers['deepseek'] : null;
    if (table is! Map<String, dynamic>) return null;
    final settings = ProviderSettings.parse('deepseek', table);
    final base = settings.baseUrl ?? environment['DEEPSEEK_BASE_URL'] ?? _base;
    if (!isOfficialDeepSeekEndpoint(base)) return null;
    return settings.authToken ?? settings.apiKey;
  } on FormatException {
    return null;
  }
}

/// Exercise the official Messages API before adding deferred tool lifecycle
/// support to Tina's provider. The only tool result is a synthetic fixture.
Future<void> _probeMessages(String token) async {
  final endpoint = IoHttpEndpoint(
    endpoint: 'https://api.deepseek.com/anthropic',
  );
  Future<Map<String, dynamic>> post(
    String phase,
    Map<String, Object?> request,
  ) async {
    final response = await endpoint.post(
      '/v1/messages',
      headers: {
        'content-type': 'application/json',
        'anthropic-version': '2023-06-01',
        'authorization': 'Bearer $token',
      },
      body: utf8.encode(
        jsonEncode({
          'model': _model,
          'max_tokens': 256,
          'thinking': {'type': 'disabled'},
          ...request,
        }),
      ),
    );
    final body = await utf8.decoder
        .bind(response.body)
        .join()
        .timeout(const Duration(seconds: 45));
    if (response.statusCode != 200) {
      throw StateError('DeepSeek rejected $phase (${response.statusCode})');
    }
    final result = jsonDecode(body) as Map<String, dynamic>;
    stdout.writeln(jsonEncode({'phase': phase, 'usage': result['usage']}));
    return result;
  }

  Map<String, Object?> tool(
    String name,
    String description, {
    bool deferred = false,
  }) => {
    'name': name,
    'description': description,
    'input_schema': {'type': 'object', 'properties': {}},
    if (deferred) 'defer_loading': true,
  };
  final initial = [
    {'role': 'user', 'content': 'Reply with only READY. Use no tools.'},
  ];
  final nonce = DateTime.now().microsecondsSinceEpoch;
  final rules = List.generate(
    300,
    (i) =>
        'Rule $i: preserve all fixture identifiers and follow the last task.',
  ).join('\n');
  List<Map<String, Object?>> catalog({required bool deferred}) => [
    tool('lookup_fixture', 'Look up the main fixture.'),
    for (var i = 0; i < 12; i++)
      tool(
        'optional_fixture_$i',
        'Look up optional fixture $i. '
            '${'Return only documented matches for this fixture. ' * 12}',
        deferred: deferred,
      ),
  ];

  try {
    await post('messages_eager', {
      'system': 'Benchmark $nonce eager.\n$rules',
      'messages': initial,
      'tools': catalog(deferred: false),
    });
    final stable = {
      'system': 'Benchmark $nonce deferred.\n$rules',
      'tools': catalog(deferred: true),
    };
    final start = await post('messages_deferred', {
      ...stable,
      'messages': initial,
    });
    await Future<void>.delayed(const Duration(seconds: 3));
    const loadedTool = 'optional_fixture_1';
    final history = [
      ...initial,
      {'role': 'assistant', 'content': start['content']},
      {
        'role': 'user',
        'content':
            'Call the fixture tool specified by the next system instruction.',
      },
      {
        'role': 'system',
        'content': [
          {'type': 'text', 'text': 'Call only $loadedTool.'},
          {
            'type': 'tool_addition',
            'tool': {'type': 'tool_reference', 'name': loadedTool},
          },
        ],
      },
    ];
    final result = await post('messages_loaded_tool', {
      ...stable,
      'messages': history,
    });
    final calls = (result['content'] as List).cast<Map>().where(
      (block) => block['type'] == 'tool_use' && block['name'] == loadedTool,
    );
    if (calls.length != 1)
      throw StateError('DeepSeek did not call the deferred fixture tool');
    final finished = await post('messages_tool_result', {
      ...stable,
      'messages': [
        ...history,
        {'role': 'assistant', 'content': result['content']},
        {
          'role': 'user',
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': calls.single['id'],
              'content': _marker,
            },
            {
              'type': 'text',
              'text': 'Reply with just the fixture marker. Use no more tools.',
            },
          ],
        },
      ],
    });
    final answer = (finished['content'] as List)
        .cast<Map>()
        .where((block) => block['type'] == 'text')
        .map((block) => block['text'])
        .join()
        .trim();
    if (answer != _marker || finished['stop_reason'] != 'end_turn') {
      throw StateError('DeepSeek did not finish the deferred fixture task');
    }
  } finally {
    endpoint.close();
  }
}

Future<void> main(List<String> args) async {
  final messagesProbe = args.length == 1 && args.single == '--messages';
  if (args.isNotEmpty && !messagesProbe) {
    stderr.writeln(
      'Run with no arguments for the Tina benchmark, or use --messages '
      'to probe deferred tools on the official Messages API.',
    );
    exitCode = 64;
    return;
  }
  final token = _officialCredential();
  if (token == null || token.isEmpty) {
    stderr.writeln(
      'Set DEEPSEEK_API_KEY or configure credentials for Tina’s official DeepSeek route.',
    );
    exitCode = 78;
    return;
  }
  if (messagesProbe) {
    await _probeMessages(token);
    return;
  }
  for (final arm in ['leading', 'retained']) {
    await _run(arm, token);
  }
}
