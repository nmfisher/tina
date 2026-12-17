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

## Confirmed root cause — TWO bugs (supersedes the single-cause traces below)

Nick's hypothesis, verified in code and reproduced by a test. His session:
config `zai-coding-plan/glm-5.3-flash`, then a mid-session switch to
`deepseek-flash` (the stale zai banner in the paste was real after all).

**Bug A — the model switch never switched the provider.**
`host.dart:574-589` `switchModel(model)` calls `providerFactory(model)` and
replaces the loop's provider: only the model string moves. On the embedded
(wasm) leg the factory (`configured_provider.dart`, `configuredEmbeddedProvider`)
built the provider for `providerOf(current)` — the session's ORIGINAL
config provider — and never looked at the reference's prefix; 07fba06f had
the policy strip the prefix and hand over the bare wire model, which fixed
the catalogue lookup and made a provider switch impossible by construction.
So `/model deepseek/deepseek-flash` on a zai-coding-plan session kept the
zai route with model `deepseek-flash`; `generationFor` resolved against the
zai descriptor — web search on (Nick's explicit `web_search` for GLM on that
plan) — and `openAi()` appended the GLM-shaped entry; the gateway's
DeepSeek backend accepts `function` tools only → the exact 422.

**Bug B — web search on the coding-plan route.**
`builtin_descriptors.dart:230` `supportsWebSearch: true` is verified for the
bigmodel chat-completions endpoint only, and the gate
(`configured_provider.dart`, `generationFor`) applied the descriptor flag on
every non-official-DeepSeek route. Fixed in `31455cf4`: `supportsWebSearchOn(
url)` holds the claim to the verified routes (`/api/paas/v4` on
open.bigmodel.cn / api.z.ai); an explicit `web_search` setting is the user's
call on any route — the confirmed brief's option 1. For a configured
`zai-coding-plan` the descriptor flag mirrors its own `web_search` key
(`provider_config.dart:186`, no builtin to inherit), so without the key
nothing ever rides there, with it the entry rides for every model on that
provider by the user's choice.

**Fix A.** One resolver, `resolveModelReference(config, reference)`
(`configured_provider.dart`), used by the scheduling policy AND the embedded
factory. Semantics: a `provider/model` reference whose prefix names a known
provider moves BOTH the provider and the model — the rebuilt provider
re-derives its generation options from the NEW provider's descriptor (wire,
base URL, web-search shape); an unqualified reference stays on the session's
provider; a slash-name whose first segment is not a provider (OpenRouter-style
ids) stays whole. The policy hands the factory the reference whole (the
prefix carries the provider); the Wasm gateway override takes the resolved
wire model.

Tests: `apps/tina_cli/test/embedded_model_switch_test.dart` (new, 5), each
request through the real policy and factory: GLM on the coding plan
(`web_search` on, as Nick had it) → `deepseek/deepseek-flash` lands on
`api.deepseek.com` with model `deepseek-flash` and `['function']` only; with
deepseek search enabled → `deepseek_web_search` (the new provider's
dialect); an unqualified reference stays on the session provider; a
non-provider slash-name stays whole; a coding-plan route carries no entry for
any model unless enabled explicitly. Negative control: without the factory
change the switched request still posts to
`https://api.z.ai/api/coding/paas/v4/chat/completions`. The two tests that
record what a fake factory is handed assert the reference again (they had
pinned the bare wire model since 07fba06f).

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
