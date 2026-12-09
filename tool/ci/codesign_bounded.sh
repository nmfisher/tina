#!/bin/sh
# Retry failed or stalled signing attempts. Sample the first stall before
# terminating codesign so the release log shows where it was waiting.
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
sampled=false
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
    echo "codesign: $LABEL: attempt $attempt hit the ${BOUND}s bound" >&2
    if [ "$sampled" = false ]; then
      sampled=true
      if sample "$pid" 5 -file "$log.sample"; then
        cat "$log.sample" >&2
      fi
    fi
    kill "$pid" 2>/dev/null || true
    sleep 2
    kill -9 "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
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
  sleep 15
done
