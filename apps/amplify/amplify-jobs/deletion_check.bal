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

// `POST /engagement/recheck` (ADR-053): the deletion check. Every few minutes the newest HELD engagement rows are
// checked on LinkedIn again with the same reads as the pre-coin verification (`LinkedInChecker`, verify.bal), so a
// post deleted soon after it earned points is reversed within minutes, not at the next Coins run. The rules live in
// amplify_domain.scoring (`checkForDeletions`). Its calls stop at `engagement.recheck_daily_call_budget` per UTC day
// (each API's own budget caps it too), so the pre-coin verification and the engagement sync keep the rest. It takes
// the Coins lock like the verification, and on a conversion day it stays out of the Coins window. Never logs tokens or
// member URNs.

import amplify_common.crypto;
import amplify_common.linkedin;
import amplify_domain.scoring;
import amplify_domain.store;

import ballerina/log;
import ballerina/time;

# Stop checking after this many seconds (`PARTIAL`); the next run carries on. Well below the scheduler's
# `deletionCheckDeadlineSeconds` (amplify-api).
configurable decimal deletionCheckMaxSeconds = 120;

# Default `engagement.recheck_daily_call_budget`.
const int DEFAULT_RECHECK_DAILY_CALL_BUDGET = 300;

# Skip reason: `engagement.recheck_enabled` is off.
const string RECHECK_OFF = "RECHECK_OFF";
# Skip reason: a conversion day's Coins window (00:50 to 03:00 UTC, around the verification and the conversion).
const string COINS_WINDOW = "COINS_WINDOW";

# The deletion check's settings (`config_app_setting`).
type RecheckSettings record {|
    # `engagement.recheck_enabled`
    boolean enabled = true;
    # `engagement.recheck_interval_minutes`
    int intervalMinutes = scoring:DEFAULT_RECHECK_INTERVAL_MINUTES;
    # `engagement.recheck_window_days`
    int windowDays = scoring:DEFAULT_RECHECK_WINDOW_DAYS;
    # `engagement.recheck_max_per_run`
    int maxPerRun = scoring:DEFAULT_RECHECK_MAX_PER_RUN;
    # `engagement.recheck_daily_call_budget`: calls per API per UTC day this check stops at
    int dailyBudget = DEFAULT_RECHECK_DAILY_CALL_BUDGET;
    # `coin.wallets_enabled`: the Coins window applies only when conversions run
    boolean walletsEnabled = false;
    # `coin.conversion_day`: the conversion runs every day from it to the 28th (V043)
    int conversionDay = scoring:DEFAULT_CONVERSION_DAY;
    # `engagement.daily_call_budget`
    int pageBudget = DEFAULT_DAILY_CALL_BUDGET;
    # `coin.verify_member_daily_call_budget`
    int memberBudget = DEFAULT_MEMBER_DAILY_CALL_BUDGET;
|};

# One deletion check.
#
# + st - Database side
# + settings - Its settings
# + member - Share on LinkedIn adapter (member-token reads), `()` when not configured
# + page - Community Management adapter (page-token reads), `()` when not configured
# + cipher - Token key ring, `()` when not configured
# + correlationId - Trigger correlation id, written on the reversals
# + now - Run time
# + return - What was done, a skip, or a database error
isolated function runDeletionCheck(VerifyStore st, RecheckSettings settings, linkedin:PostPresencePort? member,
        linkedin:CommunityPresencePort? page, crypto:TokenCipher? cipher, string? correlationId, time:Utc now)
        returns scoring:DeletionCheckReport|VerifySkipped|error {
    if !settings.enabled {
        return <VerifySkipped>{reason: RECHECK_OFF};
    }
    if settings.walletsEnabled && inCoinsWindow(settings.conversionDay, now) {
        return <VerifySkipped>{reason: COINS_WINDOW};
    }
    if member is () || cipher is () {
        return <VerifySkipped>{reason: "NOT_CONFIGURED"};
    }
    // The check's own budget, never more than each API's.
    VerifySettings budgets = {
        pageBudget: int:min(settings.pageBudget, settings.dailyBudget),
        memberBudget: int:min(settings.memberBudget, settings.dailyBudget)
    };
    Bearer pageBearer = page is () ? {reason: scoring:VERIFY_NO_TOKEN} : check openPageBearer(st, cipher, now);
    LinkedInChecker checker = new (st, member, page, cipher, pageBearer, budgets);
    return scoring:checkForDeletions(st.ledger(), checker, {
        intervalMinutes: settings.intervalMinutes,
        windowDays: settings.windowDays,
        maxPerRun: settings.maxPerRun,
        maxSeconds: deletionCheckMaxSeconds,
        correlationId
    }, now);
}

# Whether `now` is in a conversion day's Coins window: 00:50 to 03:00 UTC, around the pre-coin verification (01:00)
# and the conversion (02:00), on the days the conversion runs (`coin.conversion_day` to the 28th, V043).
#
# + conversionDay - `coin.conversion_day`
# + now - Run time
# + return - True inside the window
isolated function inCoinsWindow(int conversionDay, time:Utc now) returns boolean {
    time:Civil c = time:utcToCivil(now);
    int first = conversionDay >= 1 && conversionDay <= scoring:LAST_CONVERSION_DAY ? conversionDay
        : scoring:DEFAULT_CONVERSION_DAY;
    boolean converting = c.day >= first && c.day <= scoring:LAST_CONVERSION_DAY;
    int minuteOfDay = c.hour * 60 + c.minute;
    return converting && minuteOfDay >= 50 && minuteOfDay < 180;
}

# The deletion check's settings from rows; missing or malformed values keep the defaults.
#
# + rows - Setting rows
# + return - Settings
isolated function toRecheckSettings(store:Setting[] rows) returns RecheckSettings {
    RecheckSettings s = {};
    foreach store:Setting row in rows {
        json v = row.value;
        match row.key {
            "engagement.recheck_enabled" => {
                s.enabled = v != false;
            }
            "engagement.recheck_interval_minutes" => {
                s.intervalMinutes = v is int && v > 0 ? v : s.intervalMinutes;
            }
            "engagement.recheck_window_days" => {
                s.windowDays = v is int && v > 0 ? v : s.windowDays;
            }
            "engagement.recheck_max_per_run" => {
                s.maxPerRun = v is int && v > 0 ? v : s.maxPerRun;
            }
            "engagement.recheck_daily_call_budget" => {
                s.dailyBudget = v is int && v >= 0 ? v : s.dailyBudget;
            }
            "coin.wallets_enabled" => {
                s.walletsEnabled = v == true;
            }
            "coin.conversion_day" => {
                s.conversionDay = v is int && v >= 1 && v <= scoring:LAST_CONVERSION_DAY ? v : s.conversionDay;
            }
            "engagement.daily_call_budget" => {
                s.pageBudget = v is int && v >= 0 ? v : s.pageBudget;
            }
            "coin.verify_member_daily_call_budget" => {
                s.memberBudget = v is int && v >= 0 ? v : s.memberBudget;
            }
        }
    }
    return s;
}

# Logs a finished deletion check: counts only.
#
# + result - The result
# + correlationId - Trigger correlation id
isolated function logDeletionCheck(scoring:DeletionCheckReport|VerifySkipped result, string? correlationId) {
    if result is VerifySkipped {
        log:printDebug("Deletion check skipped", skipReason = result.reason, correlationId = correlationId);
        return;
    }
    log:printInfo("Deletion check", status = result.status, stopReason = result.stopReason, checked = result.checked,
            verified = result.verified, removed = result.removed, correlationId = correlationId);
}
