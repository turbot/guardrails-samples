#!/bin/bash
#
# Tests for run-controls-fast.sh. They run against a stub `turbot` CLI (tests/stub/turbot), so no workspace,
# credentials or AWS access is needed. Needs: bash, python3, jq, awk, pgrep.
#
#   ./tests/run-tests.sh              run everything (a few minutes: several tests wait on timers)
#   ./tests/run-tests.sh seed         run only the tests whose name contains "seed"
#
# What this does NOT cover: the real Turbot CLI/API, real cursor tokens, CloudWatch, real database load.
# Run a --max-controls smoke test on a real workspace before a big run.

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="${SCRIPT_UNDER_TEST:-${HERE}/../run-controls-fast.sh}"   # SCRIPT_UNDER_TEST: test another copy of the script (the built-in signal tests need the load-*.sh scripts next to it)
export PATH="${HERE}/stub:${PATH}"
export NODE_NO_WARNINGS=1

WORK=$(mktemp -d)
PASS=0
FAIL=0
ONLY="$1"

function cleanup {
    pkill -f "${WORK}" 2> /dev/null
    rm -rf "${WORK}"
}
trap cleanup EXIT

# ---- helpers ----------------------------------------------------------------------------------------------

function newcase {
    export STUB_DIR="${WORK}/$1"
    ST="${STUB_DIR}/state"
    mkdir -p "${STUB_DIR}"
    export STUB_N=${2:-400} STUB_LAT=${3:-0.02}
    unset STUB_FAIL_IDS STUB_BAD_IDS STUB_NOTFOUND_IDS STUB_SPLIT STUB_FETCH_FAIL STUB_FETCH_FAIL_COUNT STUB_PROC_SECS
}

function fast {
    /bin/bash "${SCRIPT}" --filter 'state:active' --dry-run false --state-dir "${ST}" "$@"
}

# Starts the script in the background and sets PID to the SCRIPT's pid (a shell function in the background would
# be a subshell, and signals sent to it would never reach the script). Output goes to $STUB_DIR/out.log.
function start_fast {
    /bin/bash "${SCRIPT}" --filter 'state:active' --dry-run false --state-dir "${ST}" "$@" > "${STUB_DIR}/out.log" 2>&1 &
    PID=$!
}

function lines { [[ -f "$1" ]] && wc -l < "$1" | tr -d ' ' || echo 0; }
function uniq_ids { [[ -f "${STUB_DIR}/ids.log" ]] && sort -u "${STUB_DIR}/ids.log" | wc -l | tr -d ' ' || echo 0; }
function leftover { pgrep -f "${ST}" 2> /dev/null | wc -l | tr -d ' '; }

function ok {   # name
    PASS=$((PASS + 1)); echo "  PASS  $1"
}
function bad {  # name detail
    FAIL=$((FAIL + 1)); echo "  FAIL  $1   ($2)"
}
function eq {   # name actual expected
    if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "got '$2', expected '$3'"; fi
}
function has {  # name file pattern
    if grep -qE "$3" "$2" 2> /dev/null; then ok "$1"; else bad "$1" "pattern '$3' not found in $2"; fi
}
function hasnt { # name file pattern
    if grep -qE "$3" "$2" 2> /dev/null; then bad "$1" "unexpected '$3' in $2"; else ok "$1"; fi
}

function exactly_once {  # name  (expects STUB_N controls)
    eq "$1: every control submitted exactly once" "$(lines "${STUB_DIR}/ids.log") / $(uniq_ids)" "${STUB_N} / ${STUB_N}"
}

# max concurrent batch calls among calls that STARTED between epoch $2 and $3 (0 = open end)
function maxconc {
    python3 - "${STUB_DIR}/mut.log" "$1" "$2" <<'PY'
import sys
rows=[tuple(map(float,l.split()[:2])) for l in open(sys.argv[1])]
lo,hi=float(sys.argv[2]),float(sys.argv[3])
sel=[r for r in rows if r[0]>=lo and (hi==0 or r[0]<hi)]
ev=sorted([(a,1) for a,b in sel]+[(b,-1) for a,b in sel]); cur=mx=0
for t,d in ev:
    cur+=d; mx=max(mx,cur)
print(mx)
PY
}
function starts_between {  # number of batch calls started between epoch $1 and $2
    python3 - "${STUB_DIR}/mut.log" "$1" "$2" <<'PY'
import sys
rows=[tuple(map(float,l.split()[:2])) for l in open(sys.argv[1])]
lo,hi=float(sys.argv[2]),float(sys.argv[3])
print(len([r for r in rows if lo<=r[0]<hi]))
PY
}
function now { python3 -c 'import time;print(time.time())'; }

function wait_gone {  # pid seconds
    local I
    for (( I=0; I<$2*2; I++ )); do kill -0 "$1" 2> /dev/null || return 0; sleep 0.5; done
    return 1
}

# ---- tests ------------------------------------------------------------------------------------------------

function t_dry_run {
    newcase dry 7
    /bin/bash "${SCRIPT}" --filter 'state:active' --batch-size 3 > "${STUB_DIR}/out.log" 2>&1
    eq "dry-run: lists all controls" "$(grep -c 'Control [0-9]* of 7' "${STUB_DIR}/out.log")" "7"
    eq "dry-run: submits nothing" "$(lines "${STUB_DIR}/ids.log")" "0"
}

function t_full_run_and_report {
    newcase full 200
    fast --workers 3 --batch-size 10 --sleep-time 0 --fetch-sleep 0 --metrics-interval 1 > "${STUB_DIR}/out.log" 2>&1
    eq "full run: exit code" "$?" "0"
    exactly_once "full run"
    has "full run: reports the filter as exhausted" "${STUB_DIR}/out.log" "Filter exhausted"
    eq "full run: ledger matches" "$(lines "${ST}/ledger")" "200"
    eq "full run: no leftover processes" "$(leftover)" "0"
    eq "metrics: 11 columns on every row" "$(awk -F, '{print NF}' "${ST}/metrics.csv" | sort -u | tr '\n' ' ')" "11 "
    /bin/bash "${SCRIPT}" --report "${ST}" > "${STUB_DIR}/report.log" 2>&1
    has "report: counts the controls done" "${STUB_DIR}/report.log" "Controls done:   200 "
    # second pass over the finished state dir
    fast --workers 3 --batch-size 10 --sleep-time 0 --fetch-sleep 0 > "${STUB_DIR}/out2.log" 2>&1
    has "second pass: nothing new" "${STUB_DIR}/out2.log" "submitted this run: 0 "
    eq "second pass: no extra submissions" "$(lines "${STUB_DIR}/ids.log")" "200"
}

function t_max_controls {
    newcase max 400
    fast --workers 2 --batch-size 10 --sleep-time 0 --fetch-sleep 0 --max-controls 25 > "${STUB_DIR}/out.log" 2>&1
    eq "max-controls: submits exactly the cap" "$(lines "${STUB_DIR}/ids.log")" "25"
    has "max-controls: says the filter was not fully processed" "${STUB_DIR}/out.log" "NOT fully processed"
}

function t_seed_ledger {
    newcase seed 10
    cat > "${STUB_DIR}/old.log" <<'EOF'
[INFO] Running controls 1-60 of 10
[INFO] [W1] Process "5001" assigned to re-run control "1000000"
[INFO] [W2] Process "5002" assigned to re-run control "1000001"
[INFO] Process null assigned to re-run control "1000002"
[INFO] Process  assigned to re-run control "1000003"
[INFO] Process "5004" assigned to re-run control 1000004
[INFO] Process "5005" assigned to re-run control "1000005" (after terminating previous process)
EOF
    /bin/bash "${SCRIPT}" --state-dir "${ST}" --seed-ledger-from-log "${STUB_DIR}/old.log" > "${STUB_DIR}/seed.log" 2>&1
    eq "seed: only real process lines count" "$(sort "${ST}/ledger" | tr '\n' ' ')" "1000000 1000001 1000004 1000005 "
    fast --workers 2 --batch-size 3 --sleep-time 0 --fetch-sleep 0 > "${STUB_DIR}/out.log" 2>&1
    eq "seed: run submits only the rest" "$(sort "${STUB_DIR}/ids.log" | tr '\n' ' ')" "1000002 1000003 1000006 1000007 1000008 1000009 "
    : > "${STUB_DIR}/empty.log"
    /bin/bash "${SCRIPT}" --state-dir "${ST}" --seed-ledger-from-log "${STUB_DIR}/empty.log" > /dev/null 2>&1
    eq "seed: an empty log is an error" "$?" "1"
    eq "seed: ledger unchanged after the error" "$(lines "${ST}/ledger")" "10"
}

function t_failures_and_terminate {
    newcase fail 60 0.01
    export STUB_FAIL_IDS=1000015 STUB_BAD_IDS=1000033
    fast --workers 2 --batch-size 10 --sleep-time 0 --fetch-sleep 0 --retry-pause 1 > "${STUB_DIR}/out.log" 2>&1
    eq "failures: only the two bad controls are missing" "$(uniq_ids)" "58"
    eq "failures: both are listed in the failed file" "$(cut -d' ' -f1 "${ST}/failed" | tr '\n' ' ')" "1000015 1000033 "
    eq "failures: neither is in the ledger" "$(grep -cE '1000015|1000033' "${ST}/ledger")" "0"
    unset STUB_BAD_IDS
    : > "${STUB_DIR}/terminated"; : > "${ST}/failed"
    fast --workers 2 --batch-size 10 --sleep-time 0 --fetch-sleep 0 --retry-pause 1 --terminate-running > "${STUB_DIR}/out2.log" 2>&1
    eq "terminate-running: the running one is terminated and re-run" "$(cat "${STUB_DIR}/terminated" | tr '\n' ' ')" "1000015 "
    eq "terminate-running: ledger now complete" "$(lines "${ST}/ledger")" "60"
}

function t_workers_file_live_change {
    newcase wf 900 0.05
    start_fast --workers 1 --batch-size 10 --sleep-time 1 --fetch-sleep 0
    sleep 6
    local EDIT; EDIT=$(now)
    echo 4 > "${ST}/workers"
    sleep 8
    kill -TERM ${PID}; wait ${PID}
    sleep 1
    eq "workers file: nothing left running after SIGTERM" "$(leftover)" "0"
    eq "workers file: 1 worker before the edit" "$(maxconc 0 "${EDIT}")" "1"
    local AFTER; AFTER=$(maxconc "$(python3 -c "print(${EDIT}+2)")" 0)
    if (( AFTER >= 3 )); then ok "workers file: >= 3 concurrent after the edit (saw ${AFTER})"; else bad "workers file: raise took no effect" "max ${AFTER}"; fi
}

function governor_run {  # extra args... ; starts in background, sets PID, uses STUB_DIR/load and /mode
    /bin/bash "${SCRIPT}" --filter 'state:active' --dry-run false --state-dir "${ST}" --workers 4 --batch-size 5 \
        --sleep-time 0 --fetch-sleep 0 --load-cmd "${LOADCMD}" --load-high 80 --load-low 60 \
        --load-interval 1 --hold 1 --metrics-interval 1 "$@" > "${STUB_DIR}/out.log" 2>&1 &
    PID=$!
}

function t_governor_ramp_cut_pause_resume {
    newcase gov 100000
    echo 50 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"
    governor_run --start-workers 1
    sleep 12
    local T1; T1=$(now)
    echo 90 > "${STUB_DIR}/load"; sleep 10
    local T2; T2=$(now)
    echo 50 > "${STUB_DIR}/load"; sleep 9
    local T3; T3=$(now)
    kill -TERM ${PID}; wait ${PID}
    local PEAK; PEAK=$(maxconc 0 "${T1}")
    if (( PEAK >= 3 )); then ok "governor: ramps up while load is low (peak ${PEAK})"; else bad "governor: no ramp" "peak ${PEAK}"; fi
    has "governor: spike is cut at once (4 -> 2)" "${STUB_DIR}/out.log" "workers 4 -> 2"
    has "governor: keeps cutting to a pause (-> 0)" "${STUB_DIR}/out.log" "workers 1 -> 0"
    eq "governor: no batch starts while paused" "$(starts_between "$(python3 -c "print(${T1}+6)")" "${T2}")" "0"
    local RESUMED; RESUMED=$(starts_between "$(python3 -c "print(${T2}+4)")" "${T3}")
    if (( RESUMED > 0 )); then ok "governor: resumes when load drops"; else bad "governor: no resume" "starts ${RESUMED}"; fi
    /bin/bash "${SCRIPT}" --report "${ST}" > "${STUB_DIR}/report.log" 2>&1
    has "report: shows worker changes" "${STUB_DIR}/report.log" "Worker changes:  [0-9]+ up, [0-9]+ down"
}

function t_governor_signal_failures {
    # (a) paused by a high reading, then blind: must stay paused
    newcase sigA 100000; echo 90 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"
    governor_run --start-workers 2; sleep 4; echo fail > "${STUB_DIR}/mode"; sleep 8
    kill -TERM ${PID}; wait ${PID}
    eq "signal failure while paused: nothing submitted" "$(lines "${STUB_DIR}/ids.log")" "0"
    hasnt "signal failure while paused: no fallback to 1 worker" "${STUB_DIR}/out.log" "falling back"
    # (b) running with several workers, then garbage: falls to 1
    newcase sigB 100000; echo 50 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"
    governor_run --start-workers 3; sleep 5; echo garbage > "${STUB_DIR}/mode"; sleep 9
    local T; T=$(now); sleep 4
    kill -TERM ${PID}; wait ${PID}
    has "signal failure while running: falls back to 1 worker" "${STUB_DIR}/out.log" "falling back to 1 worker"
    eq "signal failure while running: 1 concurrent batch afterwards" "$(maxconc "${T}" 0)" "1"
    # (c) never a valid reading: starts on 1 worker anyway
    newcase sigC 100000; echo 50 > "${STUB_DIR}/load"; echo fail > "${STUB_DIR}/mode"
    governor_run --start-workers 2; sleep 10
    kill -TERM ${PID}; wait ${PID}
    has "no valid reading ever: falls back to 1 worker" "${STUB_DIR}/out.log" "falling back to 1 worker"
    if (( $(lines "${STUB_DIR}/ids.log") > 0 )); then ok "no valid reading ever: run proceeds"; else bad "no valid reading ever" "nothing submitted"; fi
    # (d) stderr noise next to a valid number is fine
    newcase sigD 100000; echo 50 > "${STUB_DIR}/load"; echo noisy > "${STUB_DIR}/mode"
    governor_run --start-workers 2; sleep 5
    kill -TERM ${PID}; wait ${PID}
    hasnt "stderr noise: reading still accepted" "${STUB_DIR}/out.log" "unavailable"
    has "stderr noise: governor logged a load" "${STUB_DIR}/out.log" "\[GOV\] load=50"
}

function t_stop_and_resume {
    newcase stop 600 0.05
    start_fast --workers 3 --batch-size 10 --sleep-time 1 --fetch-sleep 0
    sleep 6; kill -TERM ${PID}; wait ${PID}; local RC=$?
    eq "stop: SIGTERM exit code" "${RC}" "130"
    sleep 1
    eq "stop: nothing left running" "$(leftover)" "0"
    local PART; PART=$(lines "${STUB_DIR}/ids.log")
    if (( PART > 0 && PART < 600 )); then ok "stop: stopped part-way (${PART} of 600)"; else bad "stop: not part-way" "${PART}"; fi
    fast --workers 3 --batch-size 10 --sleep-time 1 --fetch-sleep 0 > "${STUB_DIR}/o2.log" 2>&1
    eq "resume: exit code" "$?" "0"
    exactly_once "resume"
}

function t_kill9_leaves_nothing_running {
    newcase k9 100000; echo 40 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"
    governor_run --start-workers 3; sleep 6
    kill -9 ${PID}; wait ${PID} 2> /dev/null
    sleep 3
    local N1; N1=$(lines "${STUB_DIR}/ids.log"); sleep 5
    eq "kill -9: no submissions afterwards" "$(lines "${STUB_DIR}/ids.log")" "${N1}"
    eq "kill -9: all helper processes exit" "$(leftover)" "0"
}

function t_dead_id_stream_is_an_error {
    newcase eos 100000
    start_fast --workers 2 --batch-size 5 --sleep-time 0 --fetch-sleep 0
    sleep 3
    pkill -9 -f "awk.*${ST}/ledger"
    wait_gone ${PID} 30 || { kill -TERM ${PID}; wait ${PID}; }
    wait ${PID} 2> /dev/null; local RC=$?
    eq "dead ID stream: exit code 6" "${RC}" "6"
    hasnt "dead ID stream: not reported as exhausted" "${STUB_DIR}/out.log" "Filter exhausted"
}

function t_paste_guard {
    newcase paste 5
    /bin/bash "${SCRIPT}" --filter $'\xe2\x80\x98state:active\xe2\x80\x99' > "${STUB_DIR}/o.log" 2>&1
    eq "paste guard: curly quotes rejected" "$?" "1"
    /bin/bash "${SCRIPT}" $'\xe2\x80\x93workers' 2 > "${STUB_DIR}/o.log" 2>&1
    eq "paste guard: long dash rejected" "$?" "1"
    /bin/bash "${SCRIPT}" --start-workers 0 --filter x --dry-run false --state-dir "${ST}" --load-cmd true --load-high 2 --load-low 1 > "${STUB_DIR}/o.log" 2>&1
    eq "arguments: --start-workers 0 rejected" "$?" "1"
}

function t_not_found_in_batch {
    # Real server behaviour: a batch that hits a missing control answers with error text only. The missing control is
    # skipped and the rest is re-run as one batch (not one request per control), without terminating anything.
    newcase nf 60 0.01
    export STUB_NOTFOUND_IDS=1000015,1000016,1000041 STUB_PROC_SECS=3
    fast --workers 2 --batch-size 10 --sleep-time 0 --fetch-sleep 0 --retry-pause 4 --terminate-running > "${STUB_DIR}/out.log" 2>&1
    eq "not found: exit code" "$?" "0"
    eq "not found: every existing control was run" "$(uniq_ids)" "57"
    eq "not found: all of them are in the ledger" "$(lines "${ST}/ledger")" "57"
    eq "not found: only the 3 missing controls failed" "$(cut -d' ' -f1 "${ST}/failed" | sort | tr '\n' ' ')" "1000015 1000016 1000041 "
    has "not found: the reason is recorded" "${ST}/failed" "not found"
    eq "not found: nothing was terminated (even with --terminate-running)" "$(lines "${STUB_DIR}/terminated")" "0"
    local CALLS; CALLS=$(grep -c mut "${STUB_DIR}/calls.log")
    if (( CALLS <= 12 )); then ok "not found: bounded number of requests (${CALLS})"; else bad "not found: too many requests" "${CALLS}, one-by-one fallback?"; fi
    hasnt "not found: no one-by-one fallback" "${STUB_DIR}/out.log" "retrying those controls individually"
    has "not found: the final warning says they no longer exist" "${STUB_DIR}/out.log" "3 of them no longer exist"
    local DUP; DUP=$(( $(lines "${STUB_DIR}/ids.log") - $(uniq_ids) ))
    if (( DUP <= 25 )); then ok "not found: few controls run twice (${DUP})"; else bad "not found: many duplicate runs" "${DUP}"; fi
}

function t_conflict_after_failed_batch_counts_as_done {
    # No pause: the controls the failed batch did start are still running, answer "already started" on the retry,
    # and must be counted as done exactly once (no duplicate runs, no terminate)
    newcase nfc 30 0.01
    export STUB_NOTFOUND_IDS=1000015 STUB_PROC_SECS=3
    fast --workers 1 --batch-size 10 --sleep-time 0 --fetch-sleep 0 --retry-pause 0 --terminate-running > "${STUB_DIR}/out.log" 2>&1
    eq "conflict after failed batch: exit code" "$?" "0"
    eq "conflict after failed batch: every other control ran exactly once" "$(lines "${STUB_DIR}/ids.log") / $(uniq_ids)" "29 / 29"
    eq "conflict after failed batch: all 29 in the ledger" "$(lines "${ST}/ledger")" "29"
    eq "conflict after failed batch: nothing terminated" "$(lines "${STUB_DIR}/terminated")" "0"
    has "conflict after failed batch: logged as started by the failed batch" "${STUB_DIR}/out.log" "started by the batch that just failed"
}

function t_unparseable_batch_error_falls_back_to_single_runs {
    newcase bad 20 0.01
    export STUB_BAD_IDS=1000007
    fast --workers 1 --batch-size 10 --sleep-time 0 --fetch-sleep 0 > "${STUB_DIR}/out.log" 2>&1
    has "unknown batch error: falls back to one-by-one runs" "${STUB_DIR}/out.log" "retrying those controls individually"
    eq "unknown batch error: the other 19 controls ran exactly once" "$(lines "${STUB_DIR}/ids.log") / $(uniq_ids)" "19 / 19"
    eq "unknown batch error: the bad one is in the failed file" "$(cut -d' ' -f1 "${ST}/failed" | tr '\n' ' ')" "1000007 "
}

# provider of a control ID for STUB_SPLIT="aws:120,azure:20,gcp:60"
function provider_of {
    local K=$(( $1 - 1000000 ))
    if (( K < 120 )); then echo aws; elif (( K < 140 )); then echo azure; else echo gcp; fi
}

function t_providers_spread_and_take_over {
    newcase prov 200 0.05
    export STUB_SPLIT="aws:120,azure:20,gcp:60"
    fast --providers aws,azure,gcp --batch-size 5 --sleep-time 1 --fetch-sleep 0 > "${STUB_DIR}/out.log" 2>&1
    eq "providers: exit code" "$?" "0"
    exactly_once "providers"
    eq "providers: ledger complete" "$(lines "${ST}/ledger")" "200"
    has "providers: counts per provider are shown" "${STUB_DIR}/out.log" "aws: 120 controls"
    has "providers: counts add up" "${STUB_DIR}/out.log" "cover the 200 controls matching --filter \(difference 0"
    has "providers: 3 workers by default" "${STUB_DIR}/out.log" "Workers: up to 3"
    local FIRST P KINDS=""
    for FIRST in $(head -15 "${STUB_DIR}/ids.log"); do KINDS+="$(provider_of "${FIRST}")"$'\n'; done
    eq "providers: the first 3 batches are on 3 different providers" "$(echo "${KINDS}" | sort -u | grep -c .)" "3"
    # take-over: once the last non-AWS control is done, AWS alone must still keep all 3 workers busy
    local LAST_OTHER; LAST_OTHER=$(awk '{print $1, $2}' "${STUB_DIR}/ids.ts" | while read -r T ID; do [[ $(provider_of "${ID}") != aws ]] && echo "${T}"; done | sort -n | tail -1)
    local AFTER; AFTER=$(maxconc "$(python3 -c "print(${LAST_OTHER}+0.05)")" 0)
    if (( AFTER >= 3 )); then ok "providers: a finished provider's workers move to the others (3 concurrent after it)"; else bad "providers: take-over" "only ${AFTER} concurrent after the other providers finished"; fi
}

function t_providers_coverage_gap {
    newcase gap 240
    export STUB_SPLIT="aws:100,azure:20,gcp:60"      # 60 controls belong to no listed provider
    /bin/bash "${SCRIPT}" --filter 'state:active' --providers aws,azure,gcp > "${STUB_DIR}/dry.log" 2>&1
    eq "coverage gap, dry run: exit code" "$?" "0"
    has "coverage gap, dry run: warns about the difference" "${STUB_DIR}/dry.log" "cover 180 of the 240"
    hasnt "coverage gap, dry run: does not list controls" "${STUB_DIR}/dry.log" "Control 1 of"
    fast --providers aws,azure,gcp --batch-size 5 --sleep-time 0 --fetch-sleep 0 > "${STUB_DIR}/out.log" 2>&1
    eq "coverage gap: exit code" "$?" "0"
    eq "coverage gap: only the covered controls were run" "$(uniq_ids)" "180"
    has "coverage gap: final message says what is left" "${STUB_DIR}/out.log" "60 controls matching --filter belong to none"
}

function t_providers_arguments {
    newcase pargs 10
    /bin/bash "${SCRIPT}" --filter x --providers aws,AWS > "${STUB_DIR}/o.log" 2>&1
    eq "providers: upper case name rejected" "$?" "1"
    /bin/bash "${SCRIPT}" --filter x --providers aws,aws > "${STUB_DIR}/o.log" 2>&1
    eq "providers: duplicate rejected" "$?" "1"
    /bin/bash "${SCRIPT}" --filter x --providers a,b,c,d,e,f,g > "${STUB_DIR}/o.log" 2>&1
    eq "providers: more than 6 rejected" "$?" "1"
    /bin/bash "${SCRIPT}" --filter x --providers "aws gcp" > "${STUB_DIR}/o.log" 2>&1
    eq "providers: space in a name rejected" "$?" "1"
}

function t_providers_max_controls_is_per_provider {
    newcase pmax 200
    export STUB_SPLIT="aws:120,azure:20,gcp:60"
    fast --providers aws,azure,gcp --batch-size 2 --sleep-time 0 --fetch-sleep 0 --max-controls 4 > "${STUB_DIR}/out.log" 2>&1
    eq "providers: --max-controls caps each provider" "$(lines "${STUB_DIR}/ids.log")" "12"
    eq "providers: every provider got its share" "$(for I in $(cat "${STUB_DIR}/ids.log"); do provider_of "${I}"; done | sort | uniq -c | awk '{print $1}' | tr '\n' ' ')" "4 4 4 "
}

function t_providers_stop_and_resume {
    newcase pstop 600 0.05
    export STUB_SPLIT="aws:300,azure:50,gcp:250"
    start_fast --providers aws,azure,gcp --batch-size 10 --sleep-time 1 --fetch-sleep 0
    sleep 7; kill -TERM ${PID}; wait ${PID}; local RC=$?
    eq "providers stop: SIGTERM exit code" "${RC}" "130"
    sleep 3
    eq "providers stop: nothing left running" "$(leftover)" "0"
    eq "providers stop: fifos removed" "$(ls "${ST}/streams" 2> /dev/null | wc -l | tr -d ' ')" "0"
    local PART; PART=$(lines "${STUB_DIR}/ids.log")
    if (( PART > 0 && PART < 600 )); then ok "providers stop: stopped part-way (${PART} of 600)"; else bad "providers stop: not part-way" "${PART}"; fi
    fast --providers aws,azure,gcp --batch-size 10 --sleep-time 1 --fetch-sleep 0 > "${STUB_DIR}/o2.log" 2>&1
    eq "providers resume: exit code" "$?" "0"
    exactly_once "providers resume"
}

function t_providers_kill9_leaves_nothing_running {
    newcase pk9 100000
    export STUB_SPLIT="aws:60000,azure:10000,gcp:30000"
    start_fast --providers aws,azure,gcp --batch-size 10 --sleep-time 1 --fetch-sleep 0
    sleep 6
    kill -9 ${PID}; wait ${PID} 2> /dev/null
    sleep 8
    local N1; N1=$(lines "${STUB_DIR}/ids.log"); sleep 4
    eq "providers kill -9: no submissions afterwards" "$(lines "${STUB_DIR}/ids.log")" "${N1}"
    eq "providers kill -9: all helper processes exit" "$(leftover)" "0"
}

function t_providers_fetch_failure_in_one_stream {
    newcase pfetch 200
    export STUB_SPLIT="aws:100,azure:20,gcp:80" STUB_FETCH_FAIL=azure
    fast --providers aws,azure,gcp --batch-size 5 --sleep-time 0 --fetch-sleep 0 --fetch-retries 2 > "${STUB_DIR}/out.log" 2>&1
    eq "providers fetch failure (permanent): exit code 5" "$?" "5"
    eq "providers fetch failure (permanent): the other providers still ran" "$(uniq_ids)" "180"
    has "providers fetch failure (permanent): names the provider and says to re-run" "${STUB_DIR}/out.log" "Could not fetch control IDs, provider azure, giving up after 2 attempts"
}

function t_providers_fetch_failure_recovers {
    # a short outage must not drop a provider: the fetch is retried and the run completes
    newcase pfetch2 200
    export STUB_SPLIT="aws:100,azure:20,gcp:80" STUB_FETCH_FAIL=azure STUB_FETCH_FAIL_COUNT=2
    fast --providers aws,azure,gcp --batch-size 5 --sleep-time 0 --fetch-sleep 0 --fetch-retries 5 > "${STUB_DIR}/out.log" 2>&1
    eq "providers fetch failure (transient): exit code" "$?" "0"
    exactly_once "providers fetch failure (transient)"
    has "providers fetch failure (transient): the retries are logged" "${STUB_DIR}/out.log" "retrying in 5s"
    hasnt "providers fetch failure (transient): no give-up" "${STUB_DIR}/out.log" "giving up"
}

function t_providers_coverage_within_churn {
    newcase churn 200
    export STUB_SPLIT="aws:100,azure:20,gcp:79"      # 1 control belongs to none: normal churn, not a gap
    fast --providers aws,azure,gcp --batch-size 5 --sleep-time 0 --fetch-sleep 0 > "${STUB_DIR}/out.log" 2>&1
    has "coverage within churn: reported as normal" "${STUB_DIR}/out.log" "within the normal churn"
    hasnt "coverage within churn: no warning" "${STUB_DIR}/out.log" "belong to none"
    hasnt "coverage within churn: no warning at the start" "${STUB_DIR}/out.log" "WARN. The providers cover"
}

function t_governor_thresholds_change_live {
    newcase thr 100000
    echo 70 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"
    governor_run --start-workers 3           # flags: high 80, low 60; 70 is in between
    local G
    sleep 5; G=$(grep '\[GOV\] load=' "${STUB_DIR}/out.log" | tail -1)
    if [[ ${G} == *"high 80, low 60) workers 3 -> 3"* ]]; then ok "thresholds: flags apply at the start"; else bad "thresholds: start" "${G}"; fi
    echo 65 > "${ST}/load_high"; sleep 4
    has "thresholds: lowering load_high cuts workers (load 70 >= 65)" "${STUB_DIR}/out.log" "high 65, low 60\) workers 3 -> 1"
    echo abc > "${ST}/load_high"; sleep 3; G=$(grep '\[GOV\] load=' "${STUB_DIR}/out.log" | tail -1)
    if [[ ${G} == *"high 80, low 60)"* ]]; then ok "thresholds: a non numeric file falls back to the flag"; else bad "thresholds: garbage" "${G}"; fi
    echo 50 > "${ST}/load_high"; sleep 3; G=$(grep '\[GOV\] load=' "${STUB_DIR}/out.log" | tail -1)
    if [[ ${G} == *"high 80, low 60)"* ]]; then ok "thresholds: high <= low is refused, flags apply"; else bad "thresholds: inconsistent" "${G}"; fi
    kill -TERM ${PID}; wait ${PID}
    sleep 1
    eq "thresholds: nothing left running" "$(leftover)" "0"
}

function t_providers_with_governor {
    newcase pgov 100000
    export STUB_SPLIT="aws:60000,azure:10000,gcp:30000"
    echo 50 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"
    governor_run --providers aws,azure,gcp --start-workers 3
    sleep 9
    local T1; T1=$(now)
    echo 90 > "${STUB_DIR}/load"; sleep 10
    local T2; T2=$(now)
    echo 50 > "${STUB_DIR}/load"; sleep 9
    local T3; T3=$(now)
    kill -TERM ${PID}; wait ${PID}
    sleep 1
    eq "providers+governor: nothing left running" "$(leftover)" "0"
    eq "providers+governor: all three providers got work" "$(for I in $(cat "${STUB_DIR}/ids.log"); do K=$((I-1000000)); if (( K < 60000 )); then echo aws; elif (( K < 70000 )); then echo azure; else echo gcp; fi; done | sort -u | wc -l | tr -d ' ')" "3"
    local PEAK; PEAK=$(maxconc 0 "${T1}")
    if (( PEAK >= 3 )); then ok "providers+governor: 3 concurrent batches while load is low (${PEAK})"; else bad "providers+governor: no 3 concurrent" "${PEAK}"; fi
    eq "providers+governor: no batch starts while paused" "$(starts_between "$(python3 -c "print(${T1}+6)")" "${T2}")" "0"
    local RESUMED; RESUMED=$(starts_between "$(python3 -c "print(${T2}+4)")" "${T3}")
    if (( RESUMED > 0 )); then ok "providers+governor: resumes when load drops"; else bad "providers+governor: no resume" "starts ${RESUMED}"; fi
}

# Two load signals (e.g. DB CPU and cache memory): signal 1 has high 80 / low 60, signal 2 has high 70 / low 40
function two_signal_run {  # extra args...
    /bin/bash "${SCRIPT}" --filter 'state:active' --dry-run false --state-dir "${ST}" --workers 4 --batch-size 5 \
        --sleep-time 0 --fetch-sleep 0 --load-cmd "${LOADCMD}" --load-high 80 --load-low 60 \
        --load-cmd "${LOADCMD} 2" --load-high 70 --load-low 40 \
        --load-interval 1 --hold 1 --metrics-interval 1 "$@" > "${STUB_DIR}/out.log" 2>&1 &
    PID=$!
}

function t_two_signals_cut_pause_resume {
    newcase two 100000
    echo 50 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"; echo 30 > "${STUB_DIR}/load2"; echo ok > "${STUB_DIR}/mode2"
    two_signal_run --start-workers 1
    sleep 12
    local T1; T1=$(now)
    echo 75 > "${STUB_DIR}/load2"; sleep 10          # only signal 2 is high; signal 1 stays low
    local T2; T2=$(now)
    echo 30 > "${STUB_DIR}/load2"; sleep 9
    local T3; T3=$(now)
    kill -TERM ${PID}; wait ${PID}
    sleep 1
    local PEAK; PEAK=$(maxconc 0 "${T1}")
    if (( PEAK >= 3 )); then ok "two signals: ramps up while both are low (peak ${PEAK})"; else bad "two signals: no ramp" "peak ${PEAK}"; fi
    has "two signals: both readings are logged with their own thresholds" "${STUB_DIR}/out.log" "\[GOV\] load=50 \(high 80, low 60\) load2=30 \(high 70, low 40\) workers"
    has "two signals: signal 2 alone cuts (load low, load2 high)" "${STUB_DIR}/out.log" "load=50 \(high 80, low 60\) load2=75 \(high 70, low 40\) workers 4 -> 2"
    has "two signals: signal 2 alone cuts to a pause" "${STUB_DIR}/out.log" "load2=75 \(high 70, low 40\) workers 1 -> 0"
    eq "two signals: no batch starts while paused" "$(starts_between "$(python3 -c "print(${T1}+6)")" "${T2}")" "0"
    local RESUMED; RESUMED=$(starts_between "$(python3 -c "print(${T2}+4)")" "${T3}")
    if (( RESUMED > 0 )); then ok "two signals: resumes when signal 2 drops"; else bad "two signals: no resume" "starts ${RESUMED}"; fi
    eq "two signals: metrics rows have 12 columns" "$(awk -F, '{print NF}' "${ST}/metrics.csv" | sort -u | tr '\n' ' ')" "12 "
    has "two signals: metrics header names the second signal" "${ST}/metrics.csv" "^epoch,.*rate_per_min,load_2$"
    /bin/bash "${SCRIPT}" --report "${ST}" > "${STUB_DIR}/report.log" 2>&1
    has "two signals: report shows the first signal" "${STUB_DIR}/report.log" "Load reading:    min 50, avg 50.0, max 50"
    has "two signals: report shows the second signal" "${STUB_DIR}/report.log" "Load reading 2:  min 30, avg [0-9.]+, max 75"
    eq "two signals: nothing left running" "$(leftover)" "0"
}

function t_two_signals_between_and_first_high {
    # (a) signal 2 between its thresholds (40 <= 55 < 70): never adds a worker, never cuts
    newcase twoB 100000
    echo 50 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"; echo 55 > "${STUB_DIR}/load2"; echo ok > "${STUB_DIR}/mode2"
    two_signal_run --start-workers 2; sleep 9
    kill -TERM ${PID}; wait ${PID}
    hasnt "two signals: one signal between its thresholds blocks adding workers" "${STUB_DIR}/out.log" "workers 2 -> 3"
    hasnt "two signals: one signal between its thresholds does not cut" "${STUB_DIR}/out.log" "workers 2 -> 1"
    # (b) signal 1 high while signal 2 is low: cuts as before
    newcase twoC 100000
    echo 90 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"; echo 30 > "${STUB_DIR}/load2"; echo ok > "${STUB_DIR}/mode2"
    two_signal_run --start-workers 2; sleep 5
    kill -TERM ${PID}; wait ${PID}
    eq "two signals: signal 1 high from the start, nothing submitted" "$(lines "${STUB_DIR}/ids.log")" "0"
}

function t_two_signals_failures {
    # (a) signal 2 unreadable while signal 1 is low: no worker is added, repeated failures fall back to 1 worker
    newcase twoD 100000
    echo 50 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"; echo 30 > "${STUB_DIR}/load2"; echo ok > "${STUB_DIR}/mode2"
    two_signal_run --start-workers 3; sleep 5; echo fail > "${STUB_DIR}/mode2"
    local N0; N0=$(grep -c . "${STUB_DIR}/out.log"); sleep 9
    local T; T=$(now); sleep 4
    kill -TERM ${PID}; wait ${PID}
    has "two signals: the unreadable signal is named" "${STUB_DIR}/out.log" "load signal unavailable .*load2: rc=1 .*access denied"
    eq "two signals: no worker added while a signal is unreadable" "$(tail -n +$((N0 + 1)) "${STUB_DIR}/out.log" | grep -cE 'workers 3 -> 4|workers 1 -> 2')" "0"
    has "two signals: unreadable signal falls back to 1 worker" "${STUB_DIR}/out.log" "falling back to 1 worker"
    eq "two signals: 1 concurrent batch after the fallback" "$(maxconc "${T}" 0)" "1"
    eq "two signals: metrics show the empty reading" "$(awk -F, 'NR > 1 && $4 != "" && $12 == ""' "${ST}/metrics.csv" | wc -l | tr -d ' ' | sed 's/^[1-9][0-9]*$/some/')" "some"
    # (b) signal 2 unreadable AND signal 1 high: the high signal still cuts
    newcase twoE 100000
    echo 50 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"; echo 30 > "${STUB_DIR}/load2"; echo ok > "${STUB_DIR}/mode2"
    two_signal_run --start-workers 4; sleep 4
    echo fail > "${STUB_DIR}/mode2"; echo 90 > "${STUB_DIR}/load"; sleep 8
    local T2; T2=$(now); sleep 4
    kill -TERM ${PID}; wait ${PID}
    has "two signals: a high signal cuts even when the other is unreadable" "${STUB_DIR}/out.log" "load=90 \(high 80, low 60\) load2=unavailable workers [0-9] -> 0"
    eq "two signals: paused, nothing starts" "$(starts_between "${T2}" "$(now)")" "0"
    hasnt "two signals: no fallback to 1 worker while a signal is high" "${STUB_DIR}/out.log" "falling back"
}

function t_two_signals_thresholds_and_arguments {
    newcase twoF 100000
    echo 50 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"; echo 55 > "${STUB_DIR}/load2"; echo ok > "${STUB_DIR}/mode2"
    two_signal_run --start-workers 3
    sleep 4
    eq "two signals: threshold files of signal 2 are written" "$(cat "${ST}/load_high_2") $(cat "${ST}/load_low_2")" "70 40"
    echo 50 > "${ST}/load_high_2"; sleep 4          # 55 >= 50: signal 2 is now high
    has "two signals: lowering load_high_2 cuts workers" "${STUB_DIR}/out.log" "load2=55 \(high 50, low 40\) workers 3 -> 1"
    echo abc > "${ST}/load_high_2"; sleep 3
    local G; G=$(grep '\[GOV\] load=' "${STUB_DIR}/out.log" | tail -1)
    if [[ ${G} == *"load2=55 (high 70, low 40)"* ]]; then ok "two signals: a non numeric load_high_2 falls back to the flag"; else bad "two signals: garbage threshold" "${G}"; fi
    kill -TERM ${PID}; wait ${PID}
    # arguments: every --load-cmd needs its own pair of thresholds
    /bin/bash "${SCRIPT}" --filter x --dry-run false --state-dir "${ST}x" --load-cmd true --load-high 80 --load-low 60 --load-cmd true --load-high 70 > "${STUB_DIR}/a1.log" 2>&1
    eq "arguments: second --load-cmd without --load-low rejected" "$?" "2"
    /bin/bash "${SCRIPT}" --filter x --dry-run false --state-dir "${ST}x" --load-cmd true --load-high 80 --load-low 60 --load-high 70 --load-low 40 > "${STUB_DIR}/a2.log" 2>&1
    eq "arguments: thresholds without a --load-cmd rejected" "$?" "2"
    /bin/bash "${SCRIPT}" --filter x --dry-run false --state-dir "${ST}x" --load-cmd true --load-high 80 --load-low 60 --load-cmd true --load-high 40 --load-low 70 > "${STUB_DIR}/a3.log" 2>&1
    eq "arguments: signal 2 with low >= high rejected" "$?" "2"
    has "arguments: the message names the signal" "${STUB_DIR}/a3.log" "signal 2"
    [[ -d "${ST}x" ]] && bad "arguments: no state dir is created for a rejected command" "exists" || ok "arguments: no state dir is created for a rejected command"
}

# Built-in signals: --db-instance and --cache-cluster run the real load-rds-cpu.sh and load-elasticache-memory.sh
# against the stub aws (tests/stub/aws): $STUB_DIR/load is the RDS CPU, $STUB_DIR/load2 the cache memory.
function builtin_run {  # extra args...
    /bin/bash "${SCRIPT}" --filter 'state:active' --dry-run false --state-dir "${ST}" --batch-size 5 \
        --sleep-time 0 --fetch-sleep 0 --load-interval 1 --hold 1 --metrics-interval 1 "$@" > "${STUB_DIR}/out.log" 2>&1 &
    PID=$!
}

function t_builtin_signals_scale_by_themselves {
    newcase bi 100000
    echo 50 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"; echo 30 > "${STUB_DIR}/load2"; echo ok > "${STUB_DIR}/mode2"
    builtin_run --db-instance db-1 --cache-cluster cache-001
    sleep 22
    local T1; T1=$(now)
    echo 85 > "${STUB_DIR}/load2"; sleep 12          # cache memory above its default high of 80
    local T2; T2=$(now)
    kill -TERM ${PID}; wait ${PID}
    sleep 1
    has "built-in: the current readings are shown before the run" "${STUB_DIR}/out.log" "RDS CPU % of db-1: 50 now"
    has "built-in: signal 1 is the database" "${STUB_DIR}/out.log" "Load signal 1: RDS CPU % of db-1"
    has "built-in: signal 2 is the cache" "${STUB_DIR}/out.log" "Load signal 2: ElastiCache memory % of cache-001"
    has "built-in: default thresholds are 80 / 60 for both" "${STUB_DIR}/out.log" "\[GOV\] load=50 \(high 80, low 60\) load2=30 \(high 80, low 60\) workers"
    has "built-in: starts on 2 workers" "${STUB_DIR}/out.log" "workers 0 -> 2"
    eq "built-in: the worker ceiling defaults to 8" "$(cat "${ST}/workers")" "8"
    local PEAK; PEAK=$(maxconc 0 "${T1}")
    if (( PEAK >= 5 )); then ok "built-in: scales up by itself past the old default (peak ${PEAK})"; else bad "built-in: no scale-up" "peak ${PEAK}"; fi
    has "built-in: cache memory at 85 cuts workers" "${STUB_DIR}/out.log" "load2=85 \(high 80, low 60\) workers [0-9] -> [0-9]"
    has "built-in: and cuts down to a pause" "${STUB_DIR}/out.log" "load2=85 \(high 80, low 60\) workers 1 -> 0"
    hasnt "built-in: no fixed-rate warning when a signal is on" "${STUB_DIR}/out.log" "No load signal"
    has "built-in: the database id reaches CloudWatch" "${STUB_DIR}/aws.log" "AWS/RDS .*Name=DBInstanceIdentifier,Value=db-1"
    has "built-in: the cache id reaches CloudWatch" "${STUB_DIR}/aws.log" "AWS/ElastiCache .*Name=CacheClusterId,Value=cache-001"
    eq "built-in: nothing left running" "$(leftover)" "0"
}

function t_builtin_signals_options {
    # thresholds are configurable, and --workers / --start-workers still win
    newcase biB 100000
    echo 50 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"; echo 30 > "${STUB_DIR}/load2"; echo ok > "${STUB_DIR}/mode2"
    builtin_run --db-instance db-1 --db-cpu-high 70 --db-cpu-low 55 --cache-cluster cache-001 --cache-memory-high 75 --cache-memory-low 40 --workers 3 --start-workers 1
    sleep 5
    kill -TERM ${PID}; wait ${PID}
    has "built-in: thresholds can be set" "${STUB_DIR}/out.log" "\[GOV\] load=50 \(high 70, low 55\) load2=30 \(high 75, low 40\) workers"
    eq "built-in: --workers is respected" "$(cat "${ST}/workers")" "3"
    has "built-in: --start-workers is respected" "${STUB_DIR}/out.log" "workers 0 -> 1"
    # one built-in signal only (the cache), plus a custom --load-cmd as a further signal
    newcase biC 100000
    echo 30 > "${STUB_DIR}/load2"; echo ok > "${STUB_DIR}/mode2"; echo 10 > "${STUB_DIR}/load3"; echo ok > "${STUB_DIR}/mode3"
    builtin_run --cache-cluster cache-001 --load-cmd "${LOADCMD} 3" --load-high 50 --load-low 20
    sleep 5
    kill -TERM ${PID}; wait ${PID}
    has "built-in: cache alone is signal 1, a --load-cmd follows as signal 2" "${STUB_DIR}/out.log" "\[GOV\] load=30 \(high 80, low 60\) load2=10 \(high 50, low 20\) workers"
    has "built-in: the custom signal is named by its command" "${STUB_DIR}/out.log" "Load signal 2: --load-cmd "
    # no signal at all: says plainly that the rate is fixed
    newcase biD 20
    fast --workers 2 --batch-size 10 --sleep-time 0 --fetch-sleep 0 > "${STUB_DIR}/out.log" 2>&1
    has "no signal: warns that the rate is fixed" "${STUB_DIR}/out.log" "WARN. No load signal: running at a FIXED rate"
    eq "no signal: still runs everything" "$(lines "${STUB_DIR}/ids.log")" "20"
}

function t_builtin_signals_refuse_bad_input {
    # a wrong id, or a failing AWS call, stops before anything is run
    newcase biE 50
    echo 50 > "${STUB_DIR}/load"; echo ok > "${STUB_DIR}/mode"; echo 30 > "${STUB_DIR}/load2"; echo ok > "${STUB_DIR}/mode2"
    fast --db-instance not-my-db --cache-cluster cache-001 > "${STUB_DIR}/out.log" 2>&1
    eq "built-in: wrong database id, exit code 2" "$?" "2"
    has "built-in: wrong database id is explained" "${STUB_DIR}/out.log" "Cannot read RDS CPU % of not-my-db"
    eq "built-in: wrong database id, nothing submitted" "$(lines "${STUB_DIR}/ids.log")" "0"
    fast --db-instance db-1 --cache-cluster cache > "${STUB_DIR}/out.log" 2>&1
    eq "built-in: replication group name as cache id, exit code 2" "$?" "2"
    has "built-in: wrong cache id is explained" "${STUB_DIR}/out.log" "Cannot read ElastiCache memory % of cache: .*node id"
    echo fail > "${STUB_DIR}/mode"
    fast --db-instance db-1 > "${STUB_DIR}/out.log" 2>&1
    eq "built-in: AWS call refused, exit code 2" "$?" "2"
    has "built-in: the AWS error is shown" "${STUB_DIR}/out.log" "AccessDenied"
    eq "built-in: nothing was submitted by any of them" "$(lines "${STUB_DIR}/ids.log")" "0"
    echo ok > "${STUB_DIR}/mode"
    # arguments
    fast --db-cpu-high 70 > "${STUB_DIR}/a1.log" 2>&1
    eq "arguments: --db-cpu-high without --db-instance rejected" "$?" "2"
    fast --cache-memory-low 70 > "${STUB_DIR}/a2.log" 2>&1
    eq "arguments: --cache-memory-low without --cache-cluster rejected" "$?" "2"
    fast --db-instance 'db-1; touch x' > "${STUB_DIR}/a3.log" 2>&1
    eq "arguments: an id with other characters rejected" "$?" "2"
    fast --db-instance db-1 --db-cpu-high 50 --db-cpu-low 60 > "${STUB_DIR}/a4.log" 2>&1
    eq "arguments: --db-cpu-low above --db-cpu-high rejected" "$?" "2"
    # a dry run needs no AWS access
    /bin/bash "${SCRIPT}" --filter 'state:active' --db-instance not-my-db > "${STUB_DIR}/dry.log" 2>&1
    eq "built-in: a dry run does not call AWS" "$? $(grep -c 'Control [0-9]* of 50' "${STUB_DIR}/dry.log")" "0 50"
}

# ---- runner -----------------------------------------------------------------------------------------------

cat > "${WORK}/loadcmd.sh" <<'EOF'
#!/bin/bash
# load signal for the governor tests: behaviour is picked by $STUB_DIR/mode, the number comes from $STUB_DIR/load
# (with an argument N, e.g. "2", the files are mode2 and load2: a second, independent signal)
case "$(cat "${STUB_DIR}/mode$1")" in
  ok)      cat "${STUB_DIR}/load$1" ;;
  noisy)   echo "warning: some deprecation notice" >&2; cat "${STUB_DIR}/load$1" ;;
  garbage) echo "N/A" ;;
  fail)    echo "boom: access denied" >&2; exit 1 ;;
esac
EOF
LOADCMD="${WORK}/loadcmd.sh"
chmod +x "${LOADCMD}"

TESTS=$(declare -F | awk '{print $3}' | grep '^t_')
for T in ${TESTS}
do
    if [[ -n ${ONLY} ]] && [[ ${T} != *${ONLY}* ]]; then continue; fi
    echo "${T#t_}"
    ${T}
done

echo
echo "${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
