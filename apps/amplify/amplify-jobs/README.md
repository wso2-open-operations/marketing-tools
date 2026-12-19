# amplify-jobs

The Amplify worker (Ballerina). It does the background work: announcements, LinkedIn reposts, scoring and upkeep.

## What it is and how it is triggered

amplify-jobs has no timer of its own (ADR-003). Two callers start its work:

- The scheduler (the pinned `akorn/scheduler` image, ADR-026) calls `POST /runs`, `POST /maintenance/partitions`, `POST /engagement/sync`, `POST /coins/verify`, `POST /coins/convert` and `POST /reach/refresh` on the schedules in `config_app_setting`. amplify-api registers those jobs (`amplify-api/scheduler_sync.bal`).
- amplify-api calls it right away for "Save & Share Now".

It is reachable inside the Amplify project only and is never published (`workload.yaml`: `visibility: project`, port 9091).

Every route except `GET /health` and `GET /ready` needs the header `X-Amplify-Internal-Key` (ADR-039). There are two keys, each a secret of at least 32 characters, with different values:

| Key | Setting | What it opens |
| --- | --- | --- |
| Internal key | `internalApiKey` | Every route. Used by amplify-api |
| Scheduler key | `schedulerApiKey` | Only `POST /runs`, `POST /maintenance/partitions`, `POST /engagement/sync`, `POST /coins/verify`, `POST /coins/convert` and `POST /reach/refresh`. Any other route answers 403 |

A missing or wrong key answers 401. The worker refuses to start without both keys, or when they are equal (`checkKeys` in `auth.bal`). Keys are compared in constant time.

## Routes

Defined in `service.bal`; the contract is `openapi.yaml`.

| Route | What it does |
| --- | --- |
| `GET /health` | Liveness. Up when the process is |
| `GET /ready` | Readiness. Reports the database, each breaker, the outbox backlog and the token partition runway. Answers 200 unless the database is not configured (`dbHost` empty), because Choreo stops routing on any non-2xx |
| `POST /runs` | The Run. Synchronous. Returns the run log. `202 SKIPPED` while another run holds the lock, `503` when the database is not reachable. Optional `X-Correlation-ID` header |
| `POST /maintenance/partitions` | Daily upkeep (see Maintenance). `202 SKIPPED` when another pass is running |
| `POST /engagement/sync` | Community Management engagement sync (`engagement.bal`): off unless `engagement.sync_enabled`; reactions, comments and native reshares on the page's open posts become engagements with `EngagementRecorded`, within `engagement.daily_call_budget`. One `EngagementSyncRun` audit row with the counts per sync that read LinkedIn. `202 SKIPPED` when another sync is running. Refreshing the page token needs `linkedinPageClientSecret` |
| `POST /engagement/recheck` | Deletion check (`deletion_check.bal`, rules in `amplify_domain.scoring.checkForDeletions`, ADR-053): off when `engagement.recheck_enabled` is false. Every few minutes (`engagement.recheck_schedule`, default `@every 15m`) the newest HELD engagement rows of the last `engagement.recheck_window_days` days, not checked within `engagement.recheck_interval_minutes`, at most `engagement.recheck_max_per_run`, are read on LinkedIn again like the pre-coin verification: gone -> reversed "No longer on LinkedIn", still there -> VERIFIED, can't be checked -> left as it was (never action required). Stops at `engagement.recheck_daily_call_budget` calls per API per UTC day. Takes the Coins lock on its own connection (`202 SKIPPED COINS_IN_PROGRESS`) and skips a conversion day's 00:50-03:00 UTC window (`COINS_WINDOW`) |
| `POST /reach/refresh` | Post reach refresh (`reach.bal`, rules in `amplify_domain.sharing.refreshReach`, #1781): off unless `reach.enabled`. For each in-app share and own post of the last `reach.window_days` days by an employee with a Reach connection, reads the post's impressions, members reached, reactions, comments and reshares (`GET /rest/memberCreatorPostAnalytics`, `TOTAL`; totals only, #2673) with that employee's own token, refreshed near expiry, and keeps the latest value per post per UTC day in `sharing_engagement_metric`. Five calls per post against `engagement.daily_call_budget`, shared with the engagement sync; at most `reachMaxPostsPerRun` (500) posts. A refused token skips the employee, a refused post skips the post, a rate limit or outage stops the run. `202 SKIPPED` when another refresh is running |
| `POST /coins/convert` | Automatic Coins conversion (`coins.bal`, rules in `amplify_domain.scoring`, ADR-048, monthly rule V043): off unless `coin.wallets_enabled` (`202 SKIPPED WALLETS_OFF`); before `coin.conversion_day` `202 SKIPPED NOT_DUE`. Reconciles open issues of earlier runs first; decides the one-time catch-up (cutover window, and later while earlier points wait), then every earlier month still holding unpaid rows (oldest first: a month a stopped run never decided, points kept for someone who qualified), then the month just ended; converts in full every employee whose bucket reached `coin.month_threshold_points` (no carry) within `coin.max_coins_per_person` / `coin.max_coins_per_run` (the catch-up and its cutover month share both); marks expired (`EXP-YYYY-MM`) only the rows of people below the target once a run decided their month (qualified points are kept until paid); stops before sending anything when the master wallet can't cover the run, then per employee: issue PENDING + rows tagged (one transaction), transfer, rows PAID + issue SENT (one transaction). A refusal is FAILED (rows back to HELD), no clear answer is UNKNOWN (the run stops; the next run reconciles). Employees without a captured wallet are `SKIPPED_NO_WALLET`. Re-running a period sends nothing for its SENT issues. One `CoinRunCompleted` audit row per run (status, period, counts). `202 SKIPPED` when another conversion is running |
| `POST /maintenance/leavers` | Runs only the leaver sweep (the daily upkeep includes it) |
| `POST /maintenance/rebuild-recognition` | Rebuilds every leaderboard and standing table from the ledger and returns the new standing version. The ledger is the source of truth, so this is always safe |

## The Run

`run.bal` does one pass of the outbox:

1. Takes a lock (an in-process flag plus a session advisory lock, so one run at a time across replicas).
2. Releases rows left locked by a dead run, reads the settings (the kill switches, and the admin's posting limits `sharing.max_posts_per_day` / `max_posts_per_hour` / `spread_minutes` / `publish_gap_minutes`, S019, folded into the run config by `postingConfig` inside the configurables' ceilings), and counts connections that are expiring or need a reconnect.
3. Claims rows in batches with `FOR UPDATE SKIP LOCKED`, hands each to the handler for its event, and settles it.
4. Returns the run log (`RunReport` in `run.bal`).

Handlers live in `handlers.bal`, one per event:

| Outbox event | What it does |
| --- | --- |
| `CampaignRegistered` | Announces the campaign once through Novera (`POST /internal/notifications`, `novera.bal`), the only announce channel (ADR-047). The card is a post summary with an Amplify button that opens the One WSO2 Celebrate page at that post's share dialog. The button URL is `noveraButtonUrl` with `{campaignId}` filled in. Waits if the post is not open yet, skips closed or archived ones, defers if `announcements.enabled` is off, Novera is not configured, or `noveraButtonUrl` is empty. Saves `attempted_at` before the call, so a card is never sent twice automatically (table below) |
| `RepostRequested` | First re-checks the share request against its campaign: the campaign exists, belongs to `wso2OrganizationUrn` and isn't archived, the share targets the campaign's own post, it was requested inside the campaign window, and its commentary fits its kind. A mismatch fails the share (`PROVIDER_REJECTED`, `SHARE_CHECK_FAILED`) with a warning log and no LinkedIn call. The check uses the campaign as it is now: a share asked for earlier fails when the PO has since archived the campaign or moved its window past the request (the PO's later change wins). An unset or malformed `wso2OrganizationUrn` defers every share instead of failing it. The check limits what can be posted to the campaign's own post; the commentary text itself is not verified, so a database writer could still queue a share of that post with text of their choosing (residual risk, watched by the posting-rate alert, #310). It then opens the employee's encrypted token in memory, calls `POST /rest/posts` as the employee with the trimmed commentary, and records the published share and its engagement in one transaction. Clears the commentary once published. The `PUBLISH_IN_FLIGHT` marker (`constants.bal`) stops a rerun from posting again when LinkedIn answered but the record write failed. A lost answer (timeout, dropped connection, 502, 504) is retried by the outbox (ADR-025): if LinkedIn had taken the post, the retry posts a second time. A 401 revokes the connection (`NEEDS_RECONNECT`). A 429, 5xx or timeout retries. A 403 or other 4xx fails the share. A token on an old key is re-sealed on use, best effort |
| `EngagementRecorded` | Looks up the point rule in force, appends one row to the points ledger (once per action per post per person) and updates the recognition tables in the same transaction |
| `ActivityRemoved` | A PO removed an engagement as invalid activity (ADR-010 amendment 2026-11-26): flags the engagement invalid in C1 (`invalidated_at`, `invalid_reason`). amplify-api usually did it already, so the row is a no-op; an unknown engagement fails the row |
| `ExternalShareApproved`, `ExternalShareAmplified` | Nothing to do. amplify-api wrote the award when the PO decided (ADR-024). The row is marked done |
| Every other event | No phase 1 subscriber. The row is marked done |

Each handler returns one of four outcomes (`outcome.bal`):

| Outcome | Meaning | What the Run does |
| --- | --- | --- |
| `DONE` | Handled, or nothing to do | Marks the row done |
| `RETRY` | Transient failure (429, 5xx, timeout, open breaker, handler error) | Backs off and tries again. After `maxAttempts` the row fails |
| `DEFER` | Not now: a kill switch is off, a ceiling is reached, a dependency is not configured, the campaign is not open yet | Due again later. The attempt is not counted |
| `FAIL` | Permanent failure | Marks the row `FAILED` |

There is no HTTP-level retry on LinkedIn posts or Novera notifications, because a retry after a lost response could post twice. The outbox retries instead (ADR-025). Kill switches live in `config_app_setting`: `sharing.enabled` and `announcements.enabled`. Turning one off defers its rows. Nothing is lost.

### Novera announcements: at most one card

Novera does not dedupe on `Idempotency-Key`, so Amplify does (ADR-047). The handler saves `attempted_at` on the announcement before it calls Novera. The header `Idempotency-Key: amplify:<campaignId>` is still sent.

| Situation | Handler result | Announcement |
| --- | --- | --- |
| Novera answers 202 or 200 | `DONE` | `SENT` |
| Definitely not delivered: token endpoint or client build unreachable before any request, Novera connection refused or host unresolved, Novera breaker open, 401, 403, 429, 503 | `RETRY` (attempt counted) | Stays `QUEUED`, `attempted_at` cleared. `FAILED` after `maxAttempts` |
| Rejected: any other 4xx | `FAIL` | `FAILED` |
| Ambiguous: no response after the request was sent (timeout, connection reset), 500, 502, 504 or any 5xx except 503 | `FAIL`, no automatic retry | `FAILED`, `last_error` starts "Delivery unknown:" |
| Row is `QUEUED` with `attempted_at` already set when the handler starts (a crash, or the `SENT` save failed after Novera accepted) | `FAIL`, nothing sent | `FAILED`, "Delivery unknown: an earlier attempt may have reached Novera; check Novera before retrying" |
| `noveraButtonUrl` is empty | `DEFER` | Unchanged. Note "Novera button URL is not configured" |
| The attempt marker can't be saved | `RETRY`, nothing sent | Unchanged |
| Announcement already `FAILED` and the outbox row is past attempt 1 (its failure was saved but the row was not finished) | `FAIL`, nothing sent | Stays `FAILED`, waits for an admin retry |

Only an admin sends again: `POST /admin/announcements/{id}/retry` resets the outbox row, and the next run clears `failed_at` and `attempted_at` (`retryAnnouncement`) and sends once. Automatically, an uncertain delivery is never sent again: a card may be missed, not duplicated. An admin retry is not deduplicated by Novera, so for a "Delivery unknown" row check in Novera (or with a recipient) that the card did not arrive before retrying; otherwise the retry can send a second card. Runbook: `docs/runbooks/operations.md` ("An announcement shows Delivery unknown").

Files: `run.bal`, `handlers.bal`, `outcome.bal`, `ports.bal`, `novera.bal`, `outbound.bal`.

## Maintenance

`POST /maintenance/partitions` (`runMaintenance` in `service.bal`) does, in order:

- Creates token and audit partitions ahead, drops expired token days and audit months (each one audited), purges finished outbox rows and expired OAuth states (`store:runPartitionMaintenance`, which calls the V009 functions).
- Purges expired `Idempotency-Key` records.
- Re-seals token rows written under an older key with the active one (`token_rotation` in the report, never fatal).
- Runs the leaver sweep (`leaver_sweep` in the report).
- Housekeeping (`housekeeping.bal`, V029, never fatal): prunes `sharing_native_intent`, `sharing_api_usage` and the post rows of `sharing_sync_cursor` past their `housekeeping.*` ages (S017), at most `housekeeping.batch_rows` rows per statement and 20 statements per table (`PARTIAL` when rows are left), and writes one `HousekeepingRun` audit row with the counts (`housekeeping` in the report). Retention per table: `architecture/solution/Phase 1/phase1-data-model.md`, "Growth, retention and housekeeping".

One pass at a time across replicas. At start-up the worker also creates the next 14 days of token partitions in the background (`partitions.bal`).

## The leaver sweep

ADR-040 and ADR-045. `leavers.bal` compares the employees Amplify holds with the HR Entity GraphQL directory and erases the people who are gone, through the audited erase function (V018). It reads the work email only. It never fails: every problem becomes a `skipped` reason or a count in the report.

Modes (`leaverSweepMode`): `OFF` (default, does nothing), `DRY_RUN` (reports who would be erased), `ERASE`. Guards that skip the sweep and erase nobody:

- The directory is unreachable, or lists fewer than `leaverMinDirectorySize` people.
- More than `leaverMaxPerRun` leavers, or more than `leaverMaxPercent` percent of the known employees.

A person must also be away from Amplify for `leaverGraceDays` days. Start-up fails when the mode is not `OFF` and `hrEntityBaseUrl` is empty.

In `ERASE` mode each leaver's LinkedIn token is **revoked at LinkedIn before the erase** (security review), because the erase only deletes our copy and the token would otherwise stay valid there until it expires. It needs `linkedinClientSecret` (the same secret as amplify-api). An already invalid token counts as revoked. Without the secret, or when the stored token doesn't open, the sweep erases without revoking and logs a warning (`revokeSkipped`). When LinkedIn can't confirm the revoke, the person is kept for the next daily sweep (`revokeDeferred`); the grace period already allows that.

## Settings

All are `configurable`. In Choreo they arrive as `BAL_CONFIG_VAR_*` (see `workload.yaml`). Secrets are marked.

| Group | Settings | File |
| --- | --- | --- |
| Listener | `port` (9091) | `service.bal` |
| Keys | `internalApiKey` (secret), `schedulerApiKey` (secret), both required | `auth.bal` |
| Database | `dbHost` (empty gives 503), `dbPort`, `dbName`, `dbUser`, `dbPassword` (secret), `dbSchema` (default the user name), `dbSslMode` (default `VERIFY_FULL`), `dbSslRootCert`, `dbConnectTimeoutSeconds`, `dbPoolAcquireTimeoutSeconds`, `dbBreakerFailureThreshold`, `dbBreakerWindowSeconds`, `dbBreakerResetSeconds`, `dbMaintenanceSocketTimeoutSeconds`, `leaderboardTopN` | `database.bal` |
| Run tuning | `runBatchSize` (25), `runMaxRows` (200), `runMaxSeconds` (240), `runLockLeaseSeconds` (300), `maxAttempts` (8), `backoffBaseSeconds` (30), `backoffMaxSeconds` (3600), `deferSeconds` (900) | `config.bal` |
| LinkedIn | `linkedinApiBaseUrl`, `linkedinAuthBaseUrl`, `linkedinClientId` (empty defers sharing), `linkedinApiVersion`, `linkedinTimeoutSeconds`, `linkedinApiResilience`, `linkedinMaxPostsPerRun` (50), `linkedinMaxPostsPerDay` (450), `linkedinMaxPostsPerHour` (60), `sharePublishGapMinutes` (10), `shareSpreadMinutes` (120), `wso2OrganizationUrn` (the company page a campaign must belong to; same value as amplify-api); the `sharing.*` admin settings tighten the caps and set the gap and spread per run | `config.bal` |
| Card | `noveraButtonUrl` (env `NOVERABUTTONURL`): URL template for the card button, must contain `{campaignId}`, https only (http only with `noveraAllowInsecureHttp` on the local stack), no default; empty defers announcements. Plus the card icon and default image URLs (names in `config.bal`) | `config.bal` |
| Novera | `amplifyOnNovera`, `noveraNotifyUrl`, `noveraTokenUrl`, `noveraClientId`, `noveraClientSecret` (secret), `noveraScopes`, `noveraTimeoutSeconds`, `noveraAllowInsecureHttp` | `config.bal` |
| WSO2 Coins | `coinsBaseUrl` (empty = not configured), `coinsTokenUrl`, `coinsClientId`, `coinsClientSecret` (secret), `coinsScopes`, `coinsTimeoutSeconds`, `coinsResilience`, `coinsMaxSeconds` (540; below the scheduler's 600 s deadline), `coinsReconcileAfterSeconds` (600) | `coins.bal` |
| Token keys | `tokenKeys` (secret), `tokenCurrentKeyId` | `config.bal` |
| Alerts | `outboxAlertSeconds`, `outboxBacklogCacheSeconds`, `outboxAlertLogIntervalSeconds`, `tokenPartitionAlertDays` | `backlog.bal`, `partitions.bal` |
| Leaver sweep | `leaverSweepMode`, `leaverGraceDays`, `leaverMinDirectorySize`, `leaverMaxPerRun`, `leaverMaxPercent`, `linkedinClientSecret` (secret; lets the sweep revoke tokens, `config.bal`) | `leavers.bal` |
| Alerts | `outboxAlertSeconds`, `outboxBacklogCacheSeconds`, `outboxAlertLogIntervalSeconds`, `tokenPartitionAlertDays`, `linkedinPostsAlertPerHour` (150; 0 = off) | `backlog.bal`, `partitions.bal`, `run.bal` |
| Leaver sweep | `leaverSweepMode`, `leaverGraceDays`, `leaverMinDirectorySize`, `leaverMaxPerRun`, `leaverMaxPercent` | `leavers.bal` |
| HR Entity directory | `hrEntityBaseUrl`, `hrEntityTimeoutSeconds`, `hrEntityTokenUrl`, `hrEntityClientId`, `hrEntityClientSecret` (secret), `hrEntityPageSize` (1000), `hrEntityRetryCount` / `hrEntityRetryInterval` / `hrEntityRetryBackOffFactor` / `hrEntityRetryMaxWaitInterval` (3 / 3.0 / 2.0 / 20.0), `hrEntityStatuses` (`Active`, `Marked leaver`) | `leavers.bal` |

Start-up checks: `noveraButtonUrl`, when set, must be a valid https URL that contains `{campaignId}` (http only with `noveraAllowInsecureHttp`). `validateRunConfig` in `ready.bal`: `runLockLeaseSeconds` must exceed `runMaxSeconds` plus the longest external call. Otherwise the next run could release a row that is still being handled, and a LinkedIn post could go out twice.

Run defaults: backoff doubles from 30 s up to 3600 s with equal jitter (half fixed, half random). Rows still unhandled when `runMaxSeconds` runs out go back untouched.

The HR Entity client has a timeout and an optional OAuth2 client-credentials token (an empty `hrEntityTokenUrl` sends no auth header, for local stubs). It retries on a connection error or a 500, 502, 503 or 504 (`hrEntityRetryCount` 3, `hrEntityRetryInterval` 3.0 s, `hrEntityRetryBackOffFactor` 2.0, `hrEntityRetryMaxWaitInterval` 20 s, the same as the other apps that read the HR Entity). It has no breaker. A read ends on an empty page, with at most 100 pages.

## Safety rules

- A handler re-reads its aggregate before any external call, so `POST /runs` is safe to call at any time and from several places at once.
- Tokens, commentary and the Novera client secret are never logged or audited. Directory errors never carry the response body, because it names people.
- Database access goes through a breaker (opens at 3 transient failures in 60 s, tries again after 30 s). LinkedIn and Novera each have their own breaker and pool. Their trouble defers or retries rows; only the database makes the service unready.
- The correlation id travels with each row from the request that created it, through the handler, into audit and outbox writes and outbound calls.

## Files

| File | What |
| --- | --- |
| `service.bal` | The HTTP routes and the maintenance steps |
| `auth.bal` | The two keys and the interceptor |
| `run.bal` | The Run: lock, stale release, sweep, claim batches, settle, run log |
| `handlers.bal` | One handler per event, plus the LinkedIn failure rules |
| `outcome.bal` | The four outcomes and the backoff |
| `ports.bal` | Ports (`RunStore`, `Store`, `RunLock`) and their Postgres implementations |
| `novera.bal` | `NoveraPort` and the client for Novera's notifications endpoint |
| `housekeeping.bal` | The maintenance pass's housekeeping step: `housekeeping.*` settings, batched prunes through `amplify_domain.sharing` (V029), the `HousekeepingRun` audit row |
| `reach.bal` | `POST /reach/refresh` wiring: the `reach.*` settings, `ReachTokenReader` (each employee's Reach token, opened once per run, refreshed and re-sealed near expiry), `PgReachJobStore` over its own single-connection client (`reachDb`) and lock (`REACH_LOCK_KEY` in `ports.bal`) |
| `coins.bal` | `POST /coins/convert` wiring: the Coins client (`amplify_common.coins`), the `coin.*` settings, `PgCoinConversionStore` over its own single-connection client (`coinsDb`) and lock (`COINS_LOCK_KEY` in `ports.bal`) |
| `verify.bal` | `POST /coins/verify` wiring (V027, ADR-048 amendment): `LinkedInChecker` (the `scoring:EngagementChecker`: which token and which LinkedIn read per engagement, the page-token fallback, budgets, what a failure means), `PgVerifyStore` composed from sharing, connection and scoring over its own single-connection client (`coinsVerifyDb`), under the Coins lock (`COINS_LOCK_KEY`) so it never runs beside a conversion |
| `outbound.bal`, `config.bal` | LinkedIn adapter, Novera client set-up, token cipher, run tuning |
| `leavers.bal` | The leaver sweep and its HR Entity reader |
| `partitions.bal` | Start-up partitions and the token partition runway |
| `backlog.bal` | Outbox backlog report and alert |
| `ready.bal` | The readiness report and the run-config check |
| `database.bal` | Lazy database client with its breaker, the single-connection lock client, the maintenance client |
| `types.bal`, `constants.bal` | Report types and shared constants |
| `openapi.yaml`, `workload.yaml`, `Dockerfile` | Contract and deploy descriptors |
| `img/WSO2-Amplify-Poster-Default.png` | Source asset for the default card image. Host it on a WSO2 CDN and set the default image URL in `config.bal` |
| `tests/` | See below |

## Build and test

Publish `amplify_common`, then `amplify_domain`, to the local Ballerina repository first. Then, from this folder:

```sh
bal build
bal test
AMPLIFY_IT=true bal test --groups integration   # needs a migrated PostgreSQL and mock_linkedin
```

`tests/Config.toml` holds test-only keys. Unit tests use in-memory fakes (`tests/fakes.bal`) and cover the Run (`run_test.bal`, `round2_test.bal`), handlers, readiness, backlog, partitions, leavers, the service routes and keys, the Novera client, and a database outage (`db_down_test.bal`). `tests/integration_test.bal` is the group `integration`, off unless `AMPLIFY_IT=true`. Integration setup: `docs/migrations/README.md`.

## What it does not do

- It runs no timer. Nothing happens unless a caller asks.
- It does not retry LinkedIn posts or Novera notifications over HTTP.
- It does not serve end users. amplify-api and the scheduler are its only callers.
- It does not score PO decisions. amplify-api does that (ADR-024).
