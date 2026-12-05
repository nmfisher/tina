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
  BrowserController._(this._connection, this.refs);

  final CdpConnection _connection;
  final RefMap refs;

  var _title = '';
  var _url = '';

  static Future<BrowserController> open(LaunchedBrowser browser) async {
    final client = HttpClient();
    final devtools = DevToolsHttp(client, browser.httpBase);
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
    final connection = await CdpConnection.connect(wsUrl);
    await connection.call('Page.enable');
    await connection.call('Accessibility.enable');
    devtools.close();
    return BrowserController._(connection, RefMap());
  }

  /// The page's title and URL as of the last navigation or snapshot.
  ({String title, String url}) get location => (title: _title, url: _url);

  /// Navigates and waits for the load event (bounded), refreshing the
  /// cached title/URL. History moves go through the navigation history,
  /// which also fires the load event.
  Future<void> navigate(String url) async {
    final loaded = _connection.waitEvent('Page.loadEventFired', _loadTimeout);
    await _connection.call('Page.navigate', {'url': url}, _loadTimeout);
    await loaded;
    await _refreshLocation();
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
    final loaded = _connection.waitEvent('Page.loadEventFired', _loadTimeout);
    await _connection.call('Page.navigateToHistoryEntry', {'entryId': entryId});
    await loaded;
    await _refreshLocation();
  }

  Future<void> _refreshLocation() async {
    final history =
        jsonMap(await _connection.call('Page.getNavigationHistory'));
    final entries = jsonList(history?['entries']);
    final currentIndex = fieldInt(history, 'currentIndex');
    if (entries != null && currentIndex >= 0 && currentIndex < entries.length) {
      final entry = jsonMap(entries[currentIndex]);
      _url = fieldString(entry, 'url');
    }
    _title = await _evaluateTitle();
  }

  /// The document title, read from the layout metrics/navigation entry —
  /// resolved via `Target`-free means: the HTML title element through the
  /// DOM agent, not a script.
  Future<String> _evaluateTitle() async {
    final described =
        jsonMap(await _connection.call('DOM.getDocument', {'depth': 1}));
    final root = fieldMap(described ?? const {}, 'root');
    final children = jsonList(root?['children']);
    for (final child in children ?? const []) {
      final node = jsonMap(child);
      if (node == null) continue;
      if (fieldString(node, 'nodeName').toLowerCase() == 'title') {
        final titleChildren = jsonList(node['children']);
        for (final text in titleChildren ?? const []) {
          final textNode = jsonMap(text);
          if (textNode == null) continue;
          if (fieldString(textNode, 'nodeName') == '#text') {
            return fieldString(textNode, 'nodeValue');
          }
        }
      }
    }
    return '';
  }

  /// The current accessibility outline, through the page's ref map.
  Future<Snapshot> snapshot({int byteCap = snapshotByteCap}) async {
    final tree = await _connection.call(
        'Accessibility.getFullAXTree', const {}, const Duration(seconds: 20));
    if (_url.isEmpty) await _refreshLocation();
    return buildOutline(
      tree,
      refs: refs,
      title: _title,
      url: _url,
      byteCap: byteCap,
    );
  }

  /// The element's viewport center, from the DOM agent's box model.
  Future<({double x, double y})> _center(String ref) async {
    final backend = refs.backendFor(ref);
    if (backend == null) {
      throw StateError('unknown ref $ref');
    }
    final model = jsonMap(
        await _connection.call('DOM.getBoxModel', {'backendNodeId': backend}));
    final content = jsonList(model?['content']);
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
    final params = <String, Object?>{
      'key': key,
      'code': _keyCodes.containsKey(key) ? key : 'Key${key.toUpperCase()}',
      'windowsVirtualKeyCode': _keyCodes[key] ?? 0,
    };
    await _connection
        .call('Input.dispatchKeyEvent', {...params, 'type': 'keyDown'});
    await _connection
        .call('Input.dispatchKeyEvent', {...params, 'type': 'keyUp'});
  }

  /// Performs [action] on the node [ref] points at. Returns a short
  /// human-readable confirmation the tool can embed in its result.
  Future<String> act({
    required String ref,
    required String action,
    String value = '',
  }) async {
    switch (action) {
      case 'click':
        await _click(ref);
        return 'clicked $ref';
      case 'type':
        await _click(ref);
        if (value.isNotEmpty) {
          await _connection.call('Input.insertText', {'text': value});
        }
        return 'typed into $ref';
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
        return 'focused $ref'
            '${value.isEmpty ? ' — its options are in the tree; click one '
                'by ref' : ' and type-ahead selected "$value"'}';
      case 'press':
        if (value.isEmpty) {
          throw StateError('press needs a key in "value" (Enter, Tab, …)');
        }
        await _click(ref);
        await _pressKey(value);
        return 'pressed $value on $ref';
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
        return 'scrolled $ref by $amount';
      default:
        throw StateError('unknown action "$action" — use click, type, '
            'select, press or scroll');
    }
  }

  /// The visible viewport size, for screenshots and wheel coordinates.
  Future<({int width, int height})> viewport() async {
    final metrics = jsonMap(await _connection.call('Page.getLayoutMetrics'));
    final css = fieldMap(metrics ?? const {}, 'cssContentSize') ??
        fieldMap(metrics ?? const {}, 'cssVisualViewport') ??
        const {};
    return (
      width: fieldInt(css, 'width', 1280),
      height: fieldInt(css, 'height', 720),
    );
  }

  /// A PNG screenshot of the page, base64-encoded as CDP returns it.
  Future<String> screenshot() async {
    final result = jsonMap(
        await _connection.call('Page.captureScreenshot', {'format': 'png'}));
    return fieldString(result ?? const {}, 'data');
  }

  Future<void> close() => _connection.close();
}

const _loadTimeout = Duration(seconds: 20);
