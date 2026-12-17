// The plans plugin: the tracked task list the agent maintains with the
// update_plan tool. The tests pin the three surfaces and the truth:
// every change lands as a PlanChangedEntry on the log (the entry IS the
// plan — the latest wins, a resume replays it), the model-facing section
// renders the state and the approval posture, the /plan command edits
// and answers through the terminal, and a `requested` plan is put to the
// same Approver seam the sandbox's file asks use.
//
// Run: dart test
library;

import 'package:tina_persistence/tina_persistence.dart';
import 'dart:io';

import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_host/tina_host.dart';
import 'package:tina_plans/tina_plans.dart';
import 'package:tina_tools/tina_tools.dart';
import 'package:test/test.dart';

/// A capturing terminal — the same shape the mode command's tests use.
final class _CaptureTerminal implements Terminal {
  final lines = <String>[];
  final asks = <String>[];

  @override
  void writeln([String? line]) => lines.add(line ?? '');

  @override
  Future<String> ask(String prompt) async {
    asks.add(prompt);
    return '';
  }
}

/// A loop over a scripted provider with the plans plugin mounted — the
/// minimal wiring every test starts from.
(AgentLoop, PlansPlugin, ScriptedProvider) _wired({
  Approver? approver,
  Terminal? terminal,
}) {
  final provider = ScriptedProvider([]);
  final plugin = PlansPlugin(terminal: terminal, approver: approver);
  final loop = AgentLoop(provider: provider, plugins: [plugin]);
  plugin.mountOn(loop);
  return (loop, plugin, provider);
}

void main() {
  test('observations expose immutable snapshots independent of input lists',
      () {
    final (loop, plugin, _) = _wired();
    addTearDown(plugin.closeSession);
    final children = [const PlanEntryItem('child', state: 'pending')];
    final items = [
      PlanEntryItem('parent', state: 'pending', children: children)
    ];
    plugin.store.update(loop, items, approval: PlanApproval.requested);
    final snapshot = plugin.observation.state;

    children.clear();
    items.clear();
    expect(snapshot.items.single.children.single.text, 'child');
    expect(() => snapshot.items.clear(), throwsUnsupportedError);
    expect(
        () => snapshot.items.single.children.clear(), throwsUnsupportedError);
    expect(snapshot.approval, PlanApproval.requested);
    final recorded = PlanChangedEntry.decode(loop.log
        .whereType<PluginStateEntry>()
        .where(PlanChangedEntry.matches)
        .single);
    expect(recorded.items, snapshot.items);

    plugin.store
        .update(loop, const [PlanEntryItem('replacement', state: 'done')]);
    expect(plugin.observation.state.items.single.text, 'replacement');
    expect(snapshot.items.single.text, 'parent');
    expect(snapshot.items.single.children.single.state, 'pending');
    expect(snapshot.approval, PlanApproval.requested);
  });

  test('future plugin state is opaque while disabled and rejected by its owner',
      () async {
    final state = PluginStateEntry.snapshot(
        pluginId: 'tina/plans',
        stateKey: 'plan',
        schemaVersion: 999,
        value: {'future': true});
    final loop = AgentLoop(
        provider: ScriptedProvider([scriptedReply('ok')]),
        plugins: [],
        seedLog: [state]);
    expect((await loop.runTurn(const Input('hello', id: 'one'))).stopReason,
        StopReason.complete);
    final plugin = PlansPlugin();
    final enabled = AgentLoop(
        provider: ScriptedProvider([]), plugins: [plugin], seedLog: [state]);
    expect(() => plugin.mountOn(enabled), throwsFormatException);
    plugin.closeSession();
    expect(loop.log.first.toJson(), state.toJson());
  });

  test('update_plan writes a PlanChangedEntry; the store replays the log',
      () async {
    final (loop, plugin, provider) = _wired();
    await loop.runTurn(const Input('plan it', id: 't1'));
    provider.requests.clear();

    final result = await _call(loop, plugin, {
      'items': [
        {'text': 'survey', 'state': 'done'},
        {'text': 'implement', 'state': 'in_progress'},
        {'text': 'verify', 'state': 'pending'},
      ],
    });
    expect(result.isError, isFalse, reason: result.content);

    final entries = loop.log
        .whereType<PluginStateEntry>()
        .where(PlanChangedEntry.matches)
        .map(PlanChangedEntry.decode)
        .toList();
    expect(entries, hasLength(1));
    expect(entries.single.items.map((i) => i.text).toList(),
        ['survey', 'implement', 'verify']);
    expect(entries.single.approval, PlanApproval.none);
    expect(plugin.store.state.items, hasLength(3));
    expect(plugin.store.state.inProgress, ['implement']);
  });

  test('clearing the conversation context also clears the plan', () {
    final (loop, plugin, _) = _wired();
    addTearDown(plugin.closeSession);
    plugin.store.update(
      loop,
      [
        const PlanEntryItem('survey', state: 'done'),
        const PlanEntryItem('implement', state: 'in_progress'),
      ],
      approval: PlanApproval.requested,
    );
    expect(plugin.store.state.items, hasLength(2));

    loop.clearHistory();

    expect(plugin.store.state.isEmpty, isTrue);
    expect(plugin.store.state.approval, PlanApproval.none);
    // An empty plan entry is recorded durably, so a resume stays cleared.
    final entries = loop.log
        .whereType<PluginStateEntry>()
        .where(PlanChangedEntry.matches)
        .map(PlanChangedEntry.decode)
        .toList();
    expect(entries.last.items, isEmpty);
    expect(entries.last.approval, PlanApproval.none);
  });

  test('the plan survives a store round trip: a resumed host derives it',
      () async {
    final ws = await Directory.systemTemp.createTemp('tina_plans_ws_');
    addTearDown(() => ws.deleteSync(recursive: true));
    final storePath = '${ws.path}/session.db';

    final startedPlugin = PlansPlugin();
    final started = Host.start(HostConfig(
      providerFactory: (_) => ScriptedProvider([]),
      workingDirectory: ws.path,
      plugins: [
        startedPlugin,
        PersistencePlugin(openStore: () => SessionStore.open(storePath)),
      ],
    ));
    await started.session.loop.runTurn(const Input('plan it', id: 't1'));
    await _call(started.session.loop, startedPlugin, {
      'items': [
        {
          'text': 'only step',
          'state': 'in_progress',
          'summary': 'Implement the change and verify its outcome.',
          'children': [
            {
              'text': 'verify',
              'state': 'pending',
              'summary': 'Run the focused regression checks.'
            }
          ]
        },
      ],
      'approval': 'requested',
    });
    final sessionId = started.session.id;
    started.close();

    final resumed = Host.resume(
      HostConfig(
        providerFactory: (_) => ScriptedProvider([]),
        workingDirectory: ws.path,
        plugins: [
          PlansPlugin(),
          PersistencePlugin(openStore: () => SessionStore.open(storePath)),
        ],
      ),
      sessionId,
    );
    // The derive carries the plan exactly as the running session left it
    // — the entry is the truth, replayed from the same log the messages
    // come from.
    final view = resumed.session.loop.derive();
    expect(view.plan, isNotNull);
    expect(view.plan!.items.single.text, 'only step');
    expect(view.plan!.items.single.summary,
        'Implement the change and verify its outcome.');
    expect(view.plan!.items.single.children.single.summary,
        'Run the focused regression checks.');
    final resumedPlugin = resumed.plugins.whereType<PlansPlugin>().single;
    expect(resumedPlugin.store.state.items.single.summary,
        view.plan!.items.single.summary);
    expect(view.plan!.approval, PlanApproval.requested);
    resumed.close();
  });

  test(
      'the schema and the validation hold the line: bad calls are tool '
      'errors, the log is untouched', () async {
    final (loop, plugin, _) = _wired();
    await loop.runTurn(const Input('go', id: 't1'));

    final before = loop.log.length;
    expect(
        (await _call(loop, plugin, {
          'items': [
            {'text': 'x', 'state': 'sideways'},
          ],
        }))
            .isError,
        isTrue);
    expect(
        (await _call(loop, plugin, {
          'items': [
            {
              'text': 'x',
              'state': 'pending',
              'children': [
                {
                  'text': 'y',
                  'state': 'pending',
                  'children': [
                    {'text': 'z', 'state': 'pending'},
                  ],
                },
              ],
            },
          ],
        }))
            .isError,
        isTrue);
    expect(
        (await _call(loop, plugin, {
          'items': [
            {'text': 'a', 'state': 'in_progress'},
            {'text': 'b', 'state': 'in_progress'},
          ],
        }))
            .isError,
        isTrue);
    expect(
        (await _call(loop, plugin, {
          'approval': 'requested',
        }))
            .isError,
        isTrue,
        reason: 'approval-only with no plan is an error');
    expect(loop.log.length, before, reason: 'a rejected call appends nothing');
    expect(plugin.store.state.isEmpty, isTrue);
  });

  test('an edited plan clears approval; a progress tick preserves it',
      () async {
    final (loop, plugin, _) = _wired();
    await loop.runTurn(const Input('go', id: 't1'));

    await _call(loop, plugin, {
      'items': [
        {'text': 'step', 'state': 'pending'},
      ],
    });
    // Request approval on the unchanged plan.
    final asked = await _call(loop, plugin, {'approval': 'requested'});
    expect(asked.content, contains('waiting for user approval'));
    expect(plugin.store.state.approval, PlanApproval.requested);

    // A progress tick: same content, new state — approval preserved.
    await _call(loop, plugin, {
      'items': [
        {'text': 'step', 'state': 'done'},
      ],
    });
    expect(plugin.store.state.approval, PlanApproval.requested);

    // An edit: new content — approval cleared.
    await _call(loop, plugin, {
      'items': [
        {'text': 'step two', 'state': 'pending'},
      ],
    });
    expect(plugin.store.state.approval, PlanApproval.none);
  });

  test(
      'the prompt section renders state, subtasks and the approval '
      'posture; an empty plan adds nothing', () async {
    final (loop, plugin, _) = _wired();
    await loop.runTurn(const Input('go', id: 't1'));
    expect(_sections(loop, plugin), isEmpty,
        reason: 'no plan, no section — an empty plan is noise');

    await _call(loop, plugin, {
      'items': [
        {
          'text': 'parent',
          'state': 'in_progress',
          'summary': 'Implement the parent change.',
          'children': [
            {
              'text': 'child',
              'state': 'pending',
              'summary': 'Verify the child outcome.'
            },
          ],
        },
        {'text': 'done one', 'state': 'done'},
      ],
      'approval': 'requested',
    });
    final section = _sections(loop, plugin).single;
    expect(section, startsWith('<current-plan>'));
    expect(section, contains('[~] parent'));
    expect(section, contains('  [ ] child'));
    expect(section, contains('  Implement the parent change.'));
    expect(section, contains('    Verify the child outcome.'));
    expect(section, contains('[x] done one'));
    expect(section, contains('awaiting the user’s approval'));
    expect(section, endsWith('</current-plan>\n'));

    // And the user answers through the command; the section follows.
    final terminal = _CaptureTerminal();
    final own = PlansPlugin(terminal: terminal);
    final loop2 = AgentLoop(provider: ScriptedProvider([]), plugins: [own]);
    own.mountOn(loop2);
    await loop2.runTurn(const Input('go', id: 't1'));
    await _call(loop2, own, {
      'items': [
        {'text': 'step', 'state': 'pending'},
      ],
    });
    own.commands.single.handler('approve');
    expect(_sections(loop2, own).single, contains('user approved this plan'));
  });

  test(
      'the /plan command: show, add, toggle, approve, clear — told '
      'through the terminal', () async {
    final terminal = _CaptureTerminal();
    final (loop, plugin, _) = _wired(terminal: terminal);
    await loop.runTurn(const Input('go', id: 't1'));
    final handler = plugin.commands.single.handler;

    handler('add first step');
    expect(terminal.lines.last, contains('1. [ ] first step'));
    expect(plugin.commands.single.description, contains('approve'));

    handler('');
    expect(terminal.lines.last, contains('Plan:'));

    handler('done 1');
    expect(terminal.lines.last, contains('1. [x] first step'));

    handler('pending 1');
    expect(terminal.lines.last, contains('1. [ ] first step'));

    handler('request-approval');
    expect(terminal.lines.where((l) => l.contains('REQUESTED')), isNotEmpty);

    handler('approve');
    expect(terminal.lines.where((l) => l.contains('approved')), isNotEmpty);

    handler('clear');
    expect(terminal.lines.last, 'Plan cleared.');
    expect(plugin.store.state.isEmpty, isTrue);

    handler('done 1');
    expect(terminal.lines.last, 'No plan item 1.');
  });

  test(
      'a requested plan rides the wired Approver: yes approves, no '
      'rejects, the tool result names the outcome', () async {
    final (loop, plugin, _) = _wired(approver: (request, reason) async {
      expect(reason, contains('approve this plan?'));
      return Approval.yes;
    });
    await loop.runTurn(const Input('go', id: 't1'));
    final result = await _call(loop, plugin, {
      'items': [
        {'text': 'the work', 'state': 'pending'},
      ],
      'approval': 'requested',
    });
    expect(result.content, contains('approved by the user'));
    expect(plugin.store.state.approval, PlanApproval.approved);
    final entry = loop.log
        .whereType<PluginStateEntry>()
        .where(PlanChangedEntry.matches)
        .map(PlanChangedEntry.decode)
        .last;
    expect(entry.approval, PlanApproval.approved);

    final (loop2, plugin2, _) = _wired(approver: (request, reason) async {
      return Approval.no;
    });
    await loop2.runTurn(const Input('go', id: 't1'));
    final refused = await _call(loop2, plugin2, {
      'items': [
        {'text': 'the work', 'state': 'pending'},
      ],
      'approval': 'requested',
    });
    expect(refused.content, contains('rejected it'));
    expect(plugin2.store.state.approval, PlanApproval.rejected);
    expect(plugin2.store.state.items.single.text, 'the work',
        reason: 'a rejection does not clear the plan');
  });

  test(
      'nothing wired is the old park: the plan stays requested and the '
      'command answers later', () async {
    final (loop, plugin, _) = _wired();
    await loop.runTurn(const Input('go', id: 't1'));
    final result = await _call(loop, plugin, {
      'items': [
        {'text': 'the work', 'state': 'pending'},
      ],
      'approval': 'requested',
    });
    expect(result.content, contains('waiting for user approval'));
    expect(plugin.store.state.approval, PlanApproval.requested);

    // Supply a terminal to expose the command and answer the plan.
    final terminal = _CaptureTerminal();
    final (loop2, plugin2, _) = _wired(terminal: terminal);
    await loop2.runTurn(const Input('go', id: 't2'));
    await _call(loop2, plugin2, {
      'items': [
        {'text': 'the work', 'state': 'pending'},
      ],
      'approval': 'requested',
    });
    plugin2.commands.single.handler('reject');
    expect(plugin2.store.state.approval, PlanApproval.rejected);
    expect(_sections(loop2, plugin2).single,
        contains('The user rejected this plan'));
  });

  test(
      'the entry round trips the store bytes: toJson then fromJson is '
      'the same plan', () {
    const entry = PlanChangedEntry(
      items: [
        PlanEntryItem('parent',
            state: 'in_progress',
            summary: 'Parent step summary.',
            children: [
              PlanEntryItem('child',
                  state: 'done', summary: 'Child step summary.'),
            ]),
        PlanEntryItem('second', state: 'pending'),
      ],
      approval: PlanApproval.approved,
    );
    final back = PlanChangedEntry.decode(
        SessionEntry.fromJson(entry.toJson()..remove('seq'))
            as PluginStateEntry);
    expect(back, isA<PlanChangedEntry>());
    final plan = back;
    expect(plan.items.first.children.single.text, 'child');
    expect(plan.items.first.summary, 'Parent step summary.');
    expect(plan.items.first.children.single.summary, 'Child step summary.');
    expect(plan, entry);
    expect(plan.items.last.text, 'second');
    expect(plan.approval, PlanApproval.approved);

    // Junk is refused, not silently repaired.
    expect(
        () => SessionEntry.fromJson({
              'type': 'plan_changed',
              'items': [
                {'text': 'x', 'state': 'sideways'},
              ],
            }),
        throwsA(isA<FormatException>()));
    expect(
        () => SessionEntry.fromJson({
              'type': 'plan_changed',
              'items': [
                {
                  'text': 'x',
                  'state': 'pending',
                  'children': [
                    {
                      'text': 'y',
                      'state': 'pending',
                      'children': [
                        {'text': 'z', 'state': 'pending'},
                      ],
                    },
                  ],
                },
              ],
            }),
        throwsA(isA<FormatException>()));
  });

  test('old plan entries without summaries remain readable', () {
    final entry = PlanChangedEntry.fromJson({
      'items': [
        {
          'text': 'old step',
          'state': 'pending',
          'children': [
            {'text': 'old child', 'state': 'done'}
          ]
        }
      ],
      'approval': 'none'
    }, '', 0);
    expect(entry.items.single.summary, '');
    expect(entry.items.single.children.single.summary, '');
    expect(entry.value['items'].single.containsKey('summary'), false);
  });

  test('model schema requests a summary for every step and subtask', () {
    final plugin = PlansPlugin();
    addTearDown(plugin.closeSession);
    final root = ((plugin.schema.inputSchema['properties'] as Map)['items']
        as Map)['items'] as Map;
    expect(root['required'], contains('summary'));
    expect((root['properties'] as Map)['summary']['maxLength'],
        planMaxSummaryLength);
    final child =
        ((root['properties'] as Map)['children'] as Map)['items'] as Map;
    expect(child['required'], contains('summary'));
  });

  test('invalid summaries are refused without writing a plan entry', () async {
    final (loop, plugin, _) = _wired();
    addTearDown(plugin.closeSession);
    final before = loop.log.length;
    for (final invalid in [
      null,
      42,
      ['not text'],
      'x' * (planMaxSummaryLength + 1)
    ]) {
      final input = {
        'items': [
          {'text': 'step', 'state': 'pending', 'summary': invalid}
        ]
      };
      final result = await plugin.execute(input);
      expect(result.isError, true, reason: '$invalid');
      expect(result.content, contains('summary'));
      expect(loop.log.length, before);
      expect(
          () => PlanChangedEntry.fromJson(input, '', 0), throwsFormatException);
    }
  });

  test('progress preserves summaries; changing summary changes plan content',
      () {
    final (loop, plugin, _) = _wired(terminal: _CaptureTerminal());
    addTearDown(plugin.closeSession);
    const step = PlanEntryItem('step',
        state: 'pending',
        summary: 'Inspect the existing behavior.',
        children: [
          PlanEntryItem('child',
              state: 'pending', summary: 'Check the edge case.')
        ]);
    plugin.store.update(loop, [step], approval: PlanApproval.approved);
    plugin.commands.single.handler('done 1');
    expect(plugin.store.state.items.single.summary, step.summary);
    expect(plugin.store.state.items.single.children.single.summary,
        'Check the edge case.');
    expect(plugin.store.state.approval, PlanApproval.approved);
    plugin.store.update(
        loop, [step.copyWith(summary: 'Replace the existing behavior.')]);
    expect(plugin.store.state.approval, PlanApproval.none);
    expect(step.copyWith(summary: 'Different detail.'), isNot(step));
  });
}

Future<ToolResult> _call(
    AgentLoop loop, PlansPlugin plugin, Map<String, Object?> input) async {
  return plugin.execute(input);
}

List<String> _sections(AgentLoop loop, PlansPlugin plugin) {
  // Rebuild the prompt-phase view: the sections the plugins add for the
  // current state.
  final ctx = TurnContext(
    CancelToken(),
    input: const Input('probe', id: 'probe'),
    pinnedTools: const [],
    messages: const [],
    promptSections: [],
  );
  plugin.beforeModelCall(ctx);
  return ctx.sessionContext.values
      .where((section) => section.isNotEmpty)
      .toList();
}
