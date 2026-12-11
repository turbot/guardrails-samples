#!/bin/bash
#
# run-controls-fast.sh - re-run a (very large) set of controls quickly, without hammering the workspace.
#
# Differences from run-controls.sh:
#   * Workers are independent. A free worker takes the next batch immediately; nothing waits for the
#     slowest worker of a "page", and --sleep-time is a rest each worker takes after its own batch.
#   * The number of workers can change WHILE the script runs:
#       - edit "<state-dir>/workers" (the ceiling), or
#       - let --load-cmd drive it: the script samples a load number (e.g. DB CPU), halves the active
#         workers when it is >= --load-high (down to 0 = paused) and adds one worker at a time once it has
#         stayed below --load-low for a while. --load-cmd/--load-high/--load-low can be repeated for more
#         signals (e.g. DB CPU and cache memory): any signal that is high cuts, all must be low to add.
#       - the short way: --db-instance <id> and/or --cache-cluster <id> turn on the RDS CPU and ElastiCache
#         memory signals (load-rds-cpu.sh, load-elasticache-memory.sh) with thresholds of 80 / 60.
#   * A ledger (<state-dir>/ledger) records every control ID the moment it gets a process ID. A restart,
#     a kill, or a second pass skips anything in the ledger. The ledger can be seeded from the log of an
#     older run (--seed-ledger-from-log), so the old script can be replaced without repeating work.
#   * --providers aws,gcp,azure,turbot gives every provider its own stream; batches are taken from the streams in
#     turn, so concurrent workers are on different providers, and a provider that is finished hands its workers
#     to the ones that still have work (the load governor still caps the total).
#   * A batch that hits a control that no longer exists ("Not Found") does not turn into one request per control:
#     the missing control is skipped and the rest of the batch is re-run as one batch.
#   * Paging stops when the server has no next page (the older script starts over from the first page).
#   * `kill <pid>` stops dispatching and lets in-flight batches finish; no helper keeps running.
#   * <state-dir>/metrics.csv is a time series (load, workers, in-flight, ledger, rate); `--report <state-dir>`
#     summarises it, including how often the worker count changed (a sign of hunting).
#
# Requires: turbot CLI, jq, awk, sed. Works with bash 3.2+.

function displayHelp {
    echo "Mandatory arguments"
    echo "  --filter: control query filter selecting the controls to re-run"
    echo "  --state-dir: directory for the ledger, worker settings and pid file (required with --dry-run false;"
    echo "               use a different directory for every run)"
    echo "Optional arguments"
    echo "  --profile: Turbot CLI profile"
    echo "  --dry-run: list the controls instead of running them (true); pass false to run"
    echo "  --workers: maximum number of concurrent batches (1, or 3 with --providers; 8 with --db-instance or"
    echo "             --cache-cluster, which then decide how many of them are used). Editable while running: <state-dir>/workers"
    echo "  --providers: comma separated cloud providers (e.g. aws,gcp,azure,turbot). Each provider is its own stream of"
    echo "               controls; batches are taken from the streams in turn, so the workers are spread over the"
    echo "               providers, and when a provider is finished its workers move on to the others. --filter is"
    echo "               combined with each provider. --max-controls then applies per provider."
    echo "  --retry-pause: seconds to wait before re-running the rest of a batch that hit a bad control (8)"
    echo "  --fetch-retries: attempts to fetch a page of control IDs, with growing waits of 5s up to 60s (30, about 25 minutes)"
    echo "  --batch-size: controls per mutation request (20)"
    echo "  --sleep-time: seconds a worker rests after each of its batches (10)"
    echo "  --fetch-size: control IDs requested per page (batch-size x workers); raise it to skip already-done"
    echo "                controls faster on a restart, but check that the server returns that many per page"
    echo "  --fetch-sleep: seconds between ID pages (1)"
    echo "  --max-controls: stop after submitting this many NEW controls (smoke test)"
    echo "  --insecure: disable SSL certificate verification"
    echo "  --terminate-running: terminate and re-run controls that already have a running process"
    echo "Automatic scaling on AWS (needs the AWS CLI and cloudwatch:GetMetricStatistics; AWS_REGION as for the AWS CLI)"
    echo "  --db-instance: RDS DB instance id (for Aurora the WRITER instance). Scales on its CPU (load-rds-cpu.sh)"
    echo "  --db-cpu-high / --db-cpu-low: thresholds in percent for --db-instance (80 / 60)"
    echo "  --cache-cluster: ElastiCache NODE id (e.g. <replication-group>-001). Scales on its memory use"
    echo "                   (load-elasticache-memory.sh)"
    echo "  --cache-memory-high / --cache-memory-low: thresholds in percent for --cache-cluster (80 / 60)"
    echo "  With either of them the script starts on --start-workers (2) and goes up to --workers (8) by itself, halving"
    echo "  the workers when a signal is at or above its high and adding one when all are below their low."
    echo "  Without any load signal the script runs at a FIXED rate and does not react to the database or the cache."
    echo "Load-based throttling with your own signal (all three are needed together)"
    echo "  --load-cmd: command that prints one number (e.g. DB CPU %) as its last output line"
    echo "  --load-high: at or above this the active workers are halved (and 0 = paused)"
    echo "  --load-low: below this for 3 samples in a row one worker is added back"
    echo "  Repeat the three flags for more signals (e.g. DB CPU and cache memory): the first --load-high and --load-low"
    echo "  belong to the first --load-cmd, the second ones to the second, and so on. Workers are halved when ANY"
    echo "  signal is at or above its high, and added only when ALL signals are below their low."
    echo "  --start-workers: workers allowed at first, at least 1 (1; 2 with --db-instance or --cache-cluster)"
    echo "  --load-interval: seconds between samples (60)"
    echo "  --hold: seconds to wait after a change before changing again (180)"
    echo "Monitoring"
    echo "  --metrics-interval: seconds between rows of <state-dir>/metrics.csv (30)"
    echo "Utility"
    echo "  --report STATE_DIR: summarise STATE_DIR/metrics.csv (rate, load, time per worker level, worker changes) and exit"
    echo "  --seed-ledger-from-log FILE: add the control IDs an older run logged as triggered to the ledger and exit"
}

function requireValue {
    if [[ -z "$2" ]] || [[ ${2:0:1} == "-" ]]
    then
        echo "[ERROR] Argument for $1 is missing" >&2
        displayHelp
        exit 1
    fi
}

function requireInt {
    if ! [[ $2 =~ ^[0-9]+$ ]] || (( $2 < $3 ))
    then
        echo "[ERROR] Argument for $1 must be an integer >= $3" >&2
        exit 1
    fi
}

function requireNumber {
    if ! [[ $2 =~ ^[0-9]+(\.[0-9]+)?$ ]]
    then
        echo "[ERROR] Argument for $1 must be a number" >&2
        exit 1
    fi
}

# ---------------------------------------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------------------------------------

# Read-only GraphQL call (query passed as is)
function gqlQuery {
    turbot graphql --format json --query "$1" "${PROFILE_ARGS[@]}" < /dev/null
}

# Mutation call. The single quotes around query and variables are what the Turbot CLI expects here.
function gqlMutation {
    turbot graphql --format json --query "'$1'" --variables "'$2'" "${PROFILE_ARGS[@]}" < /dev/null
}

function stopped {
    [[ -f "${STATE_DIR}/halt" ]] || ! kill -0 "${MAIN_PID}" 2> /dev/null
}

function sleepInterruptible {
    local I
    for (( I=0; I<$1; I++ ))
    do
        stopped && return
        sleep 1
    done
}

function writeAtomic {
    echo "$2" > "$1.tmp" && mv "$1.tmp" "$1"
}

# Workers allowed right now: the smaller of the ceiling file and the governor's target
function effectiveLimit {
    local CEILING TARGET
    CEILING=$(cat "${STATE_DIR}/workers" 2> /dev/null)
    TARGET=$(cat "${STATE_DIR}/target" 2> /dev/null)
    [[ ${CEILING} =~ ^[0-9]+$ ]] || CEILING=${WORKERS}
    [[ ${TARGET} =~ ^[0-9]+$ ]] || TARGET=${CEILING}
    if (( TARGET < CEILING ))
    then
        CEILING=${TARGET}
    fi
    echo "${CEILING}"
}

# Control IDs travel quoted (as jq prints them); the ledger and failed files hold them bare
function recordDone {
    printf '%s\n' "${1//\"/}" >> "${STATE_DIR}/ledger"
}

function recordFailed {
    local REASON=${2//$'\n'/ }
    printf '%s %s\n' "${1//\"/}" "${REASON:0:200}" >> "${STATE_DIR}/failed"
}

# ---------------------------------------------------------------------------------------------------------
# running controls
# ---------------------------------------------------------------------------------------------------------

function terminateAndRetryControl {
    local CONTROL_ID=$1

    echo "[INFO] Control ${CONTROL_ID} already has a running process, terminating it before re-run"

    local TERMINATE_MUTATION="mutation TerminateProcess(\$input: TerminateProcessInput!) { terminateProcess(input: \$input) { turbot { id } } }"
    local TERMINATE_VARIABLES='{ "input": { "controlId": '${CONTROL_ID}' } }'
    local TERMINATE_RESULT
    TERMINATE_RESULT=$(gqlMutation "${TERMINATE_MUTATION}" "${TERMINATE_VARIABLES}")

    # The CLI returns error text instead of JSON when the mutation fails, so a parseable response
    # containing the terminateProcess key means the terminate succeeded (its turbot payload may be null)
    if ! echo "${TERMINATE_RESULT}" | jq -e 'has("terminateProcess")' > /dev/null 2>&1
    then
        echo "[INFO] Skipped control ${CONTROL_ID}, terminate failed: ${TERMINATE_RESULT}"
        recordFailed "${CONTROL_ID}" "terminate failed: ${TERMINATE_RESULT}"
        return 1
    fi

    sleep 1

    local RUN_MUTATION="mutation RunControl(\$input: RunControlInput!) { runControl(input: \$input) { turbot { id } } }"
    local RUN_VARIABLES='{ "input": { "id": '${CONTROL_ID}' } }'
    local RETRY_RESULT
    RETRY_RESULT=$(gqlMutation "${RUN_MUTATION}" "${RUN_VARIABLES}")

    if ! echo "${RETRY_RESULT}" | jq -e '.runControl' > /dev/null 2>&1
    then
        echo "[INFO] Skipped control ${CONTROL_ID}, retry after terminate failed: ${RETRY_RESULT}"
        recordFailed "${CONTROL_ID}" "retry after terminate failed: ${RETRY_RESULT}"
        return 1
    fi

    local PROCESS_ID
    PROCESS_ID=$(echo "${RETRY_RESULT}" | jq -r '.runControl.turbot.id' 2> /dev/null)

    echo "[INFO] Process \"${PROCESS_ID}\" assigned to re-run control ${CONTROL_ID} (after terminating previous process)"
    recordDone "${CONTROL_ID}"
}

function runSingleControl {
    local CONTROL_ID=$1

    local RUN_MUTATION="mutation RunControl(\$input: RunControlInput!) { runControl(input: \$input) { turbot { id } } }"
    local RUN_VARIABLES='{ "input": { "id": '${CONTROL_ID}' } }'
    local RUN_RESULT
    RUN_RESULT=$(gqlMutation "${RUN_MUTATION}" "${RUN_VARIABLES}")

    if echo "${RUN_RESULT}" | jq -e '.runControl' > /dev/null 2>&1
    then
        local PROCESS_ID
        PROCESS_ID=$(echo "${RUN_RESULT}" | jq -r '.runControl.turbot.id' 2> /dev/null)
        echo "[INFO] Process \"${PROCESS_ID}\" assigned to re-run control ${CONTROL_ID}"
        recordDone "${CONTROL_ID}"
        return 0
    fi

    if [[ ${TERMINATE_RUNNING} == true ]] && [[ ${RUN_RESULT} == *"already started"* ]]
    then
        terminateAndRetryControl "${CONTROL_ID}"
        return $?
    fi

    echo "[INFO] Skipped control ${CONTROL_ID}: ${RUN_RESULT}"
    recordFailed "${CONTROL_ID}" "${RUN_RESULT}"
    return 1
}

# The control a failed batch stopped at, taken from the server's error text (prints its bare ID, or nothing):
#   Not Found: Table "<workspace>.controls" column "id" with value "<id>"        (the control no longer exists)
#   Conflict: Process can't be started for control with id <id>, resource ... because it has already started
function offendingControlId {
    local TEXT=$1
    local RE_NOT_FOUND='Not Found: Table "[^"]*" column "id" with value "([0-9]+)"'
    local RE_CONFLICT="Process can't be started for control with id ([0-9]+)"

    if [[ ${TEXT} =~ ${RE_NOT_FOUND} ]]
    then
        echo "${BASH_REMATCH[1]}"
    elif [[ ${TEXT} =~ ${RE_CONFLICT} ]]
    then
        echo "${BASH_REMATCH[1]}"
    fi
}

# Records what to do with the control a batch stopped at. Arguments: round (1 = first attempt), quoted ID, error text.
function handleOffender {
    local ROUND=$1
    local CONTROL_ID=$2
    local TEXT=$3

    if [[ ${TEXT} == *"Not Found"* ]]
    then
        echo "[INFO] Skipped control ${CONTROL_ID}: it no longer exists (not found), nothing to run"
        recordFailed "${CONTROL_ID}" "not found (control no longer exists)"
    elif (( ROUND >= 2 ))
    then
        # Re-running a failed batch: a control that now "has already started" was most likely started by that failed
        # batch (it runs some controls before it stops), so it is done and must not be terminated
        echo "[INFO] Control ${CONTROL_ID} already has a running process (started by the batch that just failed), counted as done"
        recordDone "${CONTROL_ID}"
    elif [[ ${TERMINATE_RUNNING} == true ]]
    then
        terminateAndRetryControl "${CONTROL_ID}"
    else
        echo "[INFO] Skipped control ${CONTROL_ID}: ${TEXT}"
        recordFailed "${CONTROL_ID}" "${TEXT}"
    fi
}

# Runs one batch (arguments after the round number are quoted control IDs) as a single mutation.
# The server answers a batch that hits a bad control with error text only (no process IDs), and what ran before
# and after that control is not reliable. So: the control named in the error is handled by itself, and every other
# control goes back into NEXT_PENDING to be re-run as one batch (a control that did run is then reported as
# already started and counted as done). Errors that name no control of the batch fall back to one-by-one runs.
function runBatchOnce {
    local ROUND=$1
    shift
    local RUN_COLLECTION=("$@")
    local COLLECTION_COUNT=${#RUN_COLLECTION[@]}
    local INPUT_STRING=""
    local MUTATION_BODY=""
    local MUTATION_VARIABLES=""

    let "END_INDEX = COLLECTION_COUNT - 1"

    for (( INDEX=0; INDEX<${COLLECTION_COUNT}; INDEX++ ))
    do
        # Parameters
        if [[ -n ${INPUT_STRING} ]]
        then
            INPUT_STRING+=", "
        fi
        INPUT_STRING+="\$input${INDEX}: RunControlInput!"

        # Mutation
        MUTATION_BODY_ENTRY="run${INDEX}: runControl(input: \$input${INDEX}) { turbot { id } }"
        MUTATION_BODY+="${MUTATION_BODY_ENTRY} "

        # Variables
        VARIABLE_ENTRY='"input'${INDEX}'": { "id": '${RUN_COLLECTION[${INDEX}]}' }'
        if [[ ${INDEX} != ${END_INDEX} ]]
        then
            VARIABLE_ENTRY+=","
        fi

        MUTATION_VARIABLES+="${VARIABLE_ENTRY} "
    done

    local MUTATION="mutation RunControls(${INPUT_STRING}) { ${MUTATION_BODY}}"
    local VARIABLES="{ ${MUTATION_VARIABLES}}"

    local MUTATION_RESULT
    MUTATION_RESULT=$(gqlMutation "${MUTATION}" "${VARIABLES}")

    local PARSED
    PARSED=$(echo "${MUTATION_RESULT}" | jq -r 'to_entries[] | "\(.key) \(.value.turbot.id // "null")"' 2> /dev/null)

    local HANDLED=()
    local KEY PROCESS_ID IDX
    while read -r KEY PROCESS_ID
    do
        IDX=${KEY#run}
        [[ ${IDX} =~ ^[0-9]+$ ]] || continue
        if [[ -n ${PROCESS_ID} ]] && [[ ${PROCESS_ID} != "null" ]] && [[ -n ${RUN_COLLECTION[${IDX}]} ]]
        then
            echo "[INFO] Process \"${PROCESS_ID}\" assigned to re-run control ${RUN_COLLECTION[${IDX}]}"
            recordDone "${RUN_COLLECTION[${IDX}]}"
            HANDLED[${IDX}]=1
        fi
    done <<< "${PARSED}"

    local MISSING=()
    for (( INDEX=0; INDEX<${COLLECTION_COUNT}; INDEX++ ))
    do
        if [[ -z ${HANDLED[${INDEX}]} ]]
        then
            MISSING+=("${RUN_COLLECTION[${INDEX}]}")
        fi
    done

    if (( ${#MISSING[@]} == 0 ))
    then
        return 0
    fi

    # Error text without any process ID: look for the control the batch stopped at
    local OFFENDER="" OFFENDER_INDEX=-1
    if [[ -z ${PARSED} ]]
    then
        OFFENDER=$(offendingControlId "${MUTATION_RESULT}")
    fi
    if [[ -n ${OFFENDER} ]]
    then
        for (( INDEX=0; INDEX<${COLLECTION_COUNT}; INDEX++ ))
        do
            if [[ ${RUN_COLLECTION[${INDEX}]} == "\"${OFFENDER}\"" ]]
            then
                OFFENDER_INDEX=${INDEX}
                break
            fi
        done
    fi

    if (( OFFENDER_INDEX >= 0 ))
    then
        local REST_NOTE="it was the only control of the batch"
        if (( COLLECTION_COUNT > 1 ))
        then
            REST_NOTE="the other $((COLLECTION_COUNT - 1)) controls are re-run as one batch"
        fi
        echo "[INFO] Batch stopped at control ${RUN_COLLECTION[${OFFENDER_INDEX}]} (server returned: ${MUTATION_RESULT:0:200}); ${REST_NOTE}" | tr '\n' ' ' | sed 's/  */ /g'
        echo
        handleOffender "${ROUND}" "${RUN_COLLECTION[${OFFENDER_INDEX}]}" "${MUTATION_RESULT}"
        for (( INDEX=0; INDEX<${COLLECTION_COUNT}; INDEX++ ))
        do
            if (( INDEX != OFFENDER_INDEX ))
            then
                NEXT_PENDING+=("${RUN_COLLECTION[${INDEX}]}")
            fi
        done
        return 0
    fi

    echo "[INFO] Batch run incomplete (${#MISSING[@]} of ${COLLECTION_COUNT} controls without a process, server returned: ${MUTATION_RESULT:0:300}), retrying those controls individually"

    local ID
    for ID in "${MISSING[@]}"
    do
        runSingleControl "${ID}"
    done
}

# Runs a batch (arguments are quoted control IDs). Every round either finishes the batch or removes the control
# the server complained about, so the loop always ends. After a failed round it waits --retry-pause seconds, so
# processes the failed round did start are finished and the retry is not met with "already started".
function runControls {
    local PENDING=("$@")
    local NEXT_PENDING=()
    local ROUND=1

    while (( ${#PENDING[@]} > 0 ))
    do
        stopped && return 0
        NEXT_PENDING=()
        runBatchOnce "${ROUND}" "${PENDING[@]}"
        if (( ${#NEXT_PENDING[@]} == 0 ))
        then
            return 0
        fi
        PENDING=("${NEXT_PENDING[@]}")
        ROUND=$((ROUND + 1))
        sleepInterruptible "${RETRY_PAUSE}"
    done
}

# One worker job: run a batch, then rest. Arguments are bare control IDs.
function runBatchJob {
    stopped && return

    local QUOTED=()
    local ID
    for ID in "$@"
    do
        QUOTED+=("\"${ID}\"")
    done

    runControls "${QUOTED[@]}"
    sleepInterruptible "${SLEEP_SECONDS}"
}

# ---------------------------------------------------------------------------------------------------------
# queries
# ---------------------------------------------------------------------------------------------------------

function createTotalQuery {
    local FILTER=$1

    local TOTAL_QUERY
    read -r -d '' TOTAL_QUERY <<-EOM
        query GetControlsTotal {
          controls(filter: "${FILTER}") {
            metadata {
              stats {
                total
              }
            }
          }
        }
EOM

    echo ${TOTAL_QUERY}
}

function createControlQuery {
    local FILTER=$1
    local PAGING=$2
    local BATCH_SIZE=$3

    if [[ -z ${PAGING} ]]
    then
        PAGING='""'
    fi

    local CONTROL_QUERY
    read -r -d '' CONTROL_QUERY <<-EOM
        query GetControls {
          controls(filter: "${FILTER} limit:${BATCH_SIZE}" paging:${PAGING}) {
            paging {
              next
            }
            items {
              state
              reason
              type {
                title
              }
              resource {
                trunk {
                  title
                }
              }
              turbot {
                id
              }
            }
          }
        }
EOM

    echo ${CONTROL_QUERY}
}

function createControlIdQuery {
    local FILTER=$1
    local PAGING=$2
    local PAGE_SIZE=$3

    if [[ -z ${PAGING} ]]
    then
        PAGING='""'
    fi

    local CONTROL_ID_QUERY
    read -r -d '' CONTROL_ID_QUERY <<-EOM
        query GetControlIds {
          controls(filter: "${FILTER} limit:${PAGE_SIZE}" paging:${PAGING}) {
            paging {
              next
            }
            items {
              turbot {
                id
              }
            }
          }
        }
EOM

    echo ${CONTROL_ID_QUERY}
}

# ---------------------------------------------------------------------------------------------------------
# pipeline: producer (pages the filter) | filterAndBatch (skips ledger, groups IDs) | dispatcher (main shell)
# ---------------------------------------------------------------------------------------------------------

# Prints control IDs, one per line. Stops at the last page (no next cursor), on error, or when halted.
function producer {
    local PAGING='""'
    local ATTEMPT RESULT IDS NEXT QUERY WAIT

    while ! stopped
    do
        # Fetching IDs is also database work (a restart pages through already-done controls), so honour a pause
        while ! stopped && [[ $(effectiveLimit) == "0" ]]
        do
            sleepInterruptible 2
        done
        stopped && break

        QUERY=$(createControlIdQuery "${FILTER}" "${PAGING}" "${FETCH_SIZE}")
        RESULT=""

        # A failed fetch is retried with a growing wait (5s, 10s, 20s, 40s, then 60s), so an API or network hiccup
        # of a few minutes does not end the stream (and in --providers mode silently drop a provider)
        for (( ATTEMPT=1; ATTEMPT<=FETCH_RETRIES; ATTEMPT++ ))
        do
            RESULT=$(gqlQuery "${QUERY}")
            if echo "${RESULT}" | jq -e '.controls.items' > /dev/null 2>&1
            then
                break
            fi
            WAIT=60
            if (( ATTEMPT < 5 ))
            then
                WAIT=$(( 5 << (ATTEMPT - 1) ))
            fi
            echo "[WARN] Fetching control IDs failed (attempt ${ATTEMPT} of ${FETCH_RETRIES}${PROVIDER_TAG}), retrying in ${WAIT}s: ${RESULT:0:200}" >&2
            RESULT=""
            stopped && break
            if (( ATTEMPT < FETCH_RETRIES ))
            then
                sleepInterruptible "${WAIT}"
            fi
        done

        if [[ -z ${RESULT} ]]
        then
            if ! stopped
            then
                echo "[ERROR] Could not fetch control IDs${PROVIDER_TAG}, giving up after ${FETCH_RETRIES} attempts. Re-run the same command to continue." >&2
                touch "${STATE_DIR}/fetch_error"
            fi
            break
        fi

        IDS=$(echo "${RESULT}" | jq -r '.controls.items[].turbot.id')
        if [[ -z ${IDS} ]]
        then
            break
        fi
        echo "${IDS}"

        NEXT=$(echo "${RESULT}" | jq -c '.controls.paging.next')
        if [[ -z ${NEXT} ]] || [[ ${NEXT} == "null" ]] || [[ ${NEXT} == '""' ]]
        then
            break
        fi
        PAGING=${NEXT}

        sleepInterruptible "${FETCH_SLEEP}"
    done
}

# Drops IDs already in the ledger or already seen in this run and groups the rest into one line per batch.
# Prints __END__ when the input ends.
function filterAndBatch {
    awk -v ledger="${STATE_DIR}/ledger" -v batch="${BATCH_SIZE}" -v max="${MAX_CONTROLS}" '
        BEGIN {
            while ((getline line < ledger) > 0) { seen[line] = 1 }
            close(ledger)
            n = 0; emitted = 0; buf = ""
        }
        /^[0-9]+$/ {
            if (!($0 in seen)) {
                seen[$0] = 1
                buf = (n > 0 ? buf " " : "") $0
                n++; emitted++
                if (n == batch) { print buf; fflush(); buf = ""; n = 0 }
                if (max > 0 && emitted >= max) { exit }
            }
            next
        }
        { bad++ }
        END {
            if (n > 0) { print buf }
            if (bad > 0) { print "[WARN] ignored " bad " non-numeric IDs" > "/dev/stderr" }
            print "__END__"
            fflush()
        }'
}

# ---------------------------------------------------------------------------------------------------------
# providers: one stream of batches per provider, merged round-robin
# ---------------------------------------------------------------------------------------------------------

function providerFilter {
    echo "resourceTypeId:tmod:@turbot/$1#/resource/types/$1 resourceTypeLevel:descendant"
}

# Prints how many controls each provider has and warns when the providers do not add up to the whole filter
function checkProviders {
    local P RESULT TOTAL
    local SUM=0
    PROVIDER_TOTALS=()

    echo "[INFO] Providers (one stream each; batches are taken from the streams in turn):"
    for P in "${PROVIDERS[@]}"
    do
        RESULT=$(gqlQuery "$(createTotalQuery "${FILTER} $(providerFilter "${P}")")")
        TOTAL=$(echo "${RESULT}" | jq '.controls.metadata.stats.total' 2> /dev/null)
        if ! [[ ${TOTAL} =~ ^[0-9]+$ ]]
        then
            echo "[ERROR] Could not count the controls of provider ${P}. Server returned: ${RESULT:0:300}" >&2
            exit 3
        fi
        echo "[INFO]    ${P}: ${TOTAL} controls"
        if (( TOTAL == 0 ))
        then
            echo "[INFO]    ${P}: no controls matched (fine if the workspace has none; otherwise check the provider name)"
        fi
        SUM=$((SUM + TOTAL))
    done

    # The counts are taken seconds apart on a workspace that keeps changing, so a small difference is churn
    COVERAGE_GAP=$((TOTAL_CONTROLS - SUM))
    local GAP_ABS=${COVERAGE_GAP#-}
    local TOLERANCE=$((TOTAL_CONTROLS / 200))
    if (( TOLERANCE < 20 ))
    then
        TOLERANCE=20
    fi
    if (( GAP_ABS > TOLERANCE ))
    then
        echo "[WARN] The providers cover ${SUM} of the ${TOTAL_CONTROLS} controls matching --filter (difference ${COVERAGE_GAP}, e.g. another provider)."
        echo "[WARN] Those are not run by this command; afterwards run the same command without --providers (the ledger skips what is done)."
    else
        echo "[INFO] The providers cover the ${TOTAL_CONTROLS} controls matching --filter (difference ${COVERAGE_GAP}, within the normal churn)"
        COVERAGE_GAP=0
    fi
}

# Prints the batches of all providers, one batch from each stream in turn, then __END__ when every stream has ended
# properly. Each stream is its own producer | filterAndBatch pipeline writing into a fifo; a stream that is done
# drops out of the rotation, so the remaining streams keep every free worker busy.
function mergeProviders {
    local DIR="${STATE_DIR}/streams"
    local N=${#PROVIDERS[@]}
    local I LINE FD
    local ALIVE=()
    local LEFT=${N}
    local ENDED=0

    rm -rf "${DIR}"
    mkdir -p "${DIR}"

    for (( I=0; I<N; I++ ))
    do
        mkfifo "${DIR}/${I}"
        (
            FILTER="${FILTER} $(providerFilter "${PROVIDERS[${I}]}")"
            PROVIDER_TAG=", provider ${PROVIDERS[${I}]}"
            producer | filterAndBatch
        ) < /dev/null > "${DIR}/${I}" &
    done

    # fds 3.. are the read ends (opened after all writers were started, which keeps them out of the writers)
    for (( I=0; I<N; I++ ))
    do
        FD=$((3 + I))
        eval "exec ${FD}< \"${DIR}/${I}\""
        ALIVE[${I}]=1
    done

    while (( LEFT > 0 ))
    do
        for (( I=0; I<N; I++ ))
        do
            [[ ${ALIVE[${I}]} == 1 ]] || continue
            FD=$((3 + I))
            if IFS= read -r LINE <&${FD}
            then
                if [[ ${LINE} == "__END__" ]]
                then
                    ALIVE[${I}]=0
                    LEFT=$((LEFT - 1))
                    ENDED=$((ENDED + 1))
                else
                    echo "${LINE}"
                fi
            else
                ALIVE[${I}]=0
                LEFT=$((LEFT - 1))
            fi
        done
    done

    if (( ENDED == N ))
    then
        echo "__END__"
    fi
}

# The stream of batches the dispatcher reads
function controlStream {
    if (( ${#PROVIDERS[@]} == 0 ))
    then
        producer | filterAndBatch
    else
        mergeProviders
    fi
}

# ---------------------------------------------------------------------------------------------------------
# governor: turns a load number into a worker target
# ---------------------------------------------------------------------------------------------------------

function governor {
    local CURRENT=0
    local INITIAL=true
    local LAST_CHANGE=0
    local LAST_CUT=0
    local CLEAR=0
    local ERRORS=0
    local SEEN_VALID=false
    local OUT ERR RC VALUE NOW CEILING NEW HELD HELD_CUT HIGH LOW FILE_HIGH FILE_LOW
    local SIGNALS=${#LOAD_CMDS[@]}
    local S SUFFIX LABEL ANY_BAD ANY_HIGH ALL_LOW READINGS PROBLEMS

    writeAtomic "${STATE_DIR}/target" 0

    while ! stopped
    do
        # Every signal is sampled. Signal 1 uses the files load, load_high and load_low; signal N (2, 3, ...) uses
        # load_N, load_high_N and load_low_N. ANY signal at or above its high cuts; ALL must be below their low to add.
        ANY_BAD=false
        ANY_HIGH=false
        ALL_LOW=true
        READINGS=""
        PROBLEMS=""
        for (( S=0; S<SIGNALS; S++ ))
        do
            SUFFIX=""
            LABEL="load"
            if (( S > 0 ))
            then
                SUFFIX="_$((S + 1))"
                LABEL="load$((S + 1))"
            fi

            # The number is read from stdout only; anything on stderr (e.g. a CLI warning) is just logged on errors
            OUT=$(bash -c "${LOAD_CMDS[${S}]}" 2> "${STATE_DIR}/load.err" < /dev/null)
            RC=$?
            ERR=$(head -c 200 "${STATE_DIR}/load.err" 2> /dev/null | tr '\n' ' ')
            VALUE=$(echo "${OUT}" | tail -n 1)
            VALUE=${VALUE//[[:space:]]/}

            # The thresholds can be changed while running: <state-dir>/load_high and load_low (a missing, non numeric
            # or inconsistent file falls back to the --load-high / --load-low values)
            HIGH=${LOAD_HIGHS[${S}]}
            LOW=${LOAD_LOWS[${S}]}
            FILE_HIGH=$(cat "${STATE_DIR}/load_high${SUFFIX}" 2> /dev/null)
            FILE_LOW=$(cat "${STATE_DIR}/load_low${SUFFIX}" 2> /dev/null)
            [[ ${FILE_HIGH} =~ ^[0-9]+(\.[0-9]+)?$ ]] && HIGH=${FILE_HIGH}
            [[ ${FILE_LOW} =~ ^[0-9]+(\.[0-9]+)?$ ]] && LOW=${FILE_LOW}
            if ! awk -v l="${LOW}" -v h="${HIGH}" 'BEGIN { exit !(l < h) }'
            then
                HIGH=${LOAD_HIGHS[${S}]}
                LOW=${LOAD_LOWS[${S}]}
            fi

            if (( RC == 0 )) && [[ ${VALUE} =~ ^[0-9]+(\.[0-9]+)?$ ]]
            then
                writeAtomic "${STATE_DIR}/load${SUFFIX}" "${VALUE}"
                READINGS="${READINGS}${LABEL}=${VALUE} (high ${HIGH}, low ${LOW}) "
                if awk -v v="${VALUE}" -v t="${HIGH}" 'BEGIN { exit !(v >= t) }'
                then
                    ANY_HIGH=true
                    ALL_LOW=false
                elif ! awk -v v="${VALUE}" -v t="${LOW}" 'BEGIN { exit !(v < t) }'
                then
                    ALL_LOW=false
                fi
            else
                writeAtomic "${STATE_DIR}/load${SUFFIX}" ""
                ANY_BAD=true
                ALL_LOW=false
                READINGS="${READINGS}${LABEL}=unavailable "
                if (( SIGNALS > 1 )); then PROBLEMS="${PROBLEMS}${LABEL}: "; fi
                PROBLEMS="${PROBLEMS}rc=${RC} out='${OUT:0:100}' err='${ERR}' "
            fi
        done

        CEILING=$(cat "${STATE_DIR}/workers" 2> /dev/null)
        [[ ${CEILING} =~ ^[0-9]+$ ]] || CEILING=${WORKERS}
        if (( CURRENT > CEILING ))
        then
            CURRENT=${CEILING}
        fi

        if [[ ${ANY_BAD} == true ]] && [[ ${ANY_HIGH} == false ]]
        then
            # Never raise the worker count on a bad reading (with several signals: when any of them is unreadable and
            # none of the others is high; a signal that IS high still cuts, see below). After repeated failures: more than one worker is cut
            # to one, and a run that never got a valid reading starts on one worker. A run that was paused by a
            # high reading stays paused.
            ERRORS=$((ERRORS + 1))
            CLEAR=0
            echo "[GOV] load signal unavailable (${ERRORS} in a row), keeping ${CURRENT} workers: ${PROBLEMS% }"
            if (( ERRORS >= 5 )) && (( CEILING >= 1 ))
            then
                if (( CURRENT > 1 )) || { (( CURRENT == 0 )) && [[ ${SEEN_VALID} == false ]]; }
                then
                    CURRENT=1
                    INITIAL=false
                    LAST_CHANGE=$(date +%s)
                    LAST_CUT=${LAST_CHANGE}
                    echo "[GOV] load signal still unavailable, falling back to 1 worker"
                fi
            fi
            writeAtomic "${STATE_DIR}/target" "${CURRENT}"
            sleepInterruptible "${LOAD_INTERVAL}"
            continue
        fi

        if [[ ${ANY_BAD} == false ]]
        then
            ERRORS=0
            SEEN_VALID=true
        fi
        NOW=$(date +%s)
        # Raising workers waits for the hold after ANY change. Cutting waits only after a previous CUT (the
        # load metric lags, so a second cut would act on stale data); a spike right after a ramp-up is cut at once.
        HELD=false
        if (( NOW - LAST_CHANGE < HOLD_SECONDS ))
        then
            HELD=true
        fi
        HELD_CUT=false
        if (( NOW - LAST_CUT < HOLD_SECONDS ))
        then
            HELD_CUT=true
        fi
        NEW=${CURRENT}

        if [[ ${ANY_HIGH} == true ]]
        then
            CLEAR=0
            if [[ ${HELD_CUT} == false ]]
            then
                NEW=$(( CURRENT / 2 ))
            fi
        elif [[ ${ALL_LOW} == true ]]
        then
            CLEAR=$((CLEAR + 1))
            if [[ ${INITIAL} == true ]]
            then
                NEW=${START_WORKERS}
                if (( NEW > CEILING )); then NEW=${CEILING}; fi
            elif [[ ${HELD} == false ]]
            then
                if (( CURRENT == 0 )) && (( CEILING > 0 ))
                then
                    NEW=1
                elif (( CLEAR >= 3 )) && (( CURRENT < CEILING ))
                then
                    NEW=$((CURRENT + 1))
                fi
            fi
        else
            CLEAR=0
            if [[ ${INITIAL} == true ]]
            then
                NEW=${START_WORKERS}
                if (( NEW > CEILING )); then NEW=${CEILING}; fi
            fi
        fi

        if (( NEW != CURRENT ))
        then
            LAST_CHANGE=${NOW}
            if (( NEW < CURRENT )); then LAST_CUT=${NOW}; fi
            CLEAR=0
            INITIAL=false
        fi

        local NOTE=""
        if (( NEW == CURRENT )) && { [[ ${HELD} == true ]] || [[ ${HELD_CUT} == true ]]; }; then NOTE=" (holding after a recent change)"; fi
        echo "[GOV] ${READINGS}workers ${CURRENT} -> ${NEW}${NOTE}"

        CURRENT=${NEW}
        writeAtomic "${STATE_DIR}/target" "${CURRENT}"
        sleepInterruptible "${LOAD_INTERVAL}"
    done
}

# ---------------------------------------------------------------------------------------------------------
# dispatcher
# ---------------------------------------------------------------------------------------------------------

function prunePids {
    local P
    local ALIVE=()
    for P in "${PIDS[@]}"
    do
        if kill -0 "${P}" 2> /dev/null
        then
            ALIVE+=("${P}")
        fi
    done
    PIDS=("${ALIVE[@]}")
}

# Appends one row to metrics.csv at most every --metrics-interval seconds (pass "force" to always write)
function emitMetrics {
    local NOW DONE FAILED LOAD TARGET CEILING DT RATE S
    local EXTRA=""
    NOW=$(date +%s)
    if [[ $1 != "force" ]] && (( NOW - LAST_METRIC < METRICS_INTERVAL ))
    then
        return
    fi

    prunePids
    DONE=$(wc -l < "${STATE_DIR}/ledger" | tr -d ' ')
    FAILED=$(wc -l < "${STATE_DIR}/failed" | tr -d ' ')
    LOAD=$(cat "${STATE_DIR}/load" 2> /dev/null)
    TARGET=$(cat "${STATE_DIR}/target" 2> /dev/null)
    CEILING=$(cat "${STATE_DIR}/workers" 2> /dev/null)
    DT=$(( NOW - PREV_METRIC_TS ))
    if (( DT < 1 )); then DT=1; fi
    RATE=$(( (DONE - PREV_LEDGER) * 60 / DT ))
    # one more column per extra load signal (load_2, load_3, ...), after the 11 fixed ones
    for (( S=2; S<=${#LOAD_CMDS[@]}; S++ ))
    do
        EXTRA="${EXTRA},$(cat "${STATE_DIR}/load_${S}" 2> /dev/null)"
    done

    echo "${NOW},$(date -u +%Y-%m-%dT%H:%M:%SZ),${MAIN_PID},${LOAD},${TARGET},${CEILING},$(effectiveLimit),${#PIDS[@]},${DONE},${FAILED},${RATE}${EXTRA}" >> "${METRICS_FILE}"

    LAST_METRIC=${NOW}
    PREV_METRIC_TS=${NOW}
    PREV_LEDGER=${DONE}
}

function reportMetrics {
    local FILE="${REPORT_DIR}/metrics.csv"
    if [[ ! -s ${FILE} ]]
    then
        echo "[ERROR] No metrics found: ${FILE}" >&2
        exit 1
    fi

    awk -F, '
        NR == 1 { next }
        {
            n++; t = $1; pid = $3; load = $4; limit = $7 + 0; led = $9 + 0; rate = $11 + 0
            if (n == 1) { first = $2; runs = 1; led0 = led }
            if (n > 1 && pid == ppid) {
                dt = t - pt
                span += dt
                at[plimit] += dt
                done += led - pled
                if (limit > plimit) { up++; dir = 1 } else if (limit < plimit) { down++; dir = -1 } else { dir = 0 }
                if (dir != 0) { if (lastdir != 0 && dir != lastdir) rev++; lastdir = dir }
                if (rate > rmax) rmax = rate
            } else if (n > 1) { runs++; lastdir = 0 }
            if (load != "") {
                ls += load; lc++
                if (lc == 1 || load + 0 < lmin + 0) lmin = load
                if (lc == 1 || load + 0 > lmax + 0) lmax = load
            }
            for (c = 12; c <= NF; c++) {
                if (c > maxcol) maxcol = c
                if ($c != "") {
                    xs[c] += $c; xc[c]++
                    if (xc[c] == 1 || $c + 0 < xmin[c] + 0) xmin[c] = $c
                    if (xc[c] == 1 || $c + 0 > xmax[c] + 0) xmax[c] = $c
                }
            }
            if (limit > maxlimit) maxlimit = limit
            ppid = pid; pt = t; plimit = limit; pled = led; last = $2; led1 = led
        }
        END {
            hours = span / 3600
            printf "[REPORT] Window:          %s -> %s  (%d samples, %d run(s), %.1f h measured)\n", first, last, n, runs, hours
            printf "[REPORT] Controls done:   %d in the measured window (ledger %d -> %d)\n", done, led0, led1
            if (span > 0) printf "[REPORT] Rate:            avg %.2f/s (%.0f/min), peak interval %.2f/s\n", done / span, done * 60 / span, rmax / 60
            if (lc > 0) printf "[REPORT] Load reading:    min %s, avg %.1f, max %s  (%d readings)\n", lmin, ls / lc, lmax, lc
            else printf "[REPORT] Load reading:    none (run without --load-cmd)\n"
            for (c = 12; c <= maxcol; c++)
                if (xc[c] > 0) printf "[REPORT] Load reading %d:  min %s, avg %.1f, max %s  (%d readings)\n", c - 10, xmin[c], xs[c] / xc[c], xmax[c], xc[c]
            line = "[REPORT] Time at workers: "
            for (k = 0; k <= maxlimit; k++) line = line sprintf("%d=%.1fmin  ", k, at[k] / 60)
            print line
            printf "[REPORT] Worker changes:  %d up, %d down, %d direction reversals", up, down, rev
            if (hours > 0) printf "  (%.1f changes/hour)", (up + down) / hours
            printf "\n"
        }' "${FILE}"
}

function waitForSlot {
    local LIMIT

    while true
    do
        stopped && return 1

        prunePids
        emitMetrics

        LIMIT=$(effectiveLimit)
        if (( ${#PIDS[@]} < LIMIT ))
        then
            PAUSE_LOGGED=false
            return 0
        fi

        if (( LIMIT == 0 )) && [[ ${PAUSE_LOGGED} == false ]]
        then
            echo "[INFO] Submission paused (worker limit is 0), waiting"
            PAUSE_LOGGED=true
        fi

        sleep 0.5
    done
}

function showStatus {
    local DONE ELAPSED RATE
    DONE=$(wc -l < "${STATE_DIR}/ledger" | tr -d ' ')
    ELAPSED=$(( $(date +%s) - START ))
    if (( ELAPSED < 1 )); then ELAPSED=1; fi
    RATE=$(( (DONE - LEDGER_AT_START) * 10 / ELAPSED ))
    echo "[INFO] [STATUS] ledger=${DONE} (filter total ~${TOTAL_CONTROLS}) in-flight=${#PIDS[@]} limit=$(effectiveLimit) rate=$((RATE / 10)).$((RATE % 10))/s"
    if [[ -f "${STATE_DIR}/fetch_error" ]]
    then
        echo "[WARN] A control ID stream gave up after repeated fetch errors (see [ERROR] above): part of the filter is not being processed. Re-run the same command to continue."
    fi
}

function onSignal {
    if [[ ${STOPPING} == true ]]
    then
        echo "[WARN] Second stop request, exiting now"
        exit 1
    fi
    STOPPING=true
    touch "${STATE_DIR}/halt"
    echo "[WARN] Stop requested: no new batches will start, in-flight batches finish. Re-run the same command to continue."
}

function onExit {
    touch "${STATE_DIR}/halt" 2> /dev/null
    rm -f "${STATE_DIR}/pid" 2> /dev/null
    rm -rf "${STATE_DIR}/streams" 2> /dev/null
}

# ---------------------------------------------------------------------------------------------------------
# ledger seeding from an older run's log
# ---------------------------------------------------------------------------------------------------------

function seedLedger {
    local LOG=$1

    if [[ ! -f ${LOG} ]]
    then
        echo "[ERROR] Log file not found: ${LOG}" >&2
        exit 1
    fi

    mkdir -p "${STATE_DIR}"
    touch "${STATE_DIR}/ledger"

    local TMP="${STATE_DIR}/ledger.seed.$$"

    # Lines look like: [INFO] Process "123" assigned to re-run control "456"   (quotes optional, "[W1]" tag optional).
    # Only lines with a real process ID count; a missing or null process means the control was not triggered.
    sed -n 's/.*Process "\{0,1\}\([A-Za-z0-9]\{1,\}\)"\{0,1\} assigned to re-run control "\{0,1\}\([0-9]\{1,\}\)"\{0,1\}.*/\1 \2/p' "${LOG}" \
        | awk '$1 != "null" { print $2 }' > "${TMP}"

    local MATCHED BEFORE AFTER
    MATCHED=$(wc -l < "${TMP}" | tr -d ' ')
    BEFORE=$(wc -l < "${STATE_DIR}/ledger" | tr -d ' ')

    if (( MATCHED == 0 ))
    then
        rm -f "${TMP}"
        echo "[ERROR] No triggered controls found in ${LOG} (ledger left unchanged)." >&2
        echo "[ERROR] Wrong or empty log file? Expected lines like:  [INFO] Process \"123\" assigned to re-run control \"456\"" >&2
        echo "[ERROR] Lines in this file that mention 'assigned': $(grep -c 'assigned' "${LOG}")" >&2
        exit 1
    fi

    cat "${STATE_DIR}/ledger" "${TMP}" | sort -u > "${STATE_DIR}/ledger.new"
    mv "${STATE_DIR}/ledger.new" "${STATE_DIR}/ledger"
    rm -f "${TMP}"

    AFTER=$(wc -l < "${STATE_DIR}/ledger" | tr -d ' ')

    echo "[INFO] ${MATCHED} triggered controls found in ${LOG}"
    echo "[INFO] Ledger ${STATE_DIR}/ledger: ${BEFORE} -> ${AFTER} control IDs"
    echo "[INFO] Sample ledger entries (check these look like control IDs):"
    head -n 3 "${STATE_DIR}/ledger" | sed 's/^/[INFO]    /'
}

# ---------------------------------------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------------------------------------

# Copy/paste often turns quotes into curly quotes, "--" into a long dash and spaces into non-breaking spaces.
# Those would silently become part of a filter or flag, so refuse them with a clear message.
function rejectPasteArtefacts {
    local ARG ARTEFACT
    local ARTEFACTS=($'\xe2\x80\x9c' $'\xe2\x80\x9d' $'\xe2\x80\x98' $'\xe2\x80\x99' $'\xe2\x80\x93' $'\xe2\x80\x94' $'\xc2\xa0')
    for ARG in "$@"
    do
        for ARTEFACT in "${ARTEFACTS[@]}"
        do
            if [[ ${ARG} == *"${ARTEFACT}"* ]]
            then
                echo "[ERROR] An argument contains a curly quote, long dash or non-breaking space (usually from copy/paste): ${ARG}" >&2
                echo "[ERROR] Retype the quotes/dashes as plain ASCII characters (' \" -) and run again." >&2
                exit 1
            fi
        done
    done
}

function main {
    rejectPasteArtefacts "$@"

    WORKERS=1
    WORKERS_SET=false
    FETCH_RETRIES=30
    PROVIDER_TAG=""
    PROVIDERS=()
    PROVIDER_LIST=""
    COVERAGE_GAP=0
    RETRY_PAUSE=8
    BATCH_SIZE=20
    SLEEP_SECONDS=10
    FETCH_SIZE=""
    FETCH_SLEEP=1
    MAX_CONTROLS=0
    DRY_RUN=true
    INSECURE=false
    TERMINATE_RUNNING=false
    FILTER=""
    PROFILE=""
    STATE_DIR=""
    SEED_LOG=""
    REPORT_DIR=""
    METRICS_INTERVAL=30
    LAST_METRIC=0
    PREV_LEDGER=0
    PREV_METRIC_TS=${START:-0}
    LOAD_CMD=""
    LOAD_HIGH=""
    LOAD_LOW=""
    LOAD_CMDS=()
    LOAD_HIGHS=()
    LOAD_LOWS=()
    LOAD_NAMES=()
    DB_INSTANCE_ID=""
    DB_CPU_HIGH=80
    DB_CPU_LOW=60
    CACHE_CLUSTER_ID=""
    CACHE_MEMORY_HIGH=80
    CACHE_MEMORY_LOW=60
    DB_THRESHOLD_SET=false
    CACHE_THRESHOLD_SET=false
    START_WORKERS_SET=false
    MANAGED_SIGNALS=0
    START_WORKERS=1
    LOAD_INTERVAL=60
    HOLD_SECONDS=180
    MAIN_PID=$$
    STOPPING=false
    PAUSE_LOGGED=false
    PIDS=()

    START=$(date +%s)

    while (( "$#" )); do
        case "$1" in
            -f|--filter)         requireValue "$1" "$2"; FILTER=$2; shift 2 ;;
            -p|--profile)        requireValue "$1" "$2"; PROFILE=$2; shift 2 ;;
            -d|--dry-run)
                requireValue "$1" "$2"
                if [[ ${2} == "false" ]]; then DRY_RUN=false; fi
                shift 2
            ;;
            --sleep-time)        requireValue "$1" "$2"; requireInt "$1" "$2" 0; SLEEP_SECONDS=$2; shift 2 ;;
            --batch-size)        requireValue "$1" "$2"; requireInt "$1" "$2" 1; BATCH_SIZE=$2; shift 2 ;;
            -w|--workers)        requireValue "$1" "$2"; requireInt "$1" "$2" 1; WORKERS=$2; WORKERS_SET=true; shift 2 ;;
            --providers)         requireValue "$1" "$2"; PROVIDER_LIST=$2; shift 2 ;;
            --retry-pause)       requireValue "$1" "$2"; requireInt "$1" "$2" 0; RETRY_PAUSE=$2; shift 2 ;;
            --fetch-retries)     requireValue "$1" "$2"; requireInt "$1" "$2" 1; FETCH_RETRIES=$2; shift 2 ;;
            --fetch-size)        requireValue "$1" "$2"; requireInt "$1" "$2" 1; FETCH_SIZE=$2; shift 2 ;;
            --fetch-sleep)       requireValue "$1" "$2"; requireInt "$1" "$2" 0; FETCH_SLEEP=$2; shift 2 ;;
            --max-controls)      requireValue "$1" "$2"; requireInt "$1" "$2" 1; MAX_CONTROLS=$2; shift 2 ;;
            --state-dir)         requireValue "$1" "$2"; STATE_DIR=$2; shift 2 ;;
            --load-cmd)          requireValue "$1" "$2"; LOAD_CMDS+=("$2"); shift 2 ;;
            --load-high)         requireValue "$1" "$2"; requireNumber "$1" "$2"; LOAD_HIGHS+=("$2"); shift 2 ;;
            --load-low)          requireValue "$1" "$2"; requireNumber "$1" "$2"; LOAD_LOWS+=("$2"); shift 2 ;;
            --start-workers)     requireValue "$1" "$2"; requireInt "$1" "$2" 1; START_WORKERS=$2; START_WORKERS_SET=true; shift 2 ;;
            --db-instance)       requireValue "$1" "$2"; DB_INSTANCE_ID=$2; shift 2 ;;
            --db-cpu-high)       requireValue "$1" "$2"; requireNumber "$1" "$2"; DB_CPU_HIGH=$2; DB_THRESHOLD_SET=true; shift 2 ;;
            --db-cpu-low)        requireValue "$1" "$2"; requireNumber "$1" "$2"; DB_CPU_LOW=$2; DB_THRESHOLD_SET=true; shift 2 ;;
            --cache-cluster)     requireValue "$1" "$2"; CACHE_CLUSTER_ID=$2; shift 2 ;;
            --cache-memory-high) requireValue "$1" "$2"; requireNumber "$1" "$2"; CACHE_MEMORY_HIGH=$2; CACHE_THRESHOLD_SET=true; shift 2 ;;
            --cache-memory-low)  requireValue "$1" "$2"; requireNumber "$1" "$2"; CACHE_MEMORY_LOW=$2; CACHE_THRESHOLD_SET=true; shift 2 ;;
            --load-interval)     requireValue "$1" "$2"; requireInt "$1" "$2" 1; LOAD_INTERVAL=$2; shift 2 ;;
            --hold)              requireValue "$1" "$2"; requireInt "$1" "$2" 0; HOLD_SECONDS=$2; shift 2 ;;
            --seed-ledger-from-log) requireValue "$1" "$2"; SEED_LOG=$2; shift 2 ;;
            --report)            requireValue "$1" "$2"; REPORT_DIR=$2; shift 2 ;;
            --metrics-interval)  requireValue "$1" "$2"; requireInt "$1" "$2" 1; METRICS_INTERVAL=$2; shift 2 ;;
            -i|--insecure)       INSECURE=true; shift 1 ;;
            --terminate-running) TERMINATE_RUNNING=true; shift 1 ;;
            --help)              displayHelp; exit 0 ;;
            -*|--*=)
                echo "[ERROR] Unsupported flag $1" >&2
                displayHelp
                exit 1
            ;;
            *)
                echo "[ERROR] Error: Unsupported argument $1" >&2
                displayHelp
                exit 1
            ;;
        esac
    done

    # Utility mode: summarise a run's metrics and exit
    if [[ -n ${REPORT_DIR} ]]
    then
        reportMetrics
        exit 0
    fi

    # Utility mode: seed the ledger and exit
    if [[ -n ${SEED_LOG} ]]
    then
        if [[ -z ${STATE_DIR} ]]
        then
            echo '[ERROR] --seed-ledger-from-log needs --state-dir' >&2
            exit 2
        fi
        seedLedger "${SEED_LOG}"
        exit 0
    fi

    if [[ -z ${FILTER} ]]
    then
        echo '[ERROR] Expected argument `--filter`' >&2
        displayHelp
        exit 2
    fi

    if [[ ${DRY_RUN} == false ]] && [[ -z ${STATE_DIR} ]]
    then
        echo '[ERROR] Expected argument `--state-dir` when running (use a different directory for every run)' >&2
        exit 2
    fi

    # Signal 1 is the first --load-cmd with the first --load-high and --load-low, signal 2 the second ones, ...
    if (( ${#LOAD_CMDS[@]} != ${#LOAD_HIGHS[@]} )) || (( ${#LOAD_CMDS[@]} != ${#LOAD_LOWS[@]} ))
    then
        echo "[ERROR] Every --load-cmd needs its own --load-high and --load-low (there are no default thresholds): got ${#LOAD_CMDS[@]} --load-cmd, ${#LOAD_HIGHS[@]} --load-high, ${#LOAD_LOWS[@]} --load-low" >&2
        exit 2
    fi

    # --db-instance and --cache-cluster are the built-in signals. They come first (DB, then cache), ahead of any
    # --load-cmd, and are ordinary signals from there on: same files, same rules.
    if [[ ${DB_THRESHOLD_SET} == true ]] && [[ -z ${DB_INSTANCE_ID} ]]
    then
        echo '[ERROR] --db-cpu-high / --db-cpu-low need --db-instance' >&2
        exit 2
    fi
    if [[ ${CACHE_THRESHOLD_SET} == true ]] && [[ -z ${CACHE_CLUSTER_ID} ]]
    then
        echo '[ERROR] --cache-memory-high / --cache-memory-low need --cache-cluster' >&2
        exit 2
    fi
    local ID
    for ID in "${DB_INSTANCE_ID}" "${CACHE_CLUSTER_ID}"
    do
        if [[ -n ${ID} ]] && ! [[ ${ID} =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]]
        then
            echo "[ERROR] --db-instance / --cache-cluster take an id made of letters, digits and hyphens, got: ${ID}" >&2
            exit 2
        fi
    done
    local SCRIPT_DIR CUSTOM
    SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    for (( CUSTOM=0; CUSTOM<${#LOAD_CMDS[@]}; CUSTOM++ ))
    do
        LOAD_NAMES+=("--load-cmd ${LOAD_CMDS[${CUSTOM}]}")
    done
    if [[ -n ${CACHE_CLUSTER_ID} ]]
    then
        LOAD_CMDS=("CACHE_CLUSTER=${CACHE_CLUSTER_ID} $(printf '%q' "${SCRIPT_DIR}/load-elasticache-memory.sh")" "${LOAD_CMDS[@]}")
        LOAD_HIGHS=("${CACHE_MEMORY_HIGH}" "${LOAD_HIGHS[@]}")
        LOAD_LOWS=("${CACHE_MEMORY_LOW}" "${LOAD_LOWS[@]}")
        LOAD_NAMES=("ElastiCache memory % of ${CACHE_CLUSTER_ID}" "${LOAD_NAMES[@]}")
        MANAGED_SIGNALS=$((MANAGED_SIGNALS + 1))
    fi
    if [[ -n ${DB_INSTANCE_ID} ]]
    then
        LOAD_CMDS=("DB_INSTANCE=${DB_INSTANCE_ID} $(printf '%q' "${SCRIPT_DIR}/load-rds-cpu.sh")" "${LOAD_CMDS[@]}")
        LOAD_HIGHS=("${DB_CPU_HIGH}" "${LOAD_HIGHS[@]}")
        LOAD_LOWS=("${DB_CPU_LOW}" "${LOAD_LOWS[@]}")
        LOAD_NAMES=("RDS CPU % of ${DB_INSTANCE_ID}" "${LOAD_NAMES[@]}")
        MANAGED_SIGNALS=$((MANAGED_SIGNALS + 1))
    fi

    local S
    for (( S=0; S<${#LOAD_CMDS[@]}; S++ ))
    do
        if ! awk -v l="${LOAD_LOWS[${S}]}" -v h="${LOAD_HIGHS[${S}]}" 'BEGIN { exit !(l < h) }'
        then
            echo "[ERROR] --load-low must be lower than --load-high (signal $((S + 1)): low ${LOAD_LOWS[${S}]}, high ${LOAD_HIGHS[${S}]})" >&2
            exit 2
        fi
    done
    if (( ${#LOAD_CMDS[@]} > 0 ))
    then
        LOAD_CMD=${LOAD_CMDS[0]}
        LOAD_HIGH=${LOAD_HIGHS[0]}
        LOAD_LOW=${LOAD_LOWS[0]}
    fi

    if [[ -n ${PROVIDER_LIST} ]]
    then
        local P
        IFS=',' read -r -a PROVIDERS <<< "${PROVIDER_LIST}"
        if (( ${#PROVIDERS[@]} > 6 ))
        then
            echo '[ERROR] --providers takes at most 6 providers' >&2
            exit 1
        fi
        for P in "${PROVIDERS[@]}"
        do
            if ! [[ ${P} =~ ^[a-z][a-z0-9]*$ ]]
            then
                echo "[ERROR] Invalid provider name '${P}' in --providers (lower case letters and digits, e.g. aws,gcp,azure,turbot)" >&2
                exit 1
            fi
        done
        if [[ $(printf '%s\n' "${PROVIDERS[@]}" | sort | uniq -d) != "" ]]
        then
            echo '[ERROR] --providers lists the same provider twice' >&2
            exit 1
        fi
        if [[ ${WORKERS_SET} == false ]]
        then
            WORKERS=3
        fi
    fi

    # With a built-in signal the script scales itself: a higher ceiling, and the governor decides how much of it is used
    if (( MANAGED_SIGNALS > 0 ))
    then
        if [[ ${WORKERS_SET} == false ]]; then WORKERS=8; fi
        if [[ ${START_WORKERS_SET} == false ]]; then START_WORKERS=2; fi
    fi

    if [[ -z ${FETCH_SIZE} ]]
    then
        FETCH_SIZE=$((BATCH_SIZE * WORKERS))
    fi

    if [[ ${INSECURE} == true ]]
    then
        # The Turbot CLI is Node.js based, this disables SSL certificate verification for all of its calls
        export NODE_TLS_REJECT_UNAUTHORIZED=0
        echo "[WARN] SSL certificate verification is disabled (--insecure)"
    fi

    local EXPECTED_COMMAND
    for EXPECTED_COMMAND in turbot jq awk sed
    do
        if ! command -v ${EXPECTED_COMMAND} &> /dev/null
        then
            echo "Please install ${EXPECTED_COMMAND} in order for this script to work"
            exit
        fi
    done

    # The built-in signals are read once before anything is run: a wrong id, region or missing permission stops
    # here with the reason, not later as a run that never scales up.
    if [[ ${DRY_RUN} == false ]] && (( MANAGED_SIGNALS > 0 ))
    then
        if ! command -v aws &> /dev/null
        then
            echo '[ERROR] --db-instance / --cache-cluster need the AWS CLI (aws) on this host' >&2
            exit 2
        fi
        local CHECK_OUT CHECK_VALUE
        for (( S=0; S<MANAGED_SIGNALS; S++ ))
        do
            CHECK_OUT=$(bash -c "${LOAD_CMDS[${S}]}" 2>&1 < /dev/null)
            CHECK_VALUE=$(echo "${CHECK_OUT}" | tail -n 1)
            CHECK_VALUE=${CHECK_VALUE//[[:space:]]/}
            if ! [[ ${CHECK_VALUE} =~ ^[0-9]+(\.[0-9]+)?$ ]]
            then
                echo "[ERROR] Cannot read ${LOAD_NAMES[${S}]}: ${CHECK_OUT:0:300}" >&2
                echo '[ERROR] Check the id (for the cache: the node id, e.g. <replication-group>-001), AWS_REGION, and that this host may call cloudwatch:GetMetricStatistics. Nothing was run.' >&2
                exit 2
            fi
            echo "[INFO] ${LOAD_NAMES[${S}]}: ${CHECK_VALUE} now"
        done
    fi

    PROFILE_ARGS=()
    if [[ -n ${PROFILE} ]]
    then
        PROFILE_ARGS=(--profile "${PROFILE}")
    fi

    local TOTAL_QUERY_RESULT
    TOTAL_QUERY_RESULT=$(gqlQuery "$(createTotalQuery "${FILTER}")")
    TOTAL_CONTROLS=$(echo "${TOTAL_QUERY_RESULT}" | jq '.controls.metadata.stats.total' 2> /dev/null)

    if ! [[ ${TOTAL_CONTROLS} =~ ^[0-9]+$ ]]
    then
        echo '[ERROR] GraphQL returned from server did not match expected results' >&2
        echo '[ERROR] Server returned:' >&2
        echo -e "${TOTAL_QUERY_RESULT}"
        exit 3
    fi

    if (( ${#PROVIDERS[@]} > 0 ))
    then
        checkProviders
    fi

    if [[ ${DRY_RUN} == true ]] && (( ${#PROVIDERS[@]} > 0 ))
    then
        echo "[INFO] Dry run with --providers: only the counts are shown. Run without --providers to list the controls."
        return
    fi

    if [[ ${DRY_RUN} == true ]]
    then
        # Dry run: list the matching controls with their details
        local TOTAL_RETURNED=0
        local PAGING=""

        while (( ${TOTAL_RETURNED} < ${TOTAL_CONTROLS} ))
        do
            local CONTROLS_QUERY_RESULT=""
            let "OPTIMISED_BATCH_SIZE = TOTAL_CONTROLS - TOTAL_RETURNED < BATCH_SIZE ? TOTAL_CONTROLS - TOTAL_RETURNED : BATCH_SIZE "
            CONTROLS_QUERY_RESULT=$(gqlQuery "$(createControlQuery "${FILTER}" "${PAGING}" ${OPTIMISED_BATCH_SIZE})")

            local TOTAL_ITEMS=$(echo ${CONTROLS_QUERY_RESULT} | jq ".controls.items | length")

            if ! [[ ${TOTAL_ITEMS} =~ ^[1-9][0-9]*$ ]]
            then
                echo "[ERROR] Unexpected response while fetching controls: ${CONTROLS_QUERY_RESULT}" >&2
                break
            fi

            for ((INDEX = 0 ; INDEX < TOTAL_ITEMS ; INDEX++)); do
                local ITEM=$(echo ${CONTROLS_QUERY_RESULT} | jq ".controls.items[${INDEX}]")
                local STATE=$(echo ${ITEM} | jq ".state")
                local REASON=$(echo ${ITEM} | jq ".reason")
                local RESOURCE=$(echo ${ITEM} | jq ".resource.trunk.title")
                local TYPE=$(echo ${ITEM} | jq ".type.title")
                local ID=$(echo ${ITEM} | jq ".turbot.id")

                echo "[INFO] Control $(( INDEX + TOTAL_RETURNED + 1 )) of ${TOTAL_CONTROLS}"
                echo "[INFO]    Type: ${TYPE}"
                echo "[INFO]    Resource: ${RESOURCE}"
                echo "[INFO]    State: ${STATE}"
                echo "[INFO]    Reason: ${REASON}"
                echo "[INFO]    ID: ${ID}"
            done

            let "TOTAL_RETURNED += TOTAL_ITEMS"

            PAGING=$(echo ${CONTROLS_QUERY_RESULT} | jq ".controls.paging.next")
        done

        echo "[INFO] Total amount of controls listed: ${TOTAL_RETURNED}"
        return
    fi

    # ----- run mode -----
    mkdir -p "${STATE_DIR}" || exit 1
    STATE_DIR=$(cd "${STATE_DIR}" && pwd)

    if [[ -f "${STATE_DIR}/pid" ]] && kill -0 "$(cat "${STATE_DIR}/pid")" 2> /dev/null
    then
        echo "[ERROR] Another run is active in ${STATE_DIR} (pid $(cat "${STATE_DIR}/pid")). Use a different --state-dir or stop it first." >&2
        exit 4
    fi

    echo ${MAIN_PID} > "${STATE_DIR}/pid"
    rm -f "${STATE_DIR}/halt" "${STATE_DIR}/fetch_error" "${STATE_DIR}/target"
    touch "${STATE_DIR}/ledger" "${STATE_DIR}/failed"
    writeAtomic "${STATE_DIR}/workers" "${WORKERS}"

    trap onSignal INT TERM
    trap onExit EXIT

    LEDGER_AT_START=$(wc -l < "${STATE_DIR}/ledger" | tr -d ' ')

    METRICS_FILE="${STATE_DIR}/metrics.csv"
    if [[ ! -s ${METRICS_FILE} ]]
    then
        local HEADER="epoch,time_utc,pid,load,workers_target,workers_ceiling,workers_limit,in_flight,ledger,failed,rate_per_min"
        for (( S=2; S<=${#LOAD_CMDS[@]}; S++ ))
        do
            HEADER="${HEADER},load_${S}"
        done
        echo "${HEADER}" > "${METRICS_FILE}"
    fi
    PREV_LEDGER=${LEDGER_AT_START}
    PREV_METRIC_TS=$(date +%s)
    rm -f "${STATE_DIR}/load" "${STATE_DIR}"/load_[0-9]*

    echo "[INFO] Filter matches ${TOTAL_CONTROLS} controls; ${LEDGER_AT_START} are already in the ledger and will be skipped"
    echo "[INFO] State dir: ${STATE_DIR}   (pid ${MAIN_PID})"
    echo "[INFO] Workers: up to ${WORKERS}, batch size ${BATCH_SIZE}, rest ${SLEEP_SECONDS}s after each batch"
    if (( ${#PROVIDERS[@]} > 0 ))
    then
        echo "[INFO] Providers: ${PROVIDER_LIST}"
    fi
    echo "[INFO] Change the worker ceiling while running with:  echo <n> > ${STATE_DIR}/workers"
    if [[ -z ${LOAD_CMD} ]]
    then
        echo "[WARN] No load signal: running at a FIXED rate (--workers ${WORKERS}) that does not react to the database or the cache."
        echo "[WARN] On AWS add --db-instance <id> and/or --cache-cluster <node-id> and the script scales itself (see --help)."
    fi
    if [[ -n ${LOAD_CMD} ]]
    then
        echo "[INFO] Load signal 1: ${LOAD_NAMES[0]}"
        echo "[INFO] Load throttling on: halve workers at >= ${LOAD_HIGH}, add one below ${LOAD_LOW} (3 samples), sample every ${LOAD_INTERVAL}s, hold ${HOLD_SECONDS}s after a change"
        writeAtomic "${STATE_DIR}/load_high" "${LOAD_HIGH}"
        writeAtomic "${STATE_DIR}/load_low" "${LOAD_LOW}"
        echo "[INFO] Change the thresholds while running with:  echo <n> > ${STATE_DIR}/load_high   (and load_low)"
        rm -f "${STATE_DIR}"/load_high_[0-9]* "${STATE_DIR}"/load_low_[0-9]*
        for (( S=2; S<=${#LOAD_CMDS[@]}; S++ ))
        do
            echo "[INFO] Load signal ${S}: ${LOAD_NAMES[$((S - 1))]}"
            echo "[INFO] Load signal ${S}: halve workers at >= ${LOAD_HIGHS[$((S - 1))]}, below ${LOAD_LOWS[$((S - 1))]} counts as low (files load_high_${S} and load_low_${S})"
            writeAtomic "${STATE_DIR}/load_high_${S}" "${LOAD_HIGHS[$((S - 1))]}"
            writeAtomic "${STATE_DIR}/load_low_${S}" "${LOAD_LOWS[$((S - 1))]}"
        done
        if (( ${#LOAD_CMDS[@]} > 1 ))
        then
            echo "[INFO] ${#LOAD_CMDS[@]} load signals: workers are halved when ANY is at or above its high and added only when ALL are below their low"
        fi
        governor < /dev/null &
        GOV_PID=$!
    fi

    local LINE SEQ=0 READ_START
    local SAW_END=false
    while true
    do
        stopped && break
        emitMetrics

        LINE=""
        READ_START=${SECONDS}
        if ! IFS= read -r -t 5 LINE
        then
            # a timeout takes ~5s; returning sooner means the pipe closed
            if (( SECONDS - READ_START < 4 ))
            then
                break
            fi
            continue
        fi

        if [[ ${LINE} == "__END__" ]]
        then
            SAW_END=true
            break
        fi
        if [[ -z ${LINE} ]]
        then
            continue
        fi

        waitForSlot || break

        SEQ=$((SEQ + 1))
        local BATCH_IDS=(${LINE})
        ( runBatchJob "${BATCH_IDS[@]}" ) < /dev/null &
        PIDS+=($!)

        if (( SEQ % 10 == 1 ))
        then
            showStatus
        fi
    done < <(controlStream)

    if (( ${#PIDS[@]} > 0 ))
    then
        wait "${PIDS[@]}" 2> /dev/null
    fi

    touch "${STATE_DIR}/halt"
    if [[ -n ${GOV_PID} ]]
    then
        wait "${GOV_PID}" 2> /dev/null
    fi
    emitMetrics force

    local DONE FAILED RUNTIME
    DONE=$(wc -l < "${STATE_DIR}/ledger" | tr -d ' ')
    FAILED=$(wc -l < "${STATE_DIR}/failed" | tr -d ' ')
    RUNTIME=$(( $(date +%s) - START ))

    echo "[INFO] Controls submitted this run: $((DONE - LEDGER_AT_START)) (ledger now ${DONE})"
    if (( FAILED > 0 ))
    then
        local GONE
        GONE=$(grep -c 'not found' "${STATE_DIR}/failed")
        echo "[WARN] ${FAILED} controls could not be triggered, see ${STATE_DIR}/failed (they are not in the ledger, a re-run retries them)"
        if (( GONE > 0 ))
        then
            echo "[WARN] ${GONE} of them no longer exist (not found), so there is nothing to run for those"
        fi
    fi
    echo "[INFO] Total time taken ${RUNTIME} second(s)"

    if [[ -f "${STATE_DIR}/fetch_error" ]]
    then
        echo "[ERROR] Stopped early: control IDs could not be fetched. Re-run the same command to continue."
        exit 5
    fi

    if [[ ${STOPPING} == true ]]
    then
        exit 130
    fi

    if [[ ${SAW_END} != true ]]
    then
        echo "[ERROR] The control ID stream ended without its end marker (or the run was halted), so the filter may not be fully processed. Re-run the same command to continue; the ledger skips what is done."
        exit 6
    fi

    if (( MAX_CONTROLS > 0 )) && (( DONE - LEDGER_AT_START >= MAX_CONTROLS ))
    then
        echo "[INFO] Reached --max-controls ${MAX_CONTROLS}; the filter was NOT fully processed."
        exit 0
    fi

    if (( COVERAGE_GAP != 0 ))
    then
        echo "[WARN] ${COVERAGE_GAP} controls matching --filter belong to none of the --providers; run the same command without --providers to cover them"
    fi
    echo "[INFO] Filter exhausted. Run the same command again to pick up controls that appeared or were missed while paging;"
    echo "[INFO] when a pass reports 0 new controls submitted, every control matching the filter has been run."
}

# Explicit exit: bash reads a script as it runs, so nothing after this line must ever be executed (it also makes it
# safe to replace this file while a run is in progress).
main "$@"
exit $?
