# tina_browser

A `tina/browser` plugin: browser automation tools the model uses to
navigate, read, and act on web pages.

## Tools

`browser_navigate` (also back/forward), `browser_snapshot` (title, URL and
an accessibility outline with `[bN]` element refs), `browser_act`
(click / type / select / press / scroll addressed by ref),
`browser_screenshot` (PNG through the image input path), `browser_flow`
(up to 20 navigate/act steps in one call, final snapshot out) and
`browser_close`. The browser opens implicitly on first use.

## Shape

- Transport: hand-rolled CDP on dart:io — headless Chrome (or Chromium)
  launched with `--remote-debugging-port=0` and a throwaway profile, the
  discovery port read off stderr, JSON over a WebSocket, the `/json`
  endpoints over `HttpClient`. No new pub dependencies.
- Evidence: the accessibility tree as a bounded outline (`[b12] button
  "Sign in"`); refs map to CDP `backendNodeId`s, stay stable across
  resnapshots while nodes persist, and prune when nodes vanish. Raw DOM
  and page source are never tool outputs.
- Permissions: navigation domains check the `tina/browser/allowed_domains`
  allowlist setting (`example.com` covers subdomains, `*.corp.net` covers
  subdomains only, `*` everything); anything else goes to the session's
  approval flow, as does typing into a field that looks like a credential
  or payment input. There is no JavaScript evaluation.
- Lifecycle: a throwaway profile per session; closing (explicit tool or
  session end) stops only the Chrome process the plugin launched.
- Availability: with no browser binary found, the plugin advertises no
  tools for the turn instead of schemas that cannot run.

## Settings (registered by apps/tina_cli)

| id | kind | default |
|----|------|---------|
| `tina/browser/headless` | toggle | on |
| `tina/browser/allowed_domains` | text | *(empty — every domain prompts)* |
| `tina/browser/binary_path` | text | *(empty — PATH lookup)* |

## Tests

Everything runs against a fake DevTools server
(`test/fake_devtools.dart`) — a dart:io HTTP + WebSocket CDP endpoint with
recorded calls, scripted results and events. The real-Chrome smoke test is
tagged `browser-smoke` and skipped by default.
