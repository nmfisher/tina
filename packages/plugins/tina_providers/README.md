# Provider spend

`tina/providers` accounts for each opened provider attempt once. Reported usage
is measured spend, including usage reported with an error; explicit zero usage
stays zero. A failed, truncated or cancelled attempt without reported usage
books an input estimate (UTF-8 request bytes divided by four, rounded up).
Successful replies without usage remain unreported. Estimates are conservative
accounting, not billing receipts, and appear separately in the status strip.

Measured plus estimated spend counts toward session, turn, child and global
ceilings. Queue cancellation and preflight refusals spend nothing. A failed
attempt can exhaust a ceiling before pool failover opens another request.

Every settled attempt is recorded as `usage_recorded` through the loop's single
log writer, including child spend in the parent's global budget. These entries
do not become model messages. Resume uses them for covered turns and falls back
to `turn_ended` usage for older/imported turns, without double counting. Unknown
historical failed spend cannot be recovered. Stores containing the new entries
require this version or newer to resume; v0.9.0 predates this entry type.


Reasoning-only failures can recover once before any answer text or tool call
starts. Output-limit recovery requests brief reasoning while preserving the
configured output cap. It obeys the same gates, cancellation and spend limits;
both attempts are booked. OpenAI-compatible terminal errors preserve the model,
finish reason, requested output limit and reported usage instead of reporting
a generic missing completion. No partial tool arguments become executable.

A pre-publication HTTP 5xx (502, 503, Cloudflare 520, …) is tried on the
other pool members first; when none succeeds, the last member is retried
with backoff on its own per-request budget (`server_error_retries`, default
2; 0 makes the first 5xx surface or fail over immediately), separate from
the 429 budget, the empty-completion budget and the shared recovery. A 5xx
after output has been published stays terminal.

An EMPTY completion — a response that ends cleanly (`finish_reason=stop`,
or `[DONE]`) with no text, no reasoning and no tool call — is not a turn.
The policy resends the same request on its own per-request budget
(`empty_response_retries`, default 2; 0 makes the first one terminal), with
no injected instruction. A wire that delivers the empty reply as a
completion with no usable blocks (Anthropic `end_turn`) has it held back,
never published. Reasoning observed is reasoning-only and `length`/
`max_tokens` is an output limit, so neither existing recovery spends its
budget on an empty completion, and an empty retry never spends theirs;
nothing already published is replayed. After the budget the turn fails
with the wire's diagnostic — model, finish reason, requested output limit,
usage in/out, reasoning chars — plus the attempt count, instead of ending
as a blank reply. Every attempt is booked once; the terminal error carries
no usage of its own.
