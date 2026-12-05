/// The evidence format: an accessibility-tree outline with stable refs.
///
/// The plugin maps each interactive node of the page's accessibility tree
/// to a bracketed ref (`[b12] button "Sign in"`); tools address nodes by
/// that ref, never by raw DOM. The map lives per page and survives
/// resnapshots: a node that keeps its CDP `backendNodeId` keeps its ref,
/// refs of vanished nodes are pruned, fresh nodes get the next ref.
library;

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

/// ref (`b7`) -> CDP `backendNodeId`, and back. One map per open page.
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
    required this.name,
    required this.backendNodeId,
    this.flags = const [],
    this.sensitive = false,
  });

  final String ref;
  final String role;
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

  /// Nodes omitted by the byte cap; 0 when nothing was cut.
  final int truncated;
}

/// Renders the accessibility tree as the bounded outline. [root] is the
/// decoded `Accessibility.getFullAXTree` result. [title]/[url] head the
/// text when known. [refs] is the page's live ref map — passed in so refs
/// survive across calls.
Snapshot buildOutline(
  Object? root, {
  required RefMap refs,
  String title = '',
  String url = '',
  int byteCap = snapshotByteCap,
}) {
  final nodes = jsonList(jsonMap(root)?['nodes']);
  // The Accessibility domain identifies nodes by STRING ids; backendNodeId
  // (the stable one the tools act through) is the integer.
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
    if (role == 'Root') rootId = nodeId;
    final childIds = jsonList(map['childIds']);
    childrenOf[nodeId] = [
      for (final child in childIds ?? const []) jsonString(child),
    ];
    for (final child in childrenOf[nodeId] ?? const []) {
      hasParent.add(child);
    }
  }
  // Tree order from the Root node; when the browser sent no rooted tree,
  // fall back to the top-level nodes (the ones nothing claims as a child).
  final roots = [
    if (rootId.isNotEmpty) rootId,
    ...byNodeId.keys.where((nodeId) => !hasParent.contains(nodeId)),
  ];

  final entries = <OutlineEntry>[];
  final liveBackends = <int>{};
  void walk(String nodeId) {
    final node = byNodeId[nodeId];
    if (node == null) return;
    if (jsonBool(node['ignored'])) return;
    final role = fieldString(fieldMap(node, 'role'), 'value');
    final name = fieldString(fieldMap(node, 'name'), 'value');
    final backend = fieldInt(node, 'backendNodeId');
    if (outlineRoles.contains(role)) {
      liveBackends.add(backend);
      final flags = <String>[
        if (jsonBool(node['focused'])) 'focused',
        if (_checkedFlag(node) case final checked?) checked,
        if (_property(node, 'required')) 'required',
        if (_property(node, 'expanded')) 'expanded',
      ];
      entries.add(OutlineEntry(
        ref: refs.refFor(backend),
        role: role,
        name: name,
        backendNodeId: backend,
        flags: flags,
        sensitive: isSensitiveNode(node, role, name),
      ));
    }
    for (final child in childrenOf[nodeId] ?? const []) {
      walk(child);
    }
  }

  for (final start in roots) {
    walk(start);
  }
  refs.retain(liveBackends);

  final lines = <String>[
    if (title.isNotEmpty || url.isNotEmpty)
      'title: $title${url.isEmpty ? '' : '  ·  $url'}',
  ];
  var truncated = 0;
  final buffer = StringBuffer();
  for (final line in lines) {
    if (buffer.length + line.length + 1 > byteCap) {
      truncated++;
      continue;
    }
    buffer.writeln(line);
  }
  // The outline truncates as a prefix: the first line that no longer fits
  // ends the output, so the model never reads a page's tail without its
  // head.
  for (final entry in entries) {
    final line = entry.toString();
    if (buffer.length + line.length + 1 > byteCap) {
      truncated = entries.indexOf(entry) + 1 > 0
          ? entries.length - entries.indexOf(entry)
          : 1;
      break;
    }
    buffer.writeln(line);
  }
  final text = truncated == 0
      ? buffer.toString()
      : '${buffer.toString()}[truncated — $truncated outline line(s) '
          'past the ${byteCap ~/ 1024}KB cap]';
  return Snapshot(
      text: text.trimRight(), entries: entries, truncated: truncated);
}

/// The checkbox/radio/menubar-style checked state, when present.
String? _checkedFlag(Map<String, Object?> node) {
  final checked = fieldMap(node, 'checked') ?? const <String, Object?>{};
  return switch (checked['value']) {
    'true' => 'checked',
    'mixed' => 'mixed',
    _ => null,
  };
}

bool _property(Map<String, Object?> node, String name) {
  final properties = jsonList(node['properties']);
  for (final property in properties ?? const []) {
    final map = jsonMap(property);
    if (map == null) continue;
    if (map['name'] == name) {
      final value = jsonMap(map['value']);
      return value?['value'] == 'true';
    }
  }
  return false;
}

/// The input-policy half of the outline: a node a credential or payment
/// field would flow into. Detected from the accessibility role plus the
/// name (and properties, when the page carries them) — never from the raw
/// DOM.
bool isSensitiveNode(Map<String, Object?> node, String role, String name) {
  final inputish = {
    'textbox',
    'searchbox',
    'combobox',
    'textarea',
  }.contains(role);
  if (!inputish) return false;
  final haystacks = <String>[name];
  final properties = jsonList(node['properties']);
  for (final property in properties ?? const []) {
    final map = jsonMap(property);
    if (map == null) continue;
    haystacks.add(fieldString(map, 'name'));
    final value = fieldMap(map, 'value');
    if (value != null) haystacks.add(jsonString(value['value']));
  }
  return haystacks.any(_sensitivePattern.hasMatch);
}

final RegExp _sensitivePattern = RegExp(
  r'\b(password|passwd|pwd|passcode|pin|card[ ._-]?number|cvv|cvc|'
  r'card[ ._-]?security[ ._-]?code|expir|ssn|social[ ._-]?security|'
  r'routing[ ._-]?number|account[ ._-]?number|one[ ._-]?time[ ._-]?code|'
  r'otp|2fa|authenticator)\b',
  caseSensitive: false,
);
