/// The plugin: browser automation tools over an injected launcher and an
/// injected approval callback.
///
/// Availability is probed in `prepareTurn` — when no browser binary is
/// found the plugin advertises no tools that turn instead of schemas that
/// can only fail. The permission story is two callbacks away from this
/// package: the allowlist decision ([DomainPolicy]) and the session's
/// approval flow (the `authorize` callback), both wired by the catalog.
/// The browser reopens implicitly on the first tool call after a close;
/// there is no browser_open tool.
library;

import 'dart:async';

import 'package:tina_engine_2/tina_engine_2.dart';

import 'a11y_outline.dart';
import 'browser_controller.dart';
import 'browser_tools.dart';
import 'cdp_transport.dart';
import 'domain_policy.dart';

/// One permission the session is asked about before work runs.
final class BrowserPermission {
  const BrowserPermission({
    required this.kind,
    required this.target,
    required this.reason,
  });

  /// `'navigation'` for a non-allowlisted domain, `'sensitive-input'` for
  /// typing into a credential or payment field.
  final String kind;
  final String target;
  final String reason;
}

/// Asked per permission event; a false refusal becomes the tool call's
/// error result.
typedef BrowserAuthorizer = Future<bool> Function(BrowserPermission request);

/// Whether a browser binary is present at all. Injectable for tests.
typedef BrowserPresenceProbe = bool Function();

final class BrowserPlugin extends AgentPlugin {
  BrowserPlugin({
    this.id = 'tina/browser',
    this.order = 13,
    required ChromeLauncher launcher,
    required BrowserAuthorizer authorize,
    required DomainPolicy domainPolicy,
    BrowserPresenceProbe? presence,
    this.headless = true,
    this.binaryPath,
  })  : _launcher = launcher,
        _authorize = authorize,
        _policy = domainPolicy,
        _presence = presence ?? (() => true);

  @override
  final String id;

  /// Right after web search (12); a tool carrier.
  @override
  final int order;

  final ChromeLauncher _launcher;
  final BrowserAuthorizer _authorize;
  final DomainPolicy _policy;
  final BrowserPresenceProbe _presence;
  final bool headless;
  final String? binaryPath;

  BrowserController? _controller;
  LaunchedBrowser? _browser;
  Future<BrowserController>? _opening;
  var _available = false;
  String? _lastScreenshotSignature;

  /// Implicit open-on-first-use: one open at a time, shared by every
  /// concurrent call in the turn; a second call awaits the first open.
  Future<BrowserController> _browserController() {
    final controller = _controller;
    if (controller != null) return Future.value(controller);
    final opening = _opening;
    if (opening != null) return opening;
    final started = _open();
    _opening = started;
    return started.then((controller) {
      _controller = controller;
      _opening = null;
      return controller;
    });
  }

  Future<BrowserController> _open() async {
    final browser = await _launcher(
        BrowserLaunchOptions(headless: headless, binaryPath: binaryPath));
    _browser = browser;
    return BrowserController.open(browser);
  }

  @override
  Future<void> prepareTurn(TurnContext context) async {
    _available = _presence();
    if (!_available) {
      // Publishes unavailable this turn: the tools list comes up empty.
      await _closeBrowser();
    }
  }

  @override
  List<ToolSchema> get tools => _available ? BrowserTools.all() : const [];

  // --- executor bodies (public for tests) ---------------------------------

  Future<ToolResult> navigate({Object? url, Object? action}) async {
    final move = action is String && action.isNotEmpty ? action : 'navigate';
    if (const {'navigate', 'back', 'forward'}.contains(move) == false) {
      return ToolResult.error(
          '${BrowserTools.navigateName}: unknown action "$move"');
    }
    final target = url is String ? url.trim() : '';
    if (move == 'navigate') {
      if (target.isEmpty) {
        return ToolResult.error(
            '${BrowserTools.navigateName}: needs a non-empty "url"');
      }
      final parsed = Uri.tryParse(target);
      if (parsed == null ||
          (parsed.scheme != 'http' && parsed.scheme != 'https')) {
        return ToolResult.error('${BrowserTools.navigateName}: only http/https '
            'URLs are supported, got "$url"');
      }
      final host = parsed.host;
      if (!_policy.allowlisted(host)) {
        final granted = await _authorize(BrowserPermission(
          kind: 'navigation',
          target: target,
          reason: 'Open $host in the browser? '
              '($host is not on the browser allowlist)',
        ));
        if (!granted) {
          return ToolResult.error('${BrowserTools.navigateName}: navigation to '
              '$host was not approved');
        }
      }
    }
    try {
      final controller = await _browserController();
      if (move == 'navigate') {
        await controller.navigate(target);
      } else {
        await controller.history(move);
      }
      final location = controller.location;
      return ToolResult('title: ${location.title}\nurl: ${location.url}');
    } catch (e) {
      return ToolResult.error('${BrowserTools.navigateName}: $e');
    }
  }

  Future<ToolResult> snapshot() async {
    try {
      final controller = await _browserController();
      final snap = await controller.snapshot();
      return ToolResult(snap.text.isEmpty ? '(empty page)' : snap.text);
    } catch (e) {
      return ToolResult.error('${BrowserTools.snapshotName}: $e');
    }
  }

  Future<ToolResult> act({
    Object? ref,
    Object? target,
    Object? action,
    Object? value,
  }) async {
    final where = ref is String && ref.isNotEmpty
        ? ref
        : target is String
            ? target
            : '';
    final what = action is String ? action : '';
    if (where.isEmpty) {
      return ToolResult.error(
          '${BrowserTools.actName}: needs a "ref" from the last '
          'browser_snapshot');
    }
    if (!const {'click', 'type', 'select', 'press', 'scroll'}.contains(what)) {
      return ToolResult.error('${BrowserTools.actName}: unknown action '
          '"$what" — use click, type, select, press or scroll');
    }
    try {
      final controller = await _browserController();
      final text = value is String ? value : '${value ?? ''}';
      if (what == 'type' || (what == 'select' && text.isNotEmpty)) {
        final entry = await _findEntry(controller, where);
        if (entry != null && entry.sensitive) {
          final granted = await _authorize(BrowserPermission(
            kind: 'sensitive-input',
            target: '${entry.role} "${entry.name}"',
            reason: 'Type into "${entry.name}"? This looks like a '
                'password or payment field.',
          ));
          if (!granted) {
            return ToolResult.error('${BrowserTools.actName}: typing into '
                '"${entry.name}" was not approved');
          }
        }
      }
      final outcome =
          await controller.act(ref: where, action: what, value: text);
      return ToolResult(outcome);
    } catch (e) {
      return ToolResult.error('${BrowserTools.actName}: $e');
    }
  }

  Future<OutlineEntry?> _findEntry(
      BrowserController controller, String ref) async {
    for (final entry in (await controller.snapshot()).entries) {
      if (entry.ref == ref) return entry;
    }
    return null;
  }

  Future<ToolResult> screenshot({Object? force}) async {
    try {
      final controller = await _browserController();
      final location = controller.location;
      final signature = '${location.url}';
      final wantsForce = force == true || force == 'true';
      if (!wantsForce && _lastScreenshotSignature == signature) {
        return ToolResult('The page ($signature) is unchanged since the '
            'last screenshot; pass force: true to retake it.');
      }
      final data = await controller.screenshot();
      _lastScreenshotSignature = signature;
      return ToolResult(
        'Screenshot of $signature (${data.length} bytes, base64).',
        images: [ImageBlock(data: data, mimeType: 'image/png')],
      );
    } catch (e) {
      return ToolResult.error('${BrowserTools.screenshotName}: $e');
    }
  }

  Future<ToolResult> flow({Object? actions}) async {
    final steps = actions is List ? actions : null;
    if (steps == null || steps.isEmpty) {
      return ToolResult.error(
          '${BrowserTools.flowName}: needs a non-empty "actions" list');
    }
    if (steps.length > BrowserTools.maxFlowSteps) {
      return ToolResult.error('${BrowserTools.flowName}: ${steps.length} steps '
          'exceeds the ${BrowserTools.maxFlowSteps}-step cap');
    }
    final parsed = <({String kind, Map<String, Object?> input})>[];
    for (final step in steps) {
      final map = step is Map<String, Object?> ? step : null;
      if (map == null) {
        return ToolResult.error('${BrowserTools.flowName}: steps must be '
            'objects, got: $step');
      }
      final kind = switch (map['action']) {
        final String s => s,
        _ => '',
      };
      if (kind == 'navigate') {
        parsed.add((kind: kind, input: map));
        continue;
      }
      if (const {'click', 'type', 'select', 'press', 'scroll'}.contains(kind)) {
        parsed.add((kind: kind, input: map));
        continue;
      }
      return ToolResult.error('${BrowserTools.flowName}: unsupported step '
          'action "$kind" — use navigate or an act action');
    }

    // Preflight the whole flow: one approval covers its navigation
    // domains and any sensitive step, so the round-trip saving is real.
    for (final (kind: kind, input: step) in parsed) {
      if (kind == 'navigate') {
        final target = step['url'];
        if (target is! String || target.trim().isEmpty) {
          return ToolResult.error(
              '${BrowserTools.flowName}: a navigate step needs a "url"');
        }
        final host = Uri.tryParse(target.trim())?.host ?? '';
        if (!_policy.allowlisted(host)) {
          final granted = await _authorize(BrowserPermission(
            kind: 'navigation',
            target: target.trim(),
            reason: 'The flow opens $host (not on the browser allowlist)?',
          ));
          if (!granted) {
            return ToolResult.error('${BrowserTools.flowName}: navigation to '
                '$host was not approved');
          }
        }
      } else if (kind == 'type' || kind == 'select') {
        final ref = step['ref'];
        if (ref is String && ref.isNotEmpty) {
          final controller = await _browserController();
          final entry = await _findEntry(controller, ref);
          if (entry != null && entry.sensitive) {
            final granted = await _authorize(BrowserPermission(
              kind: 'sensitive-input',
              target: '${entry.role} "${entry.name}"',
              reason: 'The flow types into "${entry.name}"? This looks '
                  'like a password or payment field.',
            ));
            if (!granted) {
              return ToolResult.error('${BrowserTools.flowName}: typing into '
                  '"${entry.name}" was not approved');
            }
          }
        }
      }
    }

    final log = <String>[];
    try {
      for (final (kind: kind, input: step) in parsed) {
        if (kind == 'navigate') {
          final result = await navigate(url: step['url'], action: 'navigate');
          if (result.isError) return result;
          log.add('navigated to ${step['url']}');
        } else {
          final result = await act(
            ref: step['ref'],
            target: step['ref'],
            action: kind,
            value: step['value'],
          );
          if (result.isError) return result;
          log.add('$kind ${step['ref'] ?? ''}'.trim());
        }
      }
      final controller = await _browserController();
      final snap = await controller.snapshot();
      final sections = [
        for (final line in log) '• $line',
        if (snap.text.isNotEmpty) snap.text,
      ];
      return ToolResult(sections.join('\n'));
    } catch (e) {
      return ToolResult.error('${BrowserTools.flowName}: $e');
    }
  }

  Future<ToolResult> closeBrowser() async {
    await _closeBrowser();
    return ToolResult('Browser closed. It reopens on the next browser_ '
        'tool call.');
  }

  Future<void> _closeBrowser() async {
    final controller = _controller;
    _controller = null;
    final browser = _browser;
    _browser = null;
    _lastScreenshotSignature = null;
    _opening = null;
    try {
      await controller?.close();
    } catch (_) {}
    try {
      await browser?.shutdown();
    } catch (_) {}
  }

  @override
  void mountOn(AgentLoop loop) {
    loop.registerExecutor(BrowserTools.navigateName,
        (input) => navigate(url: input['url'], action: input['action']));
    loop.registerExecutor(BrowserTools.snapshotName, (input) => snapshot());
    loop.registerExecutor(
        BrowserTools.actName,
        (input) => act(
              ref: input['ref'],
              target: input['target'],
              action: input['action'],
              value: input['value'],
            ));
    loop.registerExecutor(BrowserTools.screenshotName,
        (input) => screenshot(force: input['force']));
    loop.registerExecutor(
        BrowserTools.flowName, (input) => flow(actions: input['actions']));
    loop.registerExecutor(BrowserTools.closeName, (input) => closeBrowser());
  }

  @override
  void closeSession() {
    _available = false;
    _closeBrowser();
  }
}
