// Copyright (c) 2026, WSO2 LLC. (https://www.wso2.com).
//
// WSO2 LLC. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.
import amplify_common.resilience;
import amplify_common.types;
import amplify_domain.connection;
import amplify_domain.recognition;
import amplify_domain.scoring;
import amplify_domain.store;

import ballerina/http;
import ballerina/log;
import ballerina/time;
import ballerinax/postgresql;

# Port the worker listens on (Project visibility only, never published).
configurable int port = 9091;

listener http:Listener jobsListener = new (port);

# Returned when another partition maintenance pass holds the lock.
type MaintenanceSkipped record {|
    # `SKIPPED`
    string status = "SKIPPED";
    # `MAINTENANCE_IN_PROGRESS`
    string reason = "MAINTENANCE_IN_PROGRESS";
|};

function init() returns error? {
    check checkKeys(internalApiKey, schedulerApiKey);
    check validateSweepConfig(sweepConfig(), hrEntityBaseUrl.trim() != "", linkedinClientSecret.trim() != "");
    // The database may still be starting: create the next two weeks of token partitions in the background.
    _ = start ensurePartitionsAtStartup();
    check validateRunConfig(runConfig(), longestCallSeconds());
    check validateNoveraButtonUrl(noveraButtonUrl, noveraAllowInsecureHttp);
    log:printInfo(string `${COMPONENT} starting on port ${port}`);
    string? tls = store:tlsWarning(dbConfig());
    if tls is string {
        log:printWarn(tls);
    }
}

# Amplify worker. No internal timer: the scheduler (ADR-026) and "Save & Share Now" call it (ADR-003).
@display {
    label: "Amplify Jobs",
    id: "amplify/amplify-jobs"
}
service http:InterceptableService / on jobsListener {

    // The key check first, then the phase 2-4 switch (ADR-049).
    public function createInterceptors() returns [InternalKeyInterceptor, Phase3JobGate] => [new, new];

    # Liveness probe.
    #
    # + return - Component health
    resource function get health() returns types:HealthStatus => {component: COMPONENT, status: types:UP};

    # Readiness probe: the database breaker isn't open and the database answers. LinkedIn, Novera and the
    # token keys are reported but don't fail readiness (a run defers those rows, ADR-025). Each probe also
    # refreshes the `amplify_breaker_state` gauges (ADR-028).
    #
    # A database blip (breaker open for a few seconds) keeps the worker in rotation: Choreo stops routing on
    # any non-2xx readiness response, and `POST /runs` already answers a clean, scheduler-retryable 503 while
    # the database is unavailable. Only a missing database configuration is 503.
    #
    # + return - Readiness with the checks; 503 only when the database isn't configured
    resource function get ready() returns http:Ok|http:ServiceUnavailable {
        boolean database = dbBreaker.state() != "OPEN" && dbReachable();
        map<string> breakers = breakerStates();
        resilience:exportBreakerStates(COMPONENT, breakers);
        postgresql:Client|error pg = database ? db() : error("database down");
        ReadyReport body = readiness(database, breakers, isRunInProgress(), pg is postgresql:Client ? outboxReport(pg) : (),
                pg is postgresql:Client ? tokenPartitionReport(pg) : ());
        return readyKeepsRouting(dbHost.trim() != "") ? <http:Ok>{body} : <http:ServiceUnavailable>{body};
    }

    # Runs the outbox once (announcements, sharing, scoring) and returns the run log. Safe to call any time
    # and concurrently: a second caller gets 202 `SKIPPED` while a run is in progress (here or on another
    # replica). Any scheduler can call it (ADR-003).
    #
    # + correlationId - Trigger correlation id (`X-Correlation-ID`), logged with the run
    # + return - The run log, 202 when another run is in progress, 503 when the database isn't reachable,
    # or 500
    resource function post runs(@http:Header {name: "X-Correlation-ID"} string? correlationId)
            returns RunReport|http:Accepted|http:ServiceUnavailable|http:InternalServerError {
        postgresql:Client|error dbc = db();
        postgresql:Client|error lockDbc = lockDb();
        if dbc is error || lockDbc is error {
            log:printError("Run: database unavailable", resilience:loggable(dbc is error ? dbc : <error>lockDbc));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        RunReport|RunSkipped|error result = runOnce(productionDeps(new PgRunStore(dbc), new PgRunLock(lockDbc)),
                correlationId);
        if result is error {
            recordDbFailure(result);
            log:printError("Run failed", resilience:loggable(result), correlationId = correlationId);
            return <http:InternalServerError>{body: {message: "Run failed"}};
        }
        if result is RunSkipped {
            log:printInfo("Run skipped: another run is in progress", correlationId = correlationId);
            return <http:Accepted>{body: result};
        }
        return result;
    }

    # Daily upkeep (B10): token and audit partitions ahead, expired token days and audit months past
    # retention dropped (each audited), DONE outbox rows purged, expired OAuth states swept.
    #
    # Also purges expired `Idempotency-Key` records (ADR-024 item 3), re-seals token rows written under
    # an older key with the active one (key rotation; the result is in `token_rotation`, never fatal), and
    # prunes the phase 2-4 working tables in batches (`housekeeping`, V029, never fatal, one audit row).
    #
    # One pass at a time across replicas: a pass that outlives the scheduler's deadline is not started again
    # by its retry (a second 10k-row reseal sweep, a second partition drop); the retry gets 202 `SKIPPED`.
    #
    # + return - What was done, 202 when another pass is in progress, 503 when the database isn't reachable,
    # or 500
    resource function post maintenance/partitions()
            returns MaintenanceReport|MaintenanceSkipped|http:Accepted|http:ServiceUnavailable|http:InternalServerError {
        postgresql:Client|error dbc = maintenanceDb();
        if dbc is error {
            log:printError("Partition maintenance: database unavailable", resilience:loggable(dbc));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        PgRunLock guard = new (dbc, MAINTENANCE_LOCK_KEY);
        boolean|error acquired = guard.tryAcquire();
        if acquired is error {
            log:printError("Partition maintenance: could not take the maintenance lock", resilience:loggable(acquired));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        if !acquired {
            log:printInfo("Partition maintenance skipped: another pass is in progress");
            return <http:Accepted>{body: <MaintenanceSkipped>{}};
        }
        // `trap`: however the pass ends (error or panic), the session lock is released below.
        MaintenanceReport|error result = trap runMaintenance(dbc);
        error? released = guard.release();
        if released is error {
            log:printError("Maintenance lock release failed (the session drop releases it)", released);
        }
        if result is error {
            recordDbFailure(result);
            log:printError("Partition maintenance failed", resilience:loggable(result));
            return <http:InternalServerError>{body: {message: "Partition maintenance failed"}};
        }
        log:printInfo(string `Partition maintenance done: ${result.toString()}`);
        return result;
    }

    # Community Management engagement sync (phase 4): reactions, comments and native reshares on the page's open
    # campaign posts become engagements with their `EngagementRecorded` event, scored by the next `POST /runs`.
    # Off unless `engagement.sync_enabled` is true (answers `OFF`). One sync at a time across replicas, on its own
    # connection and lock: a second caller gets 202 `SKIPPED`. The scheduler calls it (`engagement.schedule`).
    #
    # + correlationId - Trigger correlation id (`X-Correlation-ID`), logged with the sync
    # + return - What was done, 202 when another sync is in progress, 503 when the database isn't reachable, or 500
    resource function post engagement/sync(@http:Header {name: "X-Correlation-ID"} string? correlationId)
            returns EngagementSyncResult|http:Accepted|http:ServiceUnavailable|http:InternalServerError {
        postgresql:Client|error dbc = engagementDb();
        if dbc is error {
            log:printError("Engagement sync: database unavailable", resilience:loggable(dbc));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        PgRunLock guard = new (dbc, ENGAGEMENT_SYNC_LOCK_KEY);
        boolean|error acquired = guard.tryAcquire();
        if acquired is error {
            recordDbFailure(acquired);
            log:printError("Engagement sync: could not take the sync lock", resilience:loggable(acquired));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        if !acquired {
            log:printInfo("Engagement sync skipped: another sync is in progress", correlationId = correlationId);
            return <http:Accepted>{body: <EngagementSyncSkipped>{}};
        }
        // `trap`: however the sync ends (error or panic), the session lock is released below.
        EngagementSyncResult|error result = trap runEngagementSync(new PgEngagementStore(dbc), communityAdapter,
                tokenCipher, time:utcNow());
        error? released = guard.release();
        if released is error {
            log:printError("Engagement sync lock release failed (the session drop releases it)", released);
        }
        if result is error {
            recordDbFailure(result);
            log:printError("Engagement sync failed", resilience:loggable(result), correlationId = correlationId);
            // Engagements committed before the failure keep their own rows; this marks the run itself.
            recordRunAudit(dbc, failedRunAudit("EngagementSyncRun", "sharing_engagement", types:COMMUNITY_MANAGEMENT, correlationId));
            return <http:InternalServerError>{body: {message: "Engagement sync failed"}};
        }
        logEngagementSync(result, correlationId);
        recordRunAudit(dbc, engagementSyncAudit(result, correlationId));
        return result;
    }

    # Automatic Coins conversion (phase 2, ADR-048): whole blocks of HELD points become Coins in each employee's captured
    # wallet, sent from Amplify's master wallet through the WSO2 Coins transaction service. Open issues of earlier runs
    # are reconciled first; nothing is sent when the master wallet can't cover the run; re-running a period sends
    # nothing for its SENT issues. Off unless `coin.wallets_enabled` is true (202 `SKIPPED` `WALLETS_OFF`). One
    # conversion at a time across replicas, on its own connection and lock. The scheduler calls it (`coin.schedule`).
    #
    # + correlationId - Trigger correlation id (`X-Correlation-ID`), logged and sent to the Coins service
    # + return - What was done, 202 when skipped, 503 when the database isn't reachable, or 500
    resource function post coins/convert(@http:Header {name: "X-Correlation-ID"} string? correlationId)
            returns scoring:CoinRunReport|http:Accepted|http:ServiceUnavailable|http:InternalServerError {
        // In this process first: the database lock below is re-entrant on the conversion's one session, so it only
        // keeps other replicas out.
        if !takeCoinsFlag() {
            log:printInfo("Coins conversion skipped: another conversion is in progress", correlationId = correlationId);
            return <http:Accepted>{body: <CoinsSkipped>{reason: "CONVERSION_IN_PROGRESS"}};
        }
        postgresql:Client|error dbc = coinsDb();
        if dbc is error {
            releaseCoinsFlag();
            log:printError("Coins conversion: database unavailable", resilience:loggable(dbc));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        PgRunLock guard = new (dbc, COINS_LOCK_KEY);
        boolean|error acquired = guard.tryAcquire();
        if acquired is error {
            releaseCoinsFlag();
            recordDbFailure(acquired);
            log:printError("Coins conversion: could not take the lock", resilience:loggable(acquired));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        if !acquired {
            releaseCoinsFlag();
            log:printInfo("Coins conversion skipped: another conversion is in progress", correlationId = correlationId);
            return <http:Accepted>{body: <CoinsSkipped>{reason: "CONVERSION_IN_PROGRESS"}};
        }
        // `trap`: however the conversion ends (error or panic), the session lock and the flag are released below.
        scoring:CoinRunReport|CoinsSkipped|error result = trap runCoinConversion(new PgCoinConversionStore(dbc),
                coinsPort(), coinsDirectory(dbc, correlationId), correlationId, time:utcNow());
        error? released = guard.release();
        releaseCoinsFlag();
        if released is error {
            log:printError("Coins conversion lock release failed (the session drop releases it)", released);
        }
        if result is error {
            recordDbFailure(result);
            log:printError("Coins conversion failed", resilience:loggable(result), correlationId = correlationId);
            // Issues sent before the failure keep their own rows (and reconcile on the next run); this marks the run.
            recordRunAudit(dbc, failedRunAudit("CoinRunCompleted", "scoring_coin_run", "FAILED", correlationId));
            return <http:InternalServerError>{body: {message: "Coins conversion failed"}};
        }
        logCoinConversion(result, correlationId);
        recordRunAudit(dbc, coinRunAudit(result, correlationId));
        if result is CoinsSkipped {
            return <http:Accepted>{body: result};
        }
        return result;
    }

    # Pre-coin verification (V027, ADR-048 amendment): every HELD engagement row the conversion could take is checked on
    # LinkedIn again. Still there -> verified (the conversion takes a row only while `coin.verify_max_age_hours` allows);
    # gone -> reversed "No longer on LinkedIn"; can't be checked -> action required for the PO team. Off unless
    # `coin.wallets_enabled` is true (202 `SKIPPED` `WALLETS_OFF`). Takes the Coins lock on its own connection, so it
    # never runs beside a conversion (202 `SKIPPED` `COINS_IN_PROGRESS`). The scheduler calls it an hour before the
    # conversion.
    #
    # + correlationId - Trigger correlation id (`X-Correlation-ID`), logged and written on the reversals
    # + return - What was done, 202 when skipped, 503 when the database isn't reachable, or 500
    resource function post coins/verify(@http:Header {name: "X-Correlation-ID"} string? correlationId)
            returns scoring:VerifyReport|http:Accepted|http:ServiceUnavailable|http:InternalServerError {
        postgresql:Client|error dbc = coinsVerifyDb();
        if dbc is error {
            log:printError("Pre-coin verification: database unavailable", resilience:loggable(dbc));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        PgRunLock guard = new (dbc, COINS_LOCK_KEY);
        boolean|error acquired = guard.tryAcquire();
        if acquired is error {
            recordDbFailure(acquired);
            log:printError("Pre-coin verification: could not take the lock", resilience:loggable(acquired));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        if !acquired {
            log:printInfo("Pre-coin verification skipped: a Coins job is in progress", correlationId = correlationId);
            return <http:Accepted>{body: <VerifySkipped>{reason: "COINS_IN_PROGRESS"}};
        }
        // `trap`: however the verification ends (error or panic), the session lock is released below.
        scoring:VerifyReport|VerifySkipped|error result = trap runCoinVerification(new PgVerifyStore(dbc),
                linkedInAdapter, communityAdapter, tokenCipher, correlationId, time:utcNow());
        error? released = guard.release();
        if released is error {
            log:printError("Pre-coin verification lock release failed (the session drop releases it)", released);
        }
        if result is error {
            recordDbFailure(result);
            log:printError("Pre-coin verification failed", resilience:loggable(result), correlationId = correlationId);
            return <http:InternalServerError>{body: {message: "Pre-coin verification failed"}};
        }
        logCoinVerification(result, correlationId);
        if result is VerifySkipped {
            return <http:Accepted>{body: result};
        }
        return result;
    }

    # Deletion check (ADR-053): the newest HELD engagement rows are checked on LinkedIn again every few minutes; gone ->
    # reversed "No longer on LinkedIn", still there -> verified, can't be checked -> left as it was. Runs whether or not
    # wallets are on; off when `engagement.recheck_enabled` is false (202 `SKIPPED` `RECHECK_OFF`). Takes the Coins lock
    # on its own connection (202 `COINS_IN_PROGRESS` while a Coins job runs) and stays out of a conversion day's Coins
    # window (202 `COINS_WINDOW`).
    #
    # + correlationId - Trigger correlation id (`X-Correlation-ID`), logged and written on the reversals
    # + return - What was done, 202 when skipped, 503 when the database isn't reachable, or 500
    resource function post engagement/recheck(@http:Header {name: "X-Correlation-ID"} string? correlationId)
            returns scoring:DeletionCheckReport|http:Accepted|http:ServiceUnavailable|http:InternalServerError {
        postgresql:Client|error dbc = deletionCheckDb();
        if dbc is error {
            log:printError("Deletion check: database unavailable", resilience:loggable(dbc));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        store:Setting[]|error rows = store:readSettings(dbc);
        if rows is error {
            recordDbFailure(rows);
            log:printError("Deletion check: settings unreadable", resilience:loggable(rows));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        RecheckSettings settings = toRecheckSettings(rows);
        if !settings.enabled {
            return <http:Accepted>{body: <VerifySkipped>{reason: RECHECK_OFF}};
        }
        PgRunLock guard = new (dbc, COINS_LOCK_KEY);
        boolean|error acquired = guard.tryAcquire();
        if acquired is error {
            recordDbFailure(acquired);
            log:printError("Deletion check: could not take the lock", resilience:loggable(acquired));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        if !acquired {
            log:printInfo("Deletion check skipped: a Coins job is in progress", correlationId = correlationId);
            return <http:Accepted>{body: <VerifySkipped>{reason: "COINS_IN_PROGRESS"}};
        }
        // `trap`: however the check ends (error or panic), the session lock is released below.
        scoring:DeletionCheckReport|VerifySkipped|error result = trap runDeletionCheck(new PgVerifyStore(dbc), settings,
                linkedInAdapter, communityAdapter, tokenCipher, correlationId, time:utcNow());
        error? released = guard.release();
        if released is error {
            log:printError("Deletion check lock release failed (the session drop releases it)", released);
        }
        if result is error {
            recordDbFailure(result);
            log:printError("Deletion check failed", resilience:loggable(result), correlationId = correlationId);
            return <http:InternalServerError>{body: {message: "Deletion check failed"}};
        }
        logDeletionCheck(result, correlationId);
        if result is VerifySkipped {
            return <http:Accepted>{body: result};
        }
        return result;
    }

    # Post reach refresh (#1781): impressions and members reached of the in-app shares of employees who connected
    # Reach, read with each employee's own token, the latest value per post per UTC day. Within the daily Community
    # Management budget it shares with the engagement sync. Off unless `reach.enabled` is true (answers `OFF`). One
    # refresh at a time across replicas, on its own connection and lock. The scheduler calls it (`reach.schedule`).
    #
    # + correlationId - Trigger correlation id (`X-Correlation-ID`), logged with the refresh
    # + return - What was done, 202 when another refresh is in progress, 503 when the database isn't reachable, or 500
    resource function post reach/refresh(@http:Header {name: "X-Correlation-ID"} string? correlationId)
            returns ReachRefreshResult|http:Accepted|http:ServiceUnavailable|http:InternalServerError {
        postgresql:Client|error dbc = reachDb();
        if dbc is error {
            log:printError("Reach refresh: database unavailable", resilience:loggable(dbc));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        // In-process first: every request shares the one cached session, and a session advisory lock is re-entrant
        // within it, so the lock alone would let a second request here run beside the first.
        if !claimReachRefresh() {
            log:printInfo("Reach refresh skipped: another refresh is in progress", correlationId = correlationId);
            return <http:Accepted>{body: <ReachSkipped>{}};
        }
        PgRunLock guard = new (dbc, REACH_LOCK_KEY);
        boolean|error acquired = trap guard.tryAcquire();
        if acquired is error {
            releaseReachRefresh();
            recordDbFailure(acquired);
            log:printError("Reach refresh: could not take the lock", resilience:loggable(acquired));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        if !acquired {
            releaseReachRefresh();
            log:printInfo("Reach refresh skipped: another refresh is in progress", correlationId = correlationId);
            return <http:Accepted>{body: <ReachSkipped>{}};
        }
        // `trap`: however the refresh ends (error or panic), the session lock and the flag are released below.
        ReachRefreshResult|error result = trap runReachRefresh(new PgReachJobStore(dbc), communityAdapter, tokenCipher,
                reachMaxPostsPerRun, time:utcNow());
        error? released = guard.release();
        releaseReachRefresh();
        if released is error {
            log:printError("Reach refresh lock release failed (the session drop releases it)", released);
        }
        if result is error {
            recordDbFailure(result);
            log:printError("Reach refresh failed", resilience:loggable(result), correlationId = correlationId);
            return <http:InternalServerError>{body: {message: "Reach refresh failed"}};
        }
        logReachRefresh(result, correlationId);
        return result;
    }

    # Runs only the leaver sweep (the daily maintenance run includes it). With `leaverSweepMode = DRY_RUN` it
    # reports who would be erased; with `OFF` it does nothing.
    #
    # + correlationId - Trigger correlation id (`X-Correlation-ID`), passed on to the HR Entity
    # + return - What the sweep did, 503 when the database isn't reachable
    resource function post maintenance/leavers(@http:Header {name: "X-Correlation-ID"} string? correlationId)
            returns LeaverSweepReport|http:ServiceUnavailable {
        postgresql:Client|error dbc = db();
        if dbc is error {
            log:printError("Leaver sweep: database unavailable", resilience:loggable(dbc));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        return runConfiguredSweep(dbc, correlationId);
    }

    # Rebuilds every recognition read model from the ledger (recognition is never a source of truth).
    #
    # + return - The new standing version, 503 when the database isn't reachable, or 500
    resource function post maintenance/rebuild\-recognition()
            returns RebuildResult|http:ServiceUnavailable|http:InternalServerError {
        postgresql:Client|error dbc = db();
        if dbc is error {
            log:printError("Recognition rebuild: database unavailable", resilience:loggable(dbc));
            return <http:ServiceUnavailable>{body: {message: "Database unavailable"}};
        }
        int|error version = recognition:rebuild(dbc, leaderboardTopN);
        if version is error {
            recordDbFailure(version);
            log:printError("Recognition rebuild failed", resilience:loggable(version));
            return <http:InternalServerError>{body: {message: "Recognition rebuild failed"}};
        }
        log:printInfo(string `Recognition rebuilt, standing version ${version}`);
        return {standingVersion: version};
    }
}

# The partition maintenance steps, in the order B10 lists them. Kept in one function so the resource can
# release the maintenance lock however the pass ends (an error or a panic, through `trap`).
#
# + dbc - The maintenance client
# + return - What was done, or an error naming the step that failed
isolated function runMaintenance(postgresql:Client dbc) returns MaintenanceReport|error {
    store:MaintenanceResult result = check store:runPartitionMaintenance(dbc);
    int|error purged = store:purgeExpiredIdempotencyKeys(dbc);
    if purged is error {
        return error("Idempotency key purge failed", purged);
    }
    TokenRotation rotation = rotateTokenKeys(tokenCipher, new connection:PgTokenRepository(dbc));
    // Never fatal and off by default: the sweep reports what it did (or why it did nothing).
    LeaverSweepReport leavers = runConfiguredSweep(dbc);
    // Never fatal: prunes the phase 2-4 working tables in batches and audits the counts (V029).
    HousekeepingReport housekeeping = runHousekeeping(new PgHousekeepingStore(dbc));
    int|error masked = scoring:maskSettledIssueWallets(dbc, coinWalletRetentionDays);
    if masked is error {
        log:printError("Coin issue wallet masking failed", resilience:loggable(masked));
    }
    return {...result, idempotency_keys_purged: purged, token_rotation: rotation, leaver_sweep: leavers,
        housekeeping, coin_wallets_masked: masked is int ? masked : -1};
}
