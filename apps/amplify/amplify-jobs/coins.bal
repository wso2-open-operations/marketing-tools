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

// `POST /coins/convert` (phase 2, ADR-048): the automatic Coins conversion. Off unless `coin.wallets_enabled` is true
// (answers 202 SKIPPED `WALLETS_OFF`; points keep counting). The rules, the three steps per employee and the reconcile
// of unknown outcomes live in amplify_domain.scoring (`convertCoins`); this file wires the WSO2 Coins transaction
// service and the database to it. Never logs tokens or wallet addresses.

import amplify_common.coins;
import amplify_common.resilience;
import amplify_domain.identity;
import amplify_domain.scoring;
import amplify_domain.store;

import ballerina/log;
import ballerina/time;
import ballerinax/postgresql;

# Base URL of the WSO2 Coins transaction service (its Choreo gateway URL, https). Empty = not configured: the
# conversion answers 202 SKIPPED `COINS_NOT_CONFIGURED`.
configurable string coinsBaseUrl = "";
# Token endpoint of the client-credentials grant (an application subscribed to the Coins API).
configurable string coinsTokenUrl = "";
# Client id of that application; the Coins service maps it to Amplify's master wallet.
configurable string coinsClientId = "";
# Client secret of that application (Choreo secret; never logged).
configurable string coinsClientSecret = "";
# Comma-separated scopes for the token; empty = none.
configurable string coinsScopes = "";
# Seconds before a Coins call (token or API) gives up.
configurable decimal coinsTimeoutSeconds = 10;
# Coins breaker and pool. Keep `retryCount` 0: a transfer is not idempotent (the conversion reconciles instead).
configurable resilience:HttpResilience coinsResilience = {};
# Stop sending after this many seconds (`PARTIAL`; a re-run of the period carries on). Below the scheduler's
# `coinsDeadlineSeconds` (amplify-api, 600).
configurable decimal coinsMaxSeconds = 540;
# An open (PENDING/UNKNOWN) issue is reconciled only once its attempt is this old, seconds.
configurable decimal coinsReconcileAfterSeconds = 600;
# Days a settled coin issue keeps the full wallet address before daily maintenance masks it (the reconcile needs it
# only while an issue is open). The privacy notice states the same period.
configurable int coinWalletRetentionDays = 30;

final coins:CoinsClient? coinsClient = check newCoinsClient();

# Returned when the conversion did not run: another holds the lock (`CONVERSION_IN_PROGRESS`), wallets are off
# (`WALLETS_OFF`), it is before `coin.conversion_day` (`NOT_DUE`), or the Coins service is not configured
# (`COINS_NOT_CONFIGURED`).
type CoinsSkipped record {|
    # `SKIPPED`
    string status = "SKIPPED";
    # Why
    string reason;
|};

# What the conversion needs from the database (a port, so the tests run on fakes).
type CoinConversionStore isolated object {
    isolated function settings() returns scoring:CoinSettings|error;
    isolated function repository() returns scoring:CoinRepository;
    # Employees (not erased) whose work email is not among `directoryEmails`.
    isolated function employeesNotIn(string[] directoryEmails) returns string[]|error;
};

# Reads every work email the people directory lists now (the leaver sweep's reader); `()` when no directory is
# configured.
type DirectoryReader isolated function () returns string[]|error;

isolated boolean coinsInProgress = false;

# Takes the in-process conversion flag. The database lock alone does not stop two calls in this process: both share
# the conversion's one-connection client, and a PostgreSQL session lock is re-entrant, so the second call would take
# it too. `/runs` has the same flag.
#
# + return - True when taken; false when a conversion is already running here
isolated function takeCoinsFlag() returns boolean {
    lock {
        if coinsInProgress {
            return false;
        }
        coinsInProgress = true;
        return true;
    }
}

isolated function releaseCoinsFlag() {
    lock {
        coinsInProgress = false;
    }
}

# The employees to pass over because the directory no longer lists them. No directory configured: nobody (logged, so
# the gap shows). A directory that fails, or answers with fewer people than `leaverMinDirectorySize`, stops the run:
# Coins are not sent on a guess about who still works here.
#
# + st - Database side
# + directory - Directory reader, `()` when not configured
# + return - Employee id -> true, or an error that skips the run
isolated function notInDirectory(CoinConversionStore st, DirectoryReader? directory)
        returns (readonly & map<boolean>)|error {
    if directory is () {
        log:printWarn("Coins conversion: no people directory configured; leavers are not passed over");
        return {};
    }
    string[] emails = check directory();
    if emails.length() < leaverMinDirectorySize {
        return error(string `People directory listed ${emails.length()} people, fewer than ${leaverMinDirectorySize}`);
    }
    map<boolean> gone = {};
    foreach string id in check st.employeesNotIn(emails) {
        gone[id] = true;
    }
    return gone.cloneReadOnly();
}

# The Coins client, `()` when any of the URL, token endpoint or credentials is not set.
#
# + return - The client, `()`, or an error when a set value is invalid (not https)
isolated function newCoinsClient() returns coins:CoinsClient?|error {
    if coinsBaseUrl.trim() == "" || coinsTokenUrl.trim() == "" || coinsClientId.trim() == ""
            || coinsClientSecret.trim() == "" {
        return ();
    }
    return check new coins:CoinsClient({
        baseUrl: coinsBaseUrl,
        tokenUrl: coinsTokenUrl,
        clientId: coinsClientId,
        clientSecret: coinsClientSecret,
        scopes: splitScopes(coinsScopes),
        timeoutSeconds: coinsTimeoutSeconds,
        resilience: coinsResilience
    });
}

# Test seam: the Coins port.
#
# + return - The client, or `()` when not configured
isolated function coinsPort() returns coins:CoinsPort? => coinsClient;

isolated function splitScopes(string raw) returns string[] =>
    from string scope in re `,`.split(raw)
    let string trimmed = scope.trim()
    where trimmed != ""
    select trimmed;

# One conversion run.
#
# + st - Database side
# + port - Coins service, `()` when not configured
# + directory - People directory reader, `()` when not configured
# + correlationId - Trigger correlation id, sent to the Coins service
# + now - Run time
# + return - The run report, a skip, or a database error
isolated function runCoinConversion(CoinConversionStore st, coins:CoinsPort? port, DirectoryReader? directory,
        string? correlationId, time:Utc now) returns scoring:CoinRunReport|CoinsSkipped|error {
    scoring:CoinSettings settings = check st.settings();
    if !settings.walletsEnabled {
        return <CoinsSkipped>{reason: scoring:RUN_WALLETS_OFF};
    }
    if scoring:conversionMonth(now, settings.conversionDay) is () {
        // Before `coin.conversion_day`: the month just ended is not decided yet (V043).
        return <CoinsSkipped>{reason: scoring:RUN_NOT_DUE};
    }
    if port is () {
        return <CoinsSkipped>{reason: "COINS_NOT_CONFIGURED"};
    }
    (readonly & map<boolean>)|error gone = notInDirectory(st, directory);
    if gone is error {
        log:printWarn("Coins conversion skipped: the people directory could not be read", reason = gone.message(),
                correlationId = correlationId);
        return <CoinsSkipped>{reason: "DIRECTORY_UNAVAILABLE"};
    }
    return scoring:convertCoins(st.repository(), port, settings, {
        maxSeconds: coinsMaxSeconds,
        reconcileAfterSeconds: coinsReconcileAfterSeconds,
        correlationId,
        notInDirectory: gone
    }, now);
}

# The production directory reader: the leaver sweep's HR Entity reader, `()` when no directory is configured.
#
# + db - Client for the reader's port object (the reader itself only calls the directory)
# + correlationId - Sent to the directory
# + return - The reader, or `()`
isolated function coinsDirectory(postgresql:Client db, string? correlationId) returns DirectoryReader? {
    if leaverDirectoryClient is () {
        return ();
    }
    final ProductionLeaverPorts ports = new (db, leaverDirectoryClient, correlationId);
    return isolated function () returns string[]|error => ports.directoryEmails();
}

# The conversion settings from rows; missing or malformed values keep the defaults (off, 100 = 10, threshold 100,
# decided on the 5th, caps 500 / 50000, verified within 48 hours).
#
# + rows - Setting rows
# + return - Settings
isolated function toCoinSettings(store:Setting[] rows) returns scoring:CoinSettings {
    scoring:CoinSettings s = {};
    foreach store:Setting row in rows {
        json v = row.value;
        match row.key {
            "coin.wallets_enabled" => {
                s.walletsEnabled = v == true;
            }
            "coin.block_points" => {
                s.blockPoints = v is int && v > 0 ? v : s.blockPoints;
            }
            "coin.block_coins" => {
                s.blockCoins = v is int && v > 0 ? <decimal>v
                    : v is decimal && scoring:isCoinAmount(v) ? v : s.blockCoins;
            }
            "coin.max_coins_per_person" => {
                s.maxCoinsPerPerson = v is int && v > 0 ? <decimal>v : s.maxCoinsPerPerson;
            }
            "coin.max_coins_per_run" => {
                s.maxCoinsPerRun = v is int && v > 0 ? <decimal>v : s.maxCoinsPerRun;
            }
            "coin.month_threshold_points" => {
                s.monthThresholdPoints = v is int && v > 0 ? v : s.monthThresholdPoints;
            }
            "coin.conversion_day" => {
                s.conversionDay = v is int && v >= 1 && v <= scoring:LAST_CONVERSION_DAY ? v : s.conversionDay;
            }
            "coin.verify_max_age_hours" => {
                s.verifyMaxAgeHours = v is int && v > 0 ? v : s.verifyMaxAgeHours;
            }
            "coin.verification_enabled" => {
                s.verificationEnabled = v == true;
            }
        }
    }
    return s;
}

# Logs a finished conversion: counts only.
#
# + result - The result
# + correlationId - Trigger correlation id
isolated function logCoinConversion(scoring:CoinRunReport|CoinsSkipped result, string? correlationId) {
    if result is CoinsSkipped {
        log:printInfo("Coins conversion skipped", skipReason = result.reason, correlationId = correlationId);
        return;
    }
    log:printInfo("Coins conversion", status = result.status, stopReason = result.stopReason, period = result.period,
            sent = result.sent, coinsSent = result.coinsSent, failed = result.failed, unknown = result.unknown,
            skippedNoWallet = result.skippedNoWallet, passedOver = result.passedOver,
            notInDirectory = result.notInDirectory,
            reconciledSent = result.reconciledSent, reconciledNotSent = result.reconciledNotSent,
            stillOpen = result.stillOpen, expired = result.expired, catchUp = result.catchUp,
            catchUpSent = result.catchUpSent, correlationId = correlationId);
}

# Breaker state of the Coins client, for `/ready` and the gauge.
#
# + return - The state, or `NOT_CONFIGURED`
isolated function coinsBreaker() returns string {
    coins:CoinsClient? c = coinsClient;
    return c is () ? "NOT_CONFIGURED" : c.breaker();
}

// ---- PostgreSQL -----------------------------------------------------------------------------------

# `CoinConversionStore` over the conversion's own single-connection client.
isolated class PgCoinConversionStore {
    *CoinConversionStore;

    private final postgresql:Client db;

    isolated function init(postgresql:Client db) {
        self.db = db;
    }

    isolated function settings() returns scoring:CoinSettings|error => toCoinSettings(check store:readSettings(self.db));

    isolated function repository() returns scoring:CoinRepository => new scoring:PgCoinRepository(self.db);

    isolated function employeesNotIn(string[] directoryEmails) returns string[]|error =>
        identity:employeesNotInDirectory(self.db, directoryEmails);
}

# The audit row of a conversion run (`CoinRunCompleted`): status, period and counts, no wallet addresses. Each issue
# has its own `CoinsIssued` / `CoinIssueFailed` / `CoinIssueUnknown` row as well. A skip changes nothing: no row.
#
# + result - The result
# + correlationId - Trigger correlation id
# + return - The entry, or `()` for a skip
isolated function coinRunAudit(scoring:CoinRunReport|CoinsSkipped result, string? correlationId)
        returns store:AuditEntry? {
    if result is CoinsSkipped {
        return ();
    }
    return store:auditOf(systemActor(correlationId), "CoinRunCompleted", "scoring_coin_run",
            result.period ?: result.status, result.toJson());
}
