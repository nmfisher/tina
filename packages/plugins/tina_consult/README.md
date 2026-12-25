# tina/consult

The raise-a-hand tool: the model asks a human's permission to put ONE
self-contained question to a stronger model, and the answer comes back as
advice. On by default; **no consult model is configured by default** — the
user names one (`/settings` → Models → **Consult model**: `codex`,
`codex/<model>`, `antigravity`), and until then `consult` answers "no consult
model configured" and sends nothing. Never a fallback to another model.

The order is the contract (`lib/src/consult_plugin.dart`):

1. **Validate** — a question, self-contained. A question that leans on
   something only the session has is a tool validation error before any
   approval, with the fix in the message.
2. **A human approves every consult** — a confirmation through the session's
   approval channel (`ModePlugin.request`, `kind: confirmation`,
   `humanOnly: true`): the question and context verbatim, the consult model
   named. Yes/No only — no "always allow", no remembered rule, no
   classifier; `--yolo` does not reach it; a headless run with nobody to
   answer is denied.
3. **One shot** — a trusted standalone `codex exec` or `agy --print`
   runs under macOS Seatbelt or Linux Bubblewrap with a private home
   and network access. Set `CODEX_API_KEY` or `GEMINI_API_KEY` for the
   chosen backend. Each process receives only its own credential and
   isolated runtime settings. The runner refuses to fall back to a
   host launch. See [the CLI setup](../../../README.md#asking-a-stronger-model).
4. **Advice** — the result frames the answer as an external model's advice:
   tina still owns every action, and the model says it consulted. From the
   Nth consult in a turn (`tina/consult/note_after`, 3) a note names the
   count and suggests telling the user directly.

A session or global `tina/consult/command` overrides the preset. Use a
trusted standalone executable with quoted arguments. The prompt goes to
stdin and the answer comes from stdout. Optional standalone `%prompt%`
and `%output%` arguments select argv input and a private answer file.

Settings: `tina/consult/model` (text, empty), `tina/consult/note_after`
(integer, 3, 0 = never). Run: `dart test`.
