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
///
/// Pages can move themselves (link clicks, JS/HTTP redirects) past the
/// allowlist: after every load event the final URL is re-checked against
/// [DomainPolicy] through the same `authorize` callback, and a refusal
/// blocks every further browser_ tool call in the session until an
/// approved (or allowlisted) navigation clears it.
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
    required this.host,
    required this.target,
    required this.reason,
  });

  /// `'navigation'` for a non-allowlisted domain, `'sensitive-input'` for
  /// typing into a credential or payment field.
  final String kind;

  /// The URL host the permission is about (empty when no page is open).
  /// The approval identity binds to it, so remembering one host never
  /// answers for another.
  final String host;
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
    DomainPolicy? domainPolicy,
    BrowserPresenceProbe? presence,
    this.headless = true,
    this.binaryPath,
    bool Function()? headlessFrom,
    String? Function()? binaryPathFrom,
    DomainPolicy Function()? policyFrom,
  })  : _launcher = launcher,
        _authorize = authorize,
        _policy = domainPolicy ?? DomainPolicy.fromSetting(''),
        _presence = presence ?? (() => true),
        _headlessFrom = headlessFrom,
        _binaryPathFrom = binaryPathFrom,
        _policyFrom = policyFrom {
    assert(
        domainPolicy != null || policyFrom != null,
        'give the plugin a allowlist: a fixed [domainPolicy] or a fresh '
        'read via [policyFrom]');
  }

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

  /// Fresh reads for `ApplyAt.nextRequest` settings: the allowlist,
  /// headless flag and binary path are re-read on every turn instead of
  /// being frozen at plugin creation.
  final bool Function()? _headlessFrom;
  final String? Function()? _binaryPathFrom;
  final DomainPolicy Function()? _policyFrom;

  bool get _headlessNow => _headlessFrom?.call() ?? headless;
  String? get _binaryPathNow => _binaryPathFrom?.call() ?? binaryPath;
  DomainPolicy get _policyNow => _policyFrom?.call() ?? _policy;

  BrowserController? _controller;
  LaunchedBrowser? _browser;
  Future<BrowserController>? _opening;
  var _available = false;
  String? _lastScreenshotSignature;

  /// Hosts a human explicitly approved this session — the post-navigation
  /// check must not re-ask for a page the user already waved through.
  final _approvedHosts = <String>{};

  /// Set when the page navigated off-allowlist and the human refused:
  /// every browser_ tool except browser_close then errors until an
  /// approved navigation clears it.
  String? _blockReason;
  String? _lastViolationUrl;

  /// Implicit open-on-first-use: one open at a time, shared by every
  /// concurrent call in the turn; a second call awaits the first open. A
  /// closed connection (the page crashed, the browser was killed) is
  /// dropped here so the next call relaunches instead of failing forever.
  Future<BrowserController> _browserController() {
    final controller = _controller;
    if (controller != null) {
      if (!controller.isClosed) return Future.value(controller);
      _discardBrowser();
    }
    final opening = _opening;
    if (opening != null) return opening;
    final started = _open();
    _opening = started;
    // A failed open must clear the wedge: without this, every later call
    // re-awaits the same failed future forever.
    unawaited(started.then(
      (_) {},
      onError: (Object _) {
        if (identical(_opening, started)) _opening = null;
      },
    ));
    return started.then((controller) {
      _controller = controller;
      if (identical(_opening, started)) _opening = null;
      return controller;
    });
  }

  Future<BrowserController> _open() async {
    final browser = await _launcher(BrowserLaunchOptions(
        headless: _headlessNow, binaryPath: _binaryPathNow));
    _browser = browser;
    try {
      final controller = await BrowserController.open(browser);
      controller.onNavigation = _onPageNavigation;
      return controller;
    } on Object {
      // The browser launched but never became drivable: shut it down now
      // instead of leaking the process until session close.
      if (identical(_browser, browser)) _browser = null;
      unawaited(browser.shutdown().catchError((Object _) {}));
      rethrow;
    }
  }

  /// Drops the current controller/browser. Used on a dead connection; the
  /// process the launcher owns is shut down, not killed blindly.
  void _discardBrowser() {
    final controller = _controller;
    _controller = null;
    final browser = _browser;
    _browser = null;
    _lastScreenshotSignature = null;
    if (controller != null) {
      unawaited(controller.close().catchError((Object _) {}));
    }
    if (browser != null) {
      unawaited(browser.shutdown().catchError((Object _) {}));
    }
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

  // --- policy --------------------------------------------------------------

  /// The post-navigation check: after the page lands somewhere on its own,
  /// allowlisted (or human-approved) hosts pass; anything else asks once
  /// per URL, and a refusal blocks the session's browser tools.
  /// about:blank — the browser's start page — is benign and never asks;
  /// any non-http/https scheme (file://, blob:, chrome://…) is outside
  /// what the allowlist can ever cover, so it blocks without asking.
  Future<void> _onPageNavigation(String url) async {
    final parsed = Uri.tryParse(url);
    final scheme = parsed?.scheme ?? '';
    if (scheme != 'http' && scheme != 'https') {
      if (scheme == 'about') {
        // Chrome opens on about:blank; the first snapshot (and any
        // early load event) would otherwise prompt for the empty host.
        return;
      }
      _lastViolationUrl = url;
      _blockReason = 'the page navigated itself to $url, which is outside '
          'the http/https schemes the browser tools may visit';
      return;
    }
    final host = parsed?.host ?? '';
    if (_policyNow.allowlisted(host) || _approvedHosts.contains(host)) {
      _blockReason = null;
      return;
    }
    if (_blockReason != null && _lastViolationUrl == url) return;
    _lastViolationUrl = url;
    final granted = await _authorize(BrowserPermission(
      kind: 'navigation',
      host: host,
      target: url,
      reason: 'The page navigated itself to $host, which is not on the '
          'browser allowlist. Allow it?',
    ));
    if (granted) {
      _approvedHosts.add(host);
      _blockReason = null;
      return;
    }
    _blockReason = 'the page navigated itself to $host (not on the browser '
        'allowlist) and that was not approved';
  }

  /// Non-null when the session's browser tools are blocked by a refused
  /// off-allowlist navigation. browser_close stays available.
  ToolResult? _blockedResult(String toolName) {
    final reason = _blockReason;
    if (reason == null) return null;
    return ToolResult.error('$toolName: blocked — $reason. Navigate to an '
        'allowlisted (or approved) domain to unblock.');
  }

  // --- executor bodies (public for tests) ---------------------------------

  Future<ToolResult> navigate({Object? url, Object? action}) async {
    final move = action is String && action.isNotEmpty ? action : 'navigate';
    if (const {'navigate', 'back', 'forward'}.contains(move) == false) {
      return ToolResult.error(
          '${BrowserTools.navigateName}: unknown action "$move"');
    }
    final target = url is String ? url.trim() : '';
    if (move == 'navigate') {
      final invalid = _invalidNavigateUrl(target);
      if (invalid != null) {
        return ToolResult.error('${BrowserTools.navigateName}: $invalid');
      }
    }
    // Deliberately NOT gated by _blockReason: an approved navigation is
    // the way out of a blocked session.
    if (move == 'navigate') {
      final host = Uri.tryParse(target)?.host ?? '';
      if (!_policyNow.allowlisted(host)) {
        final granted = await _authorize(BrowserPermission(
          kind: 'navigation',
          host: host,
          target: target,
          reason: 'Open $host in the browser? '
              '($host is not on the browser allowlist)',
        ));
        if (!granted) {
          return ToolResult.error('${BrowserTools.navigateName}: navigation to '
              '$host was not approved');
        }
        _approvedHosts.add(host);
        _blockReason = null;
      }
    }
    return _runNavigation(target, move);
  }

  /// The navigate execution half, without the policy check — browser_flow
  /// has already asked for its navigate steps and must not ask twice.
  Future<ToolResult> _runNavigation(String target, String move) async {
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

  /// Scheme/host validation for a navigate target; null when acceptable.
  /// `http:///foo` parses fine but has no host, and a URL without one can
  /// only be a relative junk request.
  String? _invalidNavigateUrl(String target) {
    if (target.isEmpty) {
      return 'needs a non-empty "url"';
    }
    final parsed = Uri.tryParse(target);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https')) {
      return 'only http/https URLs are supported, got "$target"';
    }
    if (parsed.host.isEmpty) {
      return 'the URL has no host, got "$target"';
    }
    return null;
  }

  Future<ToolResult> snapshot() async {
    final blocked = _blockedResult(BrowserTools.snapshotName);
    if (blocked != null) return blocked;
    try {
      final controller = await _browserController();
      final snap = await controller.snapshot();
      // The sync inside snapshot() may just have refused a fresh
      // off-allowlist load: no page evidence leaves after that.
      final settled = _blockedResult(BrowserTools.snapshotName);
      if (settled != null) return settled;
      return ToolResult(snap.text.isEmpty ? '(empty page)' : snap.text);
    } catch (e) {
      return ToolResult.error('${BrowserTools.snapshotName}: $e');
    }
  }

  Future<ToolResult> act({Object? ref, Object? action, Object? value}) async {
    final where = ref is String && ref.isNotEmpty ? ref : '';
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
    final blocked = _blockedResult(BrowserTools.actName);
    if (blocked != null) return blocked;
    try {
      final controller = await _browserController();
      final text = value is String ? value : '${value ?? ''}';
      if (what == 'type' || (what == 'select' && text.isNotEmpty)) {
        // From the cached snapshot — the refs the model has seen — never
        // a fresh tree fetch (which would renumber refs mid-call).
        final entry = _cachedEntry(controller, where);
        if (entry != null && await _sensitiveEntry(controller, entry)) {
          final host = Uri.tryParse(controller.location.url)?.host ?? '';
          final granted = await _authorize(BrowserPermission(
            kind: 'sensitive-input',
            host: host,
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

  OutlineEntry? _cachedEntry(BrowserController controller, String ref) {
    for (final entry in controller.lastSnapshot?.entries ?? const []) {
      if (entry.ref == ref) return entry;
    }
    return null;
  }

  /// The accessibility data usually decides sensitivity; when it cannot
  /// (an unlabeled field), the DOM attributes backstop reads `type` and
  /// `autocomplete` through the DOM agent — no JavaScript evaluation.
  Future<bool> _sensitiveEntry(
      BrowserController controller, OutlineEntry entry) async {
    if (entry.sensitive) return true;
    if (!isInputishRole(entry.role)) return false;
    try {
      final attributes = await controller.domAttributes(entry.backendNodeId);
      final type = attributes['type'] ?? '';
      final autocomplete = attributes['autocomplete'] ?? '';
      if (type.toLowerCase() == 'password') return true;
      return autocomplete.isNotEmpty && looksSensitive(autocomplete);
    } on Object catch (_) {
      return false; // no attributes reachable: a11y answer stands
    }
  }

  Future<ToolResult> screenshot({Object? force}) async {
    final blocked = _blockedResult(BrowserTools.screenshotName);
    if (blocked != null) return blocked;
    try {
      final controller = await _browserController();
      if (!await controller.checkLocation()) {
        return ToolResult.error('Could not verify the current page.');
      }
      final denied = _blockedResult(BrowserTools.screenshotName);
      if (denied != null) return denied;
      final location = controller.location;
      final version = controller.pageVersion;
      // URL alone lies after same-URL interactions; the content version
      // moves on every load and every act.
      final signature = '${location.url}#${controller.pageVersion}';
      final wantsForce = force == true || force == 'true';
      if (!wantsForce && _lastScreenshotSignature == signature) {
        return ToolResult('The page (${location.url}) is unchanged since the '
            'last screenshot; pass force: true to retake it.');
      }
      final data = await controller.screenshot();
      if (!await controller.checkLocation() ||
          controller.pageVersion != version ||
          controller.location.url != location.url ||
          !identical(_controller, controller) ||
          _blockReason != null) {
        return ToolResult.error('Page changed during screenshot. Capture discarded.');
      }
      _lastScreenshotSignature = signature;
      return ToolResult(
        'Screenshot of ${location.url} (${data.length} bytes, base64).',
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
    final blocked = _blockedResult(BrowserTools.flowName);
    if (blocked != null) return blocked;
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
      if (const {
        'navigate',
        'click',
        'type',
        'select',
        'press',
        'scroll',
      }.contains(kind)) {
        parsed.add((kind: kind, input: map));
        continue;
      }
      return ToolResult.error('${BrowserTools.flowName}: unsupported step '
          'action "$kind" — use navigate or an act action');
    }

    // Preflight navigates ONLY: one approval covers the flow's navigation
    // domains. Per-step checks (a ref's sensitivity, and whether an
    // earlier step navigated somewhere) happen at execution time — refs
    // resolved against the preflight snapshot can be stale by the time
    // their step runs.
    for (final (kind: kind, input: step) in parsed) {
      if (kind != 'navigate') continue;
      final url = step['url'];
      final invalid = url is String ? _invalidNavigateUrl(url.trim()) : null;
      if (url is! String || invalid != null) {
        return ToolResult.error('${BrowserTools.flowName}: a navigate step '
            'needs an http/https "url" with a host'
            '${invalid == null ? '' : ' ($invalid)'}');
      }
      final target = url.trim();
      final host = Uri.tryParse(target)?.host ?? '';
      if (!_policyNow.allowlisted(host)) {
        final granted = await _authorize(BrowserPermission(
          kind: 'navigation',
          host: host,
          target: target,
          reason: 'The flow opens $host (not on the browser allowlist)?',
        ));
        if (!granted) {
          return ToolResult.error('${BrowserTools.flowName}: navigation to '
              '$host was not approved');
        }
        _approvedHosts.add(host);
      }
    }

    final log = <String>[];
    try {
      for (final (kind: kind, input: step) in parsed) {
        if (kind == 'navigate') {
          final url = step['url'];
          final target = url is String ? url.trim() : '';
          final result = await _runNavigation(target, 'navigate');
          if (result.isError) return result;
          log.add('navigated to $target');
        } else {
          final result = await act(
            ref: step['ref'],
            action: kind,
            value: step['value'],
          );
          if (result.isError) return result;
          log.add('$kind ${step['ref'] ?? ''}'.trim());
        }
      }
      final controller = await _browserController();
      final snap = await controller.snapshot();
      // The final snapshot's sync may just have refused a navigation an
      // act step caused: no page evidence leaves after that.
      final blocked = _blockedResult(BrowserTools.flowName);
      if (blocked != null) return blocked;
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
    // Closing destroys the offending page: a fresh relaunch starts clean
    // instead of inheriting the refusal.
    _blockReason = null;
    _lastViolationUrl = null;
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
