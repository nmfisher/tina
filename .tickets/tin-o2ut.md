---
id: tin-o2ut
status: open
deps: []
links: [pr2-dart2wasm-ffi]
created: 2026-12-17T00:00:00Z
type: bug
priority: 1
assignee: tina
tags: [llm, wasm, provider, generation, output-limit]
---
# The wire sent max_tokens=8192 while the Generation panel showed "Automatic (1,048,560)"

Reported on the released v0.10.33 wasm host, `deepseek-ai/DeepSeek-V4.1-Flash`
on an OpenAI-compatible provider. Branch
`asb/wasm-provider-and-toggle-fixes`, commit `07fba06f`. Nothing pushed.

## Diagnosis (each step checked against the code, then reproduced)

The brief's trace held up to the descriptor; the descriptor was never the
divergence.

- The panel reads `descriptor.models[config.model].maxOutput` with the BARE
  wire name (`config_settings_management.dart:495,538`) — the
  catalogue-corrected 1 048 560. Both wasm roots
  (`packages/libraries/tina_wasm/bin/{tui,engine}.dart`) call
  `SessionAssembly.start` with no descriptors, so the engine's list is the
  same `configuredDescriptors()` as the panel's.
- **The divergence is the model string.** The picker hands the host
  `provider/model` references (`tina_settings.dart:336`; a profile switch
  passes its leg reference whole too — `assembly.dart:474-477,577-579`).
  `configuredPolicy` resolves the reference for the configured path
  (`configured_provider.dart:270-277`) but handed it WHOLE to the injected
  — embedded/wasm — factory (`configured_provider.dart:282`,
  `override(model)`). So `generationFor` looked the catalogue up by
  `deepseek-ai/DeepSeek-V4.1-Flash`, missed (keys are wire ids), and fell to
  `config.maxOutputTokens` — the hardcoded 8192 (`generation_options.dart:5`,
  `request.dart:59`, `assembly_config.dart:83`) — and the provider sent the
  prefix to the server as the model's name.
- Reproduced before the fix: with the bare name the test's stand-in carried
  the catalogue value; with the reference it carried
  `model: "deepseek-ai/…"` and `max_tokens: 8192`.
- Second gap on the same leg: the embedded factory held the FIRST
  `TinaConfig` object (`assembly.dart:361-367`, the plain file load, before
  the stack's effective document at `:405`), so a provider setting changed
  later — a `max_output` from the Generation panel — reached the panel and
  never the wire.
- Third: no cap, no fit to the context window, 8192 as the fallback on
  every wire.

## Fix (opencode semantics, one derivation)

- `apps/tina_cli/lib/src/assembly_config.dart` — `outputLimitFor` /
  `outputGenerationFor`: the provider's explicit `max_output` (sent as set);
  else the catalogue-corrected limit capped at 256 000, fitted per request to
  the room the prompt leaves (`min(limit, context − input)`, floor 1024);
  else the config's explicit top-level `max_tokens` (a fallback — the
  existing "provider, model, then global" order is kept — sent as set);
  else null. `TinaConfig.maxOutputTokens` is now the explicit key or null:
  no default stands in for the catalogue.
- `packages/tina_llm/lib/src/generation_options.dart` — the limit is
  resolved and nullable; `fitOutputToContext`/`contextWindow` carry the
  fit; each wire applies it at the request. Anthropic always sends
  `max_tokens` (fitted, else 32 000 — the protocol requires it); the
  OpenAI-compatible and Gemini wires OMIT the field when nothing is
  derivable, because the server's default beats any guess. The estimator is
  the context budget's gauge (`estimateRequestTokensUtf8`, UTF-8 bytes / 4,
  the safe direction) over the final body minus the limit field; the three
  providers now compute the limit LAST, after structured-output fields are
  added, so a JSON schema counts as prompt. The 8192 defaults are gone from
  `GenerationOptions`, `requestBody` and `geminiBody`.
- `configured_provider.dart` — the override branch passes the WIRE model;
  `configuredEmbeddedProvider` takes `currentConfig` and resolves every
  request against the assembly's live effective configuration
  (`assembly.dart` passes `() => resolved`); the Wasm gateway override
  derives its limit the same way.
- One source of truth for the panel: `GenerationForm.automaticOutput` is
  `outputLimitFor(...)` — the number the wire starts from — or the Anthropic
  fallback, or null ("Automatic (the server default)") when the wire omits
  it; the settings catalogue's default uses the same derivation.

Decisions surfaced:
- Precedence kept as it was (provider → model → global); only the
  hardcoded 8192 tail is gone. An earlier draft promoted the global
  `max_tokens` above the catalogue; the existing precedence test caught it.
- Gemini omits the field too when nothing is derivable (its API allows it),
  consistent with the OpenAI-compatible rule.
- The Anthropic 32 000 fallback follows the brief; a model whose real
  output ceiling is lower would reject it — but so would any guess, and the
  catalogue-corrected path now supplies the real limit for known models.

## Verified locally

| Suite | Result |
| --- | --- |
| `apps/tina_cli/test/provider_output_limit_test.dart` (new, 7) | all pass — the embedded leg through the real scheduling policy with a `provider/model` reference sends the wire model and 256 000 (1 048 560 capped); fitted to `20000 − input` and floored at 1024; OpenAI-compatible omits / Anthropic sends 32 000 when nothing is derivable; an explicit `max_output` wins and is sent as set; the live configuration is read |
| `packages/tina_llm/test/generation_options_test.dart` (new, 5) | all pass — the unit rules on the three wire bodies |
| `packages/tina_llm` | 65 / 65 |
| `apps/tina_cli` | 591 passed; `restart_terminal_test` "default backend, ANSI fallback…" fails identically on an untouched checkout in this container — environmental |
| `packages/plugins/tina_providers` | 68 / 68 |
| `packages/tina_tui` | 69 / 69 |
| analyze | clean in every touched package and the consumers (`tina_wasm`, `classification`, `tina_compaction`, `tina_dynamic_context`) |

Pins updated to the new contract: the precedence table (null when nothing is
derivable, the 256 000 cap, an explicit setting is not capped); the default
Anthropic 32 000 and the omitted fields on the other wires; three tests that
asserted the embedded factory receives the reference whole — it now
receives the wire model, as the configured leg always did (judgment
diagnostics still name the configured leg).

## CI must confirm

- The wasm compositions (`bin/tui.dart`, `bin/engine.dart`) compile and boot:
  the embedded factory's signature gained a parameter and the model string it
  receives changed.
- A real request against the reported provider: `max_tokens` 256 000 or
  less, and `model` without the provider prefix.

## Result

The panel's number and the wire's number come from one derivation; the
prefix no longer leaks to the server; an explicit setting always wins; no
wire guesses 8192.
