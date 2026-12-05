/// The `browser_*` tool faces: schemas and one-line argument validation.
/// The executor bodies live on the plugin (the web_search shape — the tool
/// is the model-facing face, the plugin is the reader).
library;

import 'package:tina_core/tina_core.dart';

final class BrowserTools {
  BrowserTools._();

  static const navigateName = 'browser_navigate';
  static const snapshotName = 'browser_snapshot';
  static const actName = 'browser_act';
  static const screenshotName = 'browser_screenshot';
  static const flowName = 'browser_flow';
  static const closeName = 'browser_close';

  /// The hard ceiling on `browser_flow` steps: the point of a flow is
  /// fewer round-trips, not an unbounded batch loop.
  static const maxFlowSteps = 20;

  /// The flow step count for the tool description, without a cast.
  static String describeFlowTarget(Map<String, dynamic> input) {
    final actions = input['actions'];
    return '${actions is List ? actions.length : 0} steps';
  }

  static ToolSchema navigate() => ToolSchema(
        describe: (input) => ToolDescription(
            title: 'Browser navigate',
            target: '${input['url'] ?? input['action'] ?? ''}'),
        name: navigateName,
        description: 'Navigate the browser to a URL, or move back/forward '
            'in its history. Returns the page title and URL. Only http/https '
            'URLs are allowed. Domains outside the allowlist ask for '
            'approval; a refusal arrives as this call\'s error result.',
        inputSchema: const {
          'type': 'object',
          'properties': {
            'url': {
              'type': 'string',
              'description': 'The http/https URL to navigate to. Required '
                  'unless action is back/forward.',
            },
            'action': {
              'type': 'string',
              'enum': ['navigate', 'back', 'forward'],
              'description': 'navigate (default), or a history move.',
            },
          },
        },
      );

  static ToolSchema snapshot() => ToolSchema(
        describe: (input) => const ToolDescription(title: 'Browser snapshot'),
        name: snapshotName,
        description: 'Snapshot the current page: title, URL and an outline '
            'of the interactive elements, one per line with a ref in '
            'brackets ([b12] button "Sign in"). Address elements in '
            'browser_act by those refs. Re-run after navigating or acting; '
            'refs stay stable while nodes stay in the tree and go stale '
            'when nodes disappear. Output is capped; large pages arrive '
            'truncated.',
        inputSchema: const {'type': 'object', 'properties': {}},
      );

  static ToolSchema actSchema() => ToolSchema(
        describe: (input) => ToolDescription(
            title: 'Browser act',
            target: '${input['action'] ?? ''} '
                '${input['ref'] ?? input['target'] ?? ''}'),
        name: actName,
        description: 'Act on an element from the last browser_snapshot: '
            'click it, type text into it, select a dropdown option, press '
            'a key on it, or scroll it. There is no JavaScript evaluation '
            'in this browser. Typing into a password or payment field asks '
            'for approval; a refusal arrives as this call\'s error result.',
        inputSchema: const {
          'type': 'object',
          'properties': {
            'ref': {
              'type': 'string',
              'description': 'The element ref from the last '
                  'browser_snapshot, e.g. b12.',
            },
            'action': {
              'type': 'string',
              'enum': ['click', 'type', 'select', 'press', 'scroll'],
              'description': 'The action to perform.',
            },
            'value': {
              'type': 'string',
              'description': 'click/scroll: none (scroll accepts a pixel '
                  'amount). type: the text. select: the option text to '
                  'type-ahead. press: the key (Enter, Tab, ArrowDown, …).',
            },
          },
          'required': ['ref', 'action'],
        },
      );

  static ToolSchema screenshot() => ToolSchema(
        describe: (input) => const ToolDescription(title: 'Browser screenshot'),
        name: screenshotName,
        description: 'Capture a PNG screenshot of the page as an image. '
            'One screenshot per page state: retaking it with the page '
            'unchanged returns a note instead of a second image unless '
            'force is true.',
        inputSchema: const {
          'type': 'object',
          'properties': {
            'force': {
              'type': 'boolean',
              'description': 'Retake even when the page is unchanged '
                  'since the last screenshot. Default false.',
            },
          },
        },
      );

  static ToolSchema flowSchema() => ToolSchema(
        describe: (input) => ToolDescription(
            title: 'Browser flow', target: describeFlowTarget(input)),
        name: flowName,
        description: 'Run several navigate/act steps in ONE call and return '
            'the final snapshot — the cheap way to reach a deep page. '
            'Navigation domains are approved before the flow starts; '
            'sensitive-field typing asks when its step runs; a refusal '
            'arrives as this call\'s error result. At most '
            '$maxFlowSteps steps.',
        inputSchema: const {
          'type': 'object',
          'properties': {
            'actions': {
              'type': 'array',
              'description': 'Steps in order. Each step is {"action": '
                  '"navigate", "url": …} or {"action": "click"|"type"|'
                  '"select"|"press"|"scroll", "ref": …, "value": …}.',
              'items': {'type': 'object'},
            },
          },
          'required': ['actions'],
        },
      );

  static ToolSchema closeSchema() => ToolSchema(
        describe: (input) => const ToolDescription(title: 'Browser close'),
        name: closeName,
        description: 'Close the browser and free its process and profile. '
            'The browser reopens automatically on the next browser_ tool '
            'call, so closing is only housekeeping.',
        inputSchema: const {'type': 'object', 'properties': {}},
      );

  /// All five-plus-one schemas, in the order the model sees them.
  static List<ToolSchema> all() => [
        navigate(),
        snapshot(),
        actSchema(),
        screenshot(),
        flowSchema(),
        closeSchema(),
      ];
}
