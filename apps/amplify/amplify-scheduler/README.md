# amplify-scheduler

The pinned `akorn/scheduler` image (v1.7.8, github.com/akornatskyy/scheduler, MIT) that triggers Amplify's background work (ADR-026). It has no code of its own: this folder holds the Dockerfile, the deploy descriptors and one SQL file. See [CLAUDE.md](CLAUDE.md) for the rules.

## What it is and how it is triggered

The image runs as UID 10014 and listens on port 8080 (`Dockerfile`, `workload.yaml`, `.choreo/component.yaml`). It keeps its jobs and their history in its own Postgres database, reached through the `DSN` secret, and creates its own tables. It replaces amplify-cron and the Choreo Scheduled Task.

It starts no work on its own. amplify-api owns the jobs (`amplify-api/scheduler_sync.bal`) and pushes them into the scheduler collection `amplify`:

- at start-up,
- after an admin saves a schedule setting,
- on `POST /admin/scheduler/sync` in amplify-api.

The schedules come from `config_app_setting` (seeded by `amplify-database/seed/S004__scheduler_settings.sql`). A manual edit in the scheduler UI is overwritten by the next sync, so change the setting instead.

## Jobs

| Job id | Name | Schedule (default) | Calls | Retry | Deadline |
| --- | --- | --- | --- | --- | --- |
| `amplify-run` | Amplify Run | `@every 5m` (`run.schedule`, minimum 60 s; `run.enabled` switches it off) | `amplify-jobs POST /runs` | 1 retry, 30 s apart | 300 s (`runDeadlineSeconds`) |
| `amplify-maintenance-partitions` | Amplify partition maintenance | `0 2 * * *`, daily 02:00 UTC (`maintenance.schedule`) | `amplify-jobs POST /maintenance/partitions` | 2 retries, 60 s apart | 180 s (`maintenanceDeadlineSeconds`) |
| `amplify-engagement-sync` | Amplify engagement sync | `0 */2 * * *` (`engagement.schedule`; fires only while `engagement.sync_enabled`) | `amplify-jobs POST /engagement/sync` | none | 240 s (`engagementDeadlineSeconds`) |
| `amplify-reach-refresh` | Amplify reach refresh | `30 3 * * *`, daily 03:30 UTC (`reach.schedule`, at most hourly; fires only while `reach.enabled`) | `amplify-jobs POST /reach/refresh` | none | 240 s (`reachDeadlineSeconds`) |
| `amplify-coins-convert` | Amplify Coins conversion | `0 2 5-28 * *`, every day from `coin.conversion_day` (default the 5th) to the 28th, 02:00 UTC: the first run decides the month just ended, the rest finish it (fires only while `coin.wallets_enabled`) | `amplify-jobs POST /coins/convert` | 1 retry, 900 s apart | 600 s (`coinsDeadlineSeconds`) |
| `amplify-coins-verify` | Amplify pre-coin verification | `0 1 5-28 * *`: an hour before each conversion run, from `coin.conversion_day` (default 5) to the 28th (fires only while `coin.wallets_enabled`) | `amplify-jobs POST /coins/verify` | 1 retry, 600 s apart | 1800 s for the attempt, the interval and the retry together (`coinsVerifyDeadlineSeconds`) |

| `amplify-deletion-check` | Amplify deletion check | `@every 15m` (`engagement.recheck_schedule`, at least 60 s; fires only while `engagement.recheck_enabled`, on by default) | `amplify-jobs POST /engagement/recheck` | none | 180 s (`deletionCheckDeadlineSeconds`) |

Every job sends the scheduler key in `X-Amplify-Internal-Key`. That key opens only these routes on amplify-jobs (ADR-039).

### amplify-reach-refresh

The post reach refresh (#1781). It reads the impressions and members reached of the last `reach.window_days` days' in-app shares by employees who connected Reach, with each employee's own token, within the daily Community Management budget it shares with the engagement sync. A post already read that day is skipped, so a repeat call costs nothing; a failure is picked up the next day. Changing `reach.schedule` or `reach.enabled` pushes the job again.

### amplify-coins-convert

The automatic Coins conversion (ADR-048, monthly rule since 2026-12-18). Once a month, for the month just ended, it turns the points of every employee whose month reached `coin.month_threshold_points` into Coins at the rate (all of them, nothing carried) and sends them from Amplify's master wallet to the wallet each employee captured, through the WSO2 Coins transaction service. A re-run of the same period sends nothing for employees already paid in it, and a transfer whose outcome was unknown is reconciled against the Coins service before anything is sent again, so the one retry after a 5xx is safe. `202 SKIPPED` (`WALLETS_OFF`, `NOT_DUE`, `COINS_NOT_CONFIGURED`, `CONVERSION_IN_PROGRESS`) counts as success. Changing `coin.conversion_day` or `coin.wallets_enabled` pushes the job again.

### amplify-coins-verify

The pre-coin verification (ADR-048 amendment, V027). An hour before the conversion it checks on LinkedIn that the activity behind every HELD engagement row the conversion could take still exists: still there marks it verified (the conversion takes a row only while `coin.verify_max_age_hours` allows), gone reverses it ("No longer on LinkedIn"), can't be checked sets it action required for the PO team. A re-run checks only what is still due. `202 SKIPPED` (`WALLETS_OFF`, `NOT_CONFIGURED`, `COINS_IN_PROGRESS`) counts as success. It follows `coin.conversion_day` and `coin.wallets_enabled` like the conversion.

### amplify-deletion-check

The deletion check (ADR-053). Every few minutes it reads the newest HELD engagement rows of the last `engagement.recheck_window_days` days on LinkedIn again, so points for a post deleted soon after it earned them are reversed ("No longer on LinkedIn") within minutes rather than at the next Coins run. A row is read at most every `engagement.recheck_interval_minutes`, at most `engagement.recheck_max_per_run` rows per run, within `engagement.recheck_daily_call_budget` calls per API per UTC day. A row that can't be checked is left for the pre-coin verification. `202 SKIPPED` (`RECHECK_OFF`, `COINS_IN_PROGRESS`, `COINS_WINDOW`, `NOT_CONFIGURED`) counts as success. Changing `engagement.recheck_schedule` or `engagement.recheck_enabled` pushes the job again.

### amplify-run

The main worker pass. Each call does one synchronous Run: it releases stale locks, claims a batch of outbox events (`FOR UPDATE SKIP LOCKED`) and settles each one as done, retry, defer or failed. It returns the run log. The events handled:

- `CampaignRegistered` announces the campaign through Novera (ADR-047).
- `RepostRequested` makes the LinkedIn repost.
- `EngagementRecorded` awards points.

Only one Run holds the lock at a time. A call made while one is going returns `202 SKIPPED`, which the scheduler counts as success. The deadline must stay above amplify-jobs `runMaxSeconds` (240), or the scheduler cancels a healthy run. Set `run.enabled` to `false` to stop sharing, announcements and scoring.

### amplify-maintenance-partitions

The nightly housekeeping call. It:

- keeps the daily token partitions and the audit partitions rolling forward, and drops expired ones,
- purges finished outbox rows, expired OAuth states and expired `Idempotency-Key` records,
- re-seals tokens written under an older key,
- runs the leaver sweep (mode `OFF` by default, ADR-040).

The response carries a report, including `token_rotation` and `leaver_sweep`. A missed night is safe: the next call picks up what is left. Details: `amplify-jobs/README.md`.

## Settings

| Setting | Where | What |
| --- | --- | --- |
| `DSN` | Scheduler container (secret) | Postgres connection string for the scheduler's own database and user. Never Amplify's database |
| `run.schedule`, `run.enabled`, `maintenance.schedule` | `config_app_setting` | Schedules and the run switch, read by amplify-api |
| `schedulerUrl`, `schedulerJobsUrl`, `schedulerCollection`, `runDeadlineSeconds`, `maintenanceDeadlineSeconds` | amplify-api | How amplify-api reaches the scheduler and what it tells it |
| `AMPLIFY_SCHEDULER_API_KEY` | Compose (`local/.env`) | The scoped key the jobs carry. In Choreo it is `schedulerApiKey` on amplify-jobs and amplify-api |

## Files

| File | What |
| --- | --- |
| `Dockerfile` | The pinned image (tag and digest), UID 10014, port 8080 |
| `workload.yaml` | OpenChoreo descriptor: HTTP endpoint on 8080, project visibility, `DSN` secret |
| `.choreo/component.yaml` | Choreo descriptor for the same |
| `history-retention.sql` | A trigger on the scheduler's own database that trims `job_history` to 30 days after every insert |
| `.dockerignore` | Build context filter |
| `CLAUDE.md` | Rules for agents and maintainers |

## Run and test

- Local: `make up` from `apps/amplify` starts `scheduler`, `scheduler-db` and the `scheduler-retention` one-shot (`compose.yaml`). The scheduler has no host port: `docker compose exec amplify-api wget -qO- http://scheduler:8080/jobs`.
- Test: `scripts/it-scheduler.sh` runs the pinned image on a throwaway network and checks that amplify-api creates both jobs, that a schedule change updates a job, and that the scheduler fires `POST /runs`. `scripts/it-scheduler-history.sh` checks the retention trigger. `make test-all` runs both.
- Version bump: change tag and digest together in `Dockerfile`, `scripts/it-scheduler.sh` and `scripts/it-scheduler-history.sh`, run both tests, redeploy, then rerun `history-retention.sql` (operations runbook section 7).
- Choreo: run `history-retention.sql` once from the scheduler database console, after the scheduler's first start (it creates `job_history`).
- Research notes: `docs/research/2026-10-16-akornatskyy-scheduler.md`.

## What it does not do

- It has no API authentication. Anyone who can reach it can read and change jobs, so it is never published, never on a host port, and never behind the API proxy. Only amplify-api calls its API.
- It does not hold Amplify data. Never point it at Amplify's database or schema.
- It does not trim `job_history` by itself. `history-retention.sql` does.
- It does not own the schedules. amplify-api does.

## Sample history

The scheduler records each call in its own database, table `job_history`. These are the five newest `amplify-run` rows from the local stack on 2026-10-21 (times in UTC):

| Started | Job | Status | Secs | Retries | Message |
|---|---|---|---|---|---|
| 10-21 19:32:57 | amplify-run | completed | 0.87 | 0 | |
| 10-21 19:27:57 | amplify-run | completed | 2.80 | 0 | |
| 10-21 19:22:57 | amplify-run | completed | 0.27 | 0 | |
| 10-21 19:17:57 | amplify-run | completed | 0.22 | 0 | |
| 10-21 19:12:57 | amplify-run | completed | 0.15 | 0 | |

Look at it yourself (local Compose):

```sh
docker compose --env-file local/.env exec -T scheduler-db psql -U scheduler -d scheduler -c \
  "select h.started, h.job_id, s.name as status, h.finished - h.started as took, h.retry_count, h.message
     from job_history h join job_history_status s on s.id = h.status_id
    order by h.started desc limit 25"
```

`history-retention.sql` trims `job_history` to 30 days. Compose applies it with the `scheduler-retention` one-shot. Choreo needs it run once by hand (operations runbook §7).
