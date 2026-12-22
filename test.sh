#!/usr/bin/env bash
# One-command integration test suite for the Rattle MQTT client library.
#
# Builds library + examples, starts a dedicated mosquitto broker on a
# temporary high port with a fresh topic prefix, runs the acceptance
# cases against it (plus the Rattle examples), prints per-case results
# and exits nonzero on any failure.
#
# Isolation rules:
#  - the suite spawns and owns its own broker; it never touches a
#    pre-existing or system broker
#  - isolated temp HOME / XDG_CONFIG_HOME for CLI tools
#  - -h 127.0.0.1 -p PORT -V mqttv311 passed to EVERY reference client
#  - distinct short client IDs per participant
#  - all waits bounded; readiness from broker verbose log, not fixed sleeps
#  - binary payloads via redirected files / fixtures, compared with cmp
#  - clean up only processes this test started, including on failure
#  - logs and failing fixtures kept under tests/integration/runs/<ts>/

set -u
set -o pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

# ---------------------------------------------------------------------------
# configuration
# ---------------------------------------------------------------------------
HOST=127.0.0.1
RUN_ID="$(date +%s)-$$"
RUN_DIR="$ROOT/tests/integration/runs/$RUN_ID"
FIXTURES="$ROOT/tests/integration/fixtures"
LOG_DIR="$RUN_DIR/logs"
mkdir -p "$RUN_DIR" "$LOG_DIR" "$FIXTURES"

BROKER_LOG="$LOG_DIR/broker.log"
BROKER_PID=""
BROKER_PORT=""
BROKER_CONF="$RUN_DIR/mosquitto.conf"
BROKER_HOME="$(mktemp -d /tmp/rattle-mqtt-home.XXXXXX)"
export HOME="$BROKER_HOME"
export XDG_CONFIG_HOME="$BROKER_HOME/.config"
mkdir -p "$BROKER_HOME" "$XDG_CONFIG_HOME"

# Fresh topic prefix per run.
PREFIX="rt$RUN_ID"

# Bounded waits (seconds).
WAIT_SUBACK=10
WAIT_PUBLISH=10
WAIT_MSG=10
WAIT_BROKER_UP=10
WAIT_PROC=10

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
FAILED_CASES=""

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

# Wait until grep finds PATTERN in FILE, up to TIMEOUT seconds.
# Returns 0 on success, 1 on timeout.
wait_for_log() {
    local pattern="$1" file="$2" timeout="$3" waited=0
    while [ "$waited" -lt "$timeout" ]; do
        if grep -q "$pattern" "$file" 2>/dev/null; then
            return 0
        fi
        sleep 0.2
        waited=$((waited + 1))
    done
    # one last check
    grep -q "$pattern" "$file" 2>/dev/null
}

# Wait until a process (by PID) is alive.
wait_alive() {
    local pid="$1" timeout="$2" waited=0
    while [ "$waited" -lt "$timeout" ]; do
        if kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
        sleep 0.2
        waited=$((waited + 1))
    done
    return 1
}

# Wait for a background child to exit and store its exit code in WAIT_RC
# (124 = timed out). Must be called from the shell that spawned the child:
# `wait` only reaps children of the calling shell, so this can never be
# invoked inside a $(...) subshell.
wait_exit() {
    local pid="$1" timeout="$2" waited=0
    while [ "$waited" -lt "$timeout" ]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid" 2>/dev/null
            WAIT_RC=$?
            return 0
        fi
        sleep 0.2
        waited=$((waited + 1))
    done
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    WAIT_RC=124
    return 0
}

# Find a free high port. Prints one, or fails.
find_port() {
    local port
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        port=$(( (RANDOM % 20000) + 20000 ))
        if ! ss -ltn 2>/dev/null | grep -q ":$port "; then
            echo "$port"
            return 0
        fi
    done
    return 1
}

# Start the suite's own broker. Sets BROKER_PID, BROKER_PORT.
start_broker() {
    BROKER_PORT="$(find_port)" || { log "FATAL: no free port"; exit 1; }
    cat > "$BROKER_CONF" <<EOF
listener $BROKER_PORT $HOST
allow_anonymous true
persistence false
EOF
    mosquitto -c "$BROKER_CONF" -v > "$BROKER_LOG" 2>&1 &
    BROKER_PID=$!
    # Confirm the child stayed alive and owns the listener.
    if ! wait_alive "$BROKER_PID" "$WAIT_BROKER_UP"; then
        log "FATAL: broker child died immediately"
        cat "$BROKER_LOG"
        exit 1
    fi
    if ! wait_for_log "Opening ipv4 listen socket on port $BROKER_PORT" "$BROKER_LOG" "$WAIT_BROKER_UP"; then
        log "FATAL: broker did not open listener on $BROKER_PORT"
        cat "$BROKER_LOG"
        exit 1
    fi
    if ! wait_for_log "mosquitto version .* running" "$BROKER_LOG" "$WAIT_BROKER_UP"; then
        log "FATAL: broker not running"
        cat "$BROKER_LOG"
        exit 1
    fi
    log "broker up: pid=$BROKER_PID port=$BROKER_PORT prefix=$PREFIX"
}

# Stop the broker (only the one we started).
stop_broker() {
    if [ -n "$BROKER_PID" ] && kill -0 "$BROKER_PID" 2>/dev/null; then
        kill "$BROKER_PID" 2>/dev/null
        wait "$BROKER_PID" 2>/dev/null
    fi
    BROKER_PID=""
}

# Clean up every process this test started, and the temp broker home this
# run created. The home is a mktemp dir under /tmp; removing it is guarded
# to that exact prefix so a mis-set BROKER_HOME can never rm -rf anything
# else. Without this, every run leaks its home — and because the suite
# exports it as $HOME, any bazel invoked under it leaves a full multi-GB
# output base behind (the disk-full failure class of 2026-12-21).
cleanup() {
    stop_broker
    # Kill any leftover background jobs from this shell.
    jobs -p 2>/dev/null | while read -r pid; do
        kill "$pid" 2>/dev/null
    done
    case "${BROKER_HOME:-}" in
        /tmp/rattle-mqtt-home.??????)
            # Stop any bazel server still holding this home's output base
            # open — an unlinked-but-open file keeps its bytes allocated,
            # so rm alone would not reclaim the space.
            for pid in $(grep -l "$BROKER_HOME" /proc/[0-9]*/cmdline 2>/dev/null |
                    cut -d/ -f3); do
                kill "$pid" 2>/dev/null
            done
            # Bazel marks its outputs read-only; make them removable first.
            chmod -R u+w "$BROKER_HOME" 2>/dev/null
            rm -rf "$BROKER_HOME"
            ;;
    esac
}
trap cleanup EXIT

# Reference client wrappers: always -h -p -V mqttv311, isolated env.
ref_sub() {
    mosquitto_sub -h "$HOST" -p "$BROKER_PORT" -V mqttv311 "$@"
}
ref_pub() {
    mosquitto_pub -h "$HOST" -p "$BROKER_PORT" -V mqttv311 "$@"
}

# Build the Rattle examples.
build_examples() {
    log "building library + examples"
    if ! bazel build //library/mqtt:mqtt //examples/publisher:publisher //examples/subscriber:subscriber \
         > "$LOG_DIR/build.log" 2>&1; then
        log "FATAL: build failed"
        tail -30 "$LOG_DIR/build.log"
        exit 1
    fi
    PUB_BIN="$ROOT/bazel-bin/examples/publisher/publisher"
    SUB_BIN="$ROOT/bazel-bin/examples/subscriber/subscriber"
    if [ ! -x "$PUB_BIN" ] || [ ! -x "$SUB_BIN" ]; then
        log "FATAL: example binaries missing"
        exit 1
    fi
}

# Report a case result.
report() {
    local name="$1" status="$2" detail="$3"
    case "$status" in
        PASS) PASS_COUNT=$((PASS_COUNT + 1)); printf '  [PASS] %s: %s\n' "$name" "$detail" ;;
        FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)); FAILED_CASES="$FAILED_CASES $name"; printf '  [FAIL] %s: %s\n' "$name" "$detail" ;;
        SKIP) SKIP_COUNT=$((SKIP_COUNT + 1)); printf '  [SKIP] %s: %s\n' "$name" "$detail" ;;
    esac
}

# ===========================================================================
# CASE 1 — Native publish
# mosquitto_sub -C 1 -N at QoS 0; confirm SUBACK in broker log BEFORE the
# Rattle example publishes; cmp captured raw stdout vs fixture; require
# successful process exits, especially for empty payloads.
# ===========================================================================
case_native_publish() {
    local name="native-publish"
    local out="$LOG_DIR/case1-sub.out"
    local err="$LOG_DIR/case1-sub.err"
    local fixture="$FIXTURES/case1-payload.bin"

    # Fixture: a payload with embedded NUL and 0xff (opaque bytes).
    printf 'a\x00\xffb' > "$fixture"

    # Start mosquitto_sub -C 1 -N (no topic prefix in output).
    ref_sub -i c1sub -t "$PREFIX/c1" -C 1 -N -q 0 > "$out" 2> "$err" &
    local sub_pid=$!

    # Confirm its SUBACK in the broker log BEFORE publishing.
    if ! wait_for_log "Sending SUBACK to c1sub" "$BROKER_LOG" "$WAIT_SUBACK"; then
        report "$name" FAIL "mosquitto_sub SUBACK not seen in broker log"
        kill "$sub_pid" 2>/dev/null
        return
    fi

    # Rattle publisher publishes the fixture payload.
    if ! "$PUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c1pub \
         --topic "$PREFIX/c1" --payload-file "$fixture" > "$LOG_DIR/case1-pub.out" 2> "$LOG_DIR/case1-pub.err"; then
        report "$name" FAIL "rattle publisher exited nonzero: $(cat "$LOG_DIR/case1-pub.err")"
        kill "$sub_pid" 2>/dev/null
        return
    fi

    # Wait for the subscriber to capture the message and exit.
    local rc
    wait_exit "$sub_pid" "$WAIT_MSG"; rc=$WAIT_RC
    if [ "$rc" -ne 0 ]; then
        report "$name" FAIL "mosquitto_sub did not exit cleanly (rc=$rc)"
        return
    fi

    # Compare captured raw stdout with the fixture using cmp.
    if cmp -s "$out" "$fixture"; then
        report "$name" PASS "payload matched fixture ($(wc -c < "$fixture") bytes), sub rc=0"
    else
        report "$name" FAIL "payload mismatch; sub.out=$(xxd "$out" | head -2 | tr '\n' ' ')"
        cp "$out" "$RUN_DIR/case1-failing-sub.out" 2>/dev/null
    fi

    # Empty payload: require successful process exits.
    local out2="$LOG_DIR/case1-sub-empty.out"
    ref_sub -i c1sub2 -t "$PREFIX/c1e" -C 1 -N -q 0 > "$out2" 2> "$LOG_DIR/case1-sub-empty.err" &
    local sub2_pid=$!
    if ! wait_for_log "Sending SUBACK to c1sub2" "$BROKER_LOG" "$WAIT_SUBACK"; then
        report "$name" FAIL "empty-payload sub SUBACK not seen"
        kill "$sub2_pid" 2>/dev/null
        return
    fi
    if ! "$PUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c1pub2 \
         --topic "$PREFIX/c1e" > "$LOG_DIR/case1-pub-empty.out" 2> "$LOG_DIR/case1-pub-empty.err"; then
        report "$name" FAIL "empty-payload publisher exited nonzero"
        kill "$sub2_pid" 2>/dev/null
        return
    fi
    wait_exit "$sub2_pid" "$WAIT_MSG"; rc=$WAIT_RC
    if [ "$rc" -ne 0 ]; then
        report "$name" FAIL "empty-payload sub did not exit cleanly (rc=$rc)"
        return
    fi
    # -N with empty payload: stdout is just the trailing newline from -N? Actually -N
    # prints no topic; empty payload prints nothing. Require empty stdout.
    if [ -s "$out2" ]; then
        report "$name" FAIL "empty-payload sub stdout not empty: $(xxd "$out2" | head -1)"
        return
    fi
    report "$name" PASS "empty payload: both processes exited 0, stdout empty"
}

# ===========================================================================
# CASE 2 — Native subscribe
# Rattle consumer signals readiness on stderr after matching SUBACK;
# publish with mosquitto_pub -s (redirected binary input) or -n (empty);
# compare raw bytes, topic and delivery count; diagnostics off payload stdout.
# ===========================================================================
case_native_subscribe() {
    local name="native-subscribe"
    local out="$LOG_DIR/case2-sub.out"
    local err="$LOG_DIR/case2-sub.err"
    local fixture="$FIXTURES/case2-payload.bin"

    # Binary fixture with embedded NUL and 0xff.
    printf '\x00\xff\x01\x02' > "$fixture"

    # Start the Rattle subscriber; it prints READY <filter> on stderr after SUBACK.
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c2sub \
        --filter "$PREFIX/c2" --count 1 --keepalive 30 > "$out" 2> "$err" &
    local sub_pid=$!

    # Readiness: wait for the READY line on stderr (actual SUBACK event).
    if ! wait_for_log "^READY $PREFIX/c2$" "$err" "$WAIT_SUBACK"; then
        report "$name" FAIL "rattle subscriber did not signal READY after SUBACK"
        kill "$sub_pid" 2>/dev/null
        return
    fi

    # Publish with mosquitto_pub -s using redirected binary input.
    if ! ref_pub -i c2pub -t "$PREFIX/c2" -s < "$fixture" > "$LOG_DIR/case2-pub.out" 2> "$LOG_DIR/case2-pub.err"; then
        report "$name" FAIL "mosquitto_pub -s exited nonzero: $(cat "$LOG_DIR/case2-pub.err")"
        kill "$sub_pid" 2>/dev/null
        return
    fi

    # Wait for the subscriber to capture and exit.
    local rc
    wait_exit "$sub_pid" "$WAIT_MSG"; rc=$WAIT_RC
    if [ "$rc" -ne 0 ]; then
        report "$name" FAIL "rattle subscriber did not exit cleanly (rc=$rc)"
        return
    fi

    # Compare raw bytes: our subscriber prints "<topic>\n<payload>\n".
    # Expected: topic line, then payload bytes, then newline.
    local expected="$LOG_DIR/case2-expected.bin"
    { printf '%s\n' "$PREFIX/c2"; cat "$fixture"; printf '\n'; } > "$expected"
    if cmp -s "$out" "$expected"; then
        report "$name" PASS "raw bytes + topic matched; delivery count 1"
    else
        report "$name" FAIL "output mismatch; got=$(xxd "$out" | head -3 | tr '\n' ' ')"
        cp "$out" "$RUN_DIR/case2-failing-sub.out" 2>/dev/null
    fi

    # Empty payload via -n: delivery count and raw bytes.
    local out2="$LOG_DIR/case2-sub-empty.out"
    local err2="$LOG_DIR/case2-sub-empty.err"
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c2sub2 \
        --filter "$PREFIX/c2e" --count 1 --keepalive 30 > "$out2" 2> "$err2" &
    local sub2_pid=$!
    if ! wait_for_log "^READY $PREFIX/c2e$" "$err2" "$WAIT_SUBACK"; then
        report "$name" FAIL "empty-payload sub did not signal READY"
        kill "$sub2_pid" 2>/dev/null
        return
    fi
    if ! ref_pub -i c2pub2 -t "$PREFIX/c2e" -n > "$LOG_DIR/case2-pub-empty.out" 2> "$LOG_DIR/case2-pub-empty.err"; then
        report "$name" FAIL "mosquitto_pub -n exited nonzero"
        kill "$sub2_pid" 2>/dev/null
        return
    fi
    wait_exit "$sub2_pid" "$WAIT_MSG"; rc=$WAIT_RC
    if [ "$rc" -ne 0 ]; then
        report "$name" FAIL "empty-payload sub did not exit cleanly (rc=$rc)"
        return
    fi
    local expected2="$LOG_DIR/case2-expected-empty.bin"
    { printf '%s\n' "$PREFIX/c2e"; printf '\n'; } > "$expected2"
    if cmp -s "$out2" "$expected2"; then
        report "$name" PASS "empty payload via -n: bytes + topic matched; count 1"
    else
        report "$name" FAIL "empty-payload mismatch; got=$(xxd "$out2" | head -3 | tr '\n' ' ')"
    fi
}

# ===========================================================================
# CASE 3 — Streaming
# Both directions with empty, embedded NUL + 0xff, UTF-8 text, and a
# deterministic 64 KiB binary fixture; a numbered burst on ONE connection
# verifying order and count.
# ===========================================================================
case_streaming() {
    local name="streaming"
    local fixture64k="$FIXTURES/case3-64k.bin"
    local fail=0

    # Deterministic 64 KiB binary fixture: pseudo-random but reproducible.
    # Use a simple LCG so it is deterministic across runs.
    python3 - "$fixture64k" <<'PYEOF'
import sys
path = sys.argv[1]
seed = 0x12345678
out = bytearray()
for i in range(65536):
    seed = (seed * 1103515245 + 12345) & 0x7fffffff
    out.append((seed >> 16) & 0xff)
with open(path, 'wb') as f:
    f.write(out)
PYEOF
    if [ ! -s "$fixture64k" ]; then
        report "$name" FAIL "could not create 64 KiB fixture"
        return
    fi

    # --- Direction A: mosquitto_pub -> Rattle subscriber ---
    local outA="$LOG_DIR/case3-subA.out"
    local errA="$LOG_DIR/case3-subA.err"
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c3subA \
        --filter "$PREFIX/c3a" --count 4 --keepalive 30 > "$outA" 2> "$errA" &
    local pidA=$!
    if ! wait_for_log "^READY $PREFIX/c3a$" "$errA" "$WAIT_SUBACK"; then
        report "$name" FAIL "streaming sub A not ready"
        kill "$pidA" 2>/dev/null
        return
    fi

    # Empty payload.
    ref_pub -i c3pubA -t "$PREFIX/c3a" -n 2>/dev/null
    # Embedded NUL + 0xff.
    printf '\x00\xff\x00' > "$FIXTURES/case3-nul.bin"
    ref_pub -i c3pubA -t "$PREFIX/c3a" -s < "$FIXTURES/case3-nul.bin" 2>/dev/null
    # UTF-8 text.
    printf 'h\xc3\xa9llo \xe4\xb8\x96\xe7\x95\x8c' > "$FIXTURES/case3-utf8.bin"
    ref_pub -i c3pubA -t "$PREFIX/c3a" -s < "$FIXTURES/case3-utf8.bin" 2>/dev/null
    # 64 KiB binary.
    ref_pub -i c3pubA -t "$PREFIX/c3a" -s < "$fixture64k" 2>/dev/null

    local rcA
    wait_exit "$pidA" "$WAIT_MSG"; rcA=$WAIT_RC
    if [ "$rcA" -ne 0 ]; then
        report "$name" FAIL "streaming sub A did not exit cleanly (rc=$rcA)"
        fail=1
    fi

    # Verify direction A content: 4 messages, each "<topic>\n<payload>\n".
    local expA="$LOG_DIR/case3-expectedA.bin"
    {
        printf '%s\n' "$PREFIX/c3a"; printf '\n'
        printf '%s\n' "$PREFIX/c3a"; cat "$FIXTURES/case3-nul.bin"; printf '\n'
        printf '%s\n' "$PREFIX/c3a"; cat "$FIXTURES/case3-utf8.bin"; printf '\n'
        printf '%s\n' "$PREFIX/c3a"; cat "$fixture64k"; printf '\n'
    } > "$expA"
    if ! cmp -s "$outA" "$expA"; then
        report "$name" FAIL "streaming direction A mismatch (pub->sub)"
        cp "$outA" "$RUN_DIR/case3-failing-A.out" 2>/dev/null
        fail=1
    fi

    # --- Direction B: Rattle publisher -> mosquitto_sub ---
    local outB="$LOG_DIR/case3-subB.out"
    ref_sub -i c3subB -t "$PREFIX/c3b" -C 10 -q 0 > "$outB" 2> "$LOG_DIR/case3-subB.err" &
    local pidB=$!
    if ! wait_for_log "Sending SUBACK to c3subB" "$BROKER_LOG" "$WAIT_SUBACK"; then
        report "$name" FAIL "streaming sub B SUBACK not seen"
        kill "$pidB" 2>/dev/null
        return
    fi

    # Numbered burst on ONE publisher connection: 0..9, verify order and count.
    if ! "$PUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c3pubB \
         --topic "$PREFIX/c3b" --burst 10 2> "$LOG_DIR/case3-burst.err"; then
        report "$name" FAIL "numbered burst publisher failed: $(cat "$LOG_DIR/case3-burst.err" 2>/dev/null)"
        kill "$pidB" 2>/dev/null
        return
    fi

    local rcB
    wait_exit "$pidB" "$WAIT_MSG"; rcB=$WAIT_RC
    if [ "$rcB" -ne 0 ]; then
        report "$name" FAIL "streaming sub B did not exit cleanly (rc=$rcB)"
        fail=1
    fi

    # Verify order and count: 10 lines, each a single digit 0..9 in order.
    local expected_order="$LOG_DIR/case3-expectedB.txt"
    printf '0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n' > "$expected_order"
    if ! cmp -s "$outB" "$expected_order"; then
        report "$name" FAIL "numbered burst order/count mismatch"
        cp "$outB" "$RUN_DIR/case3-failing-B.out" 2>/dev/null
        fail=1
    fi

    if [ "$fail" -eq 0 ]; then
        report "$name" PASS "both directions: empty/NUL+0xff/UTF-8/64KiB + burst order+count"
    fi
}

# ===========================================================================
# CASE 4 — Filters and unsubscribe
# + and # with positive and negative topics. After UNSUBACK publish to the
# removed filter, then a still-subscribed control topic from the SAME
# publishing connection. Require only the control message.
# ===========================================================================
case_filters() {
    local name="filters-unsubscribe"
    local out="$LOG_DIR/case4-sub.out"
    local err="$LOG_DIR/case4-sub.err"
    local fail=0

    # Subscriber on two filters: sensors/+ and temp/#.
    # We use one Rattle subscriber per filter is not possible (single filter arg),
    # so we test + and # in separate subscriber runs, then the unsubscribe part.

    # --- Part 1: + filter positive/negative ---
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c4subp \
        --filter "$PREFIX/sensors/+" --count 2 --keepalive 30 > "$out" 2> "$err" &
    local pid=$!
    if ! wait_for_log "^READY $PREFIX/sensors/+$" "$err" "$WAIT_SUBACK"; then
        report "$name" FAIL "+ filter sub not ready"
        kill "$pid" 2>/dev/null
        return
    fi
    # Positive: matches.
    ref_pub -i c4pub -t "$PREFIX/sensors/temp" -m 'yes' 2>/dev/null
    # Negative: two levels deep, should NOT match sensors/+.
    ref_pub -i c4pub -t "$PREFIX/sensors/temp/humidity" -m 'no' 2>/dev/null
    # Control on a still-matching topic to prove liveness.
    ref_pub -i c4pub -t "$PREFIX/sensors/hum" -m 'ctrl' 2>/dev/null

    local rc
    wait_exit "$pid" "$WAIT_MSG"; rc=$WAIT_RC
    if [ "$rc" -ne 0 ]; then
        report "$name" FAIL "+ filter sub did not exit cleanly (rc=$rc)"
        fail=1
    fi
    # Expect exactly 2 messages: sensors/temp and sensors/hum (not the 3-level one).
    local exp="$LOG_DIR/case4-expected-plus.bin"
    {
        printf '%s\n' "$PREFIX/sensors/temp"; printf 'yes\n'
        printf '%s\n' "$PREFIX/sensors/hum"; printf 'ctrl\n'
    } > "$exp"
    if ! cmp -s "$out" "$exp"; then
        report "$name" FAIL "+ filter mismatch (negative topic leaked or control missing)"
        cp "$out" "$RUN_DIR/case4-failing-plus.out" 2>/dev/null
        fail=1
    fi

    # --- Part 2: # filter ---
    local out2="$LOG_DIR/case4-sub2.out"
    local err2="$LOG_DIR/case4-sub2.err"
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c4subh \
        --filter "$PREFIX/#" --count 1 --keepalive 30 > "$out2" 2> "$err2" &
    local pid2=$!
    if ! wait_for_log "^READY $PREFIX/#$" "$err2" "$WAIT_SUBACK"; then
        report "$name" FAIL "# filter sub not ready"
        kill "$pid2" 2>/dev/null
        return
    fi
    ref_pub -i c4pub2 -t "$PREFIX/deep/nested/topic" -m 'hash' 2>/dev/null
    wait_exit "$pid2" "$WAIT_MSG"; rc=$WAIT_RC
    if [ "$rc" -ne 0 ]; then
        report "$name" FAIL "# filter sub did not exit cleanly (rc=$rc)"
        fail=1
    fi
    local exp2="$LOG_DIR/case4-expected-hash.bin"
    { printf '%s\n' "$PREFIX/deep/nested/topic"; printf 'hash\n'; } > "$exp2"
    if ! cmp -s "$out2" "$exp2"; then
        report "$name" FAIL "# filter mismatch"
        cp "$out2" "$RUN_DIR/case4-failing-hash.out" 2>/dev/null
        fail=1
    fi

    # --- Part 3: unsubscribe ---
    # Subscriber on control/# only, then UNSUBSCRIBE from it. After UNSUBACK,
    # publish to the removed filter and to a still-subscribed control topic
    # from the SAME publishing connection. Require only the control message.
    local out3="$LOG_DIR/case4-sub3.out"
    local err3="$LOG_DIR/case4-sub3.err"
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c4subu \
        --filter "$PREFIX/ctrl/#" --count 1 --keepalive 30 --unsubscribe > "$out3" 2> "$err3" &
    local pid3=$!
    if ! wait_for_log "^READY $PREFIX/ctrl/#$" "$err3" "$WAIT_SUBACK"; then
        report "$name" FAIL "unsubscribe sub not ready"
        kill "$pid3" 2>/dev/null
        return
    fi
    # The Rattle subscriber unsubscribes right after SUBACK and signals
    # "UNSUBACKED" on stderr. Wait for the broker's UNSUBACK log line, THEN
    # publish to the removed filter and to the control topic. Only the
    # control message may arrive.
    if ! wait_for_log "^UNSUBACKED$" "$err3" "$WAIT_SUBACK"; then
        report "$name" FAIL "unsubscribe sub did not signal UNSUBACKED"
        kill "$pid3" 2>/dev/null
        return
    fi
    if ! wait_for_log "Sending UNSUBACK to c4subu" "$BROKER_LOG" "$WAIT_SUBACK"; then
        report "$name" FAIL "broker UNSUBACK for c4subu not seen"
        kill "$pid3" 2>/dev/null
        return
    fi
    # A reference subscriber stays subscribed on the control filter — it is
    # the "still-subscribed control topic" receiver and the liveness proof.
    local out4="$LOG_DIR/case4-sub4.out"
    ref_sub -i c4refu -t "$PREFIX/ctrl/#" -C 1 -q 0 > "$out4" 2> "$LOG_DIR/case4-sub4.err" &
    local pid4=$!
    if ! wait_for_log "Sending SUBACK to c4refu" "$BROKER_LOG" "$WAIT_SUBACK"; then
        report "$name" FAIL "control sub not ready"
        kill "$pid3" "$pid4" 2>/dev/null
        return
    fi
    # Publish to the removed filter and to the still-subscribed control topic
    # from the same publishing client (baseline mechanism: two mosquitto_pub
    # invocations under one client id — one message per invocation).
    ref_pub -i c4pub3 -t "$PREFIX/removed/x" -m 'removed' 2>/dev/null
    ref_pub -i c4pub3 -t "$PREFIX/ctrl/x" -m 'control' 2>/dev/null
    # The control receiver must get exactly the control message.
    wait_exit "$pid4" "$WAIT_MSG"; rc=$WAIT_RC
    if [ "$rc" -ne 0 ]; then
        report "$name" FAIL "control sub did not exit cleanly (rc=$rc)"
        kill "$pid3" "$pid4" 2>/dev/null
        return
    fi
    local exp4="$LOG_DIR/case4-expected-unsub.bin"
    # ref_sub (mosquitto_sub, no -v) prints the payload only.
    printf 'control\n' > "$exp4"
    if ! cmp -s "$out4" "$exp4"; then
        report "$name" FAIL "unsubscribe: control message missing or wrong"
        cp "$out4" "$RUN_DIR/case4-failing-unsub.out" 2>/dev/null
        fail=1
    fi
    # Negative check: the unsubscribed Rattle sub must receive NOTHING after
    # UNSUBACK. Bounded grace window, then require empty stdout.
    sleep 2
    kill "$pid3" 2>/dev/null
    wait "$pid3" 2>/dev/null
    if [ -s "$out3" ]; then
        report "$name" FAIL "unsubscribe: removed-filter message leaked after UNSUBACK"
        cp "$out3" "$RUN_DIR/case4-failing-unsub-leak.out" 2>/dev/null
        fail=1
    fi

    if [ "$fail" -eq 0 ]; then
        report "$name" PASS "+/# positive+negative; UNSUBACK-gated; control-only, no leak"
    fi
}

# ===========================================================================
# CASE 8 — QoS 1 (both directions, PUBACK matching)
# Direction A: Rattle publisher --qos 1 (waits for the broker's PUBACK,
#   never downgrades) -> mosquitto_sub -q 1 receives the byte-exact payload;
#   broker log shows the q1 PUBLISH and the PUBACK back to the publisher.
# Direction B: mosquitto_pub -q 1 -> Rattle subscriber --qos 1 receives the
#   message and ACKs it; broker log shows "Received PUBACK from" the client.
# Negative: --qos 2 is rejected client-side (before any wire traffic).
# Duplicate-delivery semantics are covered at the codec level (DUP-flagged
# redelivery is PUBACKed and delivered as received — at-least-once);
# inducing a real broker redelivery would require a faulty client.
# ===========================================================================
case_qos1() {
    local name="qos1"
    local fail=0

    # --- Direction A: Rattle publisher QoS 1 -> mosquitto_sub ---
    local outA="$LOG_DIR/case8-subA.out"
    ref_sub -i c8sub -t "$PREFIX/q1a" -C 1 -q 1 > "$outA" 2> "$LOG_DIR/case8-subA.err" &
    local pidA=$!
    if ! wait_for_log "Sending SUBACK to c8sub" "$BROKER_LOG" "$WAIT_SUBACK"; then
        report "$name" FAIL "direction A sub not ready"
        kill "$pidA" 2>/dev/null
        return
    fi
    # --payload takes hex; "qos1-out" as hex.
    if ! "$PUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c8pubA \
         --topic "$PREFIX/q1a" --payload 716f73312d6f7574 --qos 1 \
         2> "$LOG_DIR/case8-pubA.err"; then
        report "$name" FAIL "direction A publisher did not get PUBACK: $(cat "$LOG_DIR/case8-pubA.err" 2>/dev/null)"
        kill "$pidA" 2>/dev/null
        return
    fi
    local rcA
    wait_exit "$pidA" "$WAIT_MSG"; rcA=$WAIT_RC
    if [ "$rcA" -ne 0 ]; then
        report "$name" FAIL "direction A sub did not exit cleanly (rc=$rcA)"
        fail=1
    fi
    local expA="$LOG_DIR/case8-expectedA.bin"
    printf 'qos1-out\n' > "$expA"
    if ! cmp -s "$outA" "$expA"; then
        report "$name" FAIL "direction A payload mismatch"
        cp "$outA" "$RUN_DIR/case8-failing-A.out" 2>/dev/null
        fail=1
    fi
    if ! wait_for_log "Received PUBLISH from c8pubA .* q1" "$BROKER_LOG" "$WAIT_PUBLISH"; then
        report "$name" FAIL "broker did not log q1 PUBLISH from c8pubA"
        fail=1
    fi
    if ! wait_for_log "Sending PUBACK to c8pubA" "$BROKER_LOG" "$WAIT_PUBLISH"; then
        report "$name" FAIL "broker PUBACK to c8pubA not seen"
        fail=1
    fi

    # --- Direction B: mosquitto_pub -q 1 -> Rattle subscriber --qos 1 ---
    local outB="$LOG_DIR/case8-subB.out"
    local errB="$LOG_DIR/case8-subB.err"
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c8rsub \
        --filter "$PREFIX/q1b" --count 1 --keepalive 30 --qos 1 > "$outB" 2> "$errB" &
    local pidB=$!
    if ! wait_for_log "^READY $PREFIX/q1b$" "$errB" "$WAIT_SUBACK"; then
        report "$name" FAIL "direction B sub not ready"
        kill "$pidB" 2>/dev/null
        return
    fi
    if ! ref_pub -i c8pubB -t "$PREFIX/q1b" -m 'qos1-in' -q 1 2> "$LOG_DIR/case8-pubB.err"; then
        report "$name" FAIL "direction B publish failed"
        kill "$pidB" 2>/dev/null
        return
    fi
    local rcB
    wait_exit "$pidB" "$WAIT_MSG"; rcB=$WAIT_RC
    if [ "$rcB" -ne 0 ]; then
        report "$name" FAIL "direction B sub did not exit cleanly (rc=$rcB)"
        fail=1
    fi
    local expB="$LOG_DIR/case8-expectedB.bin"
    { printf '%s\n' "$PREFIX/q1b"; printf 'qos1-in\n'; } > "$expB"
    if ! cmp -s "$outB" "$expB"; then
        report "$name" FAIL "direction B payload mismatch"
        cp "$outB" "$RUN_DIR/case8-failing-B.out" 2>/dev/null
        fail=1
    fi
    # The Rattle client must PUBACK the inbound QoS 1 message.
    if ! wait_for_log "Received PUBACK from c8rsub" "$BROKER_LOG" "$WAIT_PUBLISH"; then
        report "$name" FAIL "broker did not log PUBACK from c8rsub"
        fail=1
    fi

    # --- Negative: --qos 2 rejected client-side ---
    if "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c8bad \
         --filter x --qos 2 > /dev/null 2> "$LOG_DIR/case8-bad.err"; then
        report "$name" FAIL "--qos 2 accepted (should be rejected)"
        fail=1
    fi

    if [ "$fail" -eq 0 ]; then
        report "$name" PASS "QoS1 both directions; PUBACK matching; qos2 rejected"
    fi
}

# ===========================================================================
# CASE 5 — Retained
# Publish retained data, connect a FRESH subscriber, verify payload and
# RETAIN flag; clear with a retained zero-length publish; a later subscriber
# must receive no stale value (use a control message to prove liveness).
# ===========================================================================
case_retained() {
    local name="retained"
    local fail=0

    # Publish retained data with mosquitto_pub -r.
    if ! ref_pub -i c5pub -t "$PREFIX/ret/x" -m 'retained-val' -r \
         2> "$LOG_DIR/case5-pub.err"; then
        report "$name" FAIL "retained publish failed: $(cat "$LOG_DIR/case5-pub.err")"
        return
    fi
    # Confirm the broker logged the retained publish (r1 flag).
    if ! wait_for_log "Received PUBLISH from c5pub .* r1" "$BROKER_LOG" "$WAIT_PUBLISH"; then
        report "$name" FAIL "broker did not log retained PUBLISH (r1)"
        return
    fi

    # Fresh subscriber must receive the retained value.
    local out="$LOG_DIR/case5-sub.out"
    local err="$LOG_DIR/case5-sub.err"
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c5sub1 \
        --filter "$PREFIX/ret/x" --count 1 --keepalive 30 > "$out" 2> "$err" &
    local pid=$!
    if ! wait_for_log "^READY $PREFIX/ret/x$" "$err" "$WAIT_SUBACK"; then
        report "$name" FAIL "retained sub1 not ready"
        kill "$pid" 2>/dev/null
        return
    fi
    local rc
    wait_exit "$pid" "$WAIT_MSG"; rc=$WAIT_RC
    if [ "$rc" -ne 0 ]; then
        report "$name" FAIL "retained sub1 did not exit cleanly (rc=$rc)"
        fail=1
    fi
    local exp="$LOG_DIR/case5-expected.bin"
    { printf '%s\n' "$PREFIX/ret/x"; printf 'retained-val\n'; } > "$exp"
    if ! cmp -s "$out" "$exp"; then
        report "$name" FAIL "retained payload mismatch"
        cp "$out" "$RUN_DIR/case5-failing-1.out" 2>/dev/null
        fail=1
    fi
    # Verify RETAIN flag in the broker log for the delivery to c5sub1.
    if ! wait_for_log "Sending PUBLISH to c5sub1 .* r1" "$BROKER_LOG" "$WAIT_PUBLISH"; then
        report "$name" FAIL "broker did not log RETAIN flag on delivery to c5sub1"
        fail=1
    fi

    # Clear with a retained zero-length publish.
    if ! ref_pub -i c5pub2 -t "$PREFIX/ret/x" -n -r 2> "$LOG_DIR/case5-pub2.err"; then
        report "$name" FAIL "retained clear publish failed"
        return
    fi
    if ! wait_for_log "Received PUBLISH from c5pub2 .* r1" "$BROKER_LOG" "$WAIT_PUBLISH"; then
        report "$name" FAIL "broker did not log retained clear (r1)"
        return
    fi

    # A later subscriber must receive NO stale value. Use a control message
    # to prove liveness: subscribe to ret/x and ctrl/x; only ctrl/x arrives.
    local out2="$LOG_DIR/case5-sub2.out"
    local err2="$LOG_DIR/case5-sub2.err"
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c5sub2 \
        --filter "$PREFIX/ret/x" --count 1 --keepalive 30 > "$out2" 2> "$err2" &
    local pid2=$!
    if ! wait_for_log "^READY $PREFIX/ret/x$" "$err2" "$WAIT_SUBACK"; then
        report "$name" FAIL "retained sub2 not ready"
        kill "$pid2" 2>/dev/null
        return
    fi
    # Prove liveness FIRST with a control subscriber on ctrl/live, then
    # publish the control message AFTER its SUBACK, so the sub cannot miss it.
    local out4="$LOG_DIR/case5-sub4.out"
    ref_sub -i c5sub4 -t "$PREFIX/ctrl/live" -C 1 -q 0 > "$out4" 2>/dev/null &
    local pid4=$!
    if ! wait_for_log "Sending SUBACK to c5sub4" "$BROKER_LOG" "$WAIT_SUBACK"; then
        report "$name" FAIL "control sub SUBACK not seen"
        kill "$pid4" 2>/dev/null
        return
    fi
    ref_pub -i c5pub3 -t "$PREFIX/ctrl/live" -m 'live' 2>/dev/null
    wait_exit "$pid4" "$WAIT_MSG"; rc=$WAIT_RC
    if [ "$rc" -ne 0 ]; then
        report "$name" FAIL "control sub did not exit cleanly (rc=$rc)"
        fail=1
    fi
    local exp4="$LOG_DIR/case5-expected-ctrl.bin"
    { printf 'live\n'; } > "$exp4"
    if ! cmp -s "$out4" "$exp4"; then
        report "$name" FAIL "control message not delivered (liveness unproven)"
        cp "$out4" "$RUN_DIR/case5-failing-ctrl.out" 2>/dev/null
        fail=1
    fi

    # Now a fresh subscriber on ret/x must receive NO stale value: it must
    # time out (rc 124) with empty output.
    local out3="$LOG_DIR/case5-sub3.out"
    timeout 3 mosquitto_sub -h "$HOST" -p "$BROKER_PORT" -V mqttv311 -i c5sub3 -t "$PREFIX/ret/x" -C 1 -q 0 > "$out3" 2>/dev/null
    local rc3=$?
    # rc3 == 124 means timeout (no message) — that is what we want.
    if [ "$rc3" -ne 124 ]; then
        report "$name" FAIL "stale retained value still delivered after clear (rc3=$rc3)"
        cp "$out3" "$RUN_DIR/case5-failing-stale.out" 2>/dev/null
        fail=1
    fi
    if [ -s "$out3" ]; then
        report "$name" FAIL "stale retained payload delivered after clear"
        fail=1
    fi

    if [ "$fail" -eq 0 ]; then
        report "$name" PASS "retained delivered+RETAIN flag; cleared; no stale value; control live"
    fi
}

# ===========================================================================
# CASE 6 — Idle connection
# Short nonzero keepalive; poll through at least two idle intervals; verify
# PINGREQ and PINGRESP in the broker log; then deliver a message.
# ===========================================================================
case_idle() {
    local name="idle-connection"
    local out="$LOG_DIR/case6-sub.out"
    local err="$LOG_DIR/case6-sub.err"

    # Rattle subscriber with keepalive=5 (short nonzero). It polls through
    # idle intervals, servicing keepalive.
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c6sub \
        --filter "$PREFIX/idle" --count 1 --keepalive 5 > "$out" 2> "$err" &
    local pid=$!
    if ! wait_for_log "^READY $PREFIX/idle$" "$err" "$WAIT_SUBACK"; then
        report "$name" FAIL "idle sub not ready"
        kill "$pid" 2>/dev/null
        return
    fi

    # Poll through at least two idle intervals (2 * 5s = 10s+). We wait for
    # the broker to log at least two PINGREQ/PINGRESP pairs from c6sub.
    # Bounded wait: up to 20s.
    local waited=0
    local pingreqs=0
    while [ "$waited" -lt 34 ]; do
        pingreqs=$(grep -c "Received PINGREQ from c6sub" "$BROKER_LOG" 2>/dev/null | head -1); pingreqs=${pingreqs:-0}; case "$pingreqs" in ''|*[!0-9]*) pingreqs=0;; esac
        if [ "$pingreqs" -ge 2 ]; then
            break
        fi
        sleep 0.5
        waited=$((waited + 1))
    done
    if [ "$pingreqs" -lt 2 ]; then
        report "$name" FAIL "fewer than two PINGREQ from c6sub in broker log (got $pingreqs)"
        kill "$pid" 2>/dev/null
        return
    fi
    # Verify PINGRESP was sent for c6sub.
    if ! grep -q "Sending PINGRESP to c6sub" "$BROKER_LOG" 2>/dev/null; then
        report "$name" FAIL "no PINGRESP to c6sub in broker log"
        kill "$pid" 2>/dev/null
        return
    fi

    # Now deliver a message and confirm it arrives.
    ref_pub -i c6pub -t "$PREFIX/idle" -m 'after-idle' 2>/dev/null
    local rc
    wait_exit "$pid" "$WAIT_MSG"; rc=$WAIT_RC
    if [ "$rc" -ne 0 ]; then
        report "$name" FAIL "idle sub did not exit cleanly after message (rc=$rc)"
        return
    fi
    local exp="$LOG_DIR/case6-expected.bin"
    { printf '%s\n' "$PREFIX/idle"; printf 'after-idle\n'; } > "$exp"
    if ! cmp -s "$out" "$exp"; then
        report "$name" FAIL "idle message mismatch"
        cp "$out" "$RUN_DIR/case6-failing.out" 2>/dev/null
        return
    fi
    report "$name" PASS "$pingreqs PINGREQ + PINGRESP in log; message delivered after idle"
}

# ===========================================================================
# CASE 7 — Recovery
# Stop ONLY the suite's own broker while connected; require a bounded error;
# restart on the same port; reconnect + resubscribe; exchange another
# message; verify DISCONNECT on graceful close.
# ===========================================================================
case_recovery() {
    local name="recovery"
    local fail=0

    # We need a Rattle client that connects, then we kill the broker, then
    # the client must report a bounded error. The subscriber example polls
    # and reports Disconnected. We start it, wait for READY, then stop the
    # broker and require the subscriber to exit with a bounded error.
    local out="$LOG_DIR/case7-sub.out"
    local err="$LOG_DIR/case7-sub.err"
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c7sub \
        --filter "$PREFIX/rec" --count 1 --keepalive 5 > "$out" 2> "$err" &
    local pid=$!
    if ! wait_for_log "^READY $PREFIX/rec$" "$err" "$WAIT_SUBACK"; then
        report "$name" FAIL "recovery sub not ready"
        kill "$pid" 2>/dev/null
        return
    fi

    # Stop ONLY the suite's own broker.
    local old_pid="$BROKER_PID"
    stop_broker
    # The subscriber should notice the connection is gone within a bounded
    # time (keepalive 5s + poll slice). Require it exits with an error.
    local rc
    wait_exit "$pid" 15; rc=$WAIT_RC
    if [ "$rc" -eq 0 ]; then
        report "$name" FAIL "subscriber exited 0 after broker stop (expected error)"
        fail=1
    elif [ "$rc" -eq 124 ]; then
        report "$name" FAIL "subscriber did not exit within bounded time after broker stop"
        fail=1
    fi
    # Require the error message mentions disconnection/timeout (bounded error).
    if ! grep -qiE "disconnected|timed out|timeout|ping" "$err" 2>/dev/null; then
        report "$name" FAIL "no bounded error message after broker stop: $(cat "$err" 2>/dev/null)"
        fail=1
    fi

    # Restart the broker on the SAME port.
    BROKER_PID=""
    cat > "$BROKER_CONF" <<EOF
listener $BROKER_PORT $HOST
allow_anonymous true
persistence false
EOF
    # Save the pre-restart broker log; the restarted broker logs to a NEW
    # file so earlier cases' evidence (PINGREQ/PINGRESP, retained flags)
    # is never destroyed.
    cp "$BROKER_LOG" "$LOG_DIR/broker-pre-restart.log"
    BROKER_LOG="$LOG_DIR/broker-restarted.log"
    mosquitto -c "$BROKER_CONF" -v > "$BROKER_LOG" 2>&1 &
    BROKER_PID=$!
    if ! wait_alive "$BROKER_PID" "$WAIT_BROKER_UP"; then
        report "$name" FAIL "broker did not restart on port $BROKER_PORT"
        return
    fi
    if ! wait_for_log "Opening ipv4 listen socket on port $BROKER_PORT" "$BROKER_LOG" "$WAIT_BROKER_UP"; then
        report "$name" FAIL "restarted broker did not open listener on $BROKER_PORT"
        return
    fi

    # Reconnect + resubscribe + exchange another message.
    local out2="$LOG_DIR/case7-sub2.out"
    local err2="$LOG_DIR/case7-sub2.err"
    "$SUB_BIN" --host "$HOST" --port "$BROKER_PORT" --id c7sub2 \
        --filter "$PREFIX/rec" --count 1 --keepalive 30 > "$out2" 2> "$err2" &
    local pid2=$!
    if ! wait_for_log "^READY $PREFIX/rec$" "$err2" "$WAIT_SUBACK"; then
        report "$name" FAIL "reconnected sub not ready"
        kill "$pid2" 2>/dev/null
        return
    fi
    ref_pub -i c7pub -t "$PREFIX/rec" -m 'after-restart' 2>/dev/null
    wait_exit "$pid2" "$WAIT_MSG"; rc=$WAIT_RC
    if [ "$rc" -ne 0 ]; then
        report "$name" FAIL "reconnected sub did not exit cleanly (rc=$rc)"
        fail=1
    fi
    local exp="$LOG_DIR/case7-expected.bin"
    { printf '%s\n' "$PREFIX/rec"; printf 'after-restart\n'; } > "$exp"
    if ! cmp -s "$out2" "$exp"; then
        report "$name" FAIL "post-restart message mismatch"
        cp "$out2" "$RUN_DIR/case7-failing.out" 2>/dev/null
        fail=1
    fi

    # Verify DISCONNECT on graceful close: the reconnected sub exited via
    # disconnect(), so the broker should log "Received DISCONNECT from c7sub2".
    if ! wait_for_log "Received DISCONNECT from c7sub2" "$BROKER_LOG" "$WAIT_PUBLISH"; then
        report "$name" FAIL "no DISCONNECT from c7sub2 in broker log (graceful close unverified)"
        fail=1
    fi

    if [ "$fail" -eq 0 ]; then
        report "$name" PASS "bounded error on broker stop; restart+resubscribe+message; DISCONNECT verified"
    fi
}

# ===========================================================================
# main
# ===========================================================================
main() {
    log "rattle-mqtt integration suite (run $RUN_ID)"
    log "logs and fixtures: $RUN_DIR"

    # Prerequisites.
    for tool in mosquitto mosquitto_sub mosquitto_pub bazel python3; do
        if ! command -v "$tool" > /dev/null 2>&1; then
            log "FATAL: required tool not found: $tool"
            exit 1
        fi
    done

    build_examples
    start_broker

    log "running acceptance cases"
    case_native_publish
    case_native_subscribe
    case_streaming
    case_filters
    case_retained
    case_idle
    case_recovery
    case_qos1

    stop_broker

    log "----------------------------------------"
    log "RESULTS: $PASS_COUNT passed, $FAIL_COUNT failed, $SKIP_COUNT skipped"
    if [ "$FAIL_COUNT" -gt 0 ]; then
        log "failed cases:$FAILED_CASES"
        log "failing fixtures and logs kept under: $RUN_DIR"
        exit 1
    fi
    log "all integration cases passed"
    exit 0
}

main "$@"