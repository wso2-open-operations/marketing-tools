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

// Automatic Coins conversion (phase 2, ADR-048; monthly rule, amendment 2026-12-18, V043). Once a month, on
// `coin.conversion_day` (00:00 UTC), the month just ended is decided: an employee whose convertible points earned in
// that month reach `coin.month_threshold_points` gets all of them as Coins at the rate (`coin.block_points` points =
// `coin.block_coins` Coins, so 150 points at 100 = 10 are 15 Coins, truncated to whole cents); below it nothing
// converts. Nothing carries to the next month. Which rows are eligible is unchanged (`isConvertible` and the
// repository's candidate query, V027); the rule only adds the month: a row counts in the month it was earned
// (`created_at`, UTC, as the monthly leaderboard counts it), and a reversal of points not yet paid counts with the row
// it reverses, so a pair stays in one month. Caps: `coin.max_coins_per_person` per month and `coin.max_coins_per_run`
// for the month; what a cap holds back is not carried either (a person the run cap leaves out is not decided: the
// month stays open for a rerun).
//
// One-time catch-up (amendment 2026-12-18, rollout): the first run that decides a month records it as the cutover
// (`scoring_coin_run` period `CATCHUP`, `covers_before` = that month's start). In that month's window, before the month
// itself, every employee's eligible points earned before the cutover (phase 1 included), plus the carry of their last
// paid conversion under the old block rule, are one bucket: when it reaches the threshold, all of it converts at the
// rate (`RULE_CATCH_UP`, references `CNV-EARLIER-…`); below it, it closes (`EXP-EARLIER`). Unique per run and employee,
// so a rerun pays nobody twice; after that window only the monthly rule runs.
//
// The runs on the days after the decision day (to the 28th) only finish that month: retries of refused transfers,
// people who captured a wallet since, a run stopped at its time limit, reconciles. When a month's run ends DONE, the
// month's rows nobody can still be paid for are marked expired (`coin_reference = 'EXP-YYYY-MM'`); a month's run also
// expires what any earlier month left, so an expired row is never paid.
//
// Per employee, three steps (the jobs' `POST /coins/convert` runs them):
//   1. `begin` (one transaction): the issue row PENDING, and its `CNV-` reference set on the ledger rows it takes;
//   2. the transfer from Amplify's master wallet, outside any transaction;
//   3. `markSent` (one transaction): the rows PAID, the issue SENT with the service's transfer reference.
// A definite refusal (nothing moved) marks the issue FAILED and gives the rows back (untagged, HELD): the next run
// takes them again. No clear answer marks it UNKNOWN and keeps the rows tagged, so nothing can take them twice; the
// next run reconciles it against the service's ledger (`POST /transactions/search`) before anything is sent again.
// The service takes no caller reference, so the reconcile matches master wallet -> employee wallet, amount, after the
// attempt, and a transfer reference no other issue holds.
//
// Pre-coin verification (verification.bal, V027) runs before: an engagement row converts only while its LinkedIn
// activity was seen within `coin.verify_max_age_hours` (or a PO cleared it); a row it could not check is action
// required (status NULL, not HELD); a row whose activity is gone is reversed, and the pair nets to zero. The candidate
// query applies the same rule (`isConvertible`), with the cutoff `verifiedSince` the run passes.

import amplify_common.coins;
import amplify_common.resilience;
import amplify_common.types;

import ballerina/log;
import ballerina/time;

# Prefix of our reference for one conversion of one employee (`scoring_coin_issue.reference`, the ledger rows'
# `coin_reference`).
public const string COIN_REFERENCE_PREFIX = "CNV-";

# Issue written, transfer not yet confirmed.
public const COIN_PENDING = "PENDING";
# The service recorded the transfer; the rows are PAID.
public const COIN_SENT = "SENT";
# The service refused; nothing moved, the rows are HELD again.
public const COIN_FAILED = "FAILED";
# No clear answer; the rows stay tagged until the reconcile settles it.
public const COIN_UNKNOWN = "UNKNOWN";
# The employee has captured no wallet; the rows stay HELD.
public const COIN_SKIPPED_NO_WALLET = "SKIPPED_NO_WALLET";

# State of one issue.
public type CoinIssueStatus COIN_PENDING|COIN_SENT|COIN_FAILED|COIN_UNKNOWN|COIN_SKIPPED_NO_WALLET;

# Run finished every candidate.
public const RUN_DONE = "DONE";
# Run stopped at the time limit; a re-run of the period carries on.
public const RUN_PARTIAL = "PARTIAL";
# Run stopped early (`stopReason`).
public const RUN_STOPPED = "STOPPED";
# `coin.wallets_enabled` is false: nothing ran, points keep counting.
public const RUN_WALLETS_OFF = "WALLETS_OFF";
# Before `coin.conversion_day`: the month just ended is not decided yet, nothing ran.
public const RUN_NOT_DUE = "NOT_DUE";

# Prefix of the mark a closed month leaves on its rows that did not convert (`EXP-2026-11`): never paid.
public const string EXPIRED_PREFIX = "EXP-";

# Issue rule before the monthly rule: whole blocks, the rest carried (V026, V034).
public const RULE_BLOCKS = "BLOCKS";
# The monthly rule (V043): all of the month's points at the rate once they reach the threshold, nothing carried.
public const RULE_MONTHLY_THRESHOLD = "MONTHLY_THRESHOLD";
# The one-time catch-up (V043): everything eligible earned before the cutover, plus an old carry, as one bucket.
public const RULE_CATCH_UP = "CATCH_UP";

# Rule of an issue.
public type CoinRule RULE_BLOCKS|RULE_MONTHLY_THRESHOLD|RULE_CATCH_UP;

# Period of the one catch-up run (`scoring_coin_run`).
public const string CATCH_UP_PERIOD = "CATCHUP";
# Prefix of a catch-up issue's reference (`CNV-EARLIER-…`): history tells converted earlier points apart.
public const string CATCH_UP_REFERENCE_PREFIX = "CNV-EARLIER-";
# Mark of earlier points the catch-up left unconverted.
public const string EXPIRED_EARLIER = "EXP-EARLIER";

# The one catch-up: its run and the cutover, the start of the first month the monthly rule decided.
public type CatchUp record {|
    # The catch-up run (`period` `CATCHUP`)
    string id;
    # Rows earned before this are the catch-up's
    time:Utc coversBefore;
|};

# Default `coin.month_threshold_points`.
public const int DEFAULT_MONTH_THRESHOLD_POINTS = 100;
# Default `coin.conversion_day`.
public const int DEFAULT_CONVERSION_DAY = 5;
# Latest `coin.conversion_day` (every month has it).
public const int LAST_CONVERSION_DAY = 28;

# Why a run stopped.
public const STOP_INSUFFICIENT_BALANCE = "INSUFFICIENT_BALANCE";
# The Coins service could not be reached or refused Amplify's credentials.
public const STOP_COINS_UNAVAILABLE = "COINS_UNAVAILABLE";
# A transfer got no clear answer; the run stops so a degraded service does not leave a trail of UNKNOWN issues.
public const STOP_OUTCOME_UNKNOWN = "OUTCOME_UNKNOWN";

# Reconcile found no transfer for the issue: nothing moved.
public const ERR_NOT_SENT = "NOT_SENT";
# Reconcile found more than one possible transfer: an operator decides (docs/runbooks/operations.md).
public const ERR_RECONCILE_AMBIGUOUS = "RECONCILE_AMBIGUOUS";
# Reconcile found no transfer once. The issue stays UNKNOWN (rows tagged) and is searched again after the back-off;
# only a second empty search marks it FAILED, so a transfer the service listed late is still found.
public const ERR_NOT_FOUND_YET = "NOT_FOUND_YET";

# First wait before a FAILED issue is retried in the same period, seconds (doubles per attempt).
const decimal RETRY_BASE_SECONDS = 900;
# Longest wait before a retry in the same period, seconds.
const decimal RETRY_MAX_SECONDS = 86400;
# How far before the attempt the reconcile searches, seconds (clock skew between Amplify and the service).
const decimal RECONCILE_SKEW_SECONDS = 120;

# The conversion settings (`config_app_setting` `coin.*`).
public type CoinSettings record {|
    # `coin.wallets_enabled`
    boolean walletsEnabled = false;
    # `coin.block_points`
    int blockPoints = 100;
    # `coin.block_coins`: Coins one block becomes, at most `COIN_PLACES` decimal places (1 point = 0.01 Coins is
    # `blockPoints = 1`, `blockCoins = 0.01`)
    decimal blockCoins = 10;
    # `coin.max_coins_per_person`
    decimal maxCoinsPerPerson = 500;
    # `coin.max_coins_per_run`
    decimal maxCoinsPerRun = 50000;
    # `coin.schedule`: no longer read by the conversion (monthly since V043); kept for the older rows
    string schedule = "MONTHLY";
    # `coin.month_threshold_points`: a month converts only when its points reach this
    int monthThresholdPoints = DEFAULT_MONTH_THRESHOLD_POINTS;
    # `coin.conversion_day`: the day of the next month (1-28, 00:00 UTC) a month is decided
    int conversionDay = DEFAULT_CONVERSION_DAY;
    # `coin.verify_max_age_hours`: an engagement row converts only when verified this recently (V027)
    int verifyMaxAgeHours = DEFAULT_VERIFY_MAX_AGE_HOURS;
    # `coin.verification_enabled`: whether an engagement row must be verified on LinkedIn (or cleared by a PO) before
    # it converts. Off by default: LinkedIn doesn't let Amplify read members' posts, so the check could only flag every
    # row for the PO. Off, HELD rows convert and a PO reverses a post found deleted (ADR-048 amendment 2026-12-14).
    boolean verificationEnabled = false;
|};

# A ledger row the conversion may take.
public type ConvertibleRow record {|
    # Ledger reference
    types:LedgerReference reference;
    # Signed points (a reversal is negative)
    int points;
|};

# What one employee brings to a run.
public type CoinCandidate record {|
    # Employee
    types:EmployeeId employeeId;
    # Carry in: always 0 under the monthly rule (kept for the issue's columns)
    int carryIn;
    # Their convertible rows of the month
    ConvertibleRow[] rows;
    # Captured wallet, `()` when none
    string? walletAddress;
|};

# The conversion of one employee in one run.
public type CoinPlan record {|
    # Employee
    types:EmployeeId employeeId;
    # Sum of the rows taken
    int pointsIn;
    # Carry in
    int carryIn;
    # Coins
    decimal coins;
    # Carry out (0 under the monthly rule)
    int carryOut;
    # Rate used
    int blockPoints;
    # Rate used
    decimal blockCoins;
    # The rule the issue follows
    CoinRule rule = RULE_BLOCKS;
    # Rows taken
    types:LedgerReference[] references;
    # Wallet, `()` when none (the issue is SKIPPED_NO_WALLET)
    string? walletAddress;
|};

# A stored issue (`scoring_coin_issue`).
public type CoinIssue record {|
    # UUIDv7
    string id;
    # Its run
    string runId;
    # Employee
    types:EmployeeId employeeId;
    # Points taken
    int pointsIn;
    # Carry in
    int carryIn;
    # Coins
    decimal coins;
    # Carry out
    int carryOut;
    # Wallet, `()` when skipped
    string? walletAddress;
    # Our `CNV-` reference
    string reference;
    # The service's reference, once known
    string? transferReference;
    # State
    CoinIssueStatus status;
    # Transfer attempts
    int attempts;
    # Last failure code
    string? lastErrorCode;
    # FAILED: not retried in the same period before this time
    time:Utc? nextAttemptAt;
    # When the last transfer call started
    time:Utc? attemptedAt;
|};

# The month a run decides: the month just ended, its bounds and the decision time.
public type CoinMonth record {|
    # `2026-11`
    string period;
    # First instant of the month, UTC
    time:Utc 'start;
    # First instant of the next month, UTC
    time:Utc end;
    # Decision time: `coin.conversion_day` of the next month, 00:00 UTC (no run decides the month before it)
    time:Utc cutoff;
|};

# The run of one period (`scoring_coin_run`).
public type CoinRun record {|
    # UUIDv7
    string id;
    # `2026-12`, `2026-W49` or `2026-12-01`
    string period;
|};

# The period's totals after a run.
public type CoinRunTotals record {|
    # Issues SENT in the period
    int issuesSent = 0;
    # Coins sent in the period
    decimal coinsSent = 0;
    # Issues FAILED
    int issuesFailed = 0;
    # Issues UNKNOWN or still PENDING
    int issuesUnknown = 0;
    # Issues SKIPPED_NO_WALLET
    int issuesSkipped = 0;
|};

# A captured wallet (`scoring_coin_wallet`).
public type CoinWallet record {|
    # Employee
    types:EmployeeId employeeId;
    # Wallet address
    string walletAddress;
    # When this address was captured
    time:Utc capturedAt;
|};

# What a run did.
public type CoinRunReport record {|
    # `DONE`, `PARTIAL`, `STOPPED` or `WALLETS_OFF`
    string status;
    # Why it stopped (`STOPPED` only)
    string? stopReason = ();
    # The period
    string? period = ();
    # Open issues reconciled as sent
    int reconciledSent = 0;
    # Open issues reconciled as never sent (their points convert again)
    int reconciledNotSent = 0;
    # Open issues still undecided (too recent, ambiguous, or the search failed)
    int stillOpen = 0;
    # Transfers recorded in this run
    int sent = 0;
    # Coins in those transfers
    decimal coinsSent = 0;
    # Transfers the service refused in this run
    int failed = 0;
    # Transfers with no clear answer in this run
    int unknown = 0;
    # Employees with Coins due but no captured wallet
    int skippedNoWallet = 0;
    # Employees passed over: an open issue, already SENT this period, or a FAILED retry not due yet
    int passedOver = 0;
    # Employees passed over because the directory no longer lists them
    int notInDirectory = 0;
    # The period's totals
    CoinRunTotals? totals = ();
    # Ledger rows marked expired by this run (a closed month's rows that did not convert)
    int expired = 0;
    # Whether this run did the one-time catch-up (the cutover month's window)
    boolean catchUp = false;
    # Transfers of the catch-up in this run (counted in `sent` too)
    int catchUpSent = 0;
|};

# Run limits.
public type ConvertOptions record {|
    # Stop sending after this many seconds (`PARTIAL`); a re-run of the period carries on
    decimal maxSeconds = 540;
    # Reconcile an open issue only once its attempt is this old, seconds (a late commit at the service is settled)
    decimal reconcileAfterSeconds = 600;
    # Sent to the Coins service with every call
    string? correlationId = ();
    # Employees the directory no longer lists: passed over, so a person who has left is not paid (their points stay
    # HELD; the leaver sweep, when on, erases them later)
    readonly & map<boolean> notInDirectory = {};
|};

# Persistence port of the conversion (`scoring_coin_*`, the ledger's settlement columns).
public type CoinRepository isolated object {
    # Opens (or reopens) the period's run as RUNNING.
    #
    # + period - Period
    # + now - Start
    # + return - The run, or an error
    public isolated function openRun(string period, time:Utc now) returns CoinRun|error;

    # PENDING and UNKNOWN issues of every period.
    #
    # + return - Issues, or an error
    public isolated function openIssues() returns CoinIssue[]|error;

    # The run's issues by employee.
    #
    # + runId - Run
    # + return - Employee -> issue, or an error
    public isolated function issuesOf(string runId) returns map<CoinIssue>|error;

    # Employees with convertible rows (`isConvertible`, the same eligibility as before the monthly rule) earned in the
    # month (a reversal of points not paid counts in the reversed row's month), oldest waiting first. No carry
    # (`carryIn` 0).
    #
    # + month - The month decided
    # + verifiedSince - An engagement row counts only when verified at or after this (or cleared by a PO); `()` = no
    # verification needed (`coin.verification_enabled` off)
    # + return - Candidates, or an error
    public isolated function candidates(CoinMonth month, time:Utc? verifiedSince) returns CoinCandidate[]|error;

    # Marks expired (`EXP-YYYY-MM`) every unpaid, untaken row earned before `before` (HELD or action required): the
    # months before the one being decided are closed. An audit row with the count.
    #
    # + before - Start of the month being decided
    # + now - Time
    # + return - Rows marked, or an error
    public isolated function expireBefore(time:Utc before, time:Utc now) returns int|error;

    # Marks expired the month's unpaid, untaken rows of everyone who has no issue still to settle in the run (none, or
    # SENT): below the threshold, or left out at the cutoff. People with a FAILED, skipped or open issue, and the
    # `undecided` ones the run passed over, keep theirs until the next month's run (`expireBefore`). An audit row with
    # the count.
    #
    # + month - The month decided
    # + runId - Its run
    # + undecided - Employees the run did not decide (an open issue elsewhere, a back-off, rows changed under the plan)
    # + now - Time
    # + return - Rows marked, or an error
    public isolated function expireMonth(CoinMonth month, string runId, string[] undecided, time:Utc now)
        returns int|error;

    # The one catch-up: records it, with `coversBefore` as the cutover, the first time; returns the recorded one after
    # (its cutover never moves).
    #
    # + coversBefore - Start of the month this run decides
    # + now - Time
    # + return - The catch-up, or an error
    public isolated function openCatchUp(time:Utc coversBefore, time:Utc now) returns CatchUp|error;

    # Employees with convertible rows earned before the cutover (the same eligibility, a reversal of unpaid points in
    # its row's month), or a carry left by their last paid block-rule conversion (`carryIn`), oldest waiting first.
    #
    # + before - The cutover
    # + verifiedSince - As in `candidates`
    # + return - Candidates, or an error
    public isolated function catchUpCandidates(time:Utc before, time:Utc? verifiedSince) returns CoinCandidate[]|error;

    # Marks `EXP-EARLIER` the unpaid, untaken rows earned before the cutover of everyone the catch-up decided (as
    # `expireMonth` decides who). An audit row with the count.
    #
    # + runId - The catch-up run
    # + before - The cutover
    # + undecided - Employees the catch-up did not decide
    # + now - Time
    # + return - Rows marked, or an error
    public isolated function expireCatchUp(string runId, time:Utc before, string[] undecided, time:Utc now)
        returns int|error;

    # Coins already committed in the run (SENT, PENDING, UNKNOWN).
    #
    # + runId - Run
    # + return - Coins, or an error
    public isolated function committedCoins(string runId) returns decimal|error;

    # Whether another issue already holds a transfer reference.
    #
    # + transferReference - The service's reference
    # + return - True when taken, or an error
    public isolated function transferTaken(string transferReference) returns boolean|error;

    # Step 1, one transaction: writes the issue PENDING (a new row, or the employee's FAILED / SKIPPED_NO_WALLET row
    # of this run again, attempts + 1) and sets its reference on exactly the planned rows, which must still be HELD
    # and untaken.
    #
    # + plan - Plan with a wallet
    # + runId - Run
    # + now - Attempt time
    # + return - The issue, or an error (nothing written)
    public isolated function begin(CoinPlan plan, string runId, time:Utc now) returns CoinIssue|error;

    # Records an employee with Coins due but no wallet (SKIPPED_NO_WALLET); the rows stay untouched.
    #
    # + plan - Plan without a wallet
    # + runId - Run
    # + now - Time
    # + return - An error on failure
    public isolated function skipNoWallet(CoinPlan plan, string runId, time:Utc now) returns error?;

    # Step 3, one transaction: the issue's rows PAID, the issue SENT, an audit row.
    #
    # + issue - PENDING or UNKNOWN issue
    # + transferReference - The service's reference
    # + now - Time
    # + return - An error on failure
    public isolated function markSent(CoinIssue issue, string transferReference, time:Utc now) returns error?;

    # One transaction: the issue FAILED and its rows untagged (HELD for the next run), an audit row.
    #
    # + issue - PENDING or UNKNOWN issue
    # + errorCode - Why
    # + nextAttemptAt - Not retried in the same period before this
    # + now - Time
    # + return - An error on failure
    public isolated function markFailed(CoinIssue issue, string errorCode, time:Utc nextAttemptAt, time:Utc now)
        returns error?;

    # The issue UNKNOWN (its rows stay tagged), an audit row.
    #
    # + issue - PENDING or UNKNOWN issue
    # + errorCode - Why
    # + now - Time
    # + recheckAt - When the reconcile may search for it again (`ERR_NOT_FOUND_YET`); `()` = every run
    # + return - An error on failure
    public isolated function markUnknown(CoinIssue issue, string errorCode, time:Utc now, time:Utc? recheckAt = ())
        returns error?;

    # Employees with a FAILED issue in any run whose retry isn't due yet: planning passes them over in every run, so a
    # back-off holds across periods, including in the run whose reconcile set it.
    #
    # + now - Run time
    # + return - Employee ids, or an error
    public isolated function backedOff(time:Utc now) returns map<boolean>|error;

    # Closes the run and refreshes the period's totals.
    #
    # + runId - Run
    # + status - `DONE`, `PARTIAL` or `STOPPED`
    # + stopReason - With `STOPPED`
    # + now - End
    # + return - The totals, or an error
    public isolated function finishRun(string runId, string status, string? stopReason, time:Utc now)
        returns CoinRunTotals|error;
};

# Persistence port of the captured wallets.
public type CoinWalletRepository isolated object {
    # The employee's captured wallet.
    #
    # + employeeId - Employee
    # + return - The wallet, `()` when none, or an error
    public isolated function walletOf(types:EmployeeId employeeId) returns CoinWallet|error?;

    # Saves the employee's wallet (a new address restarts `capturedAt`), with an audit row.
    #
    # + employeeId - Employee
    # + walletAddress - Address
    # + now - Time
    # + return - The stored wallet, or an error
    public isolated function saveWallet(types:EmployeeId employeeId, string walletAddress, time:Utc now)
        returns CoinWallet|error;
};

// ---- Pure rules --------------------------------------------------------------------------------------------

# Whether a ledger row may be converted: HELD (not action required, not PAID), not taken by another conversion, and
# for an engagement row, verified at or after `verifiedSince` or cleared by a PO (V027). The repository's candidate
# query adds what one row can't show: a reversed engagement row converts with its reversal (they net to zero), and a
# reversal converts only while the row it reverses is not action required.
#
# + entry - Ledger row
# + verifiedSince - Verification cutoff; `()` = verification not considered
# + return - True when convertible
public isolated function isConvertible(types:LedgerEntry entry, time:Utc? verifiedSince = ()) returns boolean {
    // An expired row (`EXP-`) has a coin_reference too: never convertible.
    if entry.status != types:HELD || entry.coinReference !is () {
        return false;
    }
    if verifiedSince is () || entry.sourceType != types:ENGAGEMENT {
        return true;
    }
    return verificationCurrent(entry, verifiedSince);
}

isolated function pad2(int n) returns string => n < 10 ? "0" + n.toString() : n.toString();

# The month a run at `now` decides: the month before `now`'s, once `conversionDay` 00:00 UTC of `now`'s month has
# come; `()` before that (the month is not decided yet). A day outside 1-28 falls back to the default.
#
# + now - Run time
# + conversionDay - `coin.conversion_day`
# + return - The month, or `()` when not due
public isolated function conversionMonth(time:Utc now, int conversionDay) returns CoinMonth? {
    int day = conversionDay >= 1 && conversionDay <= LAST_CONVERSION_DAY ? conversionDay : DEFAULT_CONVERSION_DAY;
    time:Civil c = time:utcToCivil(now);
    time:Utc|time:Error thisMonth = utcMidnight(c.year, c.month, 1);
    time:Utc|time:Error cutoff = utcMidnight(c.year, c.month, day);
    int py = c.month == 1 ? c.year - 1 : c.year;
    int pm = c.month == 1 ? 12 : c.month - 1;
    time:Utc|time:Error lastMonth = utcMidnight(py, pm, 1);
    if thisMonth is time:Error || cutoff is time:Error || lastMonth is time:Error || types:isBefore(now, cutoff) {
        return ();
    }
    return {period: string `${py}-${pad2(pm)}`, 'start: lastMonth, end: thisMonth, cutoff};
}

# The date `conversionDay` of the month after `now`'s, `YYYY-MM-DD`: when the points earned this month convert.
#
# + now - Time
# + conversionDay - `coin.conversion_day`
# + return - The date
public isolated function nextConversionDate(time:Utc now, int conversionDay) returns string {
    int day = conversionDay >= 1 && conversionDay <= LAST_CONVERSION_DAY ? conversionDay : DEFAULT_CONVERSION_DAY;
    time:Civil c = time:utcToCivil(now);
    int y = c.month == 12 ? c.year + 1 : c.year;
    int m = c.month == 12 ? 1 : c.month + 1;
    return string `${y}-${pad2(m)}-${pad2(day)}`;
}

isolated function utcMidnight(int year, int month, int day) returns time:Utc|time:Error =>
    time:utcFromCivil({year, month, day, hour: 0, minute: 0, second: 0, utcOffset: {hours: 0, minutes: 0}});

# Plans one employee's month under the monthly rule: when the month's points reach the threshold, all of them convert
# at the rate (truncated to whole cents), within the person cap and what is left of the run cap; nothing carries.
#
# + candidate - What the employee brings (their month's rows)
# + settings - Rate, threshold and caps
# + runRemaining - Coins left under the run cap; `()` = not counted (an employee without a wallet gets nothing now)
# + return - The plan, or `()` when the month is below the threshold or nothing is due
public isolated function planMonth(CoinCandidate candidate, CoinSettings settings, decimal? runRemaining)
        returns CoinPlan? => planBucket(candidate, settings, runRemaining, RULE_MONTHLY_THRESHOLD);

# Plans one employee's catch-up: their points earned before the cutover plus an old carry, one bucket under the same
# threshold and rate as a month.
#
# + candidate - What the employee brings (earlier rows and `carryIn`)
# + settings - Rate, threshold and caps
# + runRemaining - Coins left under the run cap; `()` = not counted
# + return - The plan, or `()` when the bucket is below the threshold or nothing is due
public isolated function planCatchUp(CoinCandidate candidate, CoinSettings settings, decimal? runRemaining)
        returns CoinPlan? => planBucket(candidate, settings, runRemaining, RULE_CATCH_UP);

isolated function planBucket(CoinCandidate candidate, CoinSettings settings, decimal? runRemaining, CoinRule rule)
        returns CoinPlan? {
    if settings.blockPoints <= 0 || !isCoinAmount(settings.blockCoins) {
        return ();
    }
    int rowPoints = 0;
    foreach ConvertibleRow r in candidate.rows {
        rowPoints += r.points;
    }
    int carryIn = rule == RULE_CATCH_UP && candidate.carryIn > 0 ? candidate.carryIn : 0;
    int points = rowPoints + carryIn;
    int threshold = settings.monthThresholdPoints < 1 ? 1 : settings.monthThresholdPoints;
    if points < threshold {
        return ();
    }
    decimal coins = wholeCents(<decimal>points * settings.blockCoins / <decimal>settings.blockPoints);
    decimal personCap = wholeCents(settings.maxCoinsPerPerson);
    if personCap < coins {
        coins = personCap;
    }
    if runRemaining is decimal {
        decimal runCap = wholeCents(runRemaining);
        if runCap < coins {
            coins = runCap;
        }
    }
    if coins <= 0d {
        return ();
    }
    return {
        employeeId: candidate.employeeId,
        pointsIn: rowPoints,
        carryIn,
        coins,
        carryOut: 0,
        blockPoints: settings.blockPoints,
        blockCoins: settings.blockCoins,
        references: from ConvertibleRow r in candidate.rows select r.reference,
        walletAddress: candidate.walletAddress,
        rule
    };
}

# A Coin amount truncated to whole cents (never rounded up); 0 for a negative amount.
#
# + amount - Coins
# + return - Whole cents
isolated function wholeCents(decimal amount) returns decimal =>
    amount <= 0d ? 0d : (amount * 100d).floor() / 100d;

# Most decimal places of a Coin amount Amplify uses (the Coins service takes up to `coins:AMOUNT_PLACES`).
public const int COIN_PLACES = 2;

# Whether an amount is a usable Coin amount: more than 0 with at most `COIN_PLACES` decimal places.
#
# + amount - Coins
# + return - True when usable
public isolated function isCoinAmount(decimal amount) returns boolean {
    decimal cents = amount * 100d;
    return amount > 0d && cents == cents.floor();
}

# When a FAILED issue may be retried in the same period: 15 minutes, doubling per attempt, at most a day.
#
# + attempts - Attempts so far (1 after the first)
# + now - Failure time
# + return - Earliest retry
public isolated function retryAt(int attempts, time:Utc now) returns time:Utc {
    decimal delay = RETRY_BASE_SECONDS;
    int n = attempts;
    while n > 1 && delay < RETRY_MAX_SECONDS {
        delay *= 2d;
        n -= 1;
    }
    return time:utcAddSeconds(now, delay < RETRY_MAX_SECONDS ? delay : RETRY_MAX_SECONDS);
}

# A new `CNV-` reference.
#
# + return - Reference
public isolated function newCoinReference() returns string => COIN_REFERENCE_PREFIX + types:newUuidV7();

# A new reference for an issue of `rule`: `CNV-EARLIER-…` for the catch-up, else `CNV-…`.
#
# + rule - The issue's rule
# + return - Reference
public isolated function newIssueReference(CoinRule rule) returns string =>
    rule == RULE_CATCH_UP ? CATCH_UP_REFERENCE_PREFIX + types:newUuidV7() : newCoinReference();

# Whether two decimal amounts are equal (`"10"` and `"10.000000000"` are).
#
# + amount - Amount as the service sent it
# + coins - Coins
# + return - True when equal
public isolated function sameAmount(string amount, decimal coins) returns boolean {
    decimal|error d = decimal:fromString(amount.trim());
    return d is decimal && d == coins;
}

# A wallet address as the screens show it: the first 6 and last 4 characters (`0x12ab…9f3c`).
#
# + address - Wallet address
# + return - Masked address
public isolated function maskWallet(string address) returns string {
    string a = address.trim();
    if a.length() <= 10 {
        return a.length() <= 4 ? "…" : a.substring(0, 2) + "…";
    }
    return a.substring(0, 6) + "…" + a.substring(a.length() - 4);
}

# Settlement change on one ledger row: only the settlement columns move, every fact stays. `PAID` comes only from a
# conversion (it names the `CNV-` reference) and only to a HELD row; a PAID row is final.
#
# + entry - Ledger row
# + status - `HELD`, `PAID`, or `()` for action required
# + now - Change time
# + coinReference - The conversion's `CNV-` reference (required for `PAID`)
# + return - The row with new settlement fields, `ALREADY_PAID`, or `PAID_NOT_ALLOWED`
public isolated function changeSettlement(types:LedgerEntry entry, types:LedgerStatus? status, time:Utc now,
        string? coinReference = ()) returns types:LedgerEntry|types:DomainError {
    if entry.status == types:PAID {
        return types:domainError(types:ERR_ALREADY_PAID, "These points became Coins and can't change");
    }
    types:LedgerEntry changed = entry.clone();
    if status == types:PAID {
        if entry.status != types:HELD {
            return types:domainError(types:ERR_PAID_NOT_ALLOWED, "Only HELD points convert to Coins");
        }
        if coinReference is () || !coinReference.startsWith(COIN_REFERENCE_PREFIX) {
            return types:domainError(types:ERR_PAID_NOT_ALLOWED, "A payout names the conversion that paid it");
        }
        changed.paidAt = now;
        changed.coinReference = coinReference;
    }
    changed.status = status;
    changed.statusChangedAt = now;
    return changed;
}

// ---- Use cases ---------------------------------------------------------------------------------------------

# One conversion run (`POST /coins/convert`). The caller holds the conversion lock; re-running a period sends nothing
# for its SENT issues.
#
# + repo - Conversion repository
# + port - Coins service
# + settings - Rate, caps, schedule, switch
# + options - Limits and correlation id
# + now - Run time (every row the run writes carries it)
# + return - What was done, or a repository error (the run row stays RUNNING; the next run reopens it)
public isolated function convertCoins(CoinRepository repo, coins:CoinsPort port, CoinSettings settings,
        ConvertOptions options, time:Utc now) returns CoinRunReport|error {
    if !settings.walletsEnabled {
        return {status: RUN_WALLETS_OFF};
    }
    CoinMonth? due = conversionMonth(now, settings.conversionDay);
    if due is () {
        return {status: RUN_NOT_DUE};
    }
    CoinMonth month = due;
    string period = month.period;
    CoinRun run = check repo.openRun(period, now);
    CoinRunReport report = {status: RUN_DONE, period};
    string? cid = options.correlationId;

    coins:MasterBalance|coins:CoinsError master = port.masterBalance(cid);
    if master is coins:CoinsError {
        log:printWarn("Coins conversion: master balance unavailable", errorCode = master.detail().code);
        return stop(repo, run, report, STOP_COINS_UNAVAILABLE, now);
    }

    // 1. Settle what earlier runs left open, before anything new goes out.
    check reconcileOpen(repo, port, master.walletAddress, options, now, report);

    // 2. The one-time catch-up: recorded by the first run that decides a month, done in that month's window only.
    // Outside it, the months before this one are closed.
    CatchUp catchUp = check repo.openCatchUp(month.'start, now);
    boolean catchingUp = catchUp.coversBefore == month.'start;
    if !catchingUp {
        report.expired += check repo.expireBefore(month.'start, now);
    }

    // Employees with an issue still open are passed over: their rows are tagged and nothing is resent.
    map<boolean> open = {};
    foreach CoinIssue i in check repo.openIssues() {
        open[i.employeeId] = true;
    }
    map<boolean> held = check repo.backedOff(now);
    time:Utc? cutoff = settings.verificationEnabled ? verifiedSince(settings, now) : ();
    decimal started = time:monotonicNow();
    string balance = master.balance;

    if catchingUp {
        report.catchUp = true;
        CoinRun catchUpRun = {id: catchUp.id, period: CATCH_UP_PERIOD};
        int sentBefore = report.sent;
        BucketOutcome earlier = check decideBucket(repo, port, settings, options, now, report, catchUpRun,
                check repo.catchUpCandidates(month.'start, cutoff), open, held, RULE_CATCH_UP, balance, started);
        report.catchUpSent = report.sent - sentBefore;
        string? why = earlier.stopReason;
        if why is string {
            _ = check repo.finishRun(catchUp.id, RUN_STOPPED, why, now);
            return stop(repo, run, report, why, now);
        }
        if report.status == RUN_PARTIAL {
            _ = check repo.finishRun(catchUp.id, RUN_PARTIAL, (), now);
            report.totals = check repo.finishRun(run.id, RUN_PARTIAL, (), now);
            return report;
        }
        report.expired += check repo.expireCatchUp(catchUp.id, month.'start, earlier.undecided, now);
        _ = check repo.finishRun(catchUp.id, RUN_DONE, (), now);
        // The catch-up spent from the master wallet: the month is checked against what is left.
        coins:MasterBalance|coins:CoinsError after = port.masterBalance(cid);
        if after is coins:CoinsError {
            log:printWarn("Coins conversion: master balance unavailable", errorCode = after.detail().code);
            return stop(repo, run, report, STOP_COINS_UNAVAILABLE, now);
        }
        balance = after.balance;
    }

    // 3. The month just ended.
    BucketOutcome thisMonth = check decideBucket(repo, port, settings, options, now, report, run,
            check repo.candidates(month, cutoff), open, held, RULE_MONTHLY_THRESHOLD, balance, started);
    string? stopReason = thisMonth.stopReason;
    if stopReason is string {
        return stop(repo, run, report, stopReason, now);
    }
    if report.status == RUN_DONE {
        // Everyone was planned: the month's rows that can no longer be paid are closed now.
        report.expired += check repo.expireMonth(month, run.id, thisMonth.undecided, now);
    }
    report.totals = check repo.finishRun(run.id, report.status, (), now);
    return report;
}

# What deciding one bucket (the catch-up, or the month) left.
type BucketOutcome record {|
    # Why the run must stop, else `()`
    string? stopReason;
    # Employees passed over without a decision
    string[] undecided;
|};

# Plans and sends one bucket in its run: the catch-up (`RULE_CATCH_UP`) or the month. Within the person cap and the
# run cap of that run, all or nothing against the master balance, one employee at a time; sets `report.status` to
# PARTIAL at the time limit.
#
# + repo - Conversion repository
# + port - Coins service
# + settings - Rate, threshold and caps
# + options - Limits and correlation id
# + now - Run time
# + report - Counts, updated here
# + run - The bucket's run
# + candidates - Its candidates
# + open - Employees with an open issue
# + held - Employees in a back-off
# + rule - `RULE_CATCH_UP` or `RULE_MONTHLY_THRESHOLD`
# + balance - The master wallet's balance, as the service answered it
# + started - When the run started (`time:monotonicNow`)
# + return - The outcome, or a repository error
isolated function decideBucket(CoinRepository repo, coins:CoinsPort port, CoinSettings settings, ConvertOptions options,
        time:Utc now, CoinRunReport report, CoinRun run, CoinCandidate[] candidates, map<boolean> open,
        map<boolean> held, CoinRule rule, string balance, decimal started) returns BucketOutcome|error {
    map<CoinIssue> existing = check repo.issuesOf(run.id);
    decimal runRemaining = settings.maxCoinsPerRun - check repo.committedCoins(run.id);
    CoinPlan[] sends = [];
    CoinPlan[] noWallet = [];
    // Passed over without a decision: their bucket stays open for a later run of the same window.
    string[] undecided = [];
    foreach CoinCandidate c in candidates {
        if options.notInDirectory.hasKey(c.employeeId) {
            report.notInDirectory += 1;
            continue;
        }
        CoinIssue? ex = existing[c.employeeId];
        if open.hasKey(c.employeeId) || held.hasKey(c.employeeId) || (ex is CoinIssue && !retryDue(ex, now)) {
            report.passedOver += 1;
            if ex is () {
                undecided.push(c.employeeId);
            }
            continue;
        }
        if c.walletAddress is () {
            CoinPlan? p = planBucket(c, settings, (), rule);
            if p is CoinPlan {
                noWallet.push(p);
            }
            continue;
        }
        CoinPlan? p = planBucket(c, settings, runRemaining, rule);
        if p is CoinPlan {
            runRemaining -= p.coins;
            sends.push(p);
        } else if planBucket(c, settings, (), rule) is CoinPlan {
            // Due, but the run cap is spent: not decided. The bucket stays open for a rerun once the cap is raised.
            report.passedOver += 1;
            undecided.push(c.employeeId);
        }
    }

    // No partial sends: the master wallet must cover the whole bucket.
    decimal total = 0;
    foreach CoinPlan p in sends {
        total += p.coins;
    }
    decimal|error have = decimal:fromString(balance.trim());
    if have is error || have < total {
        log:printWarn("Coins conversion stopped: the master wallet can't cover the run", coinsDue = total,
                period = run.period);
        return {stopReason: STOP_INSUFFICIENT_BALANCE, undecided};
    }

    foreach CoinPlan p in noWallet {
        check repo.skipNoWallet(p, run.id, now);
        report.skippedNoWallet += 1;
    }

    foreach CoinPlan p in sends {
        if time:monotonicNow() - started > options.maxSeconds {
            report.status = RUN_PARTIAL;
            break;
        }
        string? stopReason = check sendOne(repo, port, p, run.id, options.correlationId, now, report, undecided);
        if stopReason is string {
            return {stopReason, undecided};
        }
    }
    return {stopReason: (), undecided};
}

# Captures the signed-in employee's wallet from the Coins service: their default wallet, else the first.
#
# + repo - Wallet repository
# + port - Coins service
# + employeeId - The caller
# + userAssertion - The caller's token, forwarded to the service
# + correlationId - Correlation id
# + now - Time
# + return - The stored wallet, `()` when the service lists no wallet for the person, a `coins:CoinsError`, or a
# repository error
public isolated function captureWallet(CoinWalletRepository repo, coins:CoinsPort port, types:EmployeeId employeeId,
        string userAssertion, string? correlationId, time:Utc now) returns CoinWallet|coins:CoinsError|error? {
    coins:Wallet[] wallets = check port.walletsOf(userAssertion, correlationId);
    if wallets.length() == 0 {
        return ();
    }
    coins:Wallet chosen = wallets[0];
    foreach coins:Wallet w in wallets {
        if w.isDefault {
            chosen = w;
            break;
        }
    }
    return repo.saveWallet(employeeId, chosen.address, now);
}

# Whether an issue of this run may be planned again: skipped for a wallet, or FAILED and its retry is due.
#
# + issue - The employee's issue in this run
# + now - Run time
# + return - True when it may be planned again
isolated function retryDue(CoinIssue issue, time:Utc now) returns boolean {
    if issue.status == COIN_SKIPPED_NO_WALLET {
        return true;
    }
    if issue.status != COIN_FAILED {
        return false;
    }
    time:Utc? next = issue.nextAttemptAt;
    return next is () || !types:isBefore(now, next);
}

# Steps 1-3 for one employee.
#
# + repo - Conversion repository
# + port - Coins service
# + plan - Plan with a wallet
# + runId - Run
# + cid - Correlation id
# + now - Run time
# + report - Counts, updated here
# + undecided - Employees the run passes over without a decision, added to here
# + return - A stop reason when the run must stop, else `()`; an error when an outcome could not be recorded
isolated function sendOne(CoinRepository repo, coins:CoinsPort port, CoinPlan plan, string runId, string? cid,
        time:Utc now, CoinRunReport report, string[] undecided) returns string?|error {
    CoinIssue|error issue = repo.begin(plan, runId, now);
    if issue is error {
        // Rows changed under the plan (a reversal, a PO flag): nothing written, the next run plans again.
        log:printWarn("Coins conversion: issue not started", 'error = resilience:loggable(issue));
        report.passedOver += 1;
        undecided.push(plan.employeeId);
        return;
    }
    coins:Transfer|coins:CoinsError sent = port.transfer(<string>plan.walletAddress, plan.coins, cid);
    if sent is coins:Transfer {
        error? marked = repo.markSent(issue, sent.reference, now);
        if marked is error {
            // The Coins moved; the issue stays PENDING with its rows tagged and the next run reconciles it as SENT.
            log:printError("Coins sent but not recorded; the next run reconciles it", resilience:loggable(marked));
        }
        report.sent += 1;
        report.coinsSent += plan.coins;
        return;
    }
    coins:CoinsErrorDetail d = sent.detail();
    if d.delivered == "UNKNOWN" {
        check repo.markUnknown(issue, d.code, now);
        report.unknown += 1;
        log:printWarn("Coins transfer outcome unknown; reconciled on the next run", errorCode = d.code);
        return STOP_OUTCOME_UNKNOWN;
    }
    check repo.markFailed(issue, d.code, retryAt(issue.attempts, now), now);
    report.failed += 1;
    log:printWarn("Coins transfer refused", errorCode = d.code, httpStatus = d.httpStatus);
    if d.code == coins:INSUFFICIENT_FUNDS {
        return STOP_INSUFFICIENT_BALANCE;
    }
    if d.code == coins:UNAVAILABLE || d.code == coins:UNAUTHORIZED || d.code == coins:RATE_LIMITED {
        return STOP_COINS_UNAVAILABLE;
    }
    // RECIPIENT_NOT_FOUND, REJECTED: this employee only; the run goes on.
    return;
}

# Reconciles every open issue old enough: one matching transfer -> SENT; more than one -> UNKNOWN with
# `RECONCILE_AMBIGUOUS` for an operator; none -> UNKNOWN with `ERR_NOT_FOUND_YET` and a recheck time (the rows stay
# tagged), and none again once that time has passed -> FAILED with a back-off (the rows convert again in a later run,
# never this one: `backedOff`). So nothing is resent before two searches, a back-off apart, have found no transfer.
#
# + repo - Conversion repository
# + port - Coins service
# + master - Amplify's master wallet
# + options - `reconcileAfterSeconds`, correlation id
# + now - Run time
# + report - Counts, updated here
# + return - A repository error
isolated function reconcileOpen(CoinRepository repo, coins:CoinsPort port, string master, ConvertOptions options,
        time:Utc now, CoinRunReport report) returns error? {
    foreach CoinIssue issue in check repo.openIssues() {
        time:Utc? at = issue.attemptedAt;
        string? wallet = issue.walletAddress;
        if at is () || wallet is () || time:utcDiffSeconds(now, at) < options.reconcileAfterSeconds {
            report.stillOpen += 1;
            continue;
        }
        time:Utc? recheck = issue.nextAttemptAt;
        boolean notFoundBefore = issue.lastErrorCode == ERR_NOT_FOUND_YET;
        if notFoundBefore && recheck is time:Utc && types:isBefore(now, recheck) {
            report.stillOpen += 1;
            continue;
        }
        coins:TransactionPage|coins:CoinsError page = port.searchTransfers({
            fromAddresses: [master],
            toAddresses: [wallet],
            dateFrom: time:utcToString(time:utcAddSeconds(at, -RECONCILE_SKEW_SECONDS)),
            'limit: 100
        }, options.correlationId);
        if page is coins:CoinsError {
            log:printWarn("Coins reconcile: search failed", errorCode = page.detail().code);
            report.stillOpen += 1;
            continue;
        }
        string[] matches = [];
        foreach coins:Transaction t in page.transactions {
            if sameAmount(t.amount, issue.coins) && !check repo.transferTaken(t.reference) {
                matches.push(t.reference);
            }
        }
        if matches.length() == 1 {
            check repo.markSent(issue, matches[0], now);
            report.reconciledSent += 1;
        } else if matches.length() == 0 && page.total <= page.transactions.length() && !notFoundBefore {
            // First empty search: keep the rows tagged and look again after the back-off, in case the service lists
            // the transfer late.
            check repo.markUnknown(issue, ERR_NOT_FOUND_YET, now, retryAt(issue.attempts, now));
            report.stillOpen += 1;
        } else if matches.length() == 0 && page.total <= page.transactions.length() {
            // Second empty search, a back-off after the first: nothing moved. The rows go back, and the back-off
            // keeps them from being sent again in this run (`backedOff`, across periods).
            check repo.markFailed(issue, ERR_NOT_SENT, retryAt(issue.attempts, now), now);
            report.reconciledNotSent += 1;
        } else {
            // Two candidates, or more pages than one search reads: never guess with money.
            if issue.lastErrorCode != ERR_RECONCILE_AMBIGUOUS {
                check repo.markUnknown(issue, ERR_RECONCILE_AMBIGUOUS, now);
            }
            log:printWarn("Coins reconcile ambiguous; an operator decides", candidates = matches.length());
            report.stillOpen += 1;
        }
    }
}

# Closes the run as STOPPED.
#
# + repo - Conversion repository
# + run - Run
# + report - Report to complete
# + reason - Stop reason
# + now - Time
# + return - The report, or a repository error
isolated function stop(CoinRepository repo, CoinRun run, CoinRunReport report, string reason, time:Utc now)
        returns CoinRunReport|error {
    report.status = RUN_STOPPED;
    report.stopReason = reason;
    report.totals = check repo.finishRun(run.id, RUN_STOPPED, reason, now);
    return report;
}
