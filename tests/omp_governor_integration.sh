#!/bin/bash
# End-to-end test for ~/.omp/bin/omp-caffeinate.sh without real model traffic.
#
# macOS p_comm comes from an executable's basename: a tiny locally compiled
# busy loop named `omp-test` is a deterministic CPU-active stream. The
# governor watches that exact comm through OMP_CAFF_ROOT_COMM, so real omp
# sessions cannot contaminate the result. Temporary locks isolate this from
# the live PerfUsage governor; caffeinate checks are scoped to each test
# governor's child pid.
set -euo pipefail

GOVERNOR="${GOVERNOR:-$HOME/.omp/bin/omp-caffeinate.sh}"
INTERVAL=1
GRACE=3
MAX_DURATION=4
TIMEOUT=20
TMP="$(mktemp -d)"
GOV_PID=""
FAKE_PID=""

cleanup() {
  [[ -n "$FAKE_PID" ]] && kill "$FAKE_PID" 2>/dev/null || true
  [[ -n "$GOV_PID" ]] && kill -TERM "$GOV_PID" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

if [[ ! -x "$GOVERNOR" ]]; then
  echo "SKIP: governor not installed; set GOVERNOR to run this integration test."
  exit 0
fi

echo "== fake omp workload =="
cat >"$TMP/busy.c" <<'C'
#include <stdint.h>
int main(void) {
    volatile uint64_t x = 0;
    for (;;) { x++; }
}
C
/usr/bin/clang -O0 -o "$TMP/omp-test" "$TMP/busy.c"
"$TMP/omp-test" &
FAKE_PID=$!
sleep 0.2
FAKE_COMM="$(ps -o comm= -p "$FAKE_PID" | tr -d '[:space:]')"
FAKE_COMM="${FAKE_COMM##*/}"
[[ "$FAKE_COMM" == "omp-test" ]] || {
  echo "FAIL: expected comm omp-test, got ${FAKE_COMM:-<empty>}"
  exit 1
}
echo "   pid $FAKE_PID, comm $FAKE_COMM"

echo "== governor (interval=${INTERVAL}s grace=${GRACE}s) =="
OMP_CAFF_ROOT_COMM=omp-test \
OMP_CAFF_INTERVAL=$INTERVAL \
OMP_CAFF_GRACE=$GRACE \
OMP_CAFF_LOCK_DIR="$TMP/lock" \
  "$GOVERNOR" >"$TMP/governor.log" 2>&1 &
GOV_PID=$!

# 1. Active workload must spawn exactly this governor's caffeinate child.
CAFF_PID=""
for ((i=0; i<TIMEOUT; i++)); do
  CAFF_PID="$(ps -axo pid=,ppid=,comm= \
    | awk -v g="$GOV_PID" '$2 == g && $3 == "caffeinate" && pid == "" { pid = $1 } END { print pid }')"
  [[ -n "$CAFF_PID" ]] && break
  sleep 1
done
if [[ -z "$CAFF_PID" ]]; then
  echo "FAIL: governor never spawned caffeinate"
  cat "$TMP/governor.log"
  exit 1
fi
echo "PASS: caffeinate active (pid $CAFF_PID) under streaming load"

# 2. The child must own a real macOS power assertion. Process creation and
# assertion registration are not atomic, so allow the kernel a few seconds.
ASSERTED=false
for ((i=0; i<10; i++)); do
  ASSERTIONS="$(pmset -g assertions)"
  if [[ "$ASSERTIONS" == *"pid $CAFF_PID(caffeinate)"* ]]; then
    ASSERTED=true
    break
  fi
  sleep 1
done
$ASSERTED || {
  echo "FAIL: no pmset assertion for caffeinate pid $CAFF_PID"
  exit 1
}
echo "PASS: sleep assertion held"

# 3. Stop activity; the same caffeinate must die after grace (+ scheduler slack).
kill "$FAKE_PID"
wait "$FAKE_PID" 2>/dev/null || true
FAKE_PID=""
DEADLINE=$((SECONDS + GRACE + INTERVAL + 10))
while ((SECONDS < DEADLINE)); do
  ps -p "$CAFF_PID" >/dev/null 2>&1 || break
  sleep 1
done
if ps -p "$CAFF_PID" >/dev/null 2>&1; then
  echo "FAIL: caffeinate still alive past grace"
  cat "$TMP/governor.log"
  exit 1
fi
echo "PASS: caffeinate released after activity stopped"
echo
echo "== hard maximum while workload stays active (${MAX_DURATION}s) =="
kill -TERM "$GOV_PID"
wait "$GOV_PID" 2>/dev/null || true
GOV_PID=""

"$TMP/omp-test" &
FAKE_PID=$!
OMP_CAFF_ROOT_COMM=omp-test \
OMP_CAFF_MAX_DURATION=$MAX_DURATION \
OMP_CAFF_INTERVAL=$INTERVAL \
OMP_CAFF_GRACE=$GRACE \
OMP_CAFF_LOCK_DIR="$TMP/max-lock" \
  "$GOVERNOR" >"$TMP/max-governor.log" 2>&1 &
GOV_PID=$!
MAX_STARTED=$SECONDS

MAX_CAFF_PID=""
for ((i=0; i<TIMEOUT; i++)); do
  MAX_CAFF_PID="$(ps -axo pid=,ppid=,comm= \
    | awk -v g="$GOV_PID" '$2 == g && $3 == "caffeinate" && pid == "" { pid = $1 } END { print pid }')"
  [[ -n "$MAX_CAFF_PID" ]] && break
  sleep 1
done
[[ -n "$MAX_CAFF_PID" ]] || {
  echo "FAIL: timed governor never spawned caffeinate"
  cat "$TMP/max-governor.log"
  exit 1
}

MAX_DEADLINE=$((MAX_STARTED + MAX_DURATION + 3))
while ((SECONDS < MAX_DEADLINE)); do
  kill -0 "$GOV_PID" 2>/dev/null || break
  sleep 1
done
if kill -0 "$GOV_PID" 2>/dev/null; then
  echo "FAIL: governor survived its hard maximum"
  cat "$TMP/max-governor.log"
  exit 1
fi
wait "$GOV_PID" 2>/dev/null || true
GOV_PID=""

kill -0 "$FAKE_PID" 2>/dev/null || {
  echo "FAIL: fake stream died before the hard maximum check"
  exit 1
}
kill -0 "$MAX_CAFF_PID" 2>/dev/null && {
  echo "FAIL: caffeinate survived the governor hard maximum"
  exit 1
}
MAX_LOG="$(cat "$TMP/max-governor.log")"
[[ "$MAX_LOG" == *"[expire] max_duration=${MAX_DURATION}s reached"* ]] || {
  echo "FAIL: governor did not log deadline expiration"
  cat "$TMP/max-governor.log"
  exit 1
}
echo "PASS: hard maximum stopped governor and caffeinate while stream stayed active"

kill "$FAKE_PID"
wait "$FAKE_PID" 2>/dev/null || true
FAKE_PID=""
echo "ALL PASS"
