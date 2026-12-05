/// The browser plugin, headless: outline refs, truncation, domain gating,
/// sensitive-field approval, flow execution, and the CDP call surface —
/// all against a fake DevTools server. No real Chrome, no network.
library;

import 'dart:convert';

import 'package:test/test.dart';
import 'package:tina_browser/tina_browser.dart';
import 'package:tina_engine_2/tina_engine_2.dart';

import 'fake_devtools.dart';

/// One accessibility node as the real `Accessibility.getFullAXTree` emits
/// it: string nodeIds, integer backendNodeIds, role/name value wrappers.
Map<String, Object?> axNode(
  int nodeId, {
  required int backendNodeId,
  required String role,
  String name = '',
  List<String> childIds = const [],
  bool ignored = false,
  bool focused = false,
  List<Map<String, Object?>> properties = const [],
}) =>
    {
      'nodeId': '$nodeId',
      'backendNodeId': backendNodeId,
      'role': {'type': 'role', 'value': role},
      if (name.isNotEmpty) 'name': {'type': 'computedString', 'value': name},
      'ignored': ignored,
      'focused': focused,
      'childIds': childIds,
      if (properties.isNotEmpty)
        'properties': [
          for (final p in properties)
            {
              'name': p['name'],
              'value': {'type': 'boolean', 'value': p['value']},
            },
        ],
    };

/// A rooted page tree: Root → container → the given children.
Map<String, Object?> tree(List<Map<String, Object?>> children) {
  final root = axNode(1, backendNodeId: 1001, role: 'Root', childIds: [
    for (final _ in children) '',
  ]);
  // Root's childIds need the real string ids, which axNode derives from
  // nodeId; build them explicitly.
  var next = 2;
  final childIds = <String>[];
  for (final child in children) {
    final id = '${child['nodeId'] ?? next++}';
    childIds.add(id);
  }
  return {
    'nodes': [
      {...root, 'childIds': childIds},
      for (var i = 0; i < children.length; i++)
        {...children[i], 'nodeId': childIds[i]},
    ],
  };
}

/// Wires the CDP methods every test's page needs: the title document, the
/// navigation history, load-event emission on navigate, and an optional
/// accessibility tree.
void fakePage(
  FakeDevTools fake, {
  Map<String, Object?> Function()? tree,
}) {
  final original = fake.handler;
  fake.handler = (method, params) async {
    if (method == 'Page.navigate') {
      fake.emit('Page.loadEventFired');
      return {};
    }
    if (method == 'Page.getNavigationHistory') {
      return {
        'currentIndex': 0,
        'entries': [
          {'id': 1, 'url': 'https://example.com/login'},
        ],
      };
    }
    if (method == 'DOM.getDocument') {
      return {
        'root': {
          'children': [
            {
              'nodeName': 'TITLE',
              'children': [
                {'nodeName': '#text', 'nodeValue': 'Login'},
              ],
            },
          ],
        },
      };
    }
    if (method == 'Accessibility.getFullAXTree') {
      final built = tree?.call();
      if (built != null) return built;
    }
    return original?.call(method, params) ?? {};
  };
}

Future<BrowserPlugin> pluginOn(
  FakeDevTools fake, {
  String allowedDomains = 'example.com',
  Future<bool> Function(BrowserPermission request)? authorize,
  bool presence = true,
}) async {
  return BrowserPlugin(
    launcher: fakeLauncher(fake),
    authorize: authorize ?? (_) async => true,
    domainPolicy: DomainPolicy.fromSetting(allowedDomains),
    presence: () => presence,
  );
}

void main() {
  group('outline refs', () {
    test('formats interactive nodes with stable refs across resnapshots',
        () async {
      final fake = FakeDevTools();
      fakePage(fake,
          tree: () => tree([
                axNode(2, backendNodeId: 2002, role: 'button', name: 'Sign in'),
                axNode(3, backendNodeId: 2003, role: 'textbox', name: 'Email'),
              ]));
      final plugin = await pluginOn(fake);
      final first = await plugin.snapshot();
      expect(first.content, contains('[b1] button "Sign in"'));
      expect(first.content, contains('[b2] textbox "Email"'));
      expect(first.content, contains('title: Login'));
      expect(first.content, contains('https://example.com/login'));

      final second = await plugin.snapshot();
      expect(second.content, first.content);
    });

    test('prunes refs of vanished nodes and reuses surviving ones', () async {
      var gone = false;
      final fake = FakeDevTools(handler: (method, params) async {
        if (method == 'Accessibility.getFullAXTree') {
          return gone
              ? tree([
                  axNode(3,
                      backendNodeId: 2003, role: 'button', name: 'Remaining'),
                ])
              : tree([
                  axNode(2,
                      backendNodeId: 2002, role: 'button', name: 'Vanishing'),
                  axNode(3,
                      backendNodeId: 2003, role: 'button', name: 'Remaining'),
                ]);
        }
        return {};
      });
      final controller = await BrowserController.open(
          await fakeLauncher(fake)(const BrowserLaunchOptions(headless: true)));
      final first = await controller.snapshot();
      expect(first.text, contains('[b1] button "Vanishing"'));
      expect(first.text, contains('[b2] button "Remaining"'));
      expect(controller.refs.backendFor('b1'), 2002);

      gone = true;
      final second = await controller.snapshot();
      expect(second.text, isNot(contains('Vanishing')));
      expect(second.text, contains('[b2] button "Remaining"'));
      expect(controller.refs.backendFor('b1'), isNull);
      expect(controller.refs.backendFor('b2'), 2003);
    });

    test('the byte cap truncates with a marker', () {
      final refs = RefMap();
      final snap = buildOutline(
        tree([
          axNode(2, backendNodeId: 2002, role: 'button', name: 'button' * 200),
          axNode(3, backendNodeId: 2003, role: 'button', name: 'tiny'),
        ]),
        refs: refs,
        byteCap: 128,
      );
      expect(snap.text, contains('[truncated'));
      expect(snap.text.length, lessThan(400));
      expect(snap.text.contains('tiny'), isFalse);
    });
  });

  group('domain policy', () {
    test('parses the setting into patterns', () {
      final policy = DomainPolicy.fromSetting('example.com, *.corp.net');
      expect(policy.allowlisted('example.com'), isTrue);
      expect(policy.allowlisted('docs.example.com'), isTrue);
      expect(policy.allowlisted('notaexample.com'), isFalse);
      expect(policy.allowlisted('corp.net'), isFalse);
      expect(policy.allowlisted('wiki.corp.net'), isTrue);
      expect(policy.allowlisted('other.org'), isFalse);
    });

    test('allowlisted host runs without asking', () async {
      final fake = FakeDevTools();
      fakePage(fake);
      final asked = <String>[];
      final plugin = await pluginOn(fake, authorize: (request) async {
        asked.add(request.target);
        return true;
      });
      final result = await plugin.navigate(url: 'https://example.com/');
      expect(result.isError, isFalse);
      expect(asked, isEmpty);
      expect(fake.called('Page.navigate'), isTrue);
    });

    test('unknown host prompts; refusal is an error result', () async {
      final fake = FakeDevTools();
      fakePage(fake);
      final asked = <BrowserPermission>[];
      final plugin = await pluginOn(fake, allowedDomains: 'example.com',
          authorize: (request) async {
        asked.add(request);
        return false;
      });
      final result = await plugin.navigate(url: 'https://stranger.org/x');
      expect(result.isError, isTrue);
      expect(result.content, contains('not approved'));
      expect(asked, hasLength(1));
      expect(asked.single.kind, 'navigation');
      expect(fake.called('Page.navigate'), isFalse);

      final allowed = await pluginOn(fake, allowedDomains: 'example.com',
          authorize: (request) async {
        asked.add(request);
        return true;
      });
      fakePage(fake);
      final ok = await allowed.navigate(url: 'https://stranger.org/x');
      expect(ok.isError, isFalse);
      expect(asked, hasLength(2));
    });

    test('non-http schemes are rejected without asking', () async {
      final fake = FakeDevTools();
      final plugin = await pluginOn(fake);
      final result = await plugin.navigate(url: 'file:///etc/passwd');
      expect(result.isError, isTrue);
      expect(result.content, contains('http/https'));
      expect(fake.called('Page.navigate'), isFalse);
    });
  });

  group('sensitive fields', () {
    test('detects credential and payment fields by role and name', () {
      expect(
        isSensitiveNode(
          axNode(2, backendNodeId: 2, role: 'textbox', name: 'Password'),
          'textbox',
          'Password',
        ),
        isTrue,
      );
      expect(
        isSensitiveNode(
          axNode(3, backendNodeId: 3, role: 'textbox', name: 'Card number'),
          'textbox',
          'Card number',
        ),
        isTrue,
      );
      expect(
        isSensitiveNode(
          axNode(4, backendNodeId: 4, role: 'textbox', name: 'Your comment'),
          'textbox',
          'Your comment',
        ),
        isFalse,
      );
      expect(
        isSensitiveNode(
          axNode(5, backendNodeId: 5, role: 'button', name: 'Password'),
          'button',
          'Password',
        ),
        isFalse,
      );
    });

    test('typing into a password field asks first', () async {
      final fake = FakeDevTools(handler: (method, params) async {
        if (method == 'Accessibility.getFullAXTree') {
          return tree([
            axNode(2, backendNodeId: 2002, role: 'textbox', name: 'Password'),
          ]);
        }
        if (method == 'DOM.getBoxModel') {
          return {
            'content': [0, 0, 10, 0, 10, 10, 0, 10],
          };
        }
        return {};
      });
      final asked = <BrowserPermission>[];
      final plugin = await pluginOn(fake, allowedDomains: 'example.com',
          authorize: (request) async {
        asked.add(request);
        return true;
      });
      await plugin.snapshot();
      final result =
          await plugin.act(ref: 'b1', action: 'type', value: 'hunter2');
      expect(result.isError, isFalse);
      expect(asked, hasLength(1));
      expect(asked.single.kind, 'sensitive-input');
      expect(fake.lastCall('Input.insertText'), isNotNull);

      final refusing = await pluginOn(fake,
          allowedDomains: 'example.com', authorize: (request) async => false);
      fakePage(fake);
      await refusing.snapshot();
      final denied = await refusing.act(ref: 'b1', action: 'type', value: 'x');
      expect(denied.isError, isTrue);
      expect(denied.content, contains('not approved'));
    });
  });

  group('browser_act', () {
    test('dispatches clicks, keys, and wheel at element coordinates', () async {
      final fake = FakeDevTools(handler: (method, params) async {
        if (method == 'Accessibility.getFullAXTree') {
          return tree([
            axNode(2, backendNodeId: 2002, role: 'button', name: 'Go'),
          ]);
        }
        if (method == 'DOM.getBoxModel') {
          return {
            'content': [10, 10, 30, 10, 30, 30, 10, 30],
          };
        }
        return {};
      });
      final plugin = await pluginOn(fake);
      await plugin.snapshot();

      final click = await plugin.act(ref: 'b1', action: 'click');
      expect(click.isError, isFalse);
      final press = fake.lastCall('Input.dispatchMouseEvent');
      expect(press?.params['x'], 20);
      expect(press?.params['y'], 20);

      final key = await plugin.act(ref: 'b1', action: 'press', value: 'Enter');
      expect(key.isError, isFalse);
      final keyCall = fake.lastCall('Input.dispatchKeyEvent');
      expect(keyCall?.params['key'], 'Enter');
      expect(keyCall?.params['windowsVirtualKeyCode'], 13);

      final scroll =
          await plugin.act(ref: 'b1', action: 'scroll', value: '250');
      expect(scroll.isError, isFalse);
      final wheel = fake.lastCall('Input.dispatchMouseEvent');
      expect(wheel?.params['type'], 'mouseWheel');
      expect(wheel?.params['deltaY'], 250);
    });

    test('stale refs fail loudly instead of clicking nothing', () async {
      final fake = FakeDevTools();
      final plugin = await pluginOn(fake);
      final result = await plugin.act(ref: 'b99', action: 'click');
      expect(result.isError, isTrue);
      expect(result.content, contains('unknown ref b99'));
    });
  });

  group('browser_flow', () {
    test('runs steps in order and returns the final snapshot', () async {
      final fake = FakeDevTools(handler: (method, params) async {
        if (method == 'Accessibility.getFullAXTree') {
          return tree([
            axNode(2, backendNodeId: 2002, role: 'button', name: 'Go'),
          ]);
        }
        if (method == 'DOM.getBoxModel') {
          return {
            'content': [0, 0, 10, 0, 10, 10, 0, 10],
          };
        }
        return {};
      });
      fakePage(fake);
      final plugin = await pluginOn(fake,
          allowedDomains: 'example.com', authorize: (_) async => false);
      // The model has seen a snapshot, so b1 resolves through the page's
      // ref map even after the flow navigates (the backend node persists).
      await plugin.snapshot();
      final result = await plugin.flow(actions: [
        {'action': 'navigate', 'url': 'https://example.com/form'},
        {'action': 'click', 'ref': 'b1'},
      ]);
      expect(result.isError, isFalse, reason: result.content);
      expect(result.content, contains('navigated to https://example.com/form'));
      expect(result.content, contains('click b1'));
      expect(fake.lastCall('Page.navigate')?.params['url'],
          'https://example.com/form');
    });

    test('caps the step list before running anything', () async {
      final fake = FakeDevTools();
      final plugin = await pluginOn(fake);
      final result = await plugin.flow(actions: [
        for (var i = 0; i < BrowserTools.maxFlowSteps + 1; i++)
          {'action': 'navigate', 'url': 'https://example.com/$i'},
      ]);
      expect(result.isError, isTrue);
      expect(result.content, contains('step cap'));
      expect(fake.called('Page.navigate'), isFalse);
    });

    test('asks once for an un-allowlisted domain in the flow', () async {
      final fake = FakeDevTools();
      final asked = <BrowserPermission>[];
      final plugin = await pluginOn(fake, allowedDomains: 'example.com',
          authorize: (request) async {
        asked.add(request);
        return false;
      });
      final result = await plugin.flow(actions: [
        {'action': 'navigate', 'url': 'https://example.com/'},
        {'action': 'navigate', 'url': 'https://private.org/deep'},
      ]);
      expect(result.isError, isTrue);
      expect(asked, hasLength(1));
      expect(asked.single.target, 'https://private.org/deep');
    });
  });

  group('screenshot', () {
    test('returns the PNG as an image block, once per page state', () async {
      final fake = FakeDevTools(handler: (method, params) async {
        if (method == 'Page.captureScreenshot') {
          return {'data': base64.encode(utf8.encode('png-bytes'))};
        }
        return {};
      });
      final plugin = await pluginOn(fake);
      final first = await plugin.screenshot();
      expect(first.isError, isFalse);
      expect(first.images, hasLength(1));
      expect(first.images.single.mimeType, 'image/png');

      final second = await plugin.screenshot();
      expect(second.isError, isFalse);
      expect(second.images, isEmpty);
      expect(second.content, contains('unchanged'));

      final forced = await plugin.screenshot(force: true);
      expect(forced.images, hasLength(1));
    });
  });

  group('availability', () {
    test('publishes no tools when no browser binary is present', () async {
      final fake = FakeDevTools();
      final plugin = await pluginOn(fake, presence: false);
      plugin.prepareTurn(emptyTurnContext());
      expect(plugin.tools, isEmpty);

      final present = await pluginOn(fake);
      present.prepareTurn(emptyTurnContext());
      expect(present.tools, hasLength(BrowserTools.all().length));
    });

    test('implicit open happens on first use and close frees it', () async {
      final fake = FakeDevTools();
      var launches = 0;
      final plugin = BrowserPlugin(
        launcher: (options) async {
          launches++;
          return await fakeLauncher(fake)(options);
        },
        authorize: (_) async => true,
        domainPolicy: DomainPolicy.fromSetting('*'),
        presence: () => true,
      );
      fakePage(fake);
      final first = await plugin.navigate(url: 'https://example.com/');
      final second = await plugin.navigate(url: 'https://example.com/two');
      expect(first.isError, isFalse);
      expect(second.isError, isFalse);
      expect(launches, 1);

      final closed = await plugin.closeBrowser();
      expect(closed.isError, isFalse);
      plugin.closeSession();
      expect(launches, 1);
    });
  });
}

/// `prepareTurn` takes a [TurnContext]; the plugin only ignores it. The
/// engine's context cannot be built outside a loop, so tests pass this
/// stand-in through the dynamic call site.
/// A real [TurnContext] with nothing in it: the plugin's `prepareTurn`
/// ignores the context entirely, so the availability test just needs an
/// instance to pass through.
TurnContext emptyTurnContext() => TurnContext(
      CancelToken(),
      input: const Input('test', id: 'test'),
      messages: [],
      promptSections: [],
      pinnedTools: [],
    );
