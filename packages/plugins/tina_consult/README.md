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
3. **One shot** — the backend CLI runs once with the approved text
   (`lib/src/consult_backends.dart` has the exact command lines): `codex exec
   --sandbox read-only --skip-git-repo-check --ephemeral --color never
   [--model M] --output-last-message <file> "<prompt>"` in an empty temporary
   directory, stdin closed; the answer from the output file, else stdout.
   Credentials are the CLI's own, from the inherited environment; nothing
   here reads, writes or logs a key, and key-shaped text in the answer is
   swept.
4. **Advice** — the result frames the answer as an external model's advice:
   tina still owns every action, and the model says it consulted. From the
   Nth consult in a turn (`tina/consult/note_after`, 3) a note names the
   count and suggests telling the user directly.

Settings: `tina/consult/model` (text, empty), `tina/consult/note_after`
(integer, 3, 0 = never). Run: `dart test`.
