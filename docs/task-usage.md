# Task usage

New tasks record session identities at launch, and `bin/fm-task-usage.sh <id>` joins those identities to codeburn usage.
Ownership requires an exact stamp and directory containment; timestamps, parent chains, project slugs, and pooled-copy history do not decide ownership.
The immutable identity and launch-receipt format is owned by `bin/fm-task-session.mjs`.
Each activated launch retains its own receipt, including the original runtime store location, so relaunches and runtime switches keep earlier spend without sealing totals or replacing a boundary.
Registration happens in the launch shell after environment exports and activation, so a failed replacement staging does not create a receipt or mutate the previous launch's identity.
Tasks that began without a measured identity can still be relaunched, but their usage remains unavailable; no baseline or identity is inferred retrospectively.
Other supported worker runtimes can still launch, but their receipts report unsupported usage attribution until a stamping adapter exists.

Claude receives a generated UUID through `--session-id`.
Its main transcript carries that stamp, and transcripts structurally contained in its session's `subagents` directory carry the same parent stamp while joining to codeburn through their own transcript IDs.
Codex receives the launch stamp through `CODEX_INTERNAL_ORIGINATOR_OVERRIDE`, and the reader obtains it from local rollout `session_meta.payload.originator` before joining by session ID.
This INTERNAL variable is an unsupported, version-dependent surface that can change or disappear without notice; it is not a stable Codex contract.
Codex descendant inheritance is unproven: descendants lacking a matching stamp are excluded, and complete descendant cost coverage is not claimed.
A runtime that stops recording the stamp produces an unavailable reading rather than an inferred attribution.

The reader uses codeburn's precise session totals, which do not expose the Codex originator; the local rollout join is required.
The session-report shape, session-ID correspondence, and cost fields are version-dependent integrations.
Codeburn's call export rounds costs to currency precision and is unsuitable for this attribution path.
For sessions containing multiple models, task totals remain exact but amounts for the affected models are unknown rather than split speculatively.
The portable attribution tests use fixtures; the real-CLI creation guard is linked from `docs/verification/runtime-backends.md`.
The usage store covers the full history; dates do not filter ownership.
Unreadable stores, missing launch sessions, missing usage rows, and missing or changed previously snapshotted session files produce errors identifying their paths, never zero totals.
A live read is read-only; a snapshot preserves measured source paths and counters so later capture refuses lost sources and decreasing totals.
Session files removed before any measurement cannot be reconstructed; launch receipts still require a matching main session, but previously unobserved descendants cannot be proven complete.

The JSON contract is owned by `bin/fm-task-usage.mjs` and identified by `fm-task-usage.v3`.
It reports task identity, configured runtime and model, actual model totals, tokens, cost, calls, sessions, and duration, with `correlation.attribution` set to `session-stamp` and the measured session sources retained.
Model names and model totals are emitted from the same ordered collection, including across runtime switches.
`bin/fm-teardown.sh` synchronously saves `data/<id>/usage.json` before deleting volatile task metadata.
Snapshot capture then follows the append-and-enqueue lifecycle contract in [`effort-store.md`](effort-store.md), which also owns asynchronous reporting and retry behavior.
Legacy snapshots remain readable without being rewritten or backfilled.

Usage queries are best effort and bounded by `FM_TASK_USAGE_TIMEOUT` (default 60 seconds).
Reads query a host-wide Postgres usage store instead of running full-history codeburn scans, which cost tens of CPU-seconds on large session stores.
The store is reached through the `psql` CLI at `FM_USAGE_PG_DSN` (default `postgresql:///firstmate_usage`); [usage store setup](#usage-store-setup) owns its prerequisites and readiness checks.
An unreachable store makes usage unavailable before any codeburn query runs, never zero totals.
`bin/fm-codeburn-sessions.mjs` owns the ingest and its table layout: history through the day before yesterday (UTC) is queried from codeburn once and sealed, and each later ingest queries only the open window from yesterday onward.
A read sums a session's rows across those windows, so totals match one full-history query without repeating it.
Dropping the store's two tables forces a full re-ingest on the next read.
At most one ingest runs at a time host-wide, and concurrent reads wait for and reuse its result instead of starting their own.
Ingest exclusion requires Python 3's standard-library file locking on Linux and macOS; if unavailable, fresh usage is unavailable rather than ingested without exclusion.
A live read reuses an ingest started within `FM_CODEBURN_CACHE_TTL` seconds (default 60), while a snapshot always measures an ingest started after its request.
When a reused ingest lacks a row for an owned session whose file changed after that ingest started, the read waits once for an ingest started after its request.
No read accepts an ingest older than the task's saved snapshot, so reported totals never move backward.
A read that cannot obtain a qualifying ingest within its timeout fails rather than starting another ingest.
The first ingest queries all history and can exceed short limits on large stores, so final capture allows a longer bounded wait.
The fleet snapshot uses its shorter `FM_FLEET_USAGE_TIMEOUT` and may serve an existing reading marked `stale:true` when a fresh reading is unavailable.
Cleanup removes the volatile usage cache while preserving the durable snapshot.
The live demonstration of two sequential dispatched tasks sharing a reused local copy has not yet been observed, nor has an improved live capture rate; both require dispatches after deployment.

## Usage store setup

Usage reporting is optional, and ordinary development and fleet operation do not need it.
Without codeburn or a reachable store, usage reads report usage unavailable, while launches and supervision continue and cleanup only warns that it could not save a usage snapshot.
Bootstrap lists codeburn as an optional tool and never checks, creates, or migrates the store, so enabling usage adds no startup dependency.

Live usage needs three things on the host:

- `codeburn` on `PATH`, installed as bootstrap's optional-tool diagnostic suggests, or named by `FM_CODEBURN_BIN`.
- The `psql` client on `PATH`; firstmate never links a Postgres driver.
- A running Postgres server reachable at `FM_USAGE_PG_DSN` whose database already exists and lets the operator's role connect and create tables, which holds when that role owns the database.

The operator creates the database once, for example with `createdb firstmate_usage` against a local server, or exports `FM_USAGE_PG_DSN` naming an existing database in the environment firstmate runs in ([configuration.md](configuration.md#environment-variables) lists the variable).
The first usage read, such as `bin/fm-task-usage.sh <id> --json`, then creates the two tables and ingests all history, so expect it to be the slowest.

These read-only checks confirm readiness without changing the store:

```sh
command -v codeburn psql
psql -X -A -t -d "${FM_USAGE_PG_DSN:-postgresql:///firstmate_usage}" -c 'SELECT 1'   # prints 1 when the store accepts the role
psql -X -A -t -d "${FM_USAGE_PG_DSN:-postgresql:///firstmate_usage}" -c "SELECT to_regclass('codeburn_ingest') IS NOT NULL"   # t once an ingest has run
```

A connection error from the second command matches the `usage store unavailable (FM_USAGE_PG_DSN)` refusal a usage read prints.
The usage behavior tests need no configured store: [`tests/lib.sh`](../tests/lib.sh) starts a throwaway socket-only cluster when the `psql` client and Postgres server binaries are installed.
Without them, `tests/fm-task-usage.test.sh` and `tests/fm-codeburn-sessions.test.sh` print a `skip:` line, while the spend-join case in `tests/fm-spawn-dispatch-profile.test.sh` fails.

## Task taxonomy and grouped report

Task ids are classified by project, phase, and area through the optional private map `data/usage-taxonomy.json`, which stays in each home and never in tracked files.
Rules are tried in order and the first match wins; a rule may also name a milestone whose optional dollar estimate the map declares.
`bin/fm-task-taxonomy.mjs`'s header owns the exact map shape, the classification precedence, and the report's JSON contract.
A fresh ship or scout spawn records its classification in the task metadata, the usage snapshot carries it, and recovery keeps it unchanged, so later map edits never reshuffle earlier tasks.
An unclassified id or unusable map warns and still launches, and a home with no map sees nothing; the optional `config/task-taxonomy-strict` flag in [configuration.md](configuration.md#task-taxonomy-strict-mode-configtask-taxonomy-strict) turns those cases into refusals.
`bin/fm-usage-report.sh [--json] [<id-regex>]` groups recorded usage by project, phase, and area, compares each milestone's actual cost with its estimate, and lists unclassified tasks and live tasks with no usage recorded yet.
An unclassified task is fixed by adding a map rule, never by sorting it by hand.
