---
id: tin-ws22
status: open
deps: []
links: [tin-o2ut]
created: 2026-12-17T00:00:00Z
type: bug
priority: 1
assignee: tina
tags: [llm, provider, deepseek, glm, web-search, wasm]
---
# web_search tool entry 422s on DeepSeek: `tools[22].type: unknown variant 'web_search', expected 'function'`

Reported live on v0.10.34 by Nick, provider **deepseek**, model
**deepseek-flash** (the zai-coding-plan line in his paste was the stale
startup banner — the first brief named the wrong provider; corrected
before anything was built). Branch `asb/wasm-policy-fix`, one commit on
main `cf3f4a39`. Nothing pushed.

    HTTP 422: Failed to deserialize the JSON body into the target type:
    tools[22].type: unknown variant 'web_search', expected 'function'

## Trace

The error is DeepSeek's own deserializer: its chat-completions endpoint
accepts `function` tools and its own `deepseek_web_search` variant — never
the GLM-shaped `{'type': 'web_search', 'web_search': {'enable': true}}`.
`tools[22]` is the entry appended last, by `GenerationOptions.openAi()`
(`generation_options.dart`), which is the builder that fired.

- The gate, `generationFor` (`configured_provider.dart`):
  `webSearch = isOfficialDeepSeekEndpoint(baseUrl) ? settings.webSearch == true
  : descriptor.supportsWebSearch`. The deepseek descriptor has
  `supportsWebSearch: true` (`builtin_descriptors.dart:138`), so on ANY base
  URL that is not `api.deepseek.com` — a proxy, a gateway — the descriptor
  flag fired **unconditionally**.
- The DeepSeek path did not gate it: `openai_compatible_provider.dart` adds
  `{'type': 'deepseek_web_search'}` only for flash models in thinking mode
  and keyed the GLM entry's exclusion on the official host
  (`includeLegacyWebSearch: !isOfficialDeepSeekEndpoint(baseUrl)`, which
  only arrived in a9d73703, first in v0.10.35).
- So, both ways covered since the config is not visible to me:
  - **v0.10.34 and earlier** (what Nick ran): the GLM entry rode whenever
    `webSearch` was true — an explicit `web_search = true` on the official
    endpoint, or the descriptor flag on any non-official route.
  - **main since v0.10.35**: the official endpoint is excluded; the GLM
    entry still rides for a DeepSeek route whose base URL is not the
    official host.
- Other descriptors with `supportsWebSearch: true`: only DeepSeek
  (`:138`) and GLM (`:230`). A configured provider inherits the builtin's
  flag or declares its own (`provider_config.dart`).

## Fix — endpoint-aware, settings-gated, shape-aware

- `ProviderDescriptor.supportsWebSearchOn(url)` (beside the existing
  `passesBackReasoningFor(url)`): the claim holds only on the routes it was
  verified on — `webSearchVerifiedOn`: the chat-completions routes of
  **open.bigmodel.cn** and **api.z.ai** under `/api/paas/v4`
  (https://docs.z.ai/guides/tools/web_search, checked 2026-10). NOT the
  coding-plan gateways (`/api/coding/paas/v4`, `function` tools only), NOT
  DeepSeek.
- `generationFor`: an explicit `web_search` setting is the user's call —
  `true` on, `false` off, any route. Unset → `descriptor.supportsWebSearchOn(
  baseUrl ?? settings.baseUrl ?? descriptor.baseUrl)`. Official DeepSeek
  therefore stays explicit-only — unchanged for users who did not enable
  it — and so does every proxy in front of it.
- The SHAPE follows the API the route speaks, not only the official host:
  `ProviderDescriptor.deepSeekWebSearch` (true for DeepSeek, inherited by a
  configured `[providers.deepseek]` table) is passed to
  `OpenAiCompatibleProvider`, whose search path now keys on
  `officialHost || deepSeekWebSearch`: a DeepSeek route behind a proxy with
  web search on gets `deepseek_web_search`, never the GLM entry. The other
  DeepSeek behaviors (reasoning pass-back, thinking, prompt-cache prefix)
  stay keyed on the official host.

Decision surfaced: an explicit `web_search = true` on an unverified route
is honoured (the brief left the semantics to me) — it is the one way a user
can turn search on for a route this build has not verified, and the shape
is then the provider's own. The GLM-shaped entry is auto-enabled on exactly
the verified routes.

## Verified locally

| Suite | Result |
| --- | --- |
| `apps/tina_cli/test/web_search_gate_test.dart` (new, 6) | the regression — deepseek behind a proxy base URL + a function tool → `['function']` only; official endpoint: nothing without the setting, `deepseek_web_search` with it; proxy + explicit → `deepseek_web_search`; GLM on the verified route → `web_search`; GLM coding-plan gateway → nothing by default, the entry when enabled; explicit `false` wins on a verified route |
| `packages/tina_llm/test/web_search_test.dart` (+3, 12 total) | DeepSeek behind a proxy with the flag → `deepseek_web_search`; a route nobody vouched for keeps the generic entry; `webSearchVerifiedOn` / `supportsWebSearchOn` over verified, coding-plan, DeepSeek, OpenAI, http and garbage URLs |
| `packages/tina_llm`, `apps/tina_cli`, `tina_providers` | full suites — see the commit message |
| analyze | clean in `tina_llm`, `tina_cli` |

## CI must confirm

Nothing here needs the wasm runtime (the gate and the shape are engine and
composition-root code, both VM-tested). The live check: a tools-bearing
request on provider deepseek, model deepseek-flash, with and without
`web_search`, on the official endpoint and behind Nick's proxy.
