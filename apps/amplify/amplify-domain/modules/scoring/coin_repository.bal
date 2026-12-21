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

// PostgreSQL implementations of `CoinRepository` and `CoinWalletRepository` (V026, ADR-048). Reads and writes only the
// scoring context's tables: `scoring_coin_*` and the ledger's settlement columns (`status`, `status_changed_at`,
// `paid_at`, `coin_reference`; the V021 guard refuses anything else, and V026 makes a PAID row final).

import amplify_common.types;
import amplify_domain.store;

import ballerina/sql;
import ballerina/time;
import ballerinax/postgresql;

const string ISSUE_TABLE = "scoring_coin_issue";

type IssueRow record {|
    string id;
    string run_id;
    string employee_id;
    int points_in;
    int carry_in;
    decimal coins;
    int carry_out;
    string? wallet_address;
    string reference;
    string? transfer_reference;
    string status;
    int attempts;
    string? last_error_code;
    time:Utc? next_attempt_at;
    time:Utc? attempted_at;
|};

type WalletRow record {|
    string employee_id;
    string wallet_address;
    time:Utc captured_at;
|};

# `CoinRepository` over PostgreSQL. The conversion runs on the jobs' own single connection, under its advisory lock.
public isolated class PgCoinRepository {
    *CoinRepository;

    private final postgresql:Client db;
    private final store:Actor & readonly actor;

    # + db - Client
    # + actor - Who the writes are for (audit)
    public isolated function init(postgresql:Client db, store:Actor actor = store:SYSTEM) {
        self.db = db;
        self.actor = actor.cloneReadOnly();
    }

    public isolated function openRun(string period, time:Utc now) returns CoinRun|error {
        CoinRun run = check self.db->queryRow(`
            INSERT INTO scoring_coin_run (period, status, started_at)
            VALUES (${period}, 'RUNNING', CAST(${store:ts(now)} AS timestamptz))
            ON CONFLICT (period) DO UPDATE
                SET status = 'RUNNING', stop_reason = NULL, started_at = EXCLUDED.started_at, finished_at = NULL
            RETURNING id::text AS id, period`);
        return run;
    }

    public isolated function openIssues() returns CoinIssue[]|error =>
        self.issues(sql:queryConcat(`SELECT `, issueColumns(), ` FROM scoring_coin_issue
                     WHERE status IN ('PENDING', 'UNKNOWN') ORDER BY attempted_at NULLS FIRST, id`));

    public isolated function backedOff(time:Utc now) returns map<boolean>|error {
        stream<record {|string employee_id;|}, error?> rows = self.db->query(`
            SELECT DISTINCT employee_id FROM scoring_coin_issue
            WHERE status = 'FAILED' AND next_attempt_at > CAST(${store:ts(now)} AS timestamptz)`);
        map<boolean> held = {};
        check from var r in rows
            do {
                held[r.employee_id] = true;
            };
        return held;
    }

    public isolated function issuesOf(string runId) returns map<CoinIssue>|error {
        CoinIssue[] rows = check self.issues(sql:queryConcat(`SELECT `, issueColumns(), ` FROM scoring_coin_issue
                                              WHERE run_id = CAST(${runId} AS uuid)`));
        return map from CoinIssue i in rows select [i.employeeId, i];
    }

    public isolated function candidates(CoinMonth month, time:Utc? verifiedSince) returns CoinCandidate[]|error {
        // Today's eligibility, unchanged (`isConvertible` per row, and the V027 pairs: a reversed engagement row goes
        // only with its reversal, both HELD and unclaimed, so the pair nets to zero; a reversal set action required keeps
        // the original out; a reversal waits while the row it reverses is action required. Verification off (`()`):
        // every HELD engagement row converts). The monthly rule only adds the month: a row counts in the month it was
        // earned (`created_at`, UTC), and a reversal of points not paid counts with the row it reverses, so a pair
        // stays in one month. Oldest waiting first: the run cap, when it bites, serves them first.
        boolean checkVerification = verifiedSince is time:Utc;
        string? since = store:ts(verifiedSince is time:Utc ? verifiedSince : time:utcNow());
        stream<record {|string employee_id; string reference; int points;|}, error?> rows = self.db->query(
                sql:queryConcat(convertibleRows(checkVerification, since), `
              AND `, earnedAt(), ` >= CAST(${store:ts(month.'start)} AS timestamptz)
              AND `, earnedAt(), ` < CAST(${store:ts(month.end)} AS timestamptz)
            ORDER BY l.created_at, l.reference`));
        map<CoinCandidate> byEmployee = {};
        string[] arrival = [];
        check from var r in rows
            do {
                CoinCandidate? c = byEmployee[r.employee_id];
                if c is () {
                    byEmployee[r.employee_id] = {employeeId: r.employee_id, carryIn: 0,
                        rows: [{reference: r.reference, points: r.points}], walletAddress: ()};
                    arrival.push(r.employee_id);
                } else {
                    c.rows.push({reference: r.reference, points: r.points});
                }
            };
        check self.addWallets(byEmployee);
        return from string id in arrival select <CoinCandidate>byEmployee[id];
    }

    # Sets each candidate's captured wallet.
    #
    # + byEmployee - Candidates by employee, updated here
    # + return - An error on failure
    private isolated function addWallets(map<CoinCandidate> byEmployee) returns error? {
        stream<record {|string employee_id; string wallet_address;|}, error?> wallets = self.db->query(`
            SELECT employee_id, wallet_address FROM scoring_coin_wallet`);
        check from var w in wallets
            do {
                CoinCandidate? c = byEmployee[w.employee_id];
                if c is CoinCandidate {
                    c.walletAddress = w.wallet_address;
                }
            };
    }

    public isolated function openCatchUp(time:Utc coversBefore, time:Utc now) returns CatchUp|error {
        // The first call records the cutover; every later one reads it back unchanged (one row, period CATCHUP).
        _ = check self.db->execute(`
            INSERT INTO scoring_coin_run (period, status, started_at, covers_before)
            VALUES (${CATCH_UP_PERIOD}, 'RUNNING', CAST(${store:ts(now)} AS timestamptz),
                    CAST(${store:ts(coversBefore)} AS timestamptz))
            ON CONFLICT (period) DO NOTHING`);
        record {|string id; time:Utc covers_before;|} row = check self.db->queryRow(`
            SELECT id::text AS id, covers_before FROM scoring_coin_run WHERE period = ${CATCH_UP_PERIOD}`);
        return {id: row.id, coversBefore: row.covers_before};
    }

    public isolated function catchUpCandidates(time:Utc before, time:Utc? verifiedSince)
            returns CoinCandidate[]|error {
        boolean checkVerification = verifiedSince is time:Utc;
        string? since = store:ts(verifiedSince is time:Utc ? verifiedSince : time:utcNow());
        stream<record {|string employee_id; string reference; int points;|}, error?> rows = self.db->query(
                sql:queryConcat(convertibleRows(checkVerification, since), `
              AND `, earnedAt(), ` < CAST(${store:ts(before)} AS timestamptz)
            ORDER BY l.created_at, l.reference`));
        map<CoinCandidate> byEmployee = {};
        string[] arrival = [];
        check from var r in rows
            do {
                CoinCandidate? c = byEmployee[r.employee_id];
                if c is () {
                    byEmployee[r.employee_id] = {employeeId: r.employee_id, carryIn: 0,
                        rows: [{reference: r.reference, points: r.points}], walletAddress: ()};
                    arrival.push(r.employee_id);
                } else {
                    c.rows.push({reference: r.reference, points: r.points});
                }
            };
        // An old carry (`openCarries`): counted in until the catch-up settles the person, paid or closed under the
        // target.
        stream<record {|string employee_id; int carry_out;|}, error?> carries = self.db->query(openCarries());
        string[] carryOnly = [];
        check from var r in carries
            do {
                if r.carry_out > 0 {
                    CoinCandidate? c = byEmployee[r.employee_id];
                    if c is CoinCandidate {
                        c.carryIn = r.carry_out;
                    } else {
                        byEmployee[r.employee_id] = {employeeId: r.employee_id, carryIn: r.carry_out, rows: [],
                            walletAddress: ()};
                        carryOnly.push(r.employee_id);
                    }
                }
            };
        check self.addWallets(byEmployee);
        return from string id in [...carryOnly, ...arrival] select <CoinCandidate>byEmployee[id];
    }

    public isolated function expireCatchUp(string runId, time:Utc before, string[] undecided,
            CoinQualification qualification, time:Utc now) returns int|error {
        final readonly & time:Utc b = before.cloneReadOnly();
        final readonly & string[] keep = undecided.cloneReadOnly();
        final readonly & time:Utc at = now.cloneReadOnly();
        final readonly & CoinQualification q = qualification.cloneReadOnly();
        anydata|error n = store:inTransactionValue(isolated function () returns int|error =>
                self.expireTx(sql:queryConcat(`
                    e.earned_at < CAST(${store:ts(b)} AS timestamptz)
                    AND NOT (e.employee_id = ANY(CAST(${store:arrayLiteral(keep)} AS text[])))
                    AND e.employee_id NOT IN `, qualifiedNow(q, runId, `< CAST(${store:ts(b)} AS timestamptz)`, true), `
                    AND NOT EXISTS (SELECT 1 FROM scoring_coin_issue i
                                    WHERE i.employee_id = e.employee_id
                                      AND ((i.run_id = CAST(${runId} AS uuid) AND i.status <> 'SENT')
                                           OR i.status IN ('PENDING', 'UNKNOWN')
                                           OR (i.status = 'FAILED'
                                               AND i.next_attempt_at > CAST(${store:ts(at)} AS timestamptz))))`),
                    "catch-up", time:utcToString(b), at));
        return n is error ? n : n.ensureType();
    }

    public isolated function openMonths(time:Utc after, time:Utc before) returns string[]|error {
        stream<record {|string period;|}, error?> rows = self.db->query(sql:queryConcat(`
            SELECT DISTINCT to_char(e.earned_at AT TIME ZONE 'UTC', 'YYYY-MM') AS period
              FROM `, unpaidRows(), ` e
             WHERE e.earned_at >= CAST(${store:ts(after)} AS timestamptz)
               AND e.earned_at < CAST(${store:ts(before)} AS timestamptz)
             ORDER BY 1`));
        return from var r in rows select r.period;
    }

    public isolated function findRun(string period) returns CoinRun|error? {
        CoinRun|error run = self.db->queryRow(`
            SELECT id::text AS id, period FROM scoring_coin_run WHERE period = ${period}`);
        if run is error {
            return store:isNoRows(run) ? () : run;
        }
        return run;
    }

    public isolated function expireMonth(CoinMonth month, string runId, string[] undecided,
            CoinQualification qualification, time:Utc now) returns int|error {
        final readonly & CoinMonth m = month.cloneReadOnly();
        final readonly & string[] keep = undecided.cloneReadOnly();
        final readonly & time:Utc at = now.cloneReadOnly();
        final readonly & CoinQualification q = qualification.cloneReadOnly();
        anydata|error n = store:inTransactionValue(isolated function () returns int|error =>
                self.expireTx(sql:queryConcat(`
                    e.earned_at >= CAST(${store:ts(m.'start)} AS timestamptz)
                    AND e.earned_at < CAST(${store:ts(m.end)} AS timestamptz)
                    AND NOT (e.employee_id = ANY(CAST(${store:arrayLiteral(keep)} AS text[])))
                    AND e.employee_id NOT IN `, qualifiedNow(q, runId, sql:queryConcat(`>= CAST(${store:ts(m.'start)} AS timestamptz)
                        AND `, earnedAt(), ` < CAST(${store:ts(m.end)} AS timestamptz)`), false), `
                    AND NOT EXISTS (SELECT 1 FROM scoring_coin_issue i
                                    WHERE i.employee_id = e.employee_id
                                      AND ((i.run_id = CAST(${runId} AS uuid) AND i.status <> 'SENT')
                                           OR i.status IN ('PENDING', 'UNKNOWN')
                                           OR (i.status = 'FAILED'
                                               AND i.next_attempt_at > CAST(${store:ts(at)} AS timestamptz))))`),
                    "month", m.period, at));
        return n is error ? n : n.ensureType();
    }

    # Inside a gated transaction: marks the matching unpaid, untaken rows `EXP-<month earned>` and writes one audit row.
    # A row's month is its `created_at` month, or for a reversal of points not paid, the reversed row's.
    #
    # + condition - Extra condition on `e` (`earned_at`, `employee_id`)
    # + scope - `month` or `catch-up`, for the audit
    # + bound - The month or bound, for the audit
    # + now - Time
    # + return - Rows marked, or an error
    private isolated function expireTx(sql:ParameterizedQuery condition, string scope, string bound, time:Utc now)
            returns int|error {
        int marked = 0;
        transaction {
            sql:ExecutionResult r = check self.db->execute(sql:queryConcat(`
                UPDATE scoring_points_ledger l
                   SET coin_reference = CASE
                           WHEN e.earned_at < (SELECT covers_before FROM scoring_coin_run WHERE period = ${CATCH_UP_PERIOD})
                           THEN ${EXPIRED_EARLIER}
                           ELSE ${EXPIRED_PREFIX} || to_char(e.earned_at AT TIME ZONE 'UTC', 'YYYY-MM') END
                  FROM `, unpaidRows(), ` e
                 WHERE l.reference = e.reference AND `, condition));
            marked = r.affectedRowCount ?: 0;
            if marked > 0 {
                check store:writeAudit(self.db, store:auditOf(self.actor, "CoinPointsExpired", LEDGER_TABLE, scope,
                        {scope, bound, rows: marked, at: time:utcToString(now)}));
            }
            check commit;
        }
        return marked;
    }

    public isolated function committedCoins(string runId) returns decimal|error {
        decimal coins = check self.db->queryRow(`
            SELECT coalesce(sum(coins), 0)::numeric FROM scoring_coin_issue
            WHERE run_id = CAST(${runId} AS uuid) AND status IN ('SENT', 'PENDING', 'UNKNOWN')`);
        return coins;
    }

    public isolated function committedByEmployee(string runId) returns map<decimal>|error {
        stream<record {|string employee_id; decimal coins;|}, error?> rows = self.db->query(`
            SELECT employee_id, sum(coins)::numeric AS coins FROM scoring_coin_issue
            WHERE run_id = CAST(${runId} AS uuid) AND status IN ('SENT', 'PENDING', 'UNKNOWN')
            GROUP BY employee_id`);
        map<decimal> byEmployee = {};
        check from var r in rows
            do {
                byEmployee[r.employee_id] = r.coins;
            };
        return byEmployee;
    }

    public isolated function transferTaken(string transferReference) returns boolean|error {
        boolean taken = check self.db->queryRow(`
            SELECT EXISTS (SELECT 1 FROM scoring_coin_issue WHERE transfer_reference = ${transferReference})`);
        return taken;
    }

    public isolated function begin(CoinPlan plan, string runId, time:Utc now) returns CoinIssue|error {
        final readonly & CoinPlan p = plan.cloneReadOnly();
        final readonly & time:Utc at = now.cloneReadOnly();
        anydata|error issue = store:inTransactionValue(isolated function () returns CoinIssue|error =>
                self.beginTx(p, runId, at));
        return issue is error ? issue : issue.cloneWithType();
    }

    private isolated function beginTx(CoinPlan plan, string runId, time:Utc now) returns CoinIssue|error {
        CoinIssue? started = ();
        transaction {
            string? wallet = plan.walletAddress;
            if wallet is () {
                fail error("A transfer needs a wallet");
            }
            // A FAILED or skipped issue of this run is the same conversion tried again (attempts + 1, same reference);
            // a SENT, PENDING or UNKNOWN one is never overwritten (no row comes back).
            IssueRow|error row = self.db->queryRow(sql:queryConcat(`
                INSERT INTO scoring_coin_issue (run_id, employee_id, points_in, carry_in, coins, carry_out, block_points,
                    block_coins, rule, wallet_address, reference, status, attempts, attempted_at, created_at, updated_at)
                VALUES (CAST(${runId} AS uuid), ${plan.employeeId}, ${plan.pointsIn}, ${plan.carryIn}, ${plan.coins},
                    ${plan.carryOut}, ${plan.blockPoints}, ${plan.blockCoins}, ${plan.rule}, ${wallet},
                    ${newIssueReference(plan.rule)}, 'PENDING', 1, CAST(${store:ts(now)} AS timestamptz),
                    CAST(${store:ts(now)} AS timestamptz), CAST(${store:ts(now)} AS timestamptz))
                ON CONFLICT (run_id, employee_id) DO UPDATE
                    SET points_in = EXCLUDED.points_in, carry_in = EXCLUDED.carry_in, coins = EXCLUDED.coins,
                        carry_out = EXCLUDED.carry_out, block_points = EXCLUDED.block_points, rule = EXCLUDED.rule,
                        block_coins = EXCLUDED.block_coins, wallet_address = EXCLUDED.wallet_address, status = 'PENDING',
                        attempts = scoring_coin_issue.attempts + 1, last_error_code = NULL, next_attempt_at = NULL,
                        attempted_at = EXCLUDED.attempted_at, updated_at = EXCLUDED.updated_at
                    WHERE scoring_coin_issue.status IN ('FAILED', 'SKIPPED_NO_WALLET')
                RETURNING `, issueColumns()));
            if row is error {
                fail store:isNoRows(row) ? error("The employee's issue in this run is not open to a retry") : row;
            }
            if plan.references.length() > 0 {
                sql:ExecutionResult tagged = check self.db->execute(sql:queryConcat(`
                    UPDATE scoring_points_ledger SET coin_reference = ${row.reference}
                    WHERE employee_id = ${plan.employeeId} AND status = 'HELD' AND coin_reference IS NULL
                      AND reference IN (`, sql:arrayFlattenQuery(plan.references), `)`));
                if tagged.affectedRowCount != plan.references.length() {
                    fail error("The ledger rows changed since the plan");
                }
            }
            started = check toIssue(row);
            check commit;
        }
        return <CoinIssue>started;
    }

    public isolated function skipNoWallet(CoinPlan plan, string runId, time:Utc now) returns error? {
        _ = check self.db->execute(`
            INSERT INTO scoring_coin_issue (run_id, employee_id, points_in, carry_in, coins, carry_out, block_points,
                block_coins, rule, wallet_address, reference, status, attempts, created_at, updated_at)
            VALUES (CAST(${runId} AS uuid), ${plan.employeeId}, ${plan.pointsIn}, ${plan.carryIn}, ${plan.coins},
                ${plan.carryOut}, ${plan.blockPoints}, ${plan.blockCoins}, ${plan.rule}, NULL, ${newIssueReference(plan.rule)},
                'SKIPPED_NO_WALLET', 0, CAST(${store:ts(now)} AS timestamptz), CAST(${store:ts(now)} AS timestamptz))
            ON CONFLICT (run_id, employee_id) DO UPDATE
                SET points_in = EXCLUDED.points_in, carry_in = EXCLUDED.carry_in, coins = EXCLUDED.coins,
                    carry_out = EXCLUDED.carry_out, block_points = EXCLUDED.block_points, rule = EXCLUDED.rule,
                    block_coins = EXCLUDED.block_coins, wallet_address = NULL, status = 'SKIPPED_NO_WALLET',
                    updated_at = EXCLUDED.updated_at
                WHERE scoring_coin_issue.status IN ('FAILED', 'SKIPPED_NO_WALLET')`);
    }

    public isolated function deferQualified(CoinPlan plan, string runId, time:Utc now) returns error? {
        string? wallet = plan.walletAddress;
        if wallet is () {
            return self.skipNoWallet(plan, runId, now);
        }
        // No rows tagged and no back-off: `begin` takes this row up again (FAILED is open to a retry).
        _ = check self.db->execute(`
            INSERT INTO scoring_coin_issue (run_id, employee_id, points_in, carry_in, coins, carry_out, block_points,
                block_coins, rule, wallet_address, reference, status, attempts, last_error_code, created_at, updated_at)
            VALUES (CAST(${runId} AS uuid), ${plan.employeeId}, ${plan.pointsIn}, ${plan.carryIn}, ${plan.coins},
                ${plan.carryOut}, ${plan.blockPoints}, ${plan.blockCoins}, ${plan.rule}, ${wallet},
                ${newIssueReference(plan.rule)}, 'FAILED', 0, ${ERR_DEFERRED}, CAST(${store:ts(now)} AS timestamptz),
                CAST(${store:ts(now)} AS timestamptz))
            ON CONFLICT (run_id, employee_id) DO NOTHING`);
    }

    public isolated function markSent(CoinIssue issue, string transferReference, time:Utc now) returns error? {
        final readonly & CoinIssue i = issue.cloneReadOnly();
        final readonly & time:Utc at = now.cloneReadOnly();
        return store:inTransaction(isolated function () returns error? => self.markSentTx(i, transferReference, at));
    }

    private isolated function markSentTx(CoinIssue issue, string transferReference, time:Utc now) returns error? {
        transaction {
            // Settlement columns only; the rows are final from here (V026 guard).
            _ = check self.db->execute(`
                UPDATE scoring_points_ledger
                   SET status = 'PAID', paid_at = CAST(${store:ts(now)} AS timestamptz),
                       status_changed_at = CAST(${store:ts(now)} AS timestamptz)
                 WHERE coin_reference = ${issue.reference} AND status = 'HELD'`);
            sql:ExecutionResult sent = check self.db->execute(`
                UPDATE scoring_coin_issue
                   SET status = 'SENT', transfer_reference = ${transferReference},
                       sent_at = CAST(${store:ts(now)} AS timestamptz), last_error_code = NULL, next_attempt_at = NULL,
                       updated_at = CAST(${store:ts(now)} AS timestamptz)
                 WHERE id = CAST(${issue.id} AS uuid) AND status IN ('PENDING', 'UNKNOWN')`);
            if sent.affectedRowCount != 1 {
                fail error("The issue is no longer open");
            }
            check store:writeAudit(self.db, store:auditOf(self.actor, "CoinsIssued", ISSUE_TABLE, issue.id,
                    {employeeId: issue.employeeId, coins: issue.coins, reference: issue.reference, transferReference}));
            check commit;
        }
    }

    public isolated function markFailed(CoinIssue issue, string errorCode, time:Utc nextAttemptAt, time:Utc now)
            returns error? {
        final readonly & CoinIssue i = issue.cloneReadOnly();
        final readonly & time:Utc next = nextAttemptAt.cloneReadOnly();
        final readonly & time:Utc at = now.cloneReadOnly();
        return store:inTransaction(isolated function () returns error? => self.markFailedTx(i, errorCode, next, at));
    }

    private isolated function markFailedTx(CoinIssue issue, string errorCode, time:Utc nextAttemptAt, time:Utc now)
            returns error? {
        transaction {
            // Nothing moved: the rows go back to the pool the next run takes from.
            _ = check self.db->execute(`
                UPDATE scoring_points_ledger SET coin_reference = NULL
                 WHERE coin_reference = ${issue.reference} AND status = 'HELD'`);
            sql:ExecutionResult failed = check self.db->execute(`
                UPDATE scoring_coin_issue
                   SET status = 'FAILED', last_error_code = ${errorCode},
                       next_attempt_at = CAST(${store:ts(nextAttemptAt)} AS timestamptz),
                       updated_at = CAST(${store:ts(now)} AS timestamptz)
                 WHERE id = CAST(${issue.id} AS uuid) AND status IN ('PENDING', 'UNKNOWN')`);
            if failed.affectedRowCount != 1 {
                fail error("The issue is no longer open");
            }
            check store:writeAudit(self.db, store:auditOf(self.actor, "CoinIssueFailed", ISSUE_TABLE, issue.id,
                    {employeeId: issue.employeeId, coins: issue.coins, reference: issue.reference, errorCode}));
            check commit;
        }
    }

    public isolated function markUnknown(CoinIssue issue, string errorCode, time:Utc now, time:Utc? recheckAt = ())
            returns error? {
        final readonly & CoinIssue i = issue.cloneReadOnly();
        final readonly & time:Utc at = now.cloneReadOnly();
        final readonly & time:Utc? recheck = recheckAt.cloneReadOnly();
        return store:inTransaction(isolated function () returns error? => self.markUnknownTx(i, errorCode, at, recheck));
    }

    private isolated function markUnknownTx(CoinIssue issue, string errorCode, time:Utc now, time:Utc? recheckAt)
            returns error? {
        string? recheck = recheckAt is time:Utc ? store:ts(recheckAt) : ();
        transaction {
            sql:ExecutionResult unknown = check self.db->execute(`
                UPDATE scoring_coin_issue
                   SET status = 'UNKNOWN', last_error_code = ${errorCode},
                       next_attempt_at = CAST(${recheck} AS timestamptz),
                       updated_at = CAST(${store:ts(now)} AS timestamptz)
                 WHERE id = CAST(${issue.id} AS uuid) AND status IN ('PENDING', 'UNKNOWN')`);
            if unknown.affectedRowCount != 1 {
                fail error("The issue is no longer open");
            }
            check store:writeAudit(self.db, store:auditOf(self.actor, "CoinIssueUnknown", ISSUE_TABLE, issue.id,
                    {employeeId: issue.employeeId, coins: issue.coins, reference: issue.reference, errorCode}));
            check commit;
        }
    }

    public isolated function finishRun(string runId, string status, string? stopReason, time:Utc now)
            returns CoinRunTotals|error {
        CoinRunTotals totals = check self.db->queryRow(`
            UPDATE scoring_coin_run r
               SET status = CASE WHEN r.period = ${CATCH_UP_PERIOD} AND r.status = 'DONE' THEN 'DONE' ELSE ${status} END,
                   stop_reason = CASE WHEN r.period = ${CATCH_UP_PERIOD} AND r.status = 'DONE' THEN NULL
                                      ELSE ${stopReason} END,
                   finished_at = CAST(${store:ts(now)} AS timestamptz),
                   issues_sent = t.sent, coins_sent = t.coins, issues_failed = t.failed, issues_unknown = t.unknown,
                   issues_skipped = t.skipped
              FROM (SELECT (count(*) FILTER (WHERE status = 'SENT'))::int AS sent,
                           coalesce(sum(coins) FILTER (WHERE status = 'SENT'), 0)::numeric AS coins,
                           (count(*) FILTER (WHERE status = 'FAILED'))::int AS failed,
                           (count(*) FILTER (WHERE status IN ('PENDING', 'UNKNOWN')))::int AS unknown,
                           (count(*) FILTER (WHERE status = 'SKIPPED_NO_WALLET'))::int AS skipped
                      FROM scoring_coin_issue WHERE run_id = CAST(${runId} AS uuid)) t
             WHERE r.id = CAST(${runId} AS uuid)
            RETURNING r.issues_sent AS "issuesSent", r.coins_sent AS "coinsSent", r.issues_failed AS "issuesFailed",
                      r.issues_unknown AS "issuesUnknown", r.issues_skipped AS "issuesSkipped"`);
        return totals;
    }

    isolated function issues(sql:ParameterizedQuery q) returns CoinIssue[]|error {
        stream<IssueRow, error?> rows = self.db->query(q);
        return from IssueRow r in rows select check toIssue(r);
    }
}

# `CoinWalletRepository` over PostgreSQL.
public isolated class PgCoinWalletRepository {
    *CoinWalletRepository;

    private final postgresql:Client db;
    private final store:Actor & readonly actor;

    # + db - Client
    # + actor - Who the writes are for (audit)
    public isolated function init(postgresql:Client db, store:Actor actor = store:SYSTEM) {
        self.db = db;
        self.actor = actor.cloneReadOnly();
    }

    public isolated function walletOf(types:EmployeeId employeeId) returns CoinWallet|error? {
        WalletRow|error row = self.db->queryRow(`
            SELECT employee_id, wallet_address, captured_at FROM scoring_coin_wallet WHERE employee_id = ${employeeId}`);
        if row is error {
            return store:isNoRows(row) ? () : row;
        }
        return {employeeId: row.employee_id, walletAddress: row.wallet_address, capturedAt: row.captured_at};
    }

    public isolated function saveWallet(types:EmployeeId employeeId, string walletAddress, time:Utc now)
            returns CoinWallet|error {
        final readonly & time:Utc at = now.cloneReadOnly();
        anydata|error saved = store:inTransactionValue(isolated function () returns CoinWallet|error =>
                self.saveWalletTx(employeeId, walletAddress, at));
        return saved is error ? saved : saved.cloneWithType();
    }

    private isolated function saveWalletTx(types:EmployeeId employeeId, string walletAddress, time:Utc now)
            returns CoinWallet|error {
        CoinWallet? stored = ();
        transaction {
            // The address before this capture, so the audit row shows a change (masked on both sides).
            string|error previous = self.db->queryRow(`
                SELECT wallet_address FROM scoring_coin_wallet WHERE employee_id = ${employeeId} FOR UPDATE`);
            if previous is error && !store:isNoRows(previous) {
                fail previous;
            }
            string? before = previous is string ? previous : ();
            WalletRow row = check self.db->queryRow(`
                INSERT INTO scoring_coin_wallet (employee_id, wallet_address, captured_at, updated_at)
                VALUES (${employeeId}, ${walletAddress}, CAST(${store:ts(now)} AS timestamptz),
                        CAST(${store:ts(now)} AS timestamptz))
                ON CONFLICT (employee_id) DO UPDATE
                    SET wallet_address = EXCLUDED.wallet_address, updated_at = EXCLUDED.updated_at,
                        captured_at = CASE WHEN scoring_coin_wallet.wallet_address = EXCLUDED.wallet_address
                                           THEN scoring_coin_wallet.captured_at ELSE EXCLUDED.captured_at END
                RETURNING employee_id, wallet_address, captured_at`);
            // The audit keeps masked addresses only: the new one, and the one it replaced, so a change the employee did
            // not make can be traced.
            check store:writeAudit(self.db, store:auditOf(self.actor, "CoinWalletCaptured", "scoring_coin_wallet",
                    employeeId, {
                        walletAddress: maskWallet(walletAddress),
                        previousWalletAddress: before is string ? maskWallet(before) : (),
                        changed: before is string && before != walletAddress
                    }));
            stored = {employeeId: row.employee_id, walletAddress: row.wallet_address, capturedAt: row.captured_at};
            check commit;
        }
        return <CoinWallet>stored;
    }
}

# The points of one employee's month as the conversion counts them (the same rows `candidates` takes: `isConvertible`
# and the V027 pairs, a reversal of unpaid points in its row's month), so the screen's progress to the threshold is the
# figure the conversion decides on. Rows already taken or closed don't count.
#
# + db - Client
# + employeeId - Employee
# + month - The month
# + verifiedSince - As in `candidates`; `()` = no verification needed (`coin.verification_enabled` off)
# + return - The points (can be negative), or an error
public isolated function convertibleMonthPoints(postgresql:Client db, types:EmployeeId employeeId, CoinMonth month,
        time:Utc? verifiedSince) returns int|error {
    boolean checkVerification = verifiedSince is time:Utc;
    string? since = store:ts(verifiedSince is time:Utc ? verifiedSince : time:utcNow());
    int points = check db->queryRow(sql:queryConcat(`SELECT coalesce(sum(c.points), 0)::int FROM (`,
            convertibleRows(checkVerification, since), `
              AND l.employee_id = ${employeeId}
              AND `, earnedAt(), ` >= CAST(${store:ts(month.'start)} AS timestamptz)
              AND `, earnedAt(), ` < CAST(${store:ts(month.end)} AS timestamptz)) c`));
    return points;
}

# Masks the wallet address on coin issues that are settled (SENT, FAILED, SKIPPED_NO_WALLET) and older than
# `retentionDays`: the reconcile needs the full address only while an issue is PENDING or UNKNOWN, and a FAILED issue
# retried in its period is planned again with the captured wallet. The masked form (`0x12ab…9f3c`, the screens' form)
# keeps the row readable for an operator. Erasure deletes the captured wallet; this ends the copy on the issues.
#
# + db - Client
# + retentionDays - Days a settled issue keeps the full address
# + return - Issues masked, or an error
public isolated function maskSettledIssueWallets(postgresql:Client db, int retentionDays) returns int|error {
    sql:ExecutionResult r = check db->execute(`
        UPDATE scoring_coin_issue
           SET wallet_address = CASE WHEN length(btrim(wallet_address)) > 10
                   THEN left(btrim(wallet_address), 6) || '…' || right(btrim(wallet_address), 4)
                   ELSE '…' END
         WHERE status IN ('SENT', 'FAILED', 'SKIPPED_NO_WALLET')
           AND wallet_address IS NOT NULL AND position('…' IN wallet_address) = 0
           AND updated_at < now() - (CAST(${retentionDays} AS int) * interval '1 day')`);
    return r.affectedRowCount ?: 0;
}

# The issue columns every read selects, in `IssueRow` order.
#
# + return - The select list
isolated function issueColumns() returns sql:ParameterizedQuery =>
    `id::text AS id, run_id::text AS run_id, employee_id, points_in, carry_in, coins, carry_out, wallet_address,
     reference, transfer_reference, status, attempts, last_error_code, next_attempt_at, attempted_at`;

isolated function toIssue(IssueRow r) returns CoinIssue|error => {
    id: r.id,
    runId: r.run_id,
    employeeId: r.employee_id,
    pointsIn: r.points_in,
    carryIn: r.carry_in,
    coins: r.coins,
    carryOut: r.carry_out,
    walletAddress: r.wallet_address,
    reference: r.reference,
    transferReference: r.transfer_reference,
    status: check r.status.ensureType(),
    attempts: r.attempts,
    lastErrorCode: r.last_error_code,
    nextAttemptAt: r.next_attempt_at,
    attemptedAt: r.attempted_at
};

# The convertible-row query up to its month bounds: today's eligibility, unchanged (`isConvertible` per row, and the
# V027 pairs: a reversed engagement row goes only with its reversal, both HELD and unclaimed, so the pair nets to zero;
# a reversal set action required keeps the original out; a reversal waits while the row it reverses is action
# required; verification off means every HELD engagement row converts). A reversal of a row a closed month left
# (`EXP-`) never converts: the row it corrects never will. `m` is the row a reversal reverses.
#
# + checkVerification - Whether an engagement row needs a recent verification
# + since - The verification cutoff
# + return - The query, ending in its WHERE clause
isolated function convertibleRows(boolean checkVerification, string? since) returns sql:ParameterizedQuery => `
            SELECT l.employee_id, l.reference, l.points FROM scoring_points_ledger l
            LEFT JOIN scoring_points_ledger m ON m.reference = l.reverses_reference
            WHERE l.status = 'HELD' AND l.coin_reference IS NULL
              AND (l.source_type IN ('EXTERNAL_SHARE', 'ADJUSTMENT')
                   OR (l.source_type = 'REVERSAL'
                       AND EXISTS (SELECT 1 FROM scoring_points_ledger o
                                   WHERE o.reference = l.reverses_reference AND o.status IS NOT NULL
                                     AND (o.coin_reference IS NULL OR o.coin_reference NOT LIKE 'EXP-%')))
                   OR (l.source_type = 'ENGAGEMENT'
                       AND NOT EXISTS (SELECT 1 FROM scoring_points_ledger x
                                       WHERE x.reverses_reference = l.reference AND x.status IS NULL)
                       AND (NOT ${checkVerification}
                            OR l.verification = 'PO_CLEARED'
                            OR (l.verification = 'VERIFIED'
                                AND l.verified_at >= CAST(${since} AS timestamptz))
                            OR EXISTS (SELECT 1 FROM scoring_points_ledger r
                                       WHERE r.reverses_reference = l.reference
                                         AND r.status = 'HELD' AND r.coin_reference IS NULL))))`;

# Every unpaid, untaken ledger row (HELD or action required, no coin reference) with the month it was earned in, as
# `(reference, employee_id, earned_at)`: its `created_at`, or for a reversal of points not paid, the reversed row's.
#
# + return - The subquery, in parentheses
isolated function unpaidRows() returns sql:ParameterizedQuery => `(SELECT u.reference, u.employee_id,
                               CASE WHEN u.source_type = 'REVERSAL' AND o.reference IS NOT NULL
                                         AND o.status IS DISTINCT FROM 'PAID'
                                    THEN o.created_at ELSE u.created_at END AS earned_at
                          FROM scoring_points_ledger u
                          LEFT JOIN scoring_points_ledger o ON o.reference = u.reverses_reference
                         WHERE (u.status = 'HELD' OR u.status IS NULL) AND u.coin_reference IS NULL)`;

# When `l` (with `m`, the row it reverses) was earned: its own `created_at`, or for a reversal of points not paid, the
# reversed row's, so the pair stays in one month.
#
# + return - The expression
isolated function earnedAt() returns sql:ParameterizedQuery =>
    `(CASE WHEN l.source_type = 'REVERSAL' AND m.reference IS NOT NULL AND m.status IS DISTINCT FROM 'PAID'
           THEN m.created_at ELSE l.created_at END)`;

# The old carries the catch-up still counts: the carry_out of each employee's last paid block-rule conversion (V026),
# until the catch-up settles the person. Settled means paid (a SENT catch-up issue), or closed under the target: the
# catch-up is DONE, it holds no issue for the person, and none of their earlier points is still open. Someone it kept
# stays counted, whether by an issue (`deferQualified`, a skip or a failure) or by the rows it left open (qualified
# when the expiry looked again, or not assessed because the directory didn't list them). The catch-up stays DONE once
# it is (`finishRun`), and a closed carry's earlier rows are expired, so a carry it closed never reopens.
#
# + return - The query: `employee_id`, `carry_out`
isolated function openCarries() returns sql:ParameterizedQuery => `
            SELECT DISTINCT ON (i.employee_id) i.employee_id, i.carry_out FROM scoring_coin_issue i
             WHERE i.status = 'SENT' AND i.rule = 'BLOCKS'
               AND NOT EXISTS (SELECT 1 FROM scoring_coin_issue c JOIN scoring_coin_run r ON r.id = c.run_id
                               WHERE r.period = ${CATCH_UP_PERIOD} AND c.employee_id = i.employee_id
                                 AND c.status = 'SENT')
               AND (NOT EXISTS (SELECT 1 FROM scoring_coin_run WHERE period = ${CATCH_UP_PERIOD} AND status = 'DONE')
                    OR EXISTS (SELECT 1 FROM scoring_coin_issue c JOIN scoring_coin_run r ON r.id = c.run_id
                               WHERE r.period = ${CATCH_UP_PERIOD} AND c.employee_id = i.employee_id)
                    OR EXISTS (SELECT 1 FROM scoring_points_ledger u
                                WHERE u.employee_id = i.employee_id AND u.points > 0
                                  AND (u.status = 'HELD' OR u.status IS NULL) AND u.coin_reference IS NULL
                                  AND u.created_at < (SELECT covers_before FROM scoring_coin_run
                                                       WHERE period = ${CATCH_UP_PERIOD})))
             ORDER BY i.employee_id, i.sent_at DESC, i.created_at DESC`;

# The employees whose convertible rows earned in a window (plus, for the catch-up, the old carry it still counts) reach
# the threshold right now: the expiry spares them inside its own transaction, whatever the run decided earlier. Not
# someone this run already paid for the bucket: their issue is final, so a late row of theirs closes.
#
# + q - Threshold and verification cutoff
# + runId - The bucket's run
# + window - The bound(s) on `earnedAt()`, e.g. `< cutover`
# + withCarry - Whether the old block-rule carry counts (the catch-up)
# + return - The subquery, in parentheses
isolated function qualifiedNow(CoinQualification q, string runId, sql:ParameterizedQuery window, boolean withCarry)
        returns sql:ParameterizedQuery {
    time:Utc? verifiedSince = q.verifiedSince;
    boolean checkVerification = verifiedSince is time:Utc;
    string? since = store:ts(verifiedSince is time:Utc ? verifiedSince : time:utcNow());
    // The carry counts as `catchUpCandidates` counts it (`openCarries`).
    sql:ParameterizedQuery carry = withCarry ? sql:queryConcat(`
            UNION ALL
            (`, openCarries(), `)`) : ``;
    return sql:queryConcat(`(SELECT b.employee_id FROM (SELECT x.employee_id, x.points FROM (`,
            convertibleRows(checkVerification, since), `
              AND `, earnedAt(), ` `, window, `) x`, carry, `) b
            WHERE NOT EXISTS (SELECT 1 FROM scoring_coin_issue s
                              WHERE s.run_id = CAST(${runId} AS uuid) AND s.employee_id = b.employee_id
                                AND s.status = 'SENT')
            GROUP BY b.employee_id HAVING sum(b.points) >= ${q.thresholdPoints})`);
}
