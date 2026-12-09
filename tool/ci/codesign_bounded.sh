#!/bin/sh
# codesign with a bound. v0.10.23's release run hung for 2+ hours — twice —
# in the wasm runner's `codesign --timestamp`: Apple's timestamp server
# wedged for that request, while the same server answered the add-on's
# codesign minutes earlier, and codesign has no useful timeout of its own.
# This runs codesign in the background, polls it, kills it at the bound and
# retries, up to N attempts; a nonzero exit retries too (a wedged timestamp
# server can surface as one), and the last attempt's failure propagates.
#
# usage: codesign_bounded.sh <label> <bound-seconds> <attempts> -- <codesign args...>
# env:   CODESIGN (default codesign) — the binary to run; a scratch CODESIGN_LOG
#        dir for the per-attempt logs (default $TMPDIR)
set -u
LABEL="$1"; BOUND="$2"; ATTEMPTS="$3"; shift 3
[ "${1:-}" = "--" ] && shift
CODESIGN="${CODESIGN:-codesign}"
LOGDIR="${CODESIGN_LOG_DIR:-${TMPDIR:-/tmp}}"
case "$BOUND" in ''|*[!0-9]*) echo "codesign_bounded: the bound must be seconds (got '$BOUND')" >&2; exit 2 ;; esac
case "$ATTEMPTS" in ''|*[!0-9]*) echo "codesign_bounded: attempts must be a number (got '$ATTEMPTS')" >&2; exit 2 ;; esac
attempt=1
while :; do
  log="$LOGDIR/codesign-$attempt.log"
  "$CODESIGN" "$@" > "$log" 2>&1 &
  pid=$!
  waited=0
  while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt "$BOUND" ]; do
    sleep 2
    waited=$((waited + 2))
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    sleep 2
    kill -9 "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    echo "codesign: $LABEL: attempt $attempt hit the ${BOUND}s bound (the timestamp server); its output so far:" >&2
    sed 's/^/    /' "$log" >&2 || true
    rc=timeout
  else
    wait "$pid" && rc=0 || rc=$?
    cat "$log"
    [ "$rc" -eq 0 ] && exit 0
    echo "codesign: $LABEL: attempt $attempt exited $rc" >&2
  fi
  if [ "$attempt" -ge "$ATTEMPTS" ]; then
    echo "codesign: $LABEL: giving up after $attempt attempts" >&2
    exit 1
  fi
  attempt=$((attempt + 1))
  # A wedged server may clear; a short backoff before asking again.
  sleep 15
done
