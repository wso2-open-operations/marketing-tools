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

// The Coins conversion (ADR-048, monthly rule V043) on fakes: the month a run decides, the threshold and the rate (all
// of a month's points, no carry, caps), the three steps per employee, every failure path (refused, unknown,
// reconcile), the re-run of a month and the expiry of what a closed month left.

import amplify_common.coins;
import amplify_common.resilience;
import amplify_common.types;

import ballerina/test;
import ballerina/time;

// 2026-12-01T02:00:00Z. With `conversionDay: 1` (ON) a run then decides November.
final time:Utc DEC1 = [1796090400, 0];

const string NOV = "2026-11";

type FakeRow record {|
    string reference;
    string employeeId;
    // The month the row was earned in (`YYYY-MM`)
    string month;
    int points;
    types:LedgerStatus? status;
    string? coinReference;
    int seq;
|};

type FakeIssue record {|
    *CoinIssue;
    int seq;
|};

// In-memory scoring tables with the same rules as the PostgreSQL repository.
isolated class FakeCoinRepo {
    *CoinRepository;
    *CoinWalletRepository;

    private map<FakeRow> ledger = {};
    private map<FakeIssue> issueRows = {};
    private map<string> runs = {};
    private map<string> runStatus = {};
    private map<CoinWallet> wallets = {};
    // The carry_out of each employee's last paid block-rule conversion (before the monthly rule)
    private map<int> oldCarry = {};
    // The recorded cutover month (`YYYY-MM`), once a run decided a month
    private string? cutover = ();
    private int seq = 0;
    private boolean failMarkSent = false;
    private boolean failBegin = false;
    // A row a PO clears between the catch-up's planning and its expiry (test hook)
    private string? clearBeforeCatchUpExpiry = ();
    // The last row added when the catch-up finished: a row added later stands for one created after the cutover
    // (in PostgreSQL its `created_at` is past `covers_before`), which can't keep a carry the catch-up closed
    private int? catchUpDoneSeq = ();

    isolated function addRow(string employeeId, int points, types:LedgerStatus? status = types:HELD,
            string month = NOV) returns string {
        lock {
            self.seq += 1;
            string reference = string `ADJ-${employeeId}-${self.seq}`;
            self.ledger[reference] = {reference, employeeId, month, points, status, coinReference: (), seq: self.seq};
            return reference;
        }
    }

    isolated function addOldCarry(string employeeId, int points) {
        lock {
            self.oldCarry[employeeId] = points;
        }
    }

    isolated function cutoverMonth() returns string? {
        lock {
            return self.cutover;
        }
    }

    isolated function addWallet(string employeeId, string address) {
        lock {
            self.wallets[employeeId] = {employeeId, walletAddress: address, capturedAt: DEC1};
        }
    }

    isolated function setFailMarkSent(boolean v) {
        lock {
            self.failMarkSent = v;
        }
    }

    isolated function setClearBeforeCatchUpExpiry(string reference) {
        lock {
            self.clearBeforeCatchUpExpiry = reference;
        }
    }

    isolated function clearRow(string reference) {
        lock {
            FakeRow? r = self.ledger[reference];
            if r is FakeRow {
                r.status = types:HELD;
            }
        }
    }

    isolated function setFailBegin(boolean v) {
        lock {
            self.failBegin = v;
        }
    }

    isolated function row(string reference) returns FakeRow {
        lock {
            return <FakeRow>self.ledger[reference].clone();
        }
    }

    isolated function issueOf(string employeeId, string period) returns CoinIssue? {
        lock {
            string? runId = self.runs[period];
            foreach FakeIssue i in self.issueRows {
                if i.runId == runId && i.employeeId == employeeId {
                    CoinIssue c = {id: i.id, runId: i.runId, employeeId: i.employeeId, pointsIn: i.pointsIn,
                        carryIn: i.carryIn, coins: i.coins, carryOut: i.carryOut, walletAddress: i.walletAddress,
                        reference: i.reference, transferReference: i.transferReference, status: i.status,
                        attempts: i.attempts, lastErrorCode: i.lastErrorCode, nextAttemptAt: i.nextAttemptAt,
                        attemptedAt: i.attemptedAt};
                    return c.clone();
                }
            }
            return ();
        }
    }

    isolated function setAttemptedAt(string issueId, time:Utc atIn) {
        final time:Utc & readonly at = atIn.cloneReadOnly();
        lock {
            FakeIssue? i = self.issueRows[issueId];
            if i is FakeIssue {
                i.attemptedAt = at;
            }
        }
    }

    isolated function runStatusOf(string period) returns string? {
        lock {
            string? id = self.runs[period];
            return id is () ? () : self.runStatus[id];
        }
    }

    public isolated function openRun(string period, time:Utc now) returns CoinRun|error {
        lock {
            string? id = self.runs[period];
            string runId = id ?: "run-" + period;
            self.runs[period] = runId;
            self.runStatus[runId] = "RUNNING";
            return {id: runId, period};
        }
    }

    public isolated function openIssues() returns CoinIssue[]|error {
        lock {
            CoinIssue[] out = [];
            foreach FakeIssue i in self.issueRows {
                if i.status == COIN_PENDING || i.status == COIN_UNKNOWN {
                    out.push(toCoinIssue(i));
                }
            }
            return out.clone();
        }
    }

    public isolated function issuesOf(string runId) returns map<CoinIssue>|error {
        lock {
            map<CoinIssue> out = {};
            foreach FakeIssue i in self.issueRows {
                if i.runId == runId {
                    out[i.employeeId] = toCoinIssue(i);
                }
            }
            return out.clone();
        }
    }

    public isolated function candidates(CoinMonth month, time:Utc? verifiedSince) returns CoinCandidate[]|error {
        lock {
            map<CoinCandidate> byEmp = {};
            string[] arrival = [];
            FakeRow[] rows = self.ledger.toArray();
            rows = rows.sort("ascending", isolated function(FakeRow r) returns int => r.seq);
            foreach FakeRow r in rows {
                if r.month != month.period || r.status != types:HELD || r.coinReference !is () {
                    continue;
                }
                CoinCandidate? c = byEmp[r.employeeId];
                if c is () {
                    byEmp[r.employeeId] = {employeeId: r.employeeId, carryIn: 0, rows: [{reference: r.reference,
                        points: r.points}], walletAddress: ()};
                    arrival.push(r.employeeId);
                } else {
                    c.rows.push({reference: r.reference, points: r.points});
                }
            }
            foreach CoinWallet w in self.wallets {
                CoinCandidate? c = byEmp[w.employeeId];
                if c is CoinCandidate {
                    c.walletAddress = w.walletAddress;
                }
            }
            CoinCandidate[] out = [];
            foreach string id in arrival {
                out.push(<CoinCandidate>byEmp[id]);
            }
            return out.clone();
        }
    }

    public isolated function openCatchUp(time:Utc coversBefore, time:Utc now) returns CatchUp|error {
        string month = time:utcToString(coversBefore).substring(0, 7);
        lock {
            if self.cutover is () {
                self.cutover = month;
                self.runs[CATCH_UP_PERIOD] = "run-" + CATCH_UP_PERIOD;
                self.runStatus["run-" + CATCH_UP_PERIOD] = "RUNNING";
            }
            string recorded = <string>self.cutover;
            time:Utc covers = check time:utcFromString(recorded + "-01T00:00:00Z");
            return {id: "run-" + CATCH_UP_PERIOD, coversBefore: covers};
        }
    }

    public isolated function catchUpCandidates(time:Utc before, time:Utc? verifiedSince) returns CoinCandidate[]|error {
        string first = time:utcToString(before).substring(0, 7);
        lock {
            map<CoinCandidate> byEmp = {};
            string[] arrival = [];
            FakeRow[] rows = self.ledger.toArray();
            rows = rows.sort("ascending", isolated function(FakeRow r) returns int => r.seq);
            foreach FakeRow r in rows {
                if r.month >= first || r.status != types:HELD || r.coinReference !is () {
                    continue;
                }
                CoinCandidate? c = byEmp[r.employeeId];
                if c is () {
                    byEmp[r.employeeId] = {employeeId: r.employeeId, carryIn: 0, rows: [{reference: r.reference,
                        points: r.points}], walletAddress: ()};
                    arrival.push(r.employeeId);
                } else {
                    c.rows.push({reference: r.reference, points: r.points});
                }
            }
            string[] carryOnly = [];
            string catchUpRun = "run-" + CATCH_UP_PERIOD;
            boolean catchUpDone = self.runStatus[catchUpRun] == RUN_DONE;
            foreach [string, int] [e, carry] in self.oldCarry.entries() {
                // Counted until the catch-up settles the person (paid, or closed by a finished catch-up).
                boolean sent = false;
                boolean hasIssue = false;
                foreach FakeIssue i in self.issueRows {
                    if i.runId == catchUpRun && i.employeeId == e {
                        hasIssue = true;
                        sent = sent || i.status == COIN_SENT;
                    }
                }
                if sent || (catchUpDone && !hasIssue && !self.earlierRowsOpen(e)) {
                    continue;
                }
                CoinCandidate? c = byEmp[e];
                if c is CoinCandidate {
                    c.carryIn = carry;
                } else {
                    byEmp[e] = {employeeId: e, carryIn: carry, rows: [], walletAddress: ()};
                    carryOnly.push(e);
                }
            }
            foreach CoinWallet w in self.wallets {
                CoinCandidate? c = byEmp[w.employeeId];
                if c is CoinCandidate {
                    c.walletAddress = w.walletAddress;
                }
            }
            CoinCandidate[] out = [];
            foreach string id in [...carryOnly, ...arrival] {
                out.push(<CoinCandidate>byEmp[id]);
            }
            return out.clone();
        }
    }

    public isolated function expireCatchUp(string runId, time:Utc before, string[] undecidedIn,
            CoinQualification qualification, time:Utc nowIn) returns int|error {
        final string first = time:utcToString(before).substring(0, 7);
        lock {
            string? clear = self.clearBeforeCatchUpExpiry;
            if clear is string {
                FakeRow? r = self.ledger[clear];
                if r is FakeRow {
                    r.status = types:HELD;
                }
                self.clearBeforeCatchUpExpiry = ();
            }
        }
        map<boolean> keep = check self.unsettled(runId, undecidedIn, nowIn);
        foreach string e in self.qualifiedNow(runId, isolated function(string month) returns boolean => month < first,
                qualification.thresholdPoints, true) {
            keep[e] = true;
        }
        lock {
            int n = 0;
            foreach FakeRow r in self.ledger {
                if r.month < first && r.status != types:PAID && r.coinReference is () && !keep.hasKey(r.employeeId) {
                    r.coinReference = EXPIRED_EARLIER;
                    n += 1;
                }
            }
            return n;
        }
    }

    isolated function unsettled(string runId, string[] undecidedIn, time:Utc nowIn) returns map<boolean>|error {
        final string[] & readonly undecided = undecidedIn.cloneReadOnly();
        final time:Utc & readonly now = nowIn.cloneReadOnly();
        lock {
            map<boolean> keep = {};
            foreach string e in undecided {
                keep[e] = true;
            }
            foreach FakeIssue i in self.issueRows {
                time:Utc? next = i.nextAttemptAt;
                if (i.runId == runId && i.status != COIN_SENT) || i.status == COIN_PENDING || i.status == COIN_UNKNOWN
                        || (i.status == COIN_FAILED && next is time:Utc && types:isBefore(now, next)) {
                    keep[i.employeeId] = true;
                }
            }
            return keep.clone();
        }
    }

    // As `openCarries`: whether any of the employee's earlier (pre-cutover) points is still open, so the catch-up
    // kept them and their carry still counts.
    isolated function earlierRowsOpen(string employeeId) returns boolean {
        lock {
            string? cut = self.cutover;
            if cut is () {
                return false;
            }
            int lastKept = self.catchUpDoneSeq ?: int:MAX_VALUE;
            foreach FakeRow r in self.ledger {
                if r.employeeId == employeeId && r.month < cut && r.points > 0 && r.coinReference is ()
                        && (r.status == types:HELD || r.status is ()) && r.seq <= lastKept {
                    return true;
                }
            }
            return false;
        }
    }

    // The expiry's own check: employees whose HELD, untaken rows in the window (plus the unsettled old carry, for the
    // catch-up) reach the threshold now.
    isolated function qualifiedNow(string runId, isolated function (string) returns boolean inWindow, int threshold,
            boolean withCarry) returns string[] {
        lock {
            map<boolean> paidHere = {};
            foreach FakeIssue i in self.issueRows {
                if i.runId == runId && i.status == COIN_SENT {
                    paidHere[i.employeeId] = true;
                }
            }
            map<int> sums = {};
            foreach FakeRow r in self.ledger {
                if inWindow(r.month) && r.status == types:HELD && r.coinReference is () {
                    sums[r.employeeId] = (sums[r.employeeId] ?: 0) + r.points;
                }
            }
            if withCarry {
                // The same closure as `catchUpCandidates`: a carry a finished catch-up closed (no issue) stays closed.
                boolean catchUpDone = self.runStatus["run-" + CATCH_UP_PERIOD] == RUN_DONE;
                foreach [string, int] [e, carry] in self.oldCarry.entries() {
                    boolean sent = false;
                    boolean hasIssue = false;
                    foreach FakeIssue i in self.issueRows {
                        if i.runId == "run-" + CATCH_UP_PERIOD && i.employeeId == e {
                            hasIssue = true;
                            sent = sent || i.status == COIN_SENT;
                        }
                    }
                    if !sent && !(catchUpDone && !hasIssue && !self.earlierRowsOpen(e)) {
                        sums[e] = (sums[e] ?: 0) + carry;
                    }
                }
            }
            string[] out = [];
            foreach [string, int] [e, sum] in sums.entries() {
                if sum >= threshold && !paidHere.hasKey(e) {
                    out.push(e);
                }
            }
            return out.clone();
        }
    }

    public isolated function openMonths(time:Utc after, time:Utc before) returns string[]|error {
        string first = time:utcToString(after).substring(0, 7);
        string last = time:utcToString(before).substring(0, 7);
        lock {
            map<boolean> months = {};
            foreach FakeRow r in self.ledger {
                if r.month >= first && r.month < last && r.status != types:PAID && r.coinReference is () {
                    months[r.month] = true;
                }
            }
            return months.keys().sort().clone();
        }
    }

    public isolated function findRun(string period) returns CoinRun|error? {
        lock {
            string? id = self.runs[period];
            return id is () ? () : {id, period};
        }
    }

    public isolated function expireMonth(CoinMonth month, string runId, string[] undecidedIn,
            CoinQualification qualification, time:Utc nowIn) returns int|error {
        final string[] & readonly undecided = undecidedIn.cloneReadOnly();
        final time:Utc & readonly now = nowIn.cloneReadOnly();
        final string period = month.period;
        final readonly & string[] qualified = self.qualifiedNow(runId, isolated function(string m) returns boolean =>
                m == period, qualification.thresholdPoints, false).cloneReadOnly();
        lock {
            map<boolean> keep = {};
            foreach string e in undecided {
                keep[e] = true;
            }
            foreach string e in qualified {
                keep[e] = true;
            }
            foreach FakeIssue i in self.issueRows {
                time:Utc? next = i.nextAttemptAt;
                if (i.runId == runId && i.status != COIN_SENT) || i.status == COIN_PENDING || i.status == COIN_UNKNOWN
                        || (i.status == COIN_FAILED && next is time:Utc && types:isBefore(now, next)) {
                    keep[i.employeeId] = true;
                }
            }
            int n = 0;
            foreach FakeRow r in self.ledger {
                if r.month == month.period && r.status != types:PAID && r.coinReference is ()
                        && !keep.hasKey(r.employeeId) {
                    r.coinReference = EXPIRED_PREFIX + r.month;
                    n += 1;
                }
            }
            return n;
        }
    }

    public isolated function committedCoins(string runId) returns decimal|error {
        lock {
            decimal sum = 0;
            foreach FakeIssue i in self.issueRows {
                if i.runId == runId && (i.status == COIN_SENT || i.status == COIN_PENDING || i.status == COIN_UNKNOWN) {
                    sum += i.coins;
                }
            }
            return sum;
        }
    }

    public isolated function committedByEmployee(string runId) returns map<decimal>|error {
        lock {
            map<decimal> out = {};
            foreach FakeIssue i in self.issueRows {
                if i.runId == runId && (i.status == COIN_SENT || i.status == COIN_PENDING || i.status == COIN_UNKNOWN) {
                    out[i.employeeId] = (out[i.employeeId] ?: 0d) + i.coins;
                }
            }
            return out.clone();
        }
    }

    public isolated function transferTaken(string transferReference) returns boolean|error {
        lock {
            foreach FakeIssue i in self.issueRows {
                if i.transferReference == transferReference {
                    return true;
                }
            }
            return false;
        }
    }

    public isolated function begin(CoinPlan planIn, string runId, time:Utc nowIn) returns CoinIssue|error {
        final CoinPlan & readonly plan = planIn.cloneReadOnly();
        final time:Utc & readonly now = nowIn.cloneReadOnly();
        lock {
            if self.failBegin {
                return error("The ledger rows changed since the plan");
            }
            if plan.walletAddress is () {
                return error("A transfer needs a wallet");
            }
            foreach string ref in plan.references {
                FakeRow? r = self.ledger[ref];
                if r is () || r.status != types:HELD || r.coinReference !is () || r.employeeId != plan.employeeId {
                    return error("The ledger rows changed since the plan");
                }
            }
            FakeIssue? existing = ();
            foreach FakeIssue i in self.issueRows {
                if i.runId == runId && i.employeeId == plan.employeeId {
                    existing = i;
                }
            }
            self.seq += 1;
            FakeIssue issue;
            if existing is FakeIssue {
                if existing.status != COIN_FAILED && existing.status != COIN_SKIPPED_NO_WALLET {
                    return error("The employee's issue in this run is not open to a retry");
                }
                issue = existing;
                issue.attempts += 1;
            } else {
                issue = {id: "issue-" + self.seq.toString(), runId, employeeId: plan.employeeId, pointsIn: 0,
                    carryIn: 0, coins: 0, carryOut: 0, walletAddress: (), reference: newIssueReference(plan.rule),
                    transferReference: (), status: COIN_PENDING, attempts: 1, lastErrorCode: (), nextAttemptAt: (),
                    attemptedAt: (), seq: self.seq};
                self.issueRows[issue.id] = issue;
            }
            issue.pointsIn = plan.pointsIn;
            issue.carryIn = plan.carryIn;
            issue.coins = plan.coins;
            issue.carryOut = plan.carryOut;
            issue.walletAddress = plan.walletAddress;
            issue.status = COIN_PENDING;
            issue.lastErrorCode = ();
            issue.nextAttemptAt = ();
            issue.attemptedAt = now;
            issue.seq = self.seq;
            foreach string ref in plan.references {
                FakeRow r = <FakeRow>self.ledger[ref];
                r.coinReference = issue.reference;
            }
            return toCoinIssue(issue).clone();
        }
    }

    public isolated function skipNoWallet(CoinPlan planIn, string runId, time:Utc now) returns error? {
        final CoinPlan & readonly plan = planIn.cloneReadOnly();
        lock {
            foreach FakeIssue i in self.issueRows {
                if i.runId == runId && i.employeeId == plan.employeeId {
                    i.status = COIN_SKIPPED_NO_WALLET;
                    i.walletAddress = ();
                    i.coins = plan.coins;
                    return;
                }
            }
            self.seq += 1;
            string id = "issue-" + self.seq.toString();
            self.issueRows[id] = {id, runId, employeeId: plan.employeeId, pointsIn: plan.pointsIn, carryIn: plan.carryIn,
                coins: plan.coins, carryOut: plan.carryOut, walletAddress: (), reference: newIssueReference(plan.rule),
                transferReference: (), status: COIN_SKIPPED_NO_WALLET, attempts: 0, lastErrorCode: (),
                nextAttemptAt: (), attemptedAt: (), seq: self.seq};
        }
    }

    public isolated function deferQualified(CoinPlan planIn, string runId, time:Utc now) returns error? {
        if planIn.walletAddress is () {
            return self.skipNoWallet(planIn, runId, now);
        }
        final CoinPlan & readonly plan = planIn.cloneReadOnly();
        lock {
            foreach FakeIssue i in self.issueRows {
                if i.runId == runId && i.employeeId == plan.employeeId {
                    return;
                }
            }
            self.seq += 1;
            string id = "issue-" + self.seq.toString();
            self.issueRows[id] = {id, runId, employeeId: plan.employeeId, pointsIn: plan.pointsIn, carryIn: plan.carryIn,
                coins: plan.coins, carryOut: plan.carryOut, walletAddress: plan.walletAddress,
                reference: newIssueReference(plan.rule), transferReference: (), status: COIN_FAILED, attempts: 0,
                lastErrorCode: ERR_DEFERRED, nextAttemptAt: (), attemptedAt: (), seq: self.seq};
        }
    }

    public isolated function markSent(CoinIssue issueIn, string transferReference, time:Utc now) returns error? {
        final CoinIssue & readonly issue = issueIn.cloneReadOnly();
        lock {
            if self.failMarkSent {
                return error("database down");
            }
            FakeIssue? found = self.issueRows[issue.id];
            if found is () || (found.status != COIN_PENDING && found.status != COIN_UNKNOWN) {
                return error("The issue is no longer open");
            }
            FakeIssue i = found;
            foreach FakeRow r in self.ledger {
                if r.coinReference == i.reference && r.status == types:HELD {
                    r.status = types:PAID;
                }
            }
            i.status = COIN_SENT;
            i.transferReference = transferReference;
            i.lastErrorCode = ();
        }
    }

    public isolated function markFailed(CoinIssue issueIn, string errorCode, time:Utc nextAttemptAtIn, time:Utc now)
            returns error? {
        final CoinIssue & readonly issue = issueIn.cloneReadOnly();
        final time:Utc & readonly nextAttemptAt = nextAttemptAtIn.cloneReadOnly();
        lock {
            FakeIssue? found = self.issueRows[issue.id];
            if found is () || (found.status != COIN_PENDING && found.status != COIN_UNKNOWN) {
                return error("The issue is no longer open");
            }
            FakeIssue i = found;
            foreach FakeRow r in self.ledger {
                if r.coinReference == i.reference && r.status == types:HELD {
                    r.coinReference = ();
                }
            }
            i.status = COIN_FAILED;
            i.lastErrorCode = errorCode;
            i.nextAttemptAt = nextAttemptAt;
        }
    }

    public isolated function markUnknown(CoinIssue issueIn, string errorCode, time:Utc now, time:Utc? recheckAt = ())
            returns error? {
        final CoinIssue & readonly issue = issueIn.cloneReadOnly();
        lock {
            FakeIssue? found = self.issueRows[issue.id];
            if found is () || (found.status != COIN_PENDING && found.status != COIN_UNKNOWN) {
                return error("The issue is no longer open");
            }
            FakeIssue i = found;
            i.status = COIN_UNKNOWN;
            i.lastErrorCode = errorCode;
            i.nextAttemptAt = recheckAt;
        }
    }

    public isolated function backedOff(time:Utc now) returns map<boolean>|error {
        lock {
            map<boolean> held = {};
            foreach FakeIssue i in self.issueRows {
                time:Utc? next = i.nextAttemptAt;
                if i.status == COIN_FAILED && next is time:Utc && types:isBefore(now, next) {
                    held[i.employeeId] = true;
                }
            }
            return held.clone();
        }
    }

    public isolated function finishRun(string runId, string status, string? stopReason, time:Utc now)
            returns CoinRunTotals|error {
        lock {
            if runId != "run-" + CATCH_UP_PERIOD || self.runStatus[runId] != RUN_DONE {
                // The catch-up, once DONE, stays DONE.
                self.runStatus[runId] = status;
                if runId == "run-" + CATCH_UP_PERIOD && status == RUN_DONE {
                    self.catchUpDoneSeq = self.seq;
                }
            }
            CoinRunTotals t = {};
            foreach FakeIssue i in self.issueRows {
                if i.runId != runId {
                    continue;
                }
                match i.status {
                    COIN_SENT => {
                        t.issuesSent += 1;
                        t.coinsSent += i.coins;
                    }
                    COIN_FAILED => {
                        t.issuesFailed += 1;
                    }
                    COIN_SKIPPED_NO_WALLET => {
                        t.issuesSkipped += 1;
                    }
                    _ => {
                        t.issuesUnknown += 1;
                    }
                }
            }
            return t.clone();
        }
    }

    public isolated function walletOf(types:EmployeeId employeeId) returns CoinWallet|error? {
        lock {
            return self.wallets[employeeId].clone();
        }
    }

    public isolated function saveWallet(types:EmployeeId employeeId, string walletAddress, time:Utc nowIn)
            returns CoinWallet|error {
        final time:Utc & readonly now = nowIn.cloneReadOnly();
        lock {
            CoinWallet w = {employeeId, walletAddress, capturedAt: now};
            self.wallets[employeeId] = w;
            return w.clone();
        }
    }
}

isolated function toCoinIssue(FakeIssue i) returns CoinIssue => {id: i.id, runId: i.runId, employeeId: i.employeeId,
    pointsIn: i.pointsIn, carryIn: i.carryIn, coins: i.coins, carryOut: i.carryOut, walletAddress: i.walletAddress,
    reference: i.reference, transferReference: i.transferReference, status: i.status, attempts: i.attempts,
    lastErrorCode: i.lastErrorCode, nextAttemptAt: i.nextAttemptAt, attemptedAt: i.attemptedAt};

// The Coins service: a balance, scripted failures per wallet, a recorded ledger of transfers.
isolated class FakeCoins {
    *coins:CoinsPort;

    private string balance = "100000";
    private boolean balanceDown = false;
    private boolean searchDown = false;
    private map<coins:CoinsError> failures = {};
    private coins:Transaction[] recorded = [];
    private coins:Wallet[] userWallets = [];
    private int n = 0;

    isolated function setBalance(string b) {
        lock {
            self.balance = b;
        }
    }

    isolated function setBalanceDown(boolean v) {
        lock {
            self.balanceDown = v;
        }
    }

    isolated function setSearchDown(boolean v) {
        lock {
            self.searchDown = v;
        }
    }

    isolated function failFor(string wallet, coins:CoinsErrorCode code, coins:Delivery delivered = "NO",
            boolean alsoRecord = false) {
        lock {
            self.failures[wallet] = coins:coinsError(code, "scripted", (), delivered);
            if alsoRecord {
                self.failures[wallet + "#record"] = coins:coinsError(code, "record", (), delivered);
            }
        }
    }

    isolated function clearFailures() {
        lock {
            self.failures = {};
        }
    }

    # A transfer the service recorded outside Amplify's view (what a timed-out call may have done).
    isolated function recordExtra(string to, string amount) returns string {
        lock {
            self.n += 1;
            string ref = "tx-extra-" + self.n.toString();
            self.recorded.push({reference: ref, fromAddress: "0xmaster", toAddress: to, amount,
                timestamp: "2026-12-01T02:00:05Z"});
            return ref;
        }
    }

    isolated function setUserWallets(coins:Wallet[] wIn) {
        final coins:Wallet[] & readonly w = wIn.cloneReadOnly();
        lock {
            self.userWallets = w.clone();
        }
    }

    isolated function transfers() returns coins:Transaction[] {
        lock {
            return self.recorded.clone();
        }
    }

    public isolated function transfer(string toAddress, decimal amount, string? correlationId = ())
            returns coins:Transfer|coins:CoinsError {
        lock {
            coins:CoinsError? f = self.failures[toAddress];
            if self.failures.hasKey(toAddress + "#record") {
                self.n += 1;
                self.recorded.push({reference: "tx-" + self.n.toString(), fromAddress: "0xmaster", toAddress,
                    amount: amount.toString(), timestamp: "2026-12-01T02:00:05Z"});
            }
            if f is coins:CoinsError {
                return f;
            }
            self.n += 1;
            string ref = "tx-" + self.n.toString();
            self.recorded.push({reference: ref, fromAddress: "0xmaster", toAddress, amount: amount.toString(),
                timestamp: "2026-12-01T02:00:05Z"});
            return {reference: ref, fromAddress: "0xmaster", toAddress, amount: amount.toString()};
        }
    }

    public isolated function walletsOf(string userAssertion, string? correlationId = ())
            returns coins:Wallet[]|coins:CoinsError {
        lock {
            if userAssertion == "refused" {
                return coins:coinsError(coins:UNAUTHORIZED, "scripted");
            }
            return self.userWallets.clone();
        }
    }

    public isolated function masterBalance(string? correlationId = ()) returns coins:MasterBalance|coins:CoinsError {
        lock {
            if self.balanceDown {
                return coins:coinsError(coins:UNAVAILABLE, "scripted");
            }
            return {walletAddress: "0xmaster", balance: self.balance};
        }
    }

    public isolated function transactionByReference(string reference, string? correlationId = ())
            returns coins:Transaction|coins:CoinsError? {
        lock {
            foreach coins:Transaction t in self.recorded {
                if t.reference == reference {
                    return t.clone();
                }
            }
            return ();
        }
    }

    public isolated function searchTransfers(coins:SearchFilter filterIn, string? correlationId = ())
            returns coins:TransactionPage|coins:CoinsError {
        final coins:SearchFilter & readonly filter = filterIn.cloneReadOnly();
        lock {
            if self.searchDown {
                return coins:coinsError(coins:UNAVAILABLE, "scripted");
            }
            coins:Transaction[] hits = [];
            foreach coins:Transaction t in self.recorded {
                if filter.toAddresses.indexOf(t.toAddress) !is () && filter.fromAddresses.indexOf(t.fromAddress) !is () {
                    hits.push(t);
                }
            }
            return {transactions: hits.clone(), total: hits.length()};
        }
    }

    public isolated function breaker() returns resilience:BreakerState => "CLOSED";
}

final CoinSettings ON = {walletsEnabled: true, conversionDay: 1};

function later(int seconds) returns time:Utc => time:utcAddSeconds(DEC1, <decimal>seconds);

// ---- pure rules ----

@test:Config
function aRunDecidesTheMonthJustEndedFromTheConversionDay() returns error? {
    time:Utc dec4 = check time:utcFromString("2026-12-04T23:59:59Z");
    time:Utc dec5 = check time:utcFromString("2026-12-05T00:00:00Z");
    test:assertEquals(conversionMonth(dec4, 5), (), "before the 5th: November is not decided yet");
    CoinMonth nov = <CoinMonth>conversionMonth(dec5, 5);
    test:assertEquals(nov.period, NOV);
    test:assertEquals(time:utcToString(nov.'start), "2026-11-01T00:00:00Z");
    test:assertEquals(time:utcToString(nov.end), "2026-12-01T00:00:00Z");
    test:assertEquals(time:utcToString(nov.cutoff), "2026-12-05T00:00:00Z");
    test:assertEquals((<CoinMonth>conversionMonth(check time:utcFromString("2026-12-28T02:00:00Z"), 5)).period, NOV,
            "the days after the conversion day finish the same month");
    test:assertEquals((<CoinMonth>conversionMonth(check time:utcFromString("2027-01-09T02:00:00Z"), 5)).period,
            "2026-12", "January decides December");
    test:assertEquals((<CoinMonth>conversionMonth(DEC1, 1)).period, NOV);
    test:assertEquals(conversionMonth(dec4, 0), (), "an unusable day falls back to the 5th");
    test:assertEquals(nextConversionDate(check time:utcFromString("2026-12-18T10:00:00Z"), 5), "2027-01-05");
    test:assertEquals(nextConversionDate(check time:utcFromString("2026-11-30T10:00:00Z"), 28), "2026-12-28");
    test:assertEquals(nextConversionDate(DEC1, 31), "2027-01-05");
}

function cand(int[] points, string? wallet = "0xw") returns CoinCandidate =>
    {employeeId: "e", carryIn: 0, rows: from int i in 0 ..< points.length() select {reference: "ADJ-" + i.toString(),
        points: points[i]}, walletAddress: wallet};

@test:Config
function aMonthAtTheThresholdConvertsInFullAndNothingCarries() {
    CoinPlan p = <CoinPlan>planMonth(cand([100, 50]), ON, ());
    test:assertEquals([p.pointsIn, p.carryIn, p.coins, p.carryOut], [150, 0, 15d, 0], "150 points at 100 = 10");
    test:assertEquals(p.references, ["ADJ-0", "ADJ-1"]);
    test:assertEquals([p.blockPoints, p.blockCoins, p.rule], [100, 10d, RULE_MONTHLY_THRESHOLD],
            "the rate and the rule are recorded with the issue");
    test:assertEquals((<CoinPlan>planMonth(cand([100]), ON, ())).coins, 10d, "exactly the threshold");
    test:assertEquals(planMonth(cand([99]), ON, ()), (), "below the threshold: nothing");
    test:assertEquals(planMonth(cand([120, -40]), ON, ()), (), "a reversal counts negative");
    test:assertEquals(planMonth(cand([-30]), ON, ()), ());
    CoinSettings higher = {walletsEnabled: true, monthThresholdPoints: 200};
    test:assertEquals(planMonth(cand([150]), higher, ()), (), "the threshold is a setting");
    test:assertEquals((<CoinPlan>planMonth(cand([250]), higher, ())).coins, 25d);
    test:assertEquals(planMonth(cand([500]), {walletsEnabled: true, blockPoints: 0}, ()), ());
}

@test:Config
function capsLimitTheMonthAndNothingCarries() {
    CoinSettings capped = {walletsEnabled: true, maxCoinsPerPerson: 25};
    CoinPlan p = <CoinPlan>planMonth(cand([1000]), capped, ());
    test:assertEquals([p.pointsIn, p.coins, p.carryOut], [1000, 25d, 0], "the person cap; the rest is not carried");
    CoinPlan r = <CoinPlan>planMonth(cand([1000]), ON, 35.555);
    test:assertEquals(r.coins, 35.55d, "what is left of the run cap, in whole cents");
    test:assertEquals(planMonth(cand([1000]), ON, 0.001), (), "less than a cent left");
    test:assertEquals(planMonth(cand([1000]), ON, -10), ());
}

@test:Config
function fractionalRatesSendCentsOfACoin() {
    CoinSettings cents = {walletsEnabled: true, blockPoints: 1, blockCoins: 0.01, monthThresholdPoints: 1};
    CoinPlan p = <CoinPlan>planMonth(cand([37]), cents, ());
    test:assertEquals([p.coins, p.carryOut], [0.37d, 0], "1 point = 0.01 Coins");
    test:assertEquals(p.blockCoins, 0.01d);
    CoinSettings odd = {walletsEnabled: true, blockPoints: 10, blockCoins: 2.5, monthThresholdPoints: 20};
    test:assertEquals((<CoinPlan>planMonth(cand([25]), odd, ())).coins, 6.25d, "every point at the rate");
    CoinSettings third = {walletsEnabled: true, blockPoints: 3, blockCoins: 1, monthThresholdPoints: 1};
    test:assertEquals((<CoinPlan>planMonth(cand([100]), third, ())).coins, 33.33d, "truncated to whole cents");
    CoinPlan capped = <CoinPlan>planMonth(cand([1000]), {walletsEnabled: true, blockPoints: 1, blockCoins: 0.01,
        maxCoinsPerPerson: 2.345, monthThresholdPoints: 1}, ());
    test:assertEquals(capped.coins, 2.34d, "the person cap keeps whole cents");
    test:assertEquals(planMonth(cand([100]), {walletsEnabled: true, blockPoints: 1, blockCoins: 0.001,
        monthThresholdPoints: 1}, ()), (), "a rate finer than a cent is refused");
    test:assertTrue(isCoinAmount(0.01) && isCoinAmount(10) && !isCoinAmount(0.005) && !isCoinAmount(0));
    test:assertTrue(sameAmount("0.370000000", 0.37) && !sameAmount("0.36", 0.37));
}

@test:Config
function retriesBackOffUpToADay() {
    test:assertEquals(time:utcDiffSeconds(retryAt(1, DEC1), DEC1), 900d);
    test:assertEquals(time:utcDiffSeconds(retryAt(3, DEC1), DEC1), 3600d);
    test:assertEquals(time:utcDiffSeconds(retryAt(40, DEC1), DEC1), 86400d);
}

@test:Config
function amountsWalletsAndReferences() {
    test:assertTrue(sameAmount("10.000000000", 10));
    test:assertTrue(sameAmount(" 10 ", 10));
    test:assertFalse(sameAmount("10.5", 10));
    test:assertFalse(sameAmount("ten", 10));
    test:assertEquals(maskWallet("0x12ab34cd56ef9f3c"), "0x12ab…9f3c");
    test:assertEquals(maskWallet("0x12345"), "0x…");
    test:assertEquals(maskWallet("abc"), "…");
    test:assertTrue(newCoinReference().startsWith("CNV-"));
}

function entry(types:LedgerStatus? status, string? coinReference = ()) returns types:LedgerEntry => {
    reference: "ADJ-1", employeeId: "e1", campaignId: (), sourceType: types:ADJUSTMENT, sourceId: (), action: (),
    points: 100, ruleId: (), reversesReference: (), reason: "r", actorId: "po", correlationId: (), createdAt: DEC1,
    status, statusChangedAt: (), paidAt: (), coinReference
};

@test:Config
function convertibleMeansHeldAndUntaken() {
    test:assertTrue(isConvertible(entry(types:HELD)));
    test:assertFalse(isConvertible(entry(types:HELD, "CNV-x")), "taken by an open conversion");
    test:assertFalse(isConvertible(entry(())), "action required (the pre-coin verification seam)");
    test:assertFalse(isConvertible(entry(types:PAID, "CNV-x")));
}

@test:Config
function paidComesFromAConversionAndIsFinal() returns error? {
    types:LedgerEntry paid = check changeSettlement(entry(types:HELD), types:PAID, DEC1, "CNV-1");
    test:assertEquals([paid.status, paid.coinReference], [types:PAID, "CNV-1"]);
    test:assertEquals(paid.paidAt, DEC1);
    test:assertEquals(paid.statusChangedAt, DEC1);
    test:assertEquals(code(changeSettlement(paid, types:HELD, DEC1)), types:ERR_ALREADY_PAID);
    test:assertEquals(code(changeSettlement(paid, (), DEC1)), types:ERR_ALREADY_PAID);
    test:assertEquals(code(changeSettlement(entry(types:HELD), types:PAID, DEC1)), types:ERR_PAID_NOT_ALLOWED,
            "a payout names its conversion");
    test:assertEquals(code(changeSettlement(entry(types:HELD), types:PAID, DEC1, "ADJ-1")), types:ERR_PAID_NOT_ALLOWED);
    test:assertEquals(code(changeSettlement(entry(()), types:PAID, DEC1, "CNV-1")), types:ERR_PAID_NOT_ALLOWED,
            "action required rows don't convert");
    types:LedgerEntry held = check changeSettlement(entry(()), types:HELD, DEC1);
    test:assertEquals([held.status, held.paidAt], [types:HELD, ()]);
}

// ---- the run ----

@test:Config
function walletsOffRunsNothing() returns error? {
    FakeCoinRepo repo = new;
    _ = repo.addRow("e1", 500);
    CoinRunReport r = check convertCoins(repo, new FakeCoins(), {}, {}, DEC1);
    test:assertEquals(r.status, RUN_WALLETS_OFF);
    test:assertEquals(repo.runStatusOf(NOV), (), "no run row");
}

@test:Config
function beforeTheConversionDayNothingRuns() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    string row = repo.addRow("e1", 500);
    FakeCoins svc = new;
    CoinRunReport r = check convertCoins(repo, svc, {walletsEnabled: true, conversionDay: 5}, {}, DEC1);
    test:assertEquals(r.status, RUN_NOT_DUE);
    test:assertEquals(repo.runStatusOf(NOV), (), "no run row before the 5th");
    test:assertEquals(repo.row(row).coinReference, ());
    test:assertEquals(svc.transfers().length(), 0);
}

@test:Config
function noMasterBalanceStopsBeforeAnything() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    string row = repo.addRow("e1", 500);
    FakeCoins svc = new;
    svc.setBalanceDown(true);
    CoinRunReport r = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals([r.status, r.stopReason], [RUN_STOPPED, STOP_COINS_UNAVAILABLE]);
    test:assertEquals(repo.row(row).coinReference, ());
    test:assertEquals(svc.transfers().length(), 0);
}

@test:Config
function aMonthAtTheThresholdConvertsInFullAndTheRestOfTheMonthCloses() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("alice", "0xalice");
    repo.addWallet("bob", "0xbob");
    string a1 = repo.addRow("alice", 150);
    string a2 = repo.addRow("alice", 80);
    string b1 = repo.addRow("bob", 100);
    string c1 = repo.addRow("carol", 300);
    string d1 = repo.addRow("dave", 40);
    repo.addWallet("dave", "0xdave");
    string flagged = repo.addRow("alice", 500, ());
    string december = repo.addRow("alice", 70, month = "2026-12");
    FakeCoins svc = new;

    CoinRunReport r = check convertCoins(repo, svc, ON, {correlationId: "c-1"}, DEC1);
    test:assertEquals(r.status, RUN_DONE);
    test:assertEquals(r.period, NOV);
    test:assertEquals([r.sent, r.coinsSent, r.skippedNoWallet, r.failed, r.unknown], [2, 33d, 1, 0, 0]);
    test:assertEquals(r.totals, {issuesSent: 2, coinsSent: 33d, issuesFailed: 0, issuesUnknown: 0, issuesSkipped: 1});
    test:assertEquals(repo.runStatusOf(NOV), RUN_DONE);

    CoinIssue alice = <CoinIssue>repo.issueOf("alice", NOV);
    test:assertEquals([alice.pointsIn, alice.carryIn, alice.coins, alice.carryOut], [230, 0, 23d, 0],
            "all of the month's 230 points, nothing carried");
    test:assertEquals(alice.status, COIN_SENT);
    test:assertEquals([repo.row(a1).status, repo.row(a2).status], [types:PAID, types:PAID]);
    test:assertEquals(repo.row(a1).coinReference, alice.reference);
    test:assertEquals((<CoinIssue>repo.issueOf("bob", NOV)).coins, 10d, "exactly the threshold");
    test:assertEquals(repo.row(b1).status, types:PAID);
    test:assertEquals((<CoinIssue>repo.issueOf("carol", NOV)).status, COIN_SKIPPED_NO_WALLET);
    test:assertEquals([repo.row(c1).status, repo.row(c1).coinReference], [types:HELD, ()],
            "carol's month stays open until she captures a wallet");
    test:assertEquals(repo.issueOf("dave", NOV), (), "below the threshold: no issue");
    test:assertEquals(repo.row(d1).coinReference, "EXP-2026-11", "dave's month closed without Coins");
    test:assertEquals(repo.row(flagged).coinReference, "EXP-2026-11", "alice's row that wasn't eligible closes too");
    test:assertEquals(repo.row(december).coinReference, (), "December is not decided yet");
    test:assertEquals(r.expired, 2);

    // The same month again: SENT issues send nothing; a late November row of a paid person closes with the month.
    string late = repo.addRow("bob", 200);
    CoinRunReport again = check convertCoins(repo, svc, ON, {}, later(3600));
    test:assertEquals([again.sent, again.passedOver, again.skippedNoWallet], [0, 1, 1], "bob is paid; carol still waits");
    test:assertEquals(svc.transfers().length(), 2);
    test:assertEquals(repo.row(late).coinReference, "EXP-2026-11");

    // Carol captures a wallet within November's window: the next daily run pays her November.
    repo.addWallet("carol", "0xcarol");
    CoinRunReport carol = check convertCoins(repo, svc, ON, {}, later(86400));
    test:assertEquals(carol.sent, 1);
    test:assertEquals((<CoinIssue>repo.issueOf("carol", NOV)).coins, 30d);

    // January decides December: alice's 70 are below the threshold, bob's 200 convert; nothing came from November.
    _ = repo.addRow("bob", 200, month = "2026-12");
    time:Utc jan1 = check time:utcFromString("2027-01-01T02:00:00Z");
    CoinRunReport jan = check convertCoins(repo, svc, ON, {}, jan1);
    test:assertEquals(jan.period, "2026-12");
    test:assertEquals(repo.issueOf("alice", "2026-12"), (), "no carry from November tops December up");
    test:assertEquals(repo.row(december).coinReference, "EXP-2026-12");
    test:assertEquals((<CoinIssue>repo.issueOf("bob", "2026-12")).coins, 20d);
}

@test:Config
function theFirstRunCatchesUpEarlierPointsOnceThenMonthsFollow() returns error? {
    FakeCoinRepo repo = new;
    foreach string e in ["alice", "bob", "carol", "dave", "erin"] {
        repo.addWallet(e, "0x" + e);
    }
    // Before the first month the rule decides (November): phase 1 and October.
    string a1 = repo.addRow("alice", 80, month = "2026-10");
    string a2 = repo.addRow("alice", 40, month = "2026-09");
    string b1 = repo.addRow("bob", 60, month = "2026-10");
    string c1 = repo.addRow("carol", 80, month = "2026-10");
    repo.addOldCarry("carol", 30);
    string d1 = repo.addRow("dave", 150);
    FakeCoins svc = new;

    CoinRunReport r = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals(repo.cutoverMonth(), NOV, "the first decided month is recorded as the cutover");
    test:assertTrue(r.catchUp);
    test:assertEquals([r.status, r.catchUpSent, r.sent], [RUN_DONE, 2, 3]);
    CoinIssue alice = <CoinIssue>repo.issueOf("alice", CATCH_UP_PERIOD);
    test:assertEquals([alice.pointsIn, alice.carryIn, alice.coins], [120, 0, 12d], "120 earlier points: all of them");
    test:assertTrue(alice.reference.startsWith(CATCH_UP_REFERENCE_PREFIX));
    test:assertEquals([repo.row(a1).status, repo.row(a2).status], [types:PAID, types:PAID]);
    CoinIssue carol = <CoinIssue>repo.issueOf("carol", CATCH_UP_PERIOD);
    test:assertEquals([carol.pointsIn, carol.carryIn, carol.coins], [80, 30, 11d], "the old carry counts in");
    test:assertEquals(repo.issueOf("bob", CATCH_UP_PERIOD), (), "60 earlier points are under the target");
    test:assertEquals(repo.row(b1).coinReference, EXPIRED_EARLIER, "so they close");
    test:assertEquals((<CoinIssue>repo.issueOf("dave", NOV)).coins, 15d, "November follows the monthly rule");
    test:assertEquals(repo.row(d1).status, types:PAID);
    test:assertEquals(repo.row(c1).status, types:PAID);

    // A rerun in the same window pays nobody twice; a late earlier row of a paid person closes.
    string late = repo.addRow("alice", 300, month = "2026-10");
    CoinRunReport again = check convertCoins(repo, svc, ON, {}, later(3600));
    test:assertEquals([again.catchUp, again.catchUpSent, again.sent], [true, 0, 0]);
    test:assertEquals(svc.transfers().length(), 3);
    test:assertEquals(repo.row(late).coinReference, EXPIRED_EARLIER);

    // January decides December. Earlier points that still show up are decided by the catch-up rule, never closed
    // unseen; nobody already paid by it is paid again.
    string afterWindow = repo.addRow("erin", 500, month = "2026-10");
    _ = repo.addRow("erin", 120, month = "2026-12");
    time:Utc jan1 = check time:utcFromString("2027-01-01T02:00:00Z");
    CoinRunReport jan = check convertCoins(repo, svc, ON, {}, jan1);
    test:assertEquals([jan.period, jan.catchUp, jan.catchUpSent], ["2026-12", true, 1]);
    test:assertEquals((<CoinIssue>repo.issueOf("erin", CATCH_UP_PERIOD)).coins, 50d);
    test:assertEquals(repo.row(afterWindow).status, types:PAID);
    test:assertEquals((<CoinIssue>repo.issueOf("erin", "2026-12")).coins, 12d);
    test:assertEquals(repo.cutoverMonth(), NOV, "the cutover never moves");
    // A run with no earlier points left skips the catch-up.
    CoinRunReport quiet = check convertCoins(repo, svc, ON, {}, time:utcAddSeconds(jan1, 3600));
    test:assertEquals([quiet.catchUp, quiet.sent], [false, 0]);
}

@test:Config
function aRefusedCatchUpStopsBeforeTheMonth() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    _ = repo.addRow("e1", 200, month = "2026-10");
    string nov = repo.addRow("e1", 200);
    FakeCoins svc = new;
    svc.setBalance("10");
    CoinRunReport r = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals([r.status, r.stopReason], [RUN_STOPPED, STOP_INSUFFICIENT_BALANCE]);
    test:assertEquals(repo.row(nov).coinReference, (), "the month waits for the catch-up");
    svc.setBalance("1000");
    CoinRunReport ok = check convertCoins(repo, svc, ON, {}, later(60));
    test:assertEquals([ok.status, ok.catchUpSent, ok.sent], [RUN_DONE, 1, 2]);
}

@test:Config
function theMasterWalletMustCoverTheWholeRun() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    repo.addWallet("e2", "0xb");
    string r1 = repo.addRow("e1", 300);
    _ = repo.addRow("e2", 300);
    _ = repo.addRow("e3", 300);
    FakeCoins svc = new;
    svc.setBalance("59.999999999");
    CoinRunReport r = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals([r.status, r.stopReason], [RUN_STOPPED, STOP_INSUFFICIENT_BALANCE]);
    test:assertEquals(svc.transfers().length(), 0, "no partial sends");
    test:assertEquals(repo.row(r1).coinReference, ());
    test:assertEquals(repo.issueOf("e3", NOV), (), "nothing written at all");
    svc.setBalance("60");
    CoinRunReport ok = check convertCoins(repo, svc, ON, {}, later(60));
    test:assertEquals([ok.status, ok.sent], [RUN_DONE, 2]);
}

@test:Config
function capsLimitThePersonAndTheRun() returns error? {
    FakeCoinRepo repo = new;
    string e3Row = "";
    foreach string e in ["e1", "e2", "e3"] {
        repo.addWallet(e, "0x" + e);
        e3Row = repo.addRow(e, 1000);
    }
    FakeCoins svc = new;
    CoinRunReport r = check convertCoins(repo, svc, {walletsEnabled: true, conversionDay: 1, maxCoinsPerPerson: 60,
        maxCoinsPerRun: 100}, {}, DEC1);
    test:assertEquals(r.coinsSent, 100d);
    test:assertEquals((<CoinIssue>repo.issueOf("e1", NOV)).coins, 60d);
    test:assertEquals((<CoinIssue>repo.issueOf("e2", NOV)).coins, 40d, "what the run cap left");
    test:assertEquals((<CoinIssue>repo.issueOf("e2", NOV)).carryOut, 0, "nothing carries");
    CoinIssue e3 = <CoinIssue>repo.issueOf("e3", NOV);
    test:assertEquals([e3.status, e3.lastErrorCode, e3.coins], [COIN_FAILED, ERR_DEFERRED, 100d],
            "the run cap is spent: recorded as deferred, for the full amount");
    test:assertEquals(r.passedOver, 1, "e3 is not decided");
    test:assertEquals(repo.row(e3Row).coinReference, (), "e3's month stays open for a rerun with a higher cap");
}

@test:Config
function aRefusedTransferGivesThePointsBackAndRetriesLater() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xgone");
    repo.addWallet("e2", "0xok");
    string row = repo.addRow("e1", 200);
    _ = repo.addRow("e2", 200);
    FakeCoins svc = new;
    svc.failFor("0xgone", coins:RECIPIENT_NOT_FOUND);
    CoinRunReport r = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals([r.status, r.failed, r.sent], [RUN_DONE, 1, 1], "one refusal does not stop the run");
    CoinIssue failed = <CoinIssue>repo.issueOf("e1", NOV);
    test:assertEquals([failed.status, failed.lastErrorCode, failed.attempts], [COIN_FAILED, coins:RECIPIENT_NOT_FOUND, 1]);
    test:assertEquals([repo.row(row).status, repo.row(row).coinReference], [types:HELD, ()], "HELD and untagged");

    CoinRunReport early = check convertCoins(repo, svc, ON, {}, later(60));
    test:assertEquals([early.sent, early.failed], [0, 0], "not before the retry is due");
    svc.clearFailures();
    CoinRunReport due = check convertCoins(repo, svc, ON, {}, later(901));
    test:assertEquals(due.sent, 1);
    CoinIssue retried = <CoinIssue>repo.issueOf("e1", NOV);
    test:assertEquals([retried.status, retried.attempts, retried.reference], [COIN_SENT, 2, failed.reference],
            "the same issue, tried again");
}

@test:Config
function refusalsThatHitEveryoneStopTheRun() returns error? {
    [coins:CoinsErrorCode, string][] cases = [[coins:INSUFFICIENT_FUNDS, STOP_INSUFFICIENT_BALANCE],
        [coins:UNAVAILABLE, STOP_COINS_UNAVAILABLE], [coins:UNAUTHORIZED, STOP_COINS_UNAVAILABLE],
        [coins:RATE_LIMITED, STOP_COINS_UNAVAILABLE]];
    foreach [coins:CoinsErrorCode, string] [failure, reason] in cases {
        FakeCoinRepo repo = new;
        repo.addWallet("e1", "0xa");
        repo.addWallet("e2", "0xb");
        _ = repo.addRow("e1", 200);
        string second = repo.addRow("e2", 200);
        FakeCoins svc = new;
        svc.failFor("0xa", failure);
        CoinRunReport r = check convertCoins(repo, svc, ON, {}, DEC1);
        test:assertEquals([r.status, r.stopReason, r.failed], [RUN_STOPPED, reason, 1], failure);
        test:assertEquals(repo.row(second).coinReference, (), "nobody after it is touched");
        test:assertEquals(svc.transfers().length(), 0);
    }
}

@test:Config
function anUnknownOutcomeIsReconciledBeforeAnythingIsResent() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    repo.addWallet("e2", "0xb");
    string row = repo.addRow("e1", 250);
    _ = repo.addRow("e2", 100);
    FakeCoins svc = new;
    // The call timed out, but the service did record it.
    svc.failFor("0xa", coins:OUTCOME_UNKNOWN, "UNKNOWN", alsoRecord = true);
    CoinRunReport r = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals([r.status, r.stopReason, r.unknown], [RUN_STOPPED, STOP_OUTCOME_UNKNOWN, 1]);
    CoinIssue open = <CoinIssue>repo.issueOf("e1", NOV);
    test:assertEquals(open.status, COIN_UNKNOWN);
    test:assertEquals([repo.row(row).status, repo.row(row).coinReference], [types:HELD, open.reference],
            "the rows stay tagged: nothing can take them twice");
    svc.clearFailures();

    // Too soon: left open, the employee is passed over.
    CoinRunReport soon = check convertCoins(repo, svc, ON, {}, later(60));
    test:assertEquals([soon.stillOpen, soon.reconciledSent], [1, 0]);
    test:assertEquals(svc.transfers().length(), 2, "e2 was sent; e1 was not sent again");

    // Old enough: the transfer is found and the issue is SENT with the service's reference.
    CoinRunReport settled = check convertCoins(repo, svc, ON, {}, later(700));
    test:assertEquals(settled.reconciledSent, 1);
    CoinIssue sent = <CoinIssue>repo.issueOf("e1", NOV);
    test:assertEquals([sent.status, sent.transferReference], [COIN_SENT, "tx-1"]);
    test:assertEquals(repo.row(row).status, types:PAID);
    test:assertEquals(svc.transfers().length(), 2, "never resent");
}

@test:Config
function aTransferThatNeverHappenedConvertsAgain() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    string row = repo.addRow("e1", 200);
    FakeCoins svc = new;
    svc.failFor("0xa", coins:OUTCOME_UNKNOWN, "UNKNOWN");
    _ = check convertCoins(repo, svc, ON, {}, DEC1);
    svc.clearFailures();

    // First empty search: the issue stays open (rows tagged) and is searched again after the back-off.
    CoinRunReport first = check convertCoins(repo, svc, ON, {}, later(700));
    test:assertEquals([first.stillOpen, first.reconciledNotSent, first.sent], [1, 0, 0]);
    CoinIssue waiting = <CoinIssue>repo.issueOf("e1", NOV);
    test:assertEquals([waiting.status, waiting.lastErrorCode], [COIN_UNKNOWN, ERR_NOT_FOUND_YET]);
    test:assertEquals(repo.row(row).coinReference, waiting.reference, "nothing can take the rows meanwhile");
    CoinRunReport early = check convertCoins(repo, svc, ON, {}, later(700 + 600));
    test:assertEquals([early.stillOpen, early.sent], [1, 0], "inside the back-off: no second search, no send");

    // Second empty search, a back-off later: FAILED, the rows go back, and nothing is sent in this run.
    CoinRunReport second = check convertCoins(repo, svc, ON, {}, later(700 + 900));
    test:assertEquals([second.reconciledNotSent, second.sent], [1, 0]);
    test:assertEquals(repo.row(row).coinReference, (), "the rows convert again later");
    test:assertEquals(svc.transfers().length(), 0);
    CoinRunReport held = check convertCoins(repo, svc, ON, {}, later(700 + 900 + 600));
    test:assertEquals(held.sent, 0, "still inside the FAILED issue's back-off");

    CoinRunReport retried = check convertCoins(repo, svc, ON, {}, later(700 + 900 + 900));
    test:assertEquals(retried.sent, 1, "planned and sent again once the back-off has passed");
    CoinIssue issue = <CoinIssue>repo.issueOf("e1", NOV);
    test:assertEquals([issue.status, issue.attempts], [COIN_SENT, 2]);
    test:assertEquals(repo.row(row).status, types:PAID);
    test:assertEquals(svc.transfers().length(), 1);
}

@test:Config
function aTransferListedLateIsFoundByTheSecondSearch() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    string row = repo.addRow("e1", 200);
    FakeCoins svc = new;
    svc.failFor("0xa", coins:OUTCOME_UNKNOWN, "UNKNOWN");
    _ = check convertCoins(repo, svc, ON, {}, DEC1);
    svc.clearFailures();
    CoinRunReport first = check convertCoins(repo, svc, ON, {}, later(700));
    test:assertEquals(first.stillOpen, 1, "the service hasn't listed it yet");
    // The transfer did happen; the service lists it only now.
    string late = svc.recordExtra("0xa", "20");
    CoinRunReport second = check convertCoins(repo, svc, ON, {}, later(700 + 900));
    test:assertEquals([second.reconciledSent, second.reconciledNotSent, second.sent], [1, 0, 0]);
    CoinIssue issue = <CoinIssue>repo.issueOf("e1", NOV);
    test:assertEquals([issue.status, issue.transferReference], [COIN_SENT, late]);
    test:assertEquals(repo.row(row).status, types:PAID);
    test:assertEquals(svc.transfers().length(), 1, "paid once: the late transfer, never a second one");
}

@test:Config
function aQualifiedMonthWhoseTransferWasLostIsPaidLater() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    string row = repo.addRow("e1", 200);
    FakeCoins svc = new;
    svc.failFor("0xa", coins:OUTCOME_UNKNOWN, "UNKNOWN");
    _ = check convertCoins(repo, svc, ON, {}, DEC1);
    svc.clearFailures();
    _ = check convertCoins(repo, svc, ON, {}, later(700));
    string reference = (<CoinIssue>repo.issueOf("e1", NOV)).reference;
    // The second search runs in January's run: November's issue is FAILED (nothing moved). November qualified, so its
    // rows are kept, not closed; the back-off keeps them from being resent in this run.
    time:Utc jan1 = later(31 * 86400);
    CoinRunReport jan = check convertCoins(repo, svc, ON, {}, jan1);
    test:assertEquals([jan.period, jan.reconciledNotSent, jan.sent], ["2026-12", 1, 0]);
    test:assertEquals([repo.row(row).status, repo.row(row).coinReference], [types:HELD, ()], "qualified: kept");
    // After the back-off, a later run decides November again and pays it, under the same issue and reference.
    CoinRunReport afterBackOff = check convertCoins(repo, svc, ON, {}, time:utcAddSeconds(jan1, 901));
    test:assertEquals(afterBackOff.sent, 1);
    CoinIssue paid = <CoinIssue>repo.issueOf("e1", NOV);
    test:assertEquals([paid.status, paid.reference, paid.coins], [COIN_SENT, reference, 20d]);
    test:assertEquals(repo.row(row).status, types:PAID);
    test:assertEquals(svc.transfers().length(), 1, "paid once");
    CoinRunReport again = check convertCoins(repo, svc, ON, {}, time:utcAddSeconds(jan1, 1801));
    test:assertEquals([again.sent, svc.transfers().length()], [0, 1], "never twice");
}

@test:Config
function aQualifiedPersonWithoutAWalletKeepsTheirMonthUntilTheyHaveOne() returns error? {
    FakeCoinRepo repo = new;
    string c1 = repo.addRow("carol", 300);
    string d1 = repo.addRow("dave", 40);
    FakeCoins svc = new;
    CoinRunReport dec = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals(dec.skippedNoWallet, 1);
    test:assertEquals(repo.row(d1).coinReference, "EXP-2026-11", "below the threshold: closed");
    // January and February pass without a wallet: November stays hers.
    _ = check convertCoins(repo, svc, ON, {}, check time:utcFromString("2027-01-01T02:00:00Z"));
    _ = check convertCoins(repo, svc, ON, {}, check time:utcFromString("2027-02-01T02:00:00Z"));
    test:assertEquals([repo.row(c1).status, repo.row(c1).coinReference], [types:HELD, ()]);
    test:assertEquals((<CoinIssue>repo.issueOf("carol", NOV)).status, COIN_SKIPPED_NO_WALLET);
    // In March she has one: the next run pays her November.
    repo.addWallet("carol", "0xcarol");
    CoinRunReport mar = check convertCoins(repo, svc, ON, {}, check time:utcFromString("2027-03-01T02:00:00Z"));
    test:assertEquals(mar.sent, 1);
    test:assertEquals((<CoinIssue>repo.issueOf("carol", NOV)).coins, 30d);
    test:assertEquals(repo.row(c1).status, types:PAID);
}

@test:Config
function aMonthAStoppedRunNeverDecidedStaysOpenUntilARunDecidesIt() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    repo.addWallet("e2", "0xb");
    string paid = repo.addRow("e1", 200);
    string below = repo.addRow("e2", 50);
    FakeCoins svc = new;
    // The master wallet is short all through December's window: November is never decided.
    svc.setBalance("1");
    CoinRunReport dec = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals([dec.status, dec.stopReason], [RUN_STOPPED, STOP_INSUFFICIENT_BALANCE]);
    test:assertEquals([repo.row(paid).coinReference, repo.row(below).coinReference], [(), ()], "nothing closed");
    // January, funded: November is decided first (paid, and the one below the threshold closes), then December.
    svc.setBalance("1000");
    CoinRunReport jan = check convertCoins(repo, svc, ON, {}, check time:utcFromString("2027-01-01T02:00:00Z"));
    test:assertEquals([jan.status, jan.period, jan.sent], [RUN_DONE, "2026-12", 1]);
    test:assertEquals(repo.row(paid).status, types:PAID);
    test:assertEquals(repo.row(below).coinReference, "EXP-2026-11");
    test:assertEquals(repo.runStatusOf(NOV), RUN_DONE);
}

@test:Config
function theCatchUpAndItsMonthShareOneBudget() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("alice", "0xalice");
    repo.addWallet("bob", "0xbob");
    _ = repo.addRow("alice", 150, month = "2026-10");
    string novA = repo.addRow("alice", 150);
    _ = repo.addRow("bob", 100, month = "2026-10");
    string novB = repo.addRow("bob", 100);
    FakeCoins svc = new;
    // Each person at most 20 Coins and the whole run at most 25, catch-up and November together.
    CoinSettings capped = {walletsEnabled: true, conversionDay: 1, maxCoinsPerPerson: 20, maxCoinsPerRun: 25};
    CoinRunReport r = check convertCoins(repo, svc, capped, {}, DEC1);
    test:assertEquals((<CoinIssue>repo.issueOf("alice", CATCH_UP_PERIOD)).coins, 15d);
    test:assertEquals((<CoinIssue>repo.issueOf("bob", CATCH_UP_PERIOD)).coins, 10d, "the run's 25 are spent");
    // November: alice's person cap has 5 left but the shared run cap none, bob's run cap none: both wait, unclosed,
    // recorded as deferred (no transfer, no back-off) so the qualification outlives the run.
    foreach string e in ["alice", "bob"] {
        CoinIssue waiting = <CoinIssue>repo.issueOf(e, NOV);
        test:assertEquals([waiting.status, waiting.lastErrorCode, waiting.attempts, waiting.nextAttemptAt],
                [COIN_FAILED, ERR_DEFERRED, 0, ()]);
    }
    test:assertEquals([repo.row(novA).coinReference, repo.row(novB).coinReference], [(), ()], "qualified: they wait");
    test:assertEquals(r.passedOver, 2);
    decimal total = 0;
    foreach coins:Transaction t in svc.transfers() {
        total += check decimal:fromString(t.amount);
    }
    test:assertEquals(total, 25d, "never more than the run cap in the cutover window");
    // A raised run cap: November pays alice only up to her person cap left (5), bob his 10.
    CoinSettings raised = {walletsEnabled: true, conversionDay: 1, maxCoinsPerPerson: 20, maxCoinsPerRun: 100};
    _ = check convertCoins(repo, svc, raised, {}, later(3600));
    test:assertEquals((<CoinIssue>repo.issueOf("alice", NOV)).coins, 5d, "the person cap is shared too");
    test:assertEquals((<CoinIssue>repo.issueOf("bob", NOV)).coins, 10d);
}

@test:Config
function someoneTheDirectoryNoLongerListsIsNotPaid() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    repo.addWallet("gone", "0xg");
    _ = repo.addRow("e1", 200);
    string left = repo.addRow("gone", 300);
    FakeCoins svc = new;
    CoinRunReport r = check convertCoins(repo, svc, ON, {notInDirectory: {"gone": true}}, DEC1);
    test:assertEquals([r.sent, r.notInDirectory], [1, 1]);
    test:assertEquals(svc.transfers().length(), 1, "only the current employee is paid");
    test:assertEquals(repo.row(left).status, types:HELD, "the leaver's points are not paid");
    test:assertEquals(repo.row(left).coinReference, (), "not assessed, so not closed: a directory gap forfeits nothing");
    test:assertTrue(repo.issueOf("gone", NOV) is (), "no issue written for the leaver");
    // Listed again: the next run decides November for them.
    CoinRunReport back = check convertCoins(repo, svc, ON, {}, later(3600));
    test:assertEquals(back.sent, 1);
    test:assertEquals(repo.row(left).status, types:PAID);
}

@test:Config
function aDeferredQualificationOutlivesTheRun() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("alice", "0xalice");
    repo.addWallet("bob", "0xbob");
    _ = repo.addRow("alice", 200);
    string b1 = repo.addRow("bob", 150);
    FakeCoins svc = new;
    // The run cap pays alice only; bob qualified and waits.
    CoinSettings capped = {walletsEnabled: true, conversionDay: 1, maxCoinsPerRun: 20};
    _ = check convertCoins(repo, svc, capped, {}, DEC1);
    test:assertEquals((<CoinIssue>repo.issueOf("bob", NOV)).lastErrorCode, ERR_DEFERRED);
    // Before the next run his rows count for less (what an aged-out verification does): the bucket is no longer due
    // now, but he qualified, so nothing closes.
    _ = repo.addRow("bob", -100);
    _ = check convertCoins(repo, svc, capped, {}, later(3600));
    test:assertEquals(repo.row(b1).coinReference, (), "a recorded qualification is never closed unpaid");
}

@test:Config
function aCarryOnlyQualificationTheCapHeldBackStaysCounted() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("alice", "0xalice");
    repo.addWallet("bob", "0xbob");
    repo.addOldCarry("alice", 150);
    repo.addOldCarry("bob", 150);
    FakeCoins svc = new;
    CoinSettings capped = {walletsEnabled: true, conversionDay: 1, maxCoinsPerRun: 15};
    CoinRunReport first = check convertCoins(repo, svc, capped, {}, DEC1);
    test:assertEquals(first.catchUpSent, 1, "the run cap pays one carry");
    test:assertEquals(repo.runStatusOf(CATCH_UP_PERIOD), RUN_DONE);
    // A raised cap: the other carry, kept by its deferred issue, is paid by a later run.
    CoinSettings raised = {walletsEnabled: true, conversionDay: 1};
    CoinRunReport next = check convertCoins(repo, svc, raised, {}, later(3600));
    test:assertEquals(next.catchUpSent, 1);
    test:assertEquals(svc.transfers().length(), 2);
}

@test:Config
function aClosedCarryStaysClosedWhateverALaterPassEndsIn() returns error? {
    FakeCoinRepo repo = new;
    foreach string e in ["alice", "bob", "carl"] {
        repo.addWallet(e, "0x" + e);
    }
    repo.addOldCarry("alice", 60);
    _ = repo.addRow("bob", 250, month = "2026-10");
    FakeCoins svc = new;
    CoinSettings high = {walletsEnabled: true, conversionDay: 1, monthThresholdPoints: 200};
    CoinRunReport first = check convertCoins(repo, svc, high, {}, DEC1);
    test:assertEquals(first.catchUpSent, 1, "bob is paid; alice's 60 closes under 200");
    test:assertEquals(repo.runStatusOf(CATCH_UP_PERIOD), RUN_DONE);
    // A later pass (for carl's late earlier points) stops on the master balance, and the threshold drops to 50.
    _ = repo.addRow("carl", 300, month = "2026-10");
    CoinSettings low = {walletsEnabled: true, conversionDay: 1, monthThresholdPoints: 50};
    svc.setBalance("1");
    CoinRunReport stopped = check convertCoins(repo, svc, low, {}, later(60));
    test:assertEquals(stopped.status, RUN_STOPPED);
    test:assertEquals(repo.runStatusOf(CATCH_UP_PERIOD), RUN_DONE, "the catch-up's decisions stand");
    svc.setBalance("1000");
    CoinRunReport next = check convertCoins(repo, svc, low, {}, later(120));
    test:assertEquals(next.catchUpSent, 1, "carl is paid");
    test:assertEquals(repo.issueOf("alice", CATCH_UP_PERIOD), (), "the closed carry never comes back");
}

@test:Config
function aRefusedCatchUpTransferIsNotRetriedByTheMonthInTheSameRun() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("alice", "0xalice");
    _ = repo.addRow("alice", 150, month = "2026-10");
    _ = repo.addRow("alice", 150);
    FakeCoins svc = new;
    svc.failFor("0xalice", coins:REJECTED);
    CoinRunReport r = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals(r.failed, 1, "one refused transfer, not two");
    CoinIssue month = <CoinIssue>repo.issueOf("alice", NOV);
    test:assertEquals([month.status, month.lastErrorCode, month.attempts], [COIN_FAILED, ERR_DEFERRED, 0],
            "the month waits for the back-off instead of a second transfer");
}

@test:Config
function aCatchUpWithoutAWalletKeepsItsReferenceUntilPaid() returns error? {
    FakeCoinRepo repo = new;
    _ = repo.addRow("carol", 150, month = "2026-10");
    FakeCoins svc = new;
    _ = check convertCoins(repo, svc, ON, {}, DEC1);
    CoinIssue skipped = <CoinIssue>repo.issueOf("carol", CATCH_UP_PERIOD);
    test:assertEquals(skipped.status, COIN_SKIPPED_NO_WALLET);
    test:assertTrue(skipped.reference.startsWith(CATCH_UP_REFERENCE_PREFIX), "a catch-up reference from the start");
    repo.addWallet("carol", "0xcarol");
    _ = check convertCoins(repo, svc, ON, {}, later(3600));
    CoinIssue paid = <CoinIssue>repo.issueOf("carol", CATCH_UP_PERIOD);
    test:assertEquals([paid.status, paid.reference], [COIN_SENT, skipped.reference]);
}

@test:Config
function anAmbiguousReconcileWaitsForAnOperator() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    _ = repo.addRow("e1", 200);
    FakeCoins svc = new;
    svc.failFor("0xa", coins:OUTCOME_UNKNOWN, "UNKNOWN");
    _ = check convertCoins(repo, svc, ON, {}, DEC1);
    svc.clearFailures();
    _ = svc.recordExtra("0xa", "20");
    _ = svc.recordExtra("0xa", "20.000000000");
    CoinRunReport r = check convertCoins(repo, svc, ON, {}, later(700));
    test:assertEquals([r.stillOpen, r.reconciledSent, r.sent], [1, 0, 0]);
    CoinIssue issue = <CoinIssue>repo.issueOf("e1", NOV);
    test:assertEquals([issue.status, issue.lastErrorCode], [COIN_UNKNOWN, ERR_RECONCILE_AMBIGUOUS]);
    // Again: still waiting, the code is kept.
    CoinRunReport again = check convertCoins(repo, svc, ON, {}, later(800));
    test:assertEquals(again.stillOpen, 1);
}

@test:Config
function aFailedSearchLeavesTheIssueOpen() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    _ = repo.addRow("e1", 200);
    FakeCoins svc = new;
    svc.failFor("0xa", coins:BAD_RESPONSE, "UNKNOWN");
    _ = check convertCoins(repo, svc, ON, {}, DEC1);
    svc.clearFailures();
    svc.setSearchDown(true);
    // New points meanwhile: the employee is passed over while the issue is open (its own rows stay tagged).
    _ = repo.addRow("e1", 300);
    CoinRunReport r = check convertCoins(repo, svc, ON, {}, later(700));
    test:assertEquals([r.stillOpen, r.passedOver, r.sent], [1, 1, 0]);
}

@test:Config
function sentButNotRecordedIsReconciledLater() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    string row = repo.addRow("e1", 200);
    FakeCoins svc = new;
    repo.setFailMarkSent(true);
    CoinRunReport r = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals(r.sent, 1);
    test:assertEquals((<CoinIssue>repo.issueOf("e1", NOV)).status, COIN_PENDING);
    repo.setFailMarkSent(false);
    CoinRunReport next = check convertCoins(repo, svc, ON, {}, later(700));
    test:assertEquals([next.reconciledSent, next.sent], [1, 0]);
    test:assertEquals(repo.row(row).status, types:PAID);
}

@test:Config
function rowsThatChangedUnderThePlanAreLeftForTheNextRun() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    string row = repo.addRow("e1", 200);
    repo.setFailBegin(true);
    FakeCoins svc = new;
    CoinRunReport r = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals([r.status, r.sent, r.passedOver], [RUN_DONE, 0, 1]);
    test:assertEquals(svc.transfers().length(), 0);
    test:assertEquals(repo.row(row).coinReference, (), "not decided: the month stays open for the next run");
    repo.setFailBegin(false);
    CoinRunReport next = check convertCoins(repo, svc, ON, {}, later(60));
    test:assertEquals(next.sent, 1);
}

@test:Config
function theTimeLimitLeavesTheRestForARerun() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    _ = repo.addRow("e1", 200);
    FakeCoins svc = new;
    CoinRunReport r = check convertCoins(repo, svc, ON, {maxSeconds: -1}, DEC1);
    test:assertEquals([r.status, r.sent], [RUN_PARTIAL, 0]);
    test:assertEquals(repo.runStatusOf(NOV), RUN_PARTIAL);
    CoinRunReport rest = check convertCoins(repo, svc, ON, {}, later(60));
    test:assertEquals([rest.status, rest.sent], [RUN_DONE, 1]);
}

// ---- wallet capture ----

@test:Config
function captureTakesTheDefaultWalletElseTheFirst() returns error? {
    FakeCoinRepo repo = new;
    FakeCoins svc = new;
    svc.setUserWallets([{address: "0xfirst", balance: "0", isDefault: false},
        {address: "0xdefault", balance: "3", isDefault: true}]);
    CoinWallet? w = check captureWallet(repo, svc, "e1", "jwt", (), DEC1);
    test:assertEquals((<CoinWallet>w).walletAddress, "0xdefault");
    svc.setUserWallets([{address: "0xonly", balance: "0", isDefault: false}]);
    w = check captureWallet(repo, svc, "e1", "jwt", (), DEC1);
    test:assertEquals((<CoinWallet>w).walletAddress, "0xonly");
    test:assertEquals((<CoinWallet>check repo.walletOf("e1")).walletAddress, "0xonly");
    svc.setUserWallets([]);
    test:assertEquals(check captureWallet(repo, svc, "e2", "jwt", (), DEC1), (), "no wallet at the service");
    CoinWallet|error? refused = captureWallet(repo, svc, "e2", "refused", (), DEC1);
    test:assertTrue(refused is coins:CoinsError);
}

@test:Config
function aCarryTheDirectoryLeftOutIsKeptPastTheCatchUp() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("alice", "0xalice");
    repo.addOldCarry("alice", 150);
    FakeCoins svc = new;
    CoinRunReport first = check convertCoins(repo, svc, ON, {notInDirectory: {"alice": true}}, DEC1);
    test:assertEquals([first.catchUpSent, first.notInDirectory], [0, 1]);
    test:assertEquals(repo.runStatusOf(CATCH_UP_PERIOD), RUN_DONE);
    CoinIssue kept = <CoinIssue>repo.issueOf("alice", CATCH_UP_PERIOD);
    test:assertEquals([kept.status, kept.lastErrorCode], [COIN_FAILED, ERR_DEFERRED], "the carry is recorded, not closed");
    // Listed again: a later run pays the carry.
    CoinRunReport next = check convertCoins(repo, svc, ON, {}, later(3600));
    test:assertEquals(next.catchUpSent, 1);
    test:assertEquals((<CoinIssue>repo.issueOf("alice", CATCH_UP_PERIOD)).status, COIN_SENT);
}

@test:Config
function aCarryWhoseIssueCouldNotStartIsKeptPastTheCatchUp() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("alice", "0xalice");
    repo.addOldCarry("alice", 150);
    repo.setFailBegin(true);
    FakeCoins svc = new;
    CoinRunReport first = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals([first.catchUpSent, first.passedOver], [0, 1]);
    test:assertEquals(repo.runStatusOf(CATCH_UP_PERIOD), RUN_DONE);
    test:assertEquals((<CoinIssue>repo.issueOf("alice", CATCH_UP_PERIOD)).lastErrorCode, ERR_DEFERRED);
    repo.setFailBegin(false);
    CoinRunReport next = check convertCoins(repo, svc, ON, {}, later(3600));
    test:assertEquals(next.catchUpSent, 1, "the carry is paid by the next run");
}

@test:Config
function rowsOfSomeoneTheDirectoryLeftOutStayOpenEvenWhenNotCandidates() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("e1", "0xa");
    _ = repo.addRow("e1", 200);
    string flagged = repo.addRow("gone", 300, status = ());
    FakeCoins svc = new;
    CoinRunReport r = check convertCoins(repo, svc, ON, {notInDirectory: {"gone": true}}, DEC1);
    test:assertEquals([r.status, r.sent], [RUN_DONE, 1]);
    test:assertEquals(repo.row(flagged).coinReference, (), "an action-required row of an unassessed person stays open");
}

@test:Config
function aClosedCarryNoLongerCountsTowardKeepingEarlierPoints() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("alice", "0xalice");
    repo.addWallet("bob", "0xbob");
    repo.addOldCarry("alice", 60);
    _ = repo.addRow("bob", 150, month = "2026-10");
    FakeCoins svc = new;
    _ = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals(repo.runStatusOf(CATCH_UP_PERIOD), RUN_DONE);
    test:assertEquals(repo.issueOf("alice", CATCH_UP_PERIOD), (), "60 closed under 100");
    // 50 late earlier points: the closed 60 doesn't count, so 50 is under the threshold and closes.
    string late = repo.addRow("alice", 50, month = "2026-10");
    _ = check convertCoins(repo, svc, ON, {}, later(3600));
    test:assertEquals(repo.row(late).coinReference, EXPIRED_EARLIER);
}

@test:Config
function aCarryQualifiedOnlyAtTheExpiryIsPaidByTheNextRun() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("alice", "0xalice");
    repo.addOldCarry("alice", 60);
    string held = repo.addRow("alice", 20, month = "2026-10");
    string waiting = repo.addRow("alice", 60, (), month = "2026-10");
    // Planning sees 60 + 20 = 80; a PO clears the waiting 60 before the expiry, which then counts 140 and keeps them.
    repo.setClearBeforeCatchUpExpiry(waiting);
    FakeCoins svc = new;
    CoinRunReport first = check convertCoins(repo, svc, ON, {}, DEC1);
    test:assertEquals(first.catchUpSent, 0, "under 100 when planned");
    test:assertEquals(repo.runStatusOf(CATCH_UP_PERIOD), RUN_DONE);
    test:assertEquals(repo.issueOf("alice", CATCH_UP_PERIOD), (), "no issue: the open rows keep the carry counted");
    test:assertEquals(repo.row(held).coinReference, (), "kept, not expired");
    CoinRunReport next = check convertCoins(repo, svc, ON, {}, later(3600));
    test:assertEquals(next.catchUpSent, 1, "the next run pays the 80 points and the carry");
    CoinIssue paid = <CoinIssue>repo.issueOf("alice", CATCH_UP_PERIOD);
    test:assertEquals([paid.status, paid.pointsIn, paid.carryIn, paid.coins], [COIN_SENT, 80, 60, 14d]);
    test:assertNotEquals(repo.row(waiting).coinReference, EXPIRED_EARLIER);
}

@test:Config
function aCarryOfSomeoneTheDirectoryLeftOutStillCountsAfterTheCatchUp() returns error? {
    FakeCoinRepo repo = new;
    repo.addWallet("bob", "0xbob");
    repo.addOldCarry("bob", 30);
    _ = repo.addRow("bob", 40, month = "2026-10");
    string waiting = repo.addRow("bob", 50, (), month = "2026-10");
    FakeCoins svc = new;
    // Not listed, and under 100 anyway (30 + 40): no issue, but the rows stay open.
    CoinRunReport first = check convertCoins(repo, svc, ON, {notInDirectory: {"bob": true}}, DEC1);
    test:assertEquals([first.catchUpSent, first.notInDirectory], [0, 1]);
    test:assertEquals(repo.runStatusOf(CATCH_UP_PERIOD), RUN_DONE);
    test:assertEquals(repo.issueOf("bob", CATCH_UP_PERIOD), ());
    // Listed again, and the PO clears the waiting 50: 40 + 50 + the carry 30 reach 100.
    repo.clearRow(waiting);
    CoinRunReport next = check convertCoins(repo, svc, ON, {}, later(3600));
    test:assertEquals(next.catchUpSent, 1);
    CoinIssue paid = <CoinIssue>repo.issueOf("bob", CATCH_UP_PERIOD);
    test:assertEquals([paid.status, paid.pointsIn, paid.carryIn, paid.coins], [COIN_SENT, 90, 30, 12d]);
}
