#!/bin/bash
#
# load-rds-cpu.sh - prints the average RDS/Aurora CPUUtilization (%) of the most recent CloudWatch datapoints.
#
# Meant for run-controls-fast.sh:
#   ./run-controls-fast.sh ... --load-cmd "DB_INSTANCE=<instance-id> ./load-rds-cpu.sh" \
#       --load-high <percent> --load-low <percent>
#
# Environment:
#   DB_INSTANCE  (required) DB instance identifier. For Aurora use the WRITER instance, not the cluster name.
#   POINTS       number of most recent datapoints to average (default 3)
#   PERIOD       CloudWatch period in seconds (default 60)
#   AWS_PROFILE / AWS_REGION / AWS_DEFAULT_REGION   as for the AWS CLI
#
# Needs: aws CLI, jq, and cloudwatch:GetMetricStatistics permission for the host's role.
# Prints one number on success. On any problem it prints a message and exits non-zero, which
# run-controls-fast.sh treats as "signal unavailable" (it never raises workers on that).
#
# CloudWatch publishes RDS metrics about a minute late, so the reading trails the real load.

set -o pipefail

if [[ -z ${DB_INSTANCE} ]]
then
    echo "DB_INSTANCE is required" >&2
    exit 2
fi

POINTS=${POINTS:-3}
PERIOD=${PERIOD:-60}
NOW=$(date +%s)
WINDOW=$(( PERIOD * (POINTS + 3) ))

# GNU date first (Linux), BSD date as fallback (macOS)
END=$(date -u +%Y-%m-%dT%H:%M:%SZ)
START=$(date -u -d "@$(( NOW - WINDOW ))" +%Y-%m-%dT%H:%M:%SZ 2> /dev/null || date -u -r "$(( NOW - WINDOW ))" +%Y-%m-%dT%H:%M:%SZ)

aws cloudwatch get-metric-statistics \
    --namespace AWS/RDS \
    --metric-name CPUUtilization \
    --dimensions Name=DBInstanceIdentifier,Value="${DB_INSTANCE}" \
    --statistics Average \
    --period "${PERIOD}" \
    --start-time "${START}" \
    --end-time "${END}" \
    --output json \
    | jq -r --argjson n "${POINTS}" '
        [.Datapoints | sort_by(.Timestamp) | .[-$n:][] | .Average]
        | if length == 0 then error("no CloudWatch datapoints for this DB_INSTANCE yet") else (add / length * 10 | round / 10) end'
