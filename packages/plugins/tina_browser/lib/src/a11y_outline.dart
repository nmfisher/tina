/// The evidence format: an accessibility-tree outline with stable refs.
///
/// The plugin maps each interactive node of the page's accessibility tree
/// to a bracketed ref (`[b12] button "Sign in"`); tools address nodes by
/// that ref, never by raw DOM. The map lives per page and survives
/// resnapshots: a node that keeps its CDP `backendDOMNodeId` keeps its ref,
/// refs of vanished nodes are pruned, fresh nodes get the next ref.
library;

import 'dart:convert';

import 'json_refs.dart';

/// The hard ceiling on snapshot text the tools return. Anything past it is
/// cut and marked, so a huge page cannot flood the transcript.
const snapshotByteCap = 256 * 1024;

/// The roles the outline reports — everything the model can act on, plus
/// the read anchors (headings, images) that give a page its shape.
const outlineRoles = {
  'button',
  'link',
  'textbox',
  'searchbox',
  'combobox',
  'listbox',
  'option',
  'checkbox',
  'radio',
  'menuitem',
  'menuitemcheckbox',
  'menuitemradio',
  'tab',
  'switch',
  'slider',
  'spinbutton',
  'textarea',
  'heading',
  'img',
};

/// ref (`b7`) -> CDP `backendDOMNodeId`, and back. One map per open page.
final class RefMap {
  final _refByBackend = <int, String>{};
  final _backendByRef = <String, int>{};
  var _next = 1;

  /// The ref for [backendNodeId], assigning the next fresh one on first
  /// sight — and reusing the existing one on every later snapshot.
  String refFor(int backendNodeId) {
    final existing = _refByBackend[backendNodeId];
    if (existing != null) return existing;
    final ref = 'b${_next++}';
    _refByBackend[backendNodeId] = ref;
    _backendByRef[ref] = backendNodeId;
    return ref;
  }

  int? backendFor(String ref) => _backendByRef[ref];

  /// Drops refs whose nodes are gone from the tree. Called after each
  /// snapshot with the live backend ids, so stale refs stop resolving and
  /// their numbers are not handed out again mid-session.
  void retain(Iterable<int> liveBackendIds) {
    final live = Set<int>.of(liveBackendIds);
    _refByBackend.removeWhere((backend, ref) {
      final gone = !live.contains(backend);
      if (gone) _backendByRef.remove(ref);
      return gone;
    });
  }

  int get length => _refByBackend.length;
}

/// One outline line: `[b12] button "Sign in"` plus state flags.
final class OutlineEntry {
  OutlineEntry({
    required this.ref,
    required this.role,
    required String name,
    required this.backendNodeId,
    this.flags = const [],
    this.sensitive = false,
  }) : name = name.replaceAll(RegExp(r'[\r\n]+'), ' ');

  final String ref;
  final String role;

  /// The accessible name. Newlines are collapsed: a page must not be able
  /// to forge extra `[bN]` outline lines through its node names.
  final String name;
  final int backendNodeId;
  final List<String> flags;
  final bool sensitive;

  @override
  String toString() {
    final namePart = name.isEmpty ? '' : ' "$name"';
    final flagPart = flags.isEmpty ? '' : ' [${flags.join(', ')}]';
    return '[${ref}] $role$namePart$flagPart';
  }
}

/// A rendered snapshot: the outline text and the entries behind it.
final class Snapshot {
  Snapshot({required this.text, required this.entries, this.truncated = 0});

  final String text;
  final List<OutlineEntry> entries;

  /// Lines omitted by the byte cap; 0 when nothing was cut.
  final int truncated;
}

/// Renders the accessibility tree as the bounded outline. [root] is the
/// decoded `Accessibility.getFullAXTree` result — Chrome's real AXNode
/// schema: string nodeIds, `backendDOMNodeId` for the stable identity,
/// state flags (`focused`, `checked`, …) inside the `properties` list with
/// JSON-boolean values. [title]/[url] head the text when known. [refs] is
/// the page's live ref map — passed in so refs survive across calls.
Snapshot buildOutline(
  Object? root, {
  required RefMap refs,
  String title = '',
  String url = '',
  int byteCap = snapshotByteCap,
}) {
  final nodes = jsonList(jsonMap(root)?['nodes']);
  // The Accessibility domain identifies nodes by STRING ids; the backend
  // node (the stable one the tools act through) is the integer
  // `backendDOMNodeId`.
  final byNodeId = <String, Map<String, Object?>>{};
  final childrenOf = <String, List<String>>{};
  final hasParent = <String>{};
  var rootId = '';
  for (final node in nodes ?? const []) {
    final map = jsonMap(node);
    if (map == null) continue;
    final nodeId = fieldString(map, 'nodeId');
    byNodeId[nodeId] = map;
    final role = fieldString(fieldMap(map, 'role'), 'value');
    // The web page's root node is a RootWebArea, not `Root`.
    if (role == 'RootWebArea') rootId = nodeId;
    final childIds = jsonList(map['childIds']);
    childrenOf[nodeId] = [
      for (final child in childIds ?? const []) jsonString(child),
    ];
    for (final child in childrenOf[nodeId] ?? const []) {
      hasParent.add(child);
    }
  }
  // Tree order from the RootWebArea node; when the browser sent no rooted
  // tree, fall back to the top-level nodes (the ones nothing claims as a
  // child). The root itself must not be listed twice.
  final roots = [
    if (rootId.isNotEmpty) rootId,
    ...byNodeId.keys
        .where((nodeId) => nodeId != rootId && !hasParent.contains(nodeId)),
  ];

  final entries = <OutlineEntry>[];
  final liveBackends = <int>{};
  final visited = <String>{};
  void walk(String nodeId) {
    if (!visited.add(nodeId)) return;
    final node = byNodeId[nodeId];
    if (node == null) return;
    // Chrome marks structural wrappers `ignored` while interactive
    // children still sit underneath them: skip the node itself, but keep
    // recursing into its children.
    if (!jsonBool(node['ignored'])) {
      final role = fieldString(fieldMap(node, 'role'), 'value');
      if (outlineRoles.contains(role)) {
        final backend = _backendNodeId(node);
        // Nodes without a backend id cannot be acted on later; emitting
        // them would fold every such node onto one ref.
        if (backend > 0) {
          liveBackends.add(backend);
          entries.add(OutlineEntry(
            ref: refs.refFor(backend),
            role: role,
            name: fieldString(fieldMap(node, 'name'), 'value'),
            backendNodeId: backend,
            flags: [
              if (_boolProperty(node, 'focused')) 'focused',
              if (_checkedFlag(node) case final checked?) checked,
              if (_boolProperty(node, 'required')) 'required',
              if (_boolProperty(node, 'expanded')) 'expanded',
            ],
            sensitive: isSensitiveNode(
                node, role, fieldString(fieldMap(node, 'name'), 'value')),
          ));
        }
      }
    }
    for (final child in childrenOf[nodeId] ?? const []) {
      walk(child);
    }
  }

  for (final start in roots) {
    walk(start);
  }
  refs.retain(liveBackends);

  final headerLine = title.isEmpty && url.isEmpty
      ? ''
      : 'title: $title${url.isEmpty ? '' : '  ·  $url'}'
          .replaceAll(RegExp(r'[\r\n]+'), ' ');
  final lines = <String>[
    if (headerLine.isNotEmpty) headerLine,
    for (final entry in entries) entry.toString(),
  ];
  // The outline truncates as a prefix: the first line that no longer fits
  // ends the output, so the model never reads a page's tail without its
  // head. The cap counts UTF-8 bytes — the unit that actually reaches the
  // wire — not UTF-16 code units.
  final buffer = StringBuffer();
  var used = 0;
  var written = 0;
  for (final line in lines) {
    final cost = utf8.encode(line).length + 1;
    if (used + cost > byteCap) break;
    buffer.writeln(line);
    used += cost;
    written++;
  }
  final truncated = lines.length - written;
  final text = truncated == 0
      ? buffer.toString()
      : '${buffer.toString()}[truncated — $truncated outline line(s) '
          'past the ${_capLabel(byteCap)} cap]';
  return Snapshot(
      text: text.trimRight(), entries: entries, truncated: truncated);
}

/// `example.com` under 1024 shows as bytes, not a bogus `0KB`.
String _capLabel(int bytes) =>
    bytes >= 1024 ? '${bytes ~/ 1024}KB' : '${bytes}B';

/// The node's stable identity. Chrome sends `backendDOMNodeId`; the plain
/// `backendNodeId` name is accepted as a fallback for older protocol
/// variants.
int _backendNodeId(Map<String, Object?> node) =>
    fieldInt(node, 'backendDOMNodeId', fieldInt(node, 'backendNodeId'));

/// The `value` payload of the AXProperty [name] in the node's `properties`
/// list. Chrome nests `focused`, `checked`, `required` and friends there —
/// not at the top level of the AXNode.
Object? _propertyValue(Map<String, Object?> node, String name) {
  final properties = jsonList(node['properties']);
  for (final property in properties ?? const []) {
    final map = jsonMap(property);
    if (map == null) continue;
    if (map['name'] == name) return fieldMap(map, 'value')?['value'];
  }
  return null;
}

/// Boolean AXProperty values arrive as JSON true/false (older protocol
/// strings 'true' are accepted too).
bool _boolProperty(Map<String, Object?> node, String name) =>
    switch (_propertyValue(node, name)) {
      final bool value => value,
      'true' => true,
      _ => false,
    };

/// The checkbox/radio/menuitem-style checked state, when present. The
/// value is a JSON boolean or a token string ('true'/'mixed').
String? _checkedFlag(Map<String, Object?> node) =>
    switch (_propertyValue(node, 'checked')) {
      final bool value => value ? 'checked' : null,
      'true' => 'checked',
      'mixed' => 'mixed',
      _ => null,
    };

/// The input-policy half of the outline: a node a credential or payment
/// field would flow into. Detected from the accessibility role plus the
/// name (and properties, when the page carries them) — never from the raw
/// DOM.
bool isSensitiveNode(Map<String, Object?> node, String role, String name) {
  if (!_isInputishRole(role)) return false;
  final haystacks = <String>[name];
  final properties = jsonList(node['properties']);
  for (final property in properties ?? const []) {
    final map = jsonMap(property);
    if (map == null) continue;
    haystacks.add(fieldString(map, 'name'));
    final value = fieldMap(map, 'value');
    if (value != null) haystacks.add(jsonString(value['value']));
  }
  return haystacks.any(looksSensitive);
}

/// Whether the accessibility role is a field a credential or payment value
/// could be typed into.
bool isInputishRole(String role) => _isInputishRole(role);

bool _isInputishRole(String role) => const {
      'textbox',
      'searchbox',
      'combobox',
      'textarea',
    }.contains(role);

/// Whether a piece of field text (a name, a label, an autocomplete hint)
/// looks like a credential or payment field.
bool looksSensitive(String text) => _sensitivePattern.hasMatch(text);

final RegExp _sensitivePattern = RegExp(
  r'\b(password|passwd|pwd|passcode|pin|card[ ._-]?number|cvv|cvc|'
  r'card[ ._-]?security[ ._-]?code|expir(?:y|ation|es)?|ssn|'
  r'social[ ._-]?security|'
  r'routing[ ._-]?number|account[ ._-]?number|one[ ._-]?time[ ._-]?code|'
  r'otp|2fa|authenticator)\b',
  caseSensitive: false,
);
