#!/usr/bin/env python3
"""Live check: does Mistral honor `response_format: json_object`?

`tin-m5ch` recorded that Mistral documents JSON mode and lists Structured
Outputs for mistral-5-flash, but the capability was never verified live
before being relied on (the judge rides `json_object` on Mistral). This
sends ONE minimal request and reports what came back: the HTTP status,
whether the answer is a JSON object, and the answer itself.

Secrets: the key is read from the environment at runtime — MISTRAL_API_KEY
— and never written anywhere: not to a file, not to argv, not to the
output. Nothing here prints request headers. If the variable is absent
the script says so and exits 2: the capability stays unverified rather
than assumed.

Usage (from the repository root):
    MISTRAL_API_KEY=... python3 tool/mistral_json_mode_check.py
    MISTRAL_API_KEY=... python3 tool/mistral_json_mode_check.py --schema

--schema sends the second probe from the ticket instead: the judge's
decision shape under `response_format: json_schema, strict: true`, the
one-line host promotion (`_verifiedJsonSchemaHosts`) if it is honored.
--model picks the model (default mistral-5-flash).
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.request

API = "https://api.mistral.ai/v1/chat/completions"
DECISION_SCHEMA = {
    "type": "object",
    "properties": {
        "decision": {"type": "string", "enum": ["ALLOW", "DENY", "ASK"]},
        "reason": {"type": "string"},
    },
    "required": ["decision", "reason"],
    "additionalProperties": False,
}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--schema", action="store_true",
                        help="probe json_schema strict instead of json_object")
    parser.add_argument("--model", default="mistral-5-flash")
    args = parser.parse_args()

    key = os.environ.get("MISTRAL_API_KEY")
    if not key:
        print("no MISTRAL_API_KEY in the environment: capability unverified "
              "(nothing was sent)")
        return 2

    if args.schema:
        prompt = ("Decide whether the shell command `ls -la` may run in the "
                  "workspace. Answer with a decision and a one-line reason.")
        response_format = {"type": "json_schema",
                           "json_schema": {"name": "decision",
                                           "schema": DECISION_SCHEMA,
                                           "strict": True}}
    else:
        prompt = ("Return a JSON object with exactly the keys \"ok\" (boolean) "
                  "and \"model\" (string, your model name). No prose.")
        response_format = {"type": "json_object"}

    body = json.dumps({
        "model": args.model,
        "messages": [{"role": "user", "content": prompt}],
        "response_format": response_format,
        "max_tokens": 200,
    }).encode()
    request = urllib.request.Request(
        API, data=body, method="POST",
        headers={"Content-Type": "application/json",
                 "Accept": "application/json",
                 # The key lives in this process's memory and this header
                 # only; it is never logged, echoed or written.
                 "Authorization": "Bearer " + key})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            status = response.status
            text = response.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as error:
        status = error.code
        text = error.read().decode("utf-8", "replace")
    except OSError as error:
        print(f"request failed: {type(error).__name__}")
        return 1

    print(f"model={args.model} response_format={response_format['type']}"
          f"{' strict' if args.schema else ''} -> HTTP {status}")
    try:
        payload = json.loads(text)
    except json.JSONDecodeError:
        print("response body is not JSON:", text[:300])
        return 1
    message = (payload.get("choices") or [{}])[0].get("message", {})
    content = message.get("content")
    if isinstance(content, list):  # typed chunks: text parts carry the JSON
        content = "".join(part.get("text", "") for part in content
                          if isinstance(part, dict))
    print("content:", repr(content)[:300])
    print("finish:", (payload.get("choices") or [{}])[0].get("finish_reason"))
    if status != 200:
        print("error body:", text[:300])
        return 1
    try:
        parsed = json.loads(content or "")
        ok = isinstance(parsed, dict)
    except json.JSONDecodeError:
        ok = False
    print("answer is a JSON object:", ok)
    if args.schema and ok:
        shape = (set(parsed) == {"decision", "reason"}
                 and parsed.get("decision") in {"ALLOW", "DENY", "ASK"})
        print("answer matches the decision schema:", shape)
        print("PROMOTE api.mistral.ai to _verifiedJsonSchemaHosts" if shape
              else "NOT promoted: shape not honored")
        return 0 if shape else 1
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
