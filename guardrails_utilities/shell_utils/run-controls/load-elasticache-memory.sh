#!/bin/bash
#
# load-elasticache-memory.sh - prints the average ElastiCache (Valkey/Redis) DatabaseMemoryUsagePercentage (%) of the
# most recent CloudWatch datapoints.
#
# Meant for run-controls-fast.sh, usually as a second signal next to load-rds-cpu.sh:
#   export DB_INSTANCE=<db-instance-id> CACHE_CLUSTER=<cache-node-id>
#   ./run-controls-fast.sh ... --load-cmd ./load-rds-cpu.sh --load-high <percent> --load-low <percent> \
#       --load-cmd ./load-elasticache-memory.sh --load-high <percent> --load-low <percent>
#
# Environment:
#   CACHE_CLUSTER  (required) cache NODE id (CacheClusterId), e.g. <replication-group>-001. The replication group
#                  name itself has no datapoints for this metric. With several nodes use the primary.
#   CACHE_METRIC   CloudWatch metric to read (default DatabaseMemoryUsagePercentage)
#   POINTS         number of most recent datapoints to average (default 3)
#   PERIOD         CloudWatch period in seconds (default 60)
#   AWS_PROFILE / AWS_REGION / AWS_DEFAULT_REGION   as for the AWS CLI
#
# Needs: aws CLI, jq, and cloudwatch:GetMetricStatistics permission for the host's role.
# Prints one number on success. On any problem it prints a message and exits non-zero, which
# run-controls-fast.sh treats as "signal unavailable" (it never raises workers on that).
#
# Cache memory is a SLOW signal: re-running controls fills the cache, and it only empties as entries expire, which
# can take hours. Cutting workers stops the growth but does not bring the number down quickly, so a run that
# reaches the high threshold can stay paused for a long time. Pick the thresholds with that in mind.

set -o pipefail

if [[ -z ${CACHE_CLUSTER} ]]
then
    echo "CACHE_CLUSTER is required" >&2
    exit 2
fi

CACHE_METRIC=${CACHE_METRIC:-DatabaseMemoryUsagePercentage}
POINTS=${POINTS:-3}
PERIOD=${PERIOD:-60}
NOW=$(date +%s)
WINDOW=$(( PERIOD * (POINTS + 3) ))

# GNU date first (Linux), BSD date as fallback (macOS)
END=$(date -u +%Y-%m-%dT%H:%M:%SZ)
START=$(date -u -d "@$(( NOW - WINDOW ))" +%Y-%m-%dT%H:%M:%SZ 2> /dev/null || date -u -r "$(( NOW - WINDOW ))" +%Y-%m-%dT%H:%M:%SZ)

aws cloudwatch get-metric-statistics \
    --namespace AWS/ElastiCache \
    --metric-name "${CACHE_METRIC}" \
    --dimensions Name=CacheClusterId,Value="${CACHE_CLUSTER}" \
    --statistics Average \
    --period "${PERIOD}" \
    --start-time "${START}" \
    --end-time "${END}" \
    --output json \
    | jq -r --argjson n "${POINTS}" '
        [.Datapoints | sort_by(.Timestamp) | .[-$n:][] | .Average]
        | if length == 0 then error("no CloudWatch datapoints for this CACHE_CLUSTER yet (it must be the node id, not the replication group)") else (add / length * 10 | round / 10) end'
