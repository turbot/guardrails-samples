# Run controls

Finds all controls matching the provided filter, then re-runs them in batches if `--dry-run` is set to `false`.

For further reference see [filtering controls](https://turbot.com/v5/docs/reference/filter/controls#filtering-controls).

## Prerequisites

To run the scripts, you must have:

- [Turbot CLI](https://turbot.com/v5/developers/)
- [jq](https://stedolan.github.io/jq/download/)

## Setup

This sections details how to set up an environment in order to run the script.

### Turbot configuration

Credentials and end point details need to be configure before being able to connect to a Turbot installation.
This configuration can be entered either using environment variables or a configuration file.

#### Environment variables

Use either configuration for your Turbot installation:

```shell
export TURBOT_WORKSPACE="https://<environment-name>.cloud.turbot.com/"
export TURBOT_ACCESS_KEY_ID=ac61d2e4-730c-4b54-8c3c-6ef172390814
export TURBOT_SECRET_ACCESS_KEY=151b296b-0694-4a28-94c4-4b67fa82ab2c
```

or

```shell
export TURBOT_GRAPHQL_ENDPOINT="https://<environment-name>.cloud.turbot.com/api/latest/graphql"
export TURBOT_ACCESS_KEY_ID=ac61d2e4-730c-4b54-8c3c-6ef180150814
export TURBOT_SECRET_ACCESS_KEY=151b296b-0694-4a28-94c4-4767fa82bb2c
```

#### Configuration file

Example configuration file:

```yaml
default:
  accessKey: dc61d2e4-730c-4b54-8c3c-6ef180150814
  secretKey: 6ef18015-7d0c-2b51-4d2c-dc61d2e63a22
  workspace: "https://demo-acme.cloud.turbot.com/"
```

This script will automatically search for a `credentials.yml` file in `~/.config/turbot/` or you can save the yaml configuration file anywhere and provide the `--config /path/to/config.yml --profile default` as a command line option.

## Executing the script

To run the script:

1. Ensure that you have execute priviliges

### Synopsis

```shell
./run_controls.sh [options]
```

### Options

#### Details

--filter (Required)

> [String] Control query filter that will return a subset of controls to re-run.

--profile (Optional)

> [String] Turbot profile to be used from config file.
> If omitted, Turbot CLI will try use either the default profile or the environment variables that we set.

--sleep-time (Optional)

> [Integer] Time to back off during batches given in seconds.
> Defaults to 10 seconds.

--batch-size

> [Integer] The maximum size of the batch to run next.
> Defaults to 20 items.

--dry-run

> [Integer] Controls whether the batch run should actually run the controls when set to `false` or to simply display which controls will be run when set to `true`.
> Defaults to `true`

--help

> Lists all the options and their usages.

#### Example usage

##### Example 1:

List all controls that will be run in state of error.

```shell
./run_controls.sh --filter 'state:error'
```

##### Example 2:

Re-runs all the controls that will are in state of error.

```shell
./run_controls.sh --filter 'state:error' --dry-run false
```
**Note:** *If you do not provide `--dry-run false`, it will default to `--dry-run true` resulting listing of controls as mentioned in Example 1.*

##### Example 3:

Changing the batch size to 10.

In this example, it will `list` the controls in the batch size of 10.

```shell
./run_controls.sh --filter 'state:error' --batch-size 10
```

##### Example 4:

Listing specific control with batch size of 25

```shell
./run-controls.sh --filter 'state:error controlTypeId:tmod:@turbot/aws-ec2#/control/types/snapshotActive' --batch-size 25
```
Re-run specific control with batch size of 25

```shell
./run-controls.sh --filter 'state:error controlTypeId:tmod:@turbot/aws-ec2#/control/types/snapshotActive' --dry-run false --batch-size 25
```

##### Example 5:

Changing the back off time to 20 seconds.

```shell
./run_controls.sh --filter 'state:error' --sleep-time 20
```

## run-controls-fast.sh (many workers, load-aware, resumable)

For very large sweeps (hundreds of thousands of controls) where `run-controls.sh` is too slow to wait for and
the workspace database must not be overloaded.

### Quick start

You need the `turbot` CLI with credentials for the workspace, and `jq`. Only `--filter` is required; to run controls
you also pass `--dry-run false` and `--state-dir`.

| Input | When | What it is |
| --- | --- | --- |
| `--filter` | always | the control filter selecting what to re-run, e.g. `state:error` |
| `--dry-run false` | to run | without it the script only lists the matching controls |
| `--state-dir` | to run | a directory for the ledger and live settings; use a new one for each sweep |
| `--profile` | if the default Turbot CLI profile is not the target workspace | the profile name in your Turbot credentials file |

1. List what the filter matches (nothing is run):

   ```shell
   ./run-controls-fast.sh --profile <profile> --filter state:error
   ```

2. Run a small capped test:

   ```shell
   ./run-controls-fast.sh --profile <profile> --filter state:error --dry-run false --state-dir ./state-test --max-controls 50
   ```

3. Run the full sweep: the same command without `--max-controls`. Controls already done are skipped, so the same
   command also continues a run that was stopped.

Everything else has a default: 1 worker (3 with `--providers`), 20 controls per batch, 10 seconds of rest per worker
after each batch.

**Let it scale itself (AWS).** Without a load signal the script runs at that fixed rate, whatever the database and
the cache are doing, and says so in a `[WARN]` line at the start. If the host can read CloudWatch for the
workspace's database and cache, name them and the script does the rest:

```shell
export AWS_REGION=<region>
./run-controls-fast.sh --profile <profile> --filter state:error --dry-run false --state-dir ./state-errors \
  --db-instance <db-instance-id> --cache-cluster <cache-node-id>
```

| Input | What it is | Default |
| --- | --- | --- |
| `--db-instance` | RDS DB instance id (for Aurora the writer instance); scales on its CPU | off |
| `--db-cpu-high` / `--db-cpu-low` | CPU percent at which workers are halved / below which one is added | 80 / 60 |
| `--cache-cluster` | ElastiCache **node** id, e.g. `<replication-group>-001`; scales on its memory use | off |
| `--cache-memory-high` / `--cache-memory-low` | the same for cache memory percent | 80 / 60 |

With either of them the script starts on 2 workers and goes up to 8 by itself (`--start-workers`, `--workers`),
halving the workers when a signal reaches its high and adding one when all are below their low. It reads each
signal once before it runs anything, and stops with the reason if an id, the region or the permission
(`cloudwatch:GetMetricStatistics`) is wrong. Both flags are optional, and you can give one without the other; a
workspace whose database you cannot see (for example SaaS) runs at the fixed rate, so keep `--workers` low there.
For a signal of your own, use `--load-cmd` (below).

What it adds:

- **Independent workers.** A free worker takes the next batch at once. `--sleep-time` is a rest each worker takes
  after its own batch.
- **Live worker control.** `--workers` is a ceiling you can change while it runs: `echo 4 > <state-dir>/workers`.
- **Load-based backoff.** `--db-instance` and `--cache-cluster` (see Quick start) are the built-in signals. With
  `--load-cmd` (any command whose last output line is a number, e.g. DB CPU %) it halves
  the active workers (down to 0 = paused) when the number is `>= --load-high`, and adds one worker at a time after
  3 samples `< --load-low`. It waits `--hold` seconds after a cut before cutting again, and never adds workers on a
  failed reading. `--load-cmd` has **no default thresholds**: choose them from your own baseline. The thresholds can be
  changed while it runs, like the workers: `echo 90 > <state-dir>/load_high`, `echo 80 > <state-dir>/load_low`
  (a missing, non numeric or inconsistent file means the `--load-high` / `--load-low` values apply).
- **More than one load signal.** Re-running controls loads more than the database: the workspace cache
  (ElastiCache) fills up as well. Repeat `--load-cmd`, `--load-high` and `--load-low` once per signal; the first
  thresholds belong to the first command, the second ones to the second, and so on. Workers are halved when **any**
  signal is at or above its high, and one is added only when **all** signals are below their low. An unreadable
  signal never lets workers be added, and a signal that is high still cuts when another one is unreadable. The
  signals are numbered in this order: `--db-instance`, `--cache-cluster`, then every `--load-cmd`. The
  thresholds of signal 2 are in `<state-dir>/load_high_2` and `load_low_2` (signal 3: `_3`), and can be changed
  while it runs like the first ones.
- **Ledger and resume.** Every control ID is written to `<state-dir>/ledger` as soon as it gets a process ID.
  Running the same command again skips everything in the ledger, so a stop, a crash or a second pass never repeats
  work. Controls that could not be triggered are listed with the reason in `<state-dir>/failed` and are retried on
  the next run.
- **Clean stop.** `kill <pid>` stops new batches; in-flight batches finish; nothing keeps running. The pid is in
  `<state-dir>/pid`.
- Stops when the server has no next page (it does not start over from page one). A failed fetch of control IDs is
  retried with growing waits (5s, 10s, 20s, 40s, then 60s) for `--fetch-retries` attempts (30, about 25 minutes), so a
  short API outage does not end a stream. If a stream does give up, the log says so (and `[STATUS]` repeats it) and
  the run exits with code 5 when it ends: re-run the same command.
- **Providers.** `--providers aws,gcp,azure,turbot` gives every provider its own stream of controls. Batches are taken
  from the streams in turn, so concurrent workers are on different providers, and when a provider runs out its
  workers move on to the providers that still have work (the load governor still caps the total). `--workers`
  defaults to 3 with `--providers` (8 with `--db-instance` or `--cache-cluster`). The counts per provider are printed at the start, with a warning when the
  providers do not add up to everything `--filter` matches (for example another provider): check them with
  `--dry-run` (only counts are shown) before a long run. `--max-controls` then applies per provider.
- **Controls that no longer exist.** When a batch contains a control that was deleted, the server answers with an
  error and no process IDs, and what it ran before and after that control is not reliable. The script skips the
  missing control (recorded in `failed` as "not found") and re-runs the rest as one batch after `--retry-pause`
  seconds (default 8). Controls the failed batch had already started are not run again if they are still running
  (they are counted as done) but may run twice once their first process has finished. A control that already has a
  running process is never terminated by this retry, even with `--terminate-running`.

The listing is newest first by default, and the newest controls belong to resources that come and go within hours, so
a large share of them may already be gone. Add `createTimestamp:<=T-6h` to `--filter` to leave the last 6 hours for a
final pass (`createTimestamp:>T-6h`).

```shell
./run-controls-fast.sh --dry-run false --state-dir ./state-cmdb \
  --filter "controlCategoryId:'tmod:@turbot/turbot#/control/categories/cmdb' controlCategoryLevel:self state:active" \
  --workers 6 --start-workers 2 --batch-size 30 --sleep-time 10 --insecure \
  --load-cmd "DB_INSTANCE=<db-instance-id> ./load-rds-cpu.sh" --load-high <percent> --load-low <percent>
```

`load-rds-cpu.sh` prints the average RDS CPU of the last few CloudWatch datapoints (needs the AWS CLI and
`cloudwatch:GetMetricStatistics`). CloudWatch lags about a minute, and `runControl` only queues work, so the database
can keep loading after you cut workers: keep `--hold` above the metric delay.

`load-elasticache-memory.sh` does the same for the cache: it prints the average `DatabaseMemoryUsagePercentage` of
an ElastiCache (Valkey/Redis) node. `CACHE_CLUSTER` must be the **node** id (`<replication-group>-001`), not the
replication group name. Watch this one on a large run: every control that is re-run adds entries to the cache, and
a sweep of hundreds of thousands of controls can take a cache that normally sits low to its memory limit.

Cache memory is a **slow** signal. It rises while controls run and falls only as cache entries expire, which takes
hours, not minutes. So when it reaches its high threshold the run will usually cut down to a pause and stay paused
until the cache has drained below the low threshold; that is the script protecting the cache, not a hang
(`[GOV]` lines keep showing the reading). With the default thresholds of 80 / 60 that means waiting for the cache to
fall from 80 to below 60. To spend less time paused, raise `--cache-memory-low` (or `load_low_2` while it runs)
closer to the high threshold, and use fewer workers so the cache fills more slowly.

A typical CMDB run with both signals (no quote characters, so it survives copy and paste; the `\ ` keeps the filter
one argument):

```shell
export AWS_REGION=<region>
NODE_NO_WARNINGS=1 nohup ./run-controls-fast.sh --dry-run false --insecure --state-dir ./state-cmdb \
  --filter controlCategoryId:tmod:@turbot/turbot#/control/categories/cmdb\ controlCategoryLevel:self\ state:active\ createTimestamp:\<=T-6h \
  --providers aws,gcp,azure,turbot --batch-size 30 --sleep-time 10 \
  --db-instance <db-instance-id> --cache-cluster <cache-node-id> \
  > run-controls-cmdb.log 2>&1 < /dev/null &
```

`--db-instance` and `--cache-cluster` are short for the two load scripts with thresholds of 80 / 60. The long form,
for other thresholds per signal or another command, is
`--load-cmd ./load-rds-cpu.sh --load-high <percent> --load-low <percent>` with `DB_INSTANCE` exported (and the same
with `./load-elasticache-memory.sh` and `CACHE_CLUSTER`); run a load script once on its own first, it must print one
number.

### Replacing a run of `run-controls.sh` without repeating work

1. Look at the old log: `grep -m3 'assigned to re-run' <old.log>` (IDs may be quoted; the seeding handles both).
2. Stop the old run (its own PID only).
3. `./run-controls-fast.sh --state-dir ./state-x --seed-ledger-from-log <old.log>` and check the sample IDs it prints.
4. Start the new run with the same `--filter` and the same `--state-dir`.

Controls that were in flight when the old run stopped may run once more. Skipping controls already done means the
script still pages through them: raise `--fetch-size` (after checking in the console that the server returns that
many items per page) to make that quicker.

When a pass reports `0` new controls submitted, every control matching the filter has been run.

First time on a workspace: try `--max-controls 50` with a fresh `--state-dir`.

### Monitoring a run

- **Live:** `tail -f <log> | grep -E 'GOV|STATUS|WARN|ERROR'`. `[STATUS]` shows ledger count, workers in flight, the
  current limit and the average rate; `[GOV]` shows each load reading and every worker change.
- **Time series:** `<state-dir>/metrics.csv` gets a row every `--metrics-interval` seconds (default 30) with
  `epoch,time_utc,pid,load,workers_target,workers_ceiling,workers_limit,in_flight,ledger,failed,rate_per_min`.
  A row with an empty `load` means the load command failed on that reading. With more than one load signal there
  is one more column per extra signal at the end (`load_2`, ...), and `[GOV]` lines show them as `load2=...`.
  To add a signal to a run that is already under way, stop it and start it again with the extra flags and the
  **same** `--state-dir`: the ledger is kept, so nothing is repeated. `metrics.csv` then has rows with and without
  the extra column (its header line is the old one), and `--report` reads both.
- **Summary:** `./run-controls-fast.sh --report <state-dir>` prints the measured window, controls done, average and
  peak rate, min/avg/max of every load reading, minutes spent at each worker count, and how many times the worker count
  went up, down and reversed direction.

**Is the script making the database go up and down?** Put the database's own metrics next to the run's timeline.
For the same window (first and last `time_utc` in `metrics.csv`):

```shell
aws cloudwatch get-metric-statistics --namespace AWS/RDS --metric-name CPUUtilization \
  --dimensions Name=DBInstanceIdentifier,Value=<db-instance-id> --statistics Average Maximum --period 60 \
  --start-time <first time_utc> --end-time <last time_utc> \
  --query 'sort_by(Datapoints,&Timestamp)[].[Timestamp,Average,Maximum]' --output text
```

Also look at `DBLoad` (Performance Insights) against the instance's vCPU count, `DatabaseConnections`, read/write
latency and `DiskQueueDepth`, and at the cache: `DatabaseMemoryUsagePercentage`, `Evictions` and
`EngineCPUUtilization` in `AWS/ElastiCache` for the cache node. What to look for:

- CPU rising a few minutes after `workers_limit` goes up, and falling after it goes down, means the workers are
  what moves the database. Lower `--workers`, or raise `--load-low` only if you accept running that hot.
- Many worker changes per hour, or many direction reversals in `--report`, means the governor is hunting: widen the
  gap between `--load-low` and `--load-high`, or raise `--hold`.
- A flat worker count while CPU sits between the two thresholds is the settled state.
- A falling rate while CPU stays high means the database is the limit, not the script.
- Bursts at the `--sleep-time` rhythm are too short to see in 1-minute metrics. If the database reacts to them,
  smaller `--batch-size` with more workers spreads the same work more evenly.

### Tests

`./tests/run-tests.sh` runs the script against a stub `turbot` CLI and a stub `aws` CLI (`tests/stub/`), so it needs
no workspace or AWS access (it needs bash, python3, jq, awk and pgrep; it takes a few minutes). It covers: every control
submitted exactly once, a second pass doing nothing, `--max-controls`, ledger seeding, failed controls and
`--terminate-running`, controls that no longer exist inside a batch, changing workers live, the load governor (ramp,
cut, pause, resume, bad readings), two load signals (either one cuts, both must be low to add, an unreadable one,
thresholds changed live, the extra metrics column), the built-in `--db-instance` / `--cache-cluster` signals (default
and custom thresholds, scaling up to 8 workers, a wrong id stopping before anything runs), providers (spread over the providers, a finished provider handing its workers
over, coverage gaps, stop and resume, `kill -9`, a failing stream, the governor), SIGTERM and resume, `kill -9`
leaving nothing running, a dead ID stream, the copy/paste guard and the metrics report. The stub imitates what the
real server was observed to do with a batch that hits a missing or already-running control.
It does **not** cover the real Turbot API, CloudWatch, or real database and cache load: run a `--max-controls` smoke test on a
real workspace before a large run.
