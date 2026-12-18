---
id: tin-3mpt
status: open
deps: []
links: [tin-o2ut]
created: 2026-12-18T02:16:53Z
type: bug
priority: 1
assignee: tina
tags: [llm, provider, policy, deepseek, headless, retry]
---
# A clean stop with no content must retry, then fail loudly — never end as a blank turn

Reported by Nick on a headless deepseek run (provider **neuralwatt**, model
**deepseek-ai/DeepSeek-V4.1-Flash**): input 303,967 tokens, the response came
back `finish_reason=stop`, `DONE=true`, output=586, reasoning chars=0 — no
text, no tool calls — and tina "just stopped". Branch
`asb/empty-completion-recovery`, one commit on main `1223dfb1` (v0.10.37).
Nothing pushed. Brief: `/tmp/empty_completion_brief.md`.

## What the code did before (traced, then reproduced)

The diagnostic Nick quoted is `ChatCompletionsBuilder.endError`
(`tina_llm/lib/src/openai_compatible_provider.dart`): on `[DONE]` with no text
and no tool call it yields a `StreamError(providerCode: 'empty_completion',
transient: true)` carrying model, finish reason, requested max_output, usage
in/out and reasoning chars. So the wire already classified the failure. What
happened next depended on the wire — and neither path retried:

1. **OpenAI-compatible wire (Nick's).** In `provider_policy.dart` the error is
   `transient` → `retryable`, `recoverable` — but the shared recovery needs
   `reasoned` (false here: no reasoning arrived), `stream_stalled` does not
   match, and on a single-member pool `attempt + 1 == attempts` → the error
   was forwarded **after one attempt**. A multi-member pool failed over once to
   the next member, then stopped. The engine ended the turn `StopReason.error`,
   `detail: 'provider error: <diagnostic>'`; the headless CLI prints it as a
   `tina:` notice on stderr and records `stop_reason: "error"` in the status
   file. One sample, no retry — and for a 300k-token prompt a single empty
   sample is a coin flip the caller had no way to ask tina to retry.
2. **A wire that delivers the empty reply as a completion** (Anthropic
   `end_turn` with no content: `MessageComplete(content: [])`). Nothing
   classified it — `classifyEmptyCompletion` existed in `tina_core` "for pool
   failover and agent recovery" with **no callers**. The policy forwarded the
   empty completion (`MessageComplete` set `published = true`), the engine
   appended an empty assistant message and ended **`StopReason.complete`,
   `detail: ''`** — a literally silent blank turn. Reproduced before the fix
   through `AgentLoop`: `calls=1 stop=complete detail="" messages=2`. This is
   the "treated it as an empty turn and ended silently" shape, verbatim.
3. Gemini (`build()` returns null on empty) surfaces it as `'provider stream
   ended without completion'` — a misdiagnosis as a transport cut. Unchanged
   here; see follow-ups.

## Classification

An **empty completion** is a response that ended cleanly (`finish_reason=stop`
/ `[DONE]`, or a completion whose blocks are all blank text) with **no text,
no reasoning and no tool call**. It is distinct from:

- **reasoning-only** — reasoning was observed (`reasoning_only`, or a
  completion with `classifyEmptyCompletion(..., reasoningObserved: true)`):
  the model produced something; the existing shared recovery owns it;
- **output-limit truncation** — `finish_reason=length`/`max_tokens`: the
  existing output-limit path owns it, with or without reasoning;
- **filtered** — `content_filter`/`refusal`/`safety`: `requiresUserAction`,
  terminal, unchanged.

Recognised at the policy in both shapes: the wire's `providerCode ==
'empty_completion'`, and a `MessageComplete` that
`classifyEmptyCompletion` (now with its first caller) marks `transient` —
which the policy **holds back instead of publishing** (the engine would
otherwise end the turn on it), deciding at the end of the stream.

## Retry with its own budget

- `RequestLimits.emptyResponseRetries`, config key `limits.empty_response_retries`,
  setting `tina/providers/empty_response_retries` ("Empty-response retries"),
  **default 2**, `applyAt: nextRequest`; live via `updateLimits` like the 429
  budget. **0** makes the first empty completion terminal — still loud.
- **Same request, no nudge.** The resend carries the previous attempt's system
  prompt and messages byte for byte (a recovery instruction already present
  from an output-limit retry stays; nothing is added — a "continue" message
  risks loops, per the brief). Tested: `systems[2] == systems[1]`, no
  `continue`. No backoff: the request gate's spacing still applies, and the
  provider may serve a different sample on the next call.
- Per **request** (one `send`), like `rateLimitRetries` and the shared
  recovery beside it; a tool-calling turn's next step starts with the budget
  whole. Pool rotation follows the 429 retry's: the next member serves the
  retry, the empty member is not re-asked first.
- Each retry emits one notice: `empty response - attempt 2/3: the model
  stopped without text, reasoning or a tool call; resending the same
  request.` Cancellation after the notice never re-requests; the spend
  preflight refuses a retry like every other (`session token budget
  exhausted`, `requiresUserAction`).

## Fail loudly after the budget

The terminal `StreamError` is the wire's diagnostic **verbatim** — model,
`finish_reason`, requested `max_output`, `usage input=… output=…`, `reasoning
chars=…` — followed by `Empty response on 3 of 3 attempts
(empty_response_retries=2); the turn fails here instead of ending as a blank
reply. Re-prompt the turn, or restart the run, once the provider is serving
content.` `providerCode: 'empty_completion'`, `transient: true`, no usage
(every attempt was booked once already; nothing downstream can book again).
The turn ends **`StopReason.error`**, `detail: 'provider error: …'`,
`TurnEndedEntry.reason: error`, **no assistant message in the transcript**.
For the headless CLI that is a `tina:` notice on stderr, `stop_reason: "error"`
plus the full `detail` in `<store>.status`, and the command's priced exit code
— distinguishable from a completion by all three. A held Anthropic-wire
completion becomes the same shape with what the policy knows
(`requested max_output=unknown` — no wire reports it at this layer;
`CompletionDiagnostics.outputLimit` is read when one does; `reasoning
chars=0` is known because reasoning observed would have classified it
reasoning-only).

## Precedence implemented (no double-booking, no loop)

1. **One attempt, one classification**, most specific first: length/max_tokens
   → output limit; content_filter/refusal → filtered; reasoning observed →
   reasoning-only; else a clean stop with nothing usable → empty completion.
   No attempt spends two budgets.
2. **The empty budget is consulted after the 429 loop and the shared
   recovery**, and never re-arms `recovered`; neither the recovery nor a 429
   resets it. So per request the extra attempts are bounded by
   `1 (shared) + rate_limit_retries + empty_response_retries`, each counter
   monotonic — a second reasoning-only after the recovery is terminal, a
   third empty after two retries is terminal. Pinned:
   429 → empty → empty → **answer** (both empty retries still available, one
   wait); empty → 429 → answer (429 budget intact); reasoning-only → empty →
   **answer** (empty budget after the recovery); reasoning-only → empty →
   reasoning-only → **terminal** (recovery not re-armed); empty →
   reasoning-only → **answer** (empty retry did not spend the recovery);
   output-limit → empty → **answer** (instruction unchanged on the retry).
3. **Nothing published is replayed**: whitespace text deltas before an empty
   stop stay terminal (the invariant every other path keeps).
4. **Usage**: each attempt booked exactly once — the held completion's usage
   too (`settle` is per attempt and idempotent); sums pinned at
   3 × (303,967 + 586). The terminal error carries no usage.

Decision surfaced: an empty completion **after** a reasoning-only or
output-limit retry does use the empty budget (a different failure: the model
returned nothing at all, not a truncated thought) — bounded as above, and the
brief's "fail loudly" is reached either way.

## Verified locally

| Suite | Result |
| --- | --- |
| `plugins/tina_providers/test/empty_completion_recovery_test.dart` (new, 27) | the brief's four: empty → retry → answer (no failure published, same body, both booked); empty × 3 → loud failure with model/finish_reason/max_output/usage/reasoning fields + attempt count, no completion published; 429 → empty × 2 → answer (empty budget intact; reverse too); reasoning-only, output-limit, filtered and whitespace-published paths unchanged. Plus: held no-block completion retried / never published / blank text counts; turn-level — exhausted → `StopReason.error`, no assistant message, `TurnEndedEntry.reason: error` on both wire shapes, recovered → `complete` with the answer; precedence matrix above; budget 0 / 4 / live / per request / pool rotation; cancellation; spend cap; setting parse, registration, `applyAt` |
| `plugins/tina_providers` full suite | 95 passed (68 existing + 27) |
| `apps/tina_cli/test/scoped_settings_test.dart`, `settings_management_test.dart` | 40 passed — the new setting rides `providerLimitSettings` into the catalog; `RequestLimits.fromMap(table('limits'))` picks the key up with no composition-root change |
| analyze | clean in `tina_providers`, `tina_cli` |

## CI must confirm

- `plugins/tina_providers` suite (95) and the `tina_cli` settings suites on
  the runner.
- The wasm component compiles with the new `RequestLimits` field (the embedded
  factory builds limits from the live config table; blocked locally by the
  pre-existing `dart_notcurses` ABI error, as on #126).
- Live, against Nick's neuralwatt deepseek route when it serves an empty stop:
  a headless `tina run` shows `stop_reason: "error"` and the diagnostic with
  `Empty response on 3 of 3 attempts` in `<store>.status`, a non-zero exit,
  and two `empty response - attempt n/3` notices; a run that recovers on the
  second sample completes with one notice. `/settings` lists "Empty-response
  retries" (default 2).

## Not changed — follow-ups

- Gemini's empty `STOP` still surfaces as `provider stream ended without
  completion` (a Gemini `endError` would classify it; then the policy's
  budget applies with no further change).
- The Anthropic-wire synthesized diagnostic has no `max_output`; populating
  `CompletionDiagnostics.outputLimit` on that wire would complete it.
