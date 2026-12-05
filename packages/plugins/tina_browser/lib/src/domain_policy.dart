/// Navigation domain policy: the allowlist the settings carry, matched
/// against a URL's host. Allowlisted hosts run without asking; anything
/// else goes to the session's approval flow, whose refusal is the deny.
library;

/// One allowlist pattern. Plain `example.com` matches the host and any
/// subdomain; `*.example.com` matches subdomains only; `*` matches
/// everything. Empty, dot-only and partial (leading-dot) patterns match
/// nothing — a typoed allowlist entry must never silently widen access.
/// Trailing DNS dots are normalized on both sides (`example.com.` in a
/// URL matches an `example.com` pattern).
final class DomainPattern {
  DomainPattern._(this._pattern) {
    final stripped0 =
        _pattern.startsWith('*.') ? _pattern.substring(2) : _pattern;
    _subdomainsOnly = _pattern.startsWith('*.');
    // Normalize a trailing DNS dot away, then reject anything that is not
    // a plausible host: empty, or dotted at the wrong end.
    var host = stripped0.toLowerCase();
    while (host.endsWith('.') && host.length > 1) {
      host = host.substring(0, host.length - 1);
    }
    _matchesAll = _pattern.trim() == '*';
    _host = host;
    // Guard empty and partial forms: '', '.', '.example.com' (a partial
    // host) match nothing — a typoed allowlist entry must never silently
    // widen access. Single-label hosts like `localhost` stay valid.
    _usable = _matchesAll ||
        (host.isNotEmpty &&
            !host.startsWith('.') &&
            !host.endsWith('.') &&
            host != '..');
  }

  factory DomainPattern.parse(String raw) => DomainPattern._(raw.trim());

  final String _pattern;
  late final String _host;
  late final bool _subdomainsOnly;
  late final bool _matchesAll;
  late final bool _usable;

  bool matches(String host) {
    if (!_usable) return false;
    var candidate = host.toLowerCase();
    while (candidate.endsWith('.') && candidate.length > 1) {
      candidate = candidate.substring(0, candidate.length - 1);
    }
    if (_matchesAll) return true;
    // `example.com` covers the bare host and its subdomains;
    // `*.example.com` covers only the subdomains.
    if (candidate == _host) return !_subdomainsOnly;
    return candidate.endsWith('.$_host');
  }
}

/// The parsed allowlist for one session. An empty list prompts for every
/// domain.
final class DomainPolicy {
  DomainPolicy(Iterable<String> patterns)
      : _patterns = [
          for (final raw in patterns) DomainPattern.parse(raw),
        ];

  /// Parses the `tina/browser/allowed_domains` setting: comma- or
  /// whitespace-separated patterns.
  factory DomainPolicy.fromSetting(String setting) => DomainPolicy(
        setting.split(RegExp(r'[\s,]+')).where((p) => p.isNotEmpty),
      );

  final List<DomainPattern> _patterns;

  /// Whether [host] is explicitly allowlisted — navigation then runs
  /// without asking. Unknown hosts prompt.
  bool allowlisted(String host) => _patterns.any((p) => p.matches(host));
}
