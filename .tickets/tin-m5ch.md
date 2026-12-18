---
id: tin-m5ch
status: open
deps: []
links: []
created: 2026-12-18T06:40:00Z
type: bug
priority: 1
assignee: tina
tags: [llm, provider, mistral, wire, classification, json, reasoning]
---
# Mistral wire: reasoning models stream `delta.content` as typed chunks — chopped answer starts, invalid classifier JSON

Reported by Nick on provider **mistral**, model **mistral/mistral-5-flash**
(v0.10.38): (1) the start of every agent response was chopped off; (2) every
auto-approval failed with "classifier returned an invalid JSON decision".
Branch `asb/mistral-wire-fixes` from main `38dc00bc` (v0.10.38), two
commits, one per symptom: `c4d1cec7` (the wire), `20c12815` (the
classifier), this ticket last. Nothing pushed. Brief:
`/tmp/mistral_brief.md`.

## What the docs said (docs.mistral.ai, read 2026-12-18)

- **Reasoning → Streaming** (`/inference/conversations/reasoning`): "When
  streaming, `delta.content` changes shape during the response:
  1. Thinking phase: `delta.content` is a list containing a `ThinkChunk`;
  2. Transition: a single list containing both a closing `ThinkChunk` and
     the first `TextChunk`;
  3. Answer phase: `delta.content` is a plain string." A `ThinkChunk` is
  `{"type":"thinking","thinking":[{"type":"text","text":"…"}]}`, a
  `TextChunk` `{"type":"text","text":"…"}`. With `reasoning_effort: "none"`
  the thinking chunk is omitted and content is a plain string throughout.
- **Multi-turn** (same page): "always replay the full assistant message
  (including `ThinkChunk`) back into the message history. Dropping the
  reasoning trace across turns degrades model performance."
- **JSON mode** (`/inference/conversations/structured-output/json-mode`):
  `response_format: {"type":"json_object"}` "ensures that the model's
  response is formatted as a valid JSON object regardless of the content of
  the prompt".
- **Custom Structured Outputs** (…/structured-output/custom):
  `response_format: {"type":"json_schema","json_schema":{"schema":…,
  "strict":true}}`.
- **Mistral 5 Flash** (`/models/mistral-5-flash`): "Output modalities:
  Text, Reasoning"; features list Chat Completions, Function Calling,
  Structured Outputs. Released 2026-12-17, Public Preview, 1M context,
  256K max output. Reasoning on by default is what produced the shapes
  above (tina sends `reasoning_effort` only when configured).

## Quirk 1 — the chop (commit `c4d1cec7`)

`ChatCompletionsBuilder.applyFrame`
(`packages/tina_llm/lib/src/openai_compatible_provider.dart:117-121` before
the fix) read only `content is String`, and knew reasoning only as
`delta.reasoning_content` (:111-116). Mistral's thinking phase — a list —
was dropped whole, and the transition frame's list carries **the first
piece of every answer** with it. For the permission judge that piece is the
`{"` of the decision JSON → `"ALLOW","reason":…` → invalid JSON, every
time. **One root cause, both symptoms.** The brief's other candidates were
traced and are not it: text in the role-only first delta was already read,
nothing trims leading content, and the jsonObject path only prefixes the
system prompt of structured requests.

Fix: `applyFrame` reads `delta.content` by shape — a string as before, a
list chunk by chunk (`thinking` parts as reasoning through the same
emitters the string path uses, `text` as text, anything else ignored). The
builder's buffers, `endError`'s diagnosis and the completion keep their
shape; Mistral's thinking now shows as a reasoning block.

Fixture (`tina_llm/test/mistral_chunk_list_test.dart`, 4, documented shapes;
red on main): reasoning → transition → answer with a fence-wrapped block
assembled whole; a classifier decision whole JSON; a non-reasoning stream
(text in the first delta) unchanged; unknown chunk types ignored.

**Follow-up, not in these commits:** replay the assistant message with its
`ThinkChunk` on later turns as the docs ask. This wire passes reasoning back
only for DeepSeek (`reasoning_content`); Mistral wants `content` as the
chunk list (`[{"type":"thinking",…},{"type":"text",…}]`). A request-shape
change of its own, keyed on the Mistral route.

## Quirk 2 — the classifier's strictness (commit `20c12815`)

Three model-JSON parsers decoded the whole answer with a bare `jsonDecode`
(`permissions.dart:343`, `command_regex.dart:172`,
`input/category_learner.dart:185`), under a deliberate rule from f10bbfa8:
"Never extract a verdict from prose." With the chop fixed, Mistral in JSON
mode is documented to return a valid object — but a fence or "Here is the
decision:" from a smaller model would still fail every approval.

Decision surfaced: the rule is relaxed **narrowly**, by the brief. One
extractor (`classification/lib/src/shared/model_json.dart`,
`modelJsonObject`): the answer must carry exactly **one** JSON object —
bare, fenced, or embedded in prose (a string-aware brace scan; braces in
strings do not count, nested objects are part of the one, an array is not an
object). No object, or several, is `null`: ambiguity is never resolved by
picking — a model that shows an example and then the decision has two
objects, and choosing between them would be a guess with a permission behind
it. The object is parsed, not trusted: every caller's shape validation is
unchanged. The 18-case "never extracts permission from ambiguous prose" list
is unchanged and still rejected (the fenced 1-key decision among them).

Structured output: the judge already rides `json_object` on Mistral (the
wire adds `json_schema` strict only for live-verified hosts — today
`api.openai.com`). Mistral **documents** strict `json_schema` and Mistral 5
Flash lists Structured Outputs; promotion is a one-line host entry after a
live check (below).

Tests: `classification/test/model_json_test.dart` (new, 8); permissions
(4 wrapped decisions parse with the assessment intact, 3 wrapped-but-invalid
fail cleanly after the one retry); command_regex and category_learner accept
a fenced / prose-wrapped valid reply, malformed lists unchanged.

## Verified locally

| Suite | Result |
| --- | --- |
| `tina_llm` | 78/78 (4 new) |
| `classification` | 333/333 (14 new) |
| `tina_mode` | 68/68 — the approval path through the relaxed judge |
| `tina_cli` classification / classification_views / approval_approver / approval_channel / approval_grants / mode_policy / tool_call_format / provider_reload | 49/49 |
| analyze | clean in `tina_llm`, `classification`, `tina_cli` |

## CI must confirm

- **Live, on mistral-5-flash with reasoning on**: an agent reply's first
  words are present in the transcript and the thinking shows as a reasoning
  block; an auto-approval returns a verdict (the session log's
  `permission` diagnostics show `answer_characters` ≈ the whole decision).
- **Live, structured output**: send the judge's request with
  `response_format: json_schema, strict: true` to `api.mistral.ai`; if it
  is honored (no 400, schema-valid reply), add `api.mistral.ai` to
  `_verifiedJsonSchemaHosts` so the judge stops relying on `json_object` +
  extraction there.
- The Mistral descriptor's catalogue lists only `mistral-large-latest`;
  `mistral-5-flash` (1M context, 256K output, Public Preview) is served
  through the models.dev catalogue — confirm the output limit fitted for it
  is sane for a 1M-context model (`outputLimitFor` caps at 256 000).
