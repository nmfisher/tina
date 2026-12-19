/// The page-level orchestration on top of [CdpConnection]: navigation with
/// load waiting, the accessibility snapshot, ref-addressed input, and
/// screenshots. No JavaScript is ever evaluated in the page — input is
/// dispatched as trusted browser events at element coordinates the DOM
/// agent reports.
library;

import 'dart:async';
import 'dart:io';

import 'a11y_outline.dart';
import 'cdp_transport.dart';
import 'json_refs.dart';

/// Keys `Input.dispatchKeyEvent` needs beyond `key` for Chromium to treat
/// them as real key presses (Enter submits forms only with its virtual
/// key code, for instance).
const _keyCodes = {
  'Enter': 13,
  'Tab': 9,
  'Backspace': 8,
  'Delete': 46,
  'Escape': 27,
  'Space': 32,
  'ArrowUp': 38,
  'ArrowDown': 40,
  'ArrowLeft': 37,
  'ArrowRight': 39,
  'Home': 36,
  'End': 35,
  'PageUp': 33,
  'PageDown': 34,
};

/// One open page in one browser instance.
final class BrowserController {
  BrowserController._(this._connection, this.refs) {
    // Pages navigate themselves (links, redirects, hash changes); the
    // plugin's post-navigation policy check and the location/version
    // tracking ride these events.
    _subscription = _connection.events.listen(_onEvent, onDone: () {
      // A dead socket must settle pending navigation waits immediately —
      // not after the 20s load timeout.
      for (final waiter in _settleWaiters) {
        if (!waiter.isCompleted) {
          waiter.completeError(StateError('CDP connection closed'));
        }
      }
      _settleWaiters.clear();
    });
  }

  final CdpConnection _connection;
  final RefMap refs;

  StreamSubscription<Map<String, Object?>>? _subscription;
  Future<bool>? _syncing;

  var _title = '';
  var _url = '';

  /// Bumped whenever the page's content can have changed: every load /
  /// within-document event, and every act() (an interaction can redraw the
  /// page without navigating). Screenshot dedup keys on (url, version).
  int _pageVersion = 0;
  Snapshot? _lastSnapshot;

  /// Asked after the page moved itself (or was moved by a link) — the
  /// plugin's DomainPolicy check and approval flow hook in here. Errors
  /// from the callback never fail the act that caused the navigation.
  Future<void> Function(String url)? onNavigation;

  /// A monotonic content version: bumped on load/within-document events
  /// and on every act.
  int get pageVersion => _pageVersion;

  /// The entries behind the most recent snapshot — the refs the model has
  /// actually seen. act() reads this cache instead of re-fetching the
  /// tree, which would also renumber refs mid-call.
  Snapshot? get lastSnapshot => _lastSnapshot;

  void _onEvent(Map<String, Object?> event) {
    switch (event['method']) {
      case 'Page.loadEventFired':
      case 'Page.navigatedWithinDocument':
        // Either event settles a navigation: document replacements fire
        // the load event, same-document (hash, pushState) moves fire the
        // within-document event and never a load event.
        _pageVersion++;
        for (final waiter in [..._settleWaiters]) {
          waiter.complete();
        }
        _settleWaiters.clear();
        _syncLocation();
      default:
    }
  }

  /// In-flight `_waitForSettlement` futures; completed by either settle
  /// event above.
  final _settleWaiters = <Completer<void>>[];

  /// Waits for the current navigation to settle — the load event for a
  /// document replacement, the within-document event for a same-document
  /// move. The waiter is registered before the browser can dispatch the
  /// event (single-threaded event loop), so a fast page cannot outrun it.
  Future<void> _waitForSettlement(Duration timeout) {
    final waiter = Completer<void>();
    _settleWaiters.add(waiter);
    return waiter.future.timeout(timeout, onTimeout: () {
      _settleWaiters.remove(waiter);
      throw TimeoutException(
          'the page never settled '
          '(neither Page.loadEventFired nor Page.navigatedWithinDocument)',
          timeout);
    });
  }

  /// Reads the current navigation entry into [location] and notifies
  /// [onNavigation]. Concurrent triggers collapse into one round-trip.
  Future<bool> _syncLocation() =>
      _syncing ??= _syncUntilStable().whenComplete(() => _syncing = null);

  /// Another load may arrive during the history request or a human
  /// decision. Check that location too before releasing any waiters.
  Future<bool> _syncUntilStable() async {
    while (!isClosed) {
      final version = pageVersion;
      final checked = await _syncLocationOnce();
      if (version == pageVersion) return checked;
    }
    return false;
  }

  Future<bool> checkLocation() => _syncLocation();

  Future<bool> _syncLocationOnce() async {
    try {
      final history =
          jsonMap(await _connection.call('Page.getNavigationHistory'));
      final entries = jsonList(history?['entries']);
      final currentIndex = fieldInt(history, 'currentIndex');
      if (entries != null &&
          currentIndex >= 0 &&
          currentIndex < entries.length) {
        final entry = jsonMap(entries[currentIndex]);
        _url = fieldString(entry, 'url');
        // The navigation entry carries the page title; DOM.getDocument at
        // depth 1 never reaches <TITLE> (it sits under HTML -> HEAD).
        _title = fieldString(entry, 'title');
      } else {
        return false;
      }
      if (_url.isEmpty) return false;
      await onNavigation?.call(_url);
      return true;
    } on Object {
      return false;
    }
  }

  static Future<BrowserController> open(LaunchedBrowser browser) async {
    final client = HttpClient();
    final devtools = DevToolsHttp(client, browser.httpBase);
    CdpConnection? connection;
    try {
      final targets = await devtools.listTargets();
      final page = targets.firstWhere(
        (target) => fieldString(target, 'type') == 'page',
        orElse: () => throw const BrowserUnavailableException(
            'the browser hosts no page target'),
      );
      final wsUrl = fieldString(page, 'webSocketDebuggerUrl');
      if (wsUrl.isEmpty) {
        throw const BrowserUnavailableException(
            'the page target carries no debugger URL');
      }
      connection = await CdpConnection.connect(wsUrl);
      await connection.call('Page.enable');
      await connection.call('Accessibility.enable');
      return BrowserController._(connection, RefMap());
    } on Object {
      // A half-open HTTP client or debugger socket is worse than none.
      if (connection != null) {
        try {
          await connection.close();
        } catch (_) {}
      }
      rethrow;
    } finally {
      devtools.close();
    }
  }

  /// The page's title and URL as of the last navigation or snapshot.
  ({String title, String url}) get location => (title: _title, url: _url);

  /// Whether the CDP socket is gone (the page crashed or the browser
  /// closed): the plugin relaunches on the next tool call instead of
  /// failing forever.
  bool get isClosed => _connection.isClosed;

  /// Navigates and waits for the page to settle, refreshing the cached
  /// title/URL. `errorText` (net::ERR_*) fails the call immediately;
  /// same-document moves settle on their own event instead of waiting out
  /// a load event that never comes.
  Future<void> navigate(String url) async {
    // Registered before the call: whether the browser answers with the
    // result first (real Chrome — the load follows the commit) or fires
    // the event first, the waiter is already listening.
    final settled = _waitForSettlement(_loadTimeout);
    try {
      final result = jsonMap(
          await _connection.call('Page.navigate', {'url': url}, _loadTimeout));
      final errorText = fieldString(result, 'errorText');
      if (errorText.isNotEmpty) {
        throw CdpError(errorText);
      }
      await settled;
      await _refreshLocation();
    } on Object {
      // The wait dies with the navigation; swallow its eventual timeout
      // instead of leaking an unhandled async error.
      settled.ignore();
      rethrow;
    }
  }

  /// `back`/`forward` through the page's own navigation history.
  Future<void> history(String action) async {
    final history =
        jsonMap(await _connection.call('Page.getNavigationHistory'));
    final index = fieldInt(history, 'currentIndex');
    final entries = jsonList(history?['entries']);
    final delta = action == 'back' ? -1 : 1;
    final target = index + delta;
    if (entries == null || target < 0 || target >= entries.length) {
      throw StateError('no ${action == 'back' ? 'previous' : 'next'} '
          'history entry');
    }
    final entryId = fieldInt(jsonMap(entries[target]), 'id');
    final settled = _waitForSettlement(_loadTimeout);
    try {
      await _connection.call(
          'Page.navigateToHistoryEntry', {'entryId': entryId}, _loadTimeout);
      await settled;
      await _refreshLocation();
    } on Object {
      settled.ignore();
      rethrow;
    }
  }

  Future<void> _refreshLocation() async {
    await _syncLocation();
  }

  /// The current accessibility outline, through the page's ref map. The
  /// location sync is awaited unconditionally — a load event that just
  /// fired may still be running its (possibly human-gated) policy check,
  /// and no page evidence may leave before that settles.
  Future<Snapshot> snapshot({int byteCap = snapshotByteCap}) async {
    final tree = await _connection.call(
        'Accessibility.getFullAXTree', const {}, const Duration(seconds: 20));
    await _syncLocation();
    final snap = buildOutline(
      tree,
      refs: refs,
      title: _title,
      url: _url,
      byteCap: byteCap,
    );
    _lastSnapshot = snap;
    return snap;
  }

  /// The element's viewport center, from the DOM agent's box model.
  Future<({double x, double y})> _center(String ref) async {
    final backend = refs.backendFor(ref);
    if (backend == null) {
      throw StateError('unknown ref $ref');
    }
    // Bring the element into view first: coordinates from a box outside
    // the viewport hit whatever happens to overlap that spot.
    try {
      await _connection
          .call('DOM.scrollIntoViewIfNeeded', {'backendNodeId': backend});
    } on Object catch (_) {
      // Best effort; the box model below decides whether we can click.
    }
    final model = jsonMap(
        await _connection.call('DOM.getBoxModel', {'backendNodeId': backend}));
    // The box rides a `model` wrapper: {"model": {"content": [...]}}.
    final content = jsonList(fieldMap(model, 'model')?['content']);
    if (content == null || content.length < 8) {
      throw StateError('ref $ref has no layout box (it may be display:none)');
    }
    double average(int Function(int index) pick) {
      var total = 0.0;
      for (var i = 0; i < 4; i++) {
        total += jsonDouble(content[pick(i)]);
      }
      return total / 4;
    }

    return (x: average((i) => i * 2), y: average((i) => i * 2 + 1));
  }

  Future<void> _mouse(double x, double y,
      {String type = 'mousePressed', int clickCount = 1}) {
    return _connection.call('Input.dispatchMouseEvent', {
      'type': type,
      'x': x,
      'y': y,
      'button': 'left',
      'clickCount': clickCount,
    });
  }

  Future<void> _click(String ref) async {
    final center = await _center(ref);
    await _mouse(center.x, center.y, type: 'mousePressed');
    await _mouse(center.x, center.y, type: 'mouseReleased');
  }

  Future<void> _pressKey(String key) async {
    // Chromium inserts a character only when keyDown carries `text`:
    // 'Space' speaks key names but types ' ', printable characters type
    // themselves, and Enter needs '\r' (form submit, textarea newline).
    // `text` belongs on keyDown alone — repeating it on keyUp types the
    // character twice.
    final text = _insertedText(key);
    final code = _keyCode(key);
    final shared = <String, Object?>{
      'key': key == 'Space' ? ' ' : key,
      if (code.isNotEmpty) 'code': code,
      'windowsVirtualKeyCode': _virtualKeyCode(key),
    };
    await _connection.call('Input.dispatchKeyEvent',
        {...shared, if (text != null) 'text': text, 'type': 'keyDown'});
    await _connection
        .call('Input.dispatchKeyEvent', {...shared, 'type': 'keyUp'});
  }

  /// The character Chromium inserts for [key]; null for keys that insert
  /// nothing (named keys except Enter).
  String? _insertedText(String key) {
    if (key == 'Space') return ' ';
    if (key == 'Enter') return '\r';
    if (key.length != 1) return null;
    final unit = key.codeUnitAt(0);
    return unit >= 0x20 && unit != 0x7f ? key : null;
  }

  /// The US-layout `code`: named keys keep their name, digits are
  /// Digit<N>, letters Key<X>. Other printable characters carry no code —
  /// Chromium inserts them from `text`.
  String _keyCode(String key) {
    if (_keyCodes.containsKey(key)) return key;
    if (key.length == 1) {
      final unit = key.codeUnitAt(0);
      if (unit >= 0x30 && unit <= 0x39) return 'Digit$key';
      final isLetter =
          (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A);
      if (isLetter) return 'Key${key.toUpperCase()}';
      return '';
    }
    return 'Key${key.toUpperCase()}';
  }

  /// Windows virtual key codes: A–Z and 0–9 are the ASCII of the
  /// UPPERCASE character ('a' is 65, not 97 — 97 is VK_NUMPAD1); named
  /// keys keep their table entry; anything else reports 0.
  int _virtualKeyCode(String key) {
    final known = _keyCodes[key];
    if (known != null) return known;
    if (key.length == 1) return key.toUpperCase().codeUnitAt(0);
    return 0;
  }

  /// Performs [action] on the node [ref] points at. Returns a short
  /// human-readable confirmation the tool can embed in its result.
  Future<String> act({
    required String ref,
    required String action,
    String value = '',
  }) async {
    final String outcome;
    switch (action) {
      case 'click':
        await _click(ref);
        outcome = 'clicked $ref';
      case 'type':
        await _click(ref);
        if (value.isNotEmpty) {
          await _connection.call('Input.insertText', {'text': value});
        }
        outcome = 'typed into $ref';
      case 'select':
        // A dropdown's options are nodes in the accessibility tree: focus
        // and open the element, then let the model click the option by
        // its ref in a refreshed snapshot. When a value is given, it is
        // typed ahead as key presses, which native selects honor.
        await _click(ref);
        if (value.isNotEmpty) {
          for (final char in value.split('')) {
            await _pressKey(char);
          }
          await _pressKey('Enter');
        }
        outcome = 'focused $ref'
            '${value.isEmpty ? ' — its options are in the tree; click one '
                'by ref' : ' and type-ahead selected "$value"'}';
      case 'press':
        if (value.isEmpty) {
          throw StateError('press needs a key in "value" (Enter, Tab, …)');
        }
        await _click(ref);
        await _pressKey(value);
        outcome = 'pressed $value on $ref';
      case 'scroll':
        final center = await _center(ref);
        final amount = int.tryParse(value) ?? 600;
        await _connection.call('Input.dispatchMouseEvent', {
          'type': 'mouseWheel',
          'x': center.x,
          'y': center.y,
          'deltaX': 0,
          'deltaY': amount,
        });
        outcome = 'scrolled $ref by $amount';
      default:
        throw StateError('unknown action "$action" — use click, type, '
            'select, press or scroll');
    }
    // An interaction can redraw or navigate the page before any load
    // event fires; the version marker moves so screenshot dedup cannot
    // mistake the new state for the old one.
    _pageVersion++;
    return outcome;
  }

  /// The element's HTML attributes (`type`, `autocomplete`, …) through
  /// the DOM agent — the unlabeled-password backstop an accessibility
  /// name alone cannot see. No JavaScript ever evaluates.
  ///
  /// One DOM.describeNode call, reading the Node's own `attributes` list:
  /// DOM.getAttributes would need a second round-trip AND a node that was
  /// pushed into the DOM agent's tree — describeNode answers
  /// `nodeId: 0` (and still carries the attributes) when the tree was
  /// never pushed, which is the normal state for a freshly discovered
  /// backend node.
  Future<Map<String, String>> domAttributes(int backendNodeId) async {
    final described = jsonMap(await _connection
        .call('DOM.describeNode', {'backendNodeId': backendNodeId}));
    final attributes = jsonList(fieldMap(described, 'node')?['attributes']);
    final out = <String, String>{};
    final list = attributes ?? const [];
    for (var i = 0; i + 1 < list.length; i += 2) {
      out[jsonString(list[i])] = jsonString(list[i + 1]);
    }
    return out;
  }

  /// A PNG screenshot of the page, base64-encoded as CDP returns it.
  Future<String> screenshot() async {
    final result = jsonMap(
        await _connection.call('Page.captureScreenshot', {'format': 'png'}));
    return fieldString(result ?? const {}, 'data');
  }

  Future<void> close() async {
    await _subscription?.cancel();
    _subscription = null;
    await _connection.close();
  }
}

const _loadTimeout = Duration(seconds: 20);
