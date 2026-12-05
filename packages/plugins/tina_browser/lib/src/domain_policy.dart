/// Navigation domain policy: the allowlist the settings carry, matched
/// against a URL's host. Allowlisted hosts run without asking; anything
/// else goes to the session's approval flow, whose refusal is the deny.
library;

/// One allowlist pattern. Plain `example.com` matches the host and any
/// subdomain; `*.example.com` matches subdomains only; `*` matches
/// everything.
final class DomainPattern {
  DomainPattern._(this._pattern) {
    final stripped =
        _pattern.startsWith('*.') ? _pattern.substring(2) : _pattern;
    _subdomainsOnly = _pattern.startsWith('*.');
    _host = stripped.toLowerCase();
  }

  factory DomainPattern.parse(String raw) => DomainPattern._(raw.trim());

  final String _pattern;
  late final String _host;
  late final bool _subdomainsOnly;

  bool matches(String host) {
    final candidate = host.toLowerCase();
    if (_pattern == '*') return true;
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

/// The host part of a URL string, or the empty string when the URL does
/// not parse. Uses [Uri] rather than a regex so the parsing matches what
/// `Page.navigate` will see.
String hostOf(String url) {
  final uri = Uri.tryParse(url);
  return uri?.host ?? '';
}
