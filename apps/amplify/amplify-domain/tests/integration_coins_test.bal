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

// The Coins conversion repositories against PostgreSQL (V026, ADR-048, monthly rule V043): begin tags exactly the
// planned rows, SENT pays them (and they are final), FAILED gives them back, a retry reuses the issue, the run totals,
// the wallet, the Coins summary, the month a row counts in and the expiry of a closed month. The database is shared
// with the other integration tests, so every read is filtered to this test's employees and period, and the expiry
// only ever touches months no other test writes.

import amplify_common.types;
import amplify_domain.scoring;

import ballerina/test;
import ballerina/time;
import ballerinax/postgresql;

function find(scoring:CoinCandidate[] all, string employeeId) returns scoring:CoinCandidate? {
    foreach scoring:CoinCandidate c in all {
        if c.employeeId == employeeId {
            return c;
        }
    }
    return ();
}

// The calendar month (UTC) that contains `t`, as a run decides it.
function monthAround(time:Utc t) returns scoring:CoinMonth {
    time:Civil c = time:utcToCivil(t);
    int y = c.month == 12 ? c.year + 1 : c.year;
    int m = c.month == 12 ? 1 : c.month + 1;
    time:Utc nextFirst = checkpanic time:utcFromCivil({year: y, month: m, day: 1, hour: 0, minute: 0, second: 0,
        utcOffset: {hours: 0, minutes: 0}});
    return <scoring:CoinMonth>scoring:conversionMonth(nextFirst, 1);
}

function ledgerStatus(postgresql:Client db, string reference) returns [string?, string?]|error {
    record {|string? status; string? coin_reference;|} r = check db->queryRow(`
        SELECT status, coin_reference FROM scoring_points_ledger WHERE reference = ${reference}`);
    return [r.status, r.coin_reference];
}

@test:Config {groups: ["integration"], enable: itEnabled}
function testCoinRepositoryRoundTrip() returns error? {
    postgresql:Client db = check jobs();
    string po = check newEmployee(db, "coin-po");
    string alice = check newEmployee(db, "coin-alice");
    string bob = check newEmployee(db, "coin-bob");
    scoring:PgLedgerRepository ledger = new (db, poActor(po));
    time:Utc now = time:utcNow();
    types:LedgerEntry a1 = check scoring:adjustPoints(ledger, alice, 150, "it", po, (), (), now);
    types:LedgerEntry a2 = check scoring:adjustPoints(ledger, alice, 80, "it", po, (), (), now);
    types:LedgerEntry b1 = check scoring:adjustPoints(ledger, bob, 120, "it", po, (), (), now);

    scoring:PgCoinWalletRepository wallets = new (db, poActor(alice));
    scoring:CoinWallet w = check wallets.saveWallet(alice, "0xalice0000aaaa", now);
    test:assertEquals(w.walletAddress, "0xalice0000aaaa");
    scoring:CoinWallet again = check wallets.saveWallet(alice, "0xalice0000aaaa", time:utcAddSeconds(now, 60));
    test:assertEquals(again.capturedAt, w.capturedAt, "the same address keeps its capture time");
    scoring:CoinWallet changed = check wallets.saveWallet(alice, "0xalice1111bbbb", time:utcAddSeconds(now, 120));
    test:assertNotEquals(changed.capturedAt, w.capturedAt, "a new address restarts it");
    test:assertEquals((<scoring:CoinWallet>check wallets.walletOf(alice)).walletAddress, "0xalice1111bbbb");
    test:assertEquals(check wallets.walletOf(bob), ());
    test:assertEquals(check count(db, `SELECT count(*)::int FROM audit_log WHERE action = 'CoinWalletCaptured'
        AND entity_id = ${alice} AND after::text LIKE '%…%'`), 3, "audited with the masked address only");
    test:assertEquals(check count(db, `SELECT count(*)::int FROM audit_log WHERE action = 'CoinWalletCaptured'
        AND entity_id = ${alice} AND after->>'changed' = 'true'
        AND after->>'previousWalletAddress' = '0xalic…aaaa' AND after->>'walletAddress' = '0xalic…bbbb'`), 1,
        "a change keeps the masked address it replaced");
    test:assertEquals(check count(db, `SELECT count(*)::int FROM audit_log WHERE action = 'CoinWalletCaptured'
        AND entity_id = ${alice} AND after::text LIKE '%0xalice%'`), 0, "never a full address");

    scoring:PgCoinRepository repo = new (db);
    // A period of its own: the shared database may hold others, and a rerun on the same database must not reuse it.
    int n = check int:fromHexString(uniq().substring(0, 4));
    string period = string `2091-${(n / 100 % 100).toString().padZero(2)}-${(n % 100).toString().padZero(2)}`;
    scoring:CoinRun run = check repo.openRun(period, now);
    scoring:CoinRun reopened = check repo.openRun(period, now);
    test:assertEquals(reopened.id, run.id, "one run per period");

    scoring:CoinCandidate ca = <scoring:CoinCandidate>find(check repo.candidates(monthAround(now), now), alice);
    test:assertEquals(ca.walletAddress, "0xalice1111bbbb");
    test:assertEquals(ca.carryIn, 0);
    test:assertEquals(from scoring:ConvertibleRow r in ca.rows select r.reference, [a1.reference, a2.reference]);
    scoring:CoinCandidate cb = <scoring:CoinCandidate>find(check repo.candidates(monthAround(now), now), bob);
    test:assertEquals(cb.walletAddress, ());

    scoring:CoinSettings settings = {walletsEnabled: true};
    scoring:CoinPlan pa = <scoring:CoinPlan>scoring:planMonth(ca, settings, 1000);
    scoring:CoinIssue ia = check repo.begin(pa, run.id, now);
    test:assertEquals([ia.status, ia.attempts, ia.coins, ia.carryOut], [scoring:COIN_PENDING, 1, 23d, 0],
            "all 230 of the month's points at 100 = 10");
    test:assertEquals(check count(db, `SELECT count(*)::int FROM scoring_coin_issue
        WHERE id = CAST(${ia.id} AS uuid) AND rule = 'MONTHLY_THRESHOLD'`), 1);
    test:assertEquals(check ledgerStatus(db, a1.reference), ["HELD", ia.reference], "tagged, still HELD");
    test:assertEquals(check repo.committedCoins(run.id), 23d);
    test:assertTrue(find(check repo.candidates(monthAround(now), now), alice) is (), "tagged rows are no longer convertible");
    error? heldDuringTransfer = ledger.updateSettlement(a1.reference, (), now);
    test:assertTrue(heldDuringTransfer is types:DomainError && heldDuringTransfer.detail().code == types:ERR_ALREADY_PAID,
            "a row a conversion has claimed can't be set action required mid-transfer");
    test:assertEquals(check ledgerStatus(db, a1.reference), ["HELD", ia.reference], "unchanged");
    test:assertTrue(repo.begin(pa, run.id, now) is error, "an open issue is never overwritten");
    boolean openFound = false;
    foreach scoring:CoinIssue i in check repo.openIssues() {
        openFound = openFound || i.id == ia.id;
    }
    test:assertTrue(openFound);

    // Refused: the rows come back, then the same issue is tried again with the same reference.
    check repo.markFailed(ia, "RECIPIENT_NOT_FOUND", time:utcAddSeconds(now, 900), now);
    test:assertEquals(check ledgerStatus(db, a1.reference), ["HELD", ()]);
    scoring:CoinIssue failed = <scoring:CoinIssue>(check repo.issuesOf(run.id))[alice];
    test:assertEquals([failed.status, failed.lastErrorCode], [scoring:COIN_FAILED, "RECIPIENT_NOT_FOUND"]);
    scoring:CoinIssue retried = check repo.begin(pa, run.id, time:utcAddSeconds(now, 1000));
    test:assertEquals([retried.id, retried.reference, retried.attempts], [ia.id, ia.reference, 2]);

    // Unknown, then sent: the rows are PAID and final.
    check repo.markUnknown(retried, "OUTCOME_UNKNOWN", now);
    test:assertFalse(check repo.transferTaken("tx-it-" + alice));
    check repo.markSent(retried, "tx-it-" + alice, now);
    test:assertTrue(check repo.transferTaken("tx-it-" + alice));
    test:assertEquals(check ledgerStatus(db, a2.reference), ["PAID", ia.reference]);
    test:assertTrue(repo.markSent(retried, "tx-it-2", now) is error, "a SENT issue is closed");
    error? repaid = ledger.updateSettlement(a1.reference, (), now);
    test:assertTrue(repaid is types:DomainError && repaid.detail().code == types:ERR_ALREADY_PAID, "PAID is final");
    error? paidDirect = ledger.updateSettlement(b1.reference, types:PAID, now);
    test:assertTrue(paidDirect is types:DomainError && paidDirect.detail().code == types:ERR_PAID_NOT_ALLOWED);
    test:assertEquals(check count(db, `SELECT count(*)::int FROM audit_log WHERE entity_id = ${ia.id}
        AND action IN ('CoinIssueFailed', 'CoinIssueUnknown', 'CoinsIssued')`), 3);

    // Bob has no wallet: skipped, his row untouched; a second skip updates the same issue.
    scoring:CoinPlan pb = <scoring:CoinPlan>scoring:planMonth(cb, settings, ());
    check repo.skipNoWallet(pb, run.id, now);
    check repo.skipNoWallet(pb, run.id, now);
    test:assertEquals(check ledgerStatus(db, b1.reference), ["HELD", ()]);
    test:assertEquals((<scoring:CoinIssue>(check repo.issuesOf(run.id))[bob]).status, scoring:COIN_SKIPPED_NO_WALLET);

    scoring:CoinRunTotals totals = check repo.finishRun(run.id, scoring:RUN_DONE, (), now);
    scoring:CoinRunTotals expectedTotals = {issuesSent: 1, coinsSent: 23, issuesFailed: 0, issuesUnknown: 0, issuesSkipped: 1};
    test:assertEquals(totals, expectedTotals);
    _ = check repo.finishRun(run.id, scoring:RUN_STOPPED, scoring:STOP_INSUFFICIENT_BALANCE, now);
    test:assertTrue(repo.finishRun(run.id, scoring:RUN_STOPPED, (), now) is error, "STOPPED needs a reason");

    // Nothing carries: alice has nothing left to convert; the summary shows what she got.
    test:assertTrue(find(check repo.candidates(monthAround(now), now), alice) is (), "no carry");
    scoring:CoinSummary summary = check scoring:coinSummaryOf(db, alice);
    test:assertEquals(summary.coinsReceived, 23d);
    test:assertEquals(summary.walletAddress, "0xalice1111bbbb");
    scoring:PointsSummary points = check scoring:pointsSummaryOf(db, alice);
    test:assertEquals([points.held, points.paid], [0, 230]);
    scoring:CoinSummary none = check scoring:coinSummaryOf(db, bob);
    test:assertEquals(none.coinsReceived, 0d);
    test:assertEquals(none.walletAddress, ());

    // History: the conversion is a row of its own next to the ledger rows; a skipped issue moved nothing and is not.
    scoring:TimelinePage timeline = check scoring:timelineOf(db, alice, 0, 10);
    test:assertEquals(timeline.total, 3);
    scoring:CoinConversion[] conversions = from scoring:TimelineEntry e in timeline.items
        where e is scoring:CoinConversion select e;
    test:assertEquals(conversions.length(), 1);
    test:assertEquals([conversions[0].points, conversions[0].coins], [230, 23d], "the month's points, all converted");
    test:assertEquals(conversions[0].status, scoring:COIN_SENT);
    test:assertEquals(conversions[0].transferReference, "tx-it-" + alice);
    test:assertEquals(conversions[0].reference, ia.reference);
    scoring:TimelinePage second = check scoring:timelineOf(db, alice, 1, 2);
    test:assertEquals([second.total, second.items.length()], [3, 1], "paged across both kinds");
    scoring:TimelinePage past = check scoring:timelineOf(db, alice, 5, 2);
    test:assertEquals([past.total, past.items.length()], [3, 0]);
    scoring:TimelinePage bobs = check scoring:timelineOf(db, bob, 0, 10);
    test:assertEquals(bobs.total, 1, "SKIPPED_NO_WALLET is not a history row");
    check db.close();
}

// A month far in the past that no other test writes.
function utcAt(string iso) returns time:Utc => checkpanic time:utcFromString(iso);

@test:Config {groups: ["integration"], enable: itEnabled}
function testAMonthCountsWhereItWasEarnedAndClosesWhenDecided() returns error? {
    postgresql:Client db = check jobs();
    string po = check newEmployee(db, "month-po");
    string carol = check newEmployee(db, "month-carol");
    string dan = check newEmployee(db, "month-dan");
    scoring:PgLedgerRepository ledger = new (db, poActor(po));
    // March 1991: carol earns 150 + 30, dan 40; dan also has 50 left from February.
    types:LedgerEntry c1 = check scoring:adjustPoints(ledger, carol, 150, "it", po, (), (), utcAt("1991-03-10T10:00:00Z"));
    types:LedgerEntry c2 = check scoring:adjustPoints(ledger, carol, 30, "it", po, (), (), utcAt("1991-03-20T10:00:00Z"));
    types:LedgerEntry d1 = check scoring:adjustPoints(ledger, dan, 40, "it", po, (), (), utcAt("1991-03-12T10:00:00Z"));
    types:LedgerEntry d0 = check scoring:adjustPoints(ledger, dan, 50, "it", po, (), (), utcAt("1991-02-12T10:00:00Z"));
    // April 2nd: carol's 30 is reversed before March is decided. The reversal counts in March, with its row.
    types:LedgerEntry rev = check scoring:reverseEntry(ledger, c2.reference, "it", po, (), utcAt("1991-04-02T10:00:00Z"));
    // April's own row is not March's.
    types:LedgerEntry april = check scoring:adjustPoints(ledger, carol, 500, "it", po, (), (), utcAt("1991-04-03T10:00:00Z"));

    scoring:PgCoinRepository repo = new (db);
    scoring:CoinMonth march = <scoring:CoinMonth>scoring:conversionMonth(utcAt("1991-04-05T00:00:00Z"), 5);
    test:assertEquals(march.period, "1991-03");
    scoring:CoinCandidate[] all = check repo.candidates(march, ());
    scoring:CoinCandidate cc = <scoring:CoinCandidate>find(all, carol);
    string[] carolRows = from scoring:ConvertibleRow r in cc.rows select r.reference;
    test:assertEquals(carolRows.sort(),
            (<string[]>[c1.reference, c2.reference, rev.reference]).sort(),
            "March's rows and the reversal of one of them");
    scoring:CoinSettings settings = {walletsEnabled: true};
    scoring:CoinPlan pc = <scoring:CoinPlan>scoring:planMonth(cc, settings, ());
    test:assertEquals([pc.pointsIn, pc.coins], [150, 15d], "150 points at 100 = 10");
    scoring:CoinCandidate dc = <scoring:CoinCandidate>find(all, dan);
    test:assertEquals(from scoring:ConvertibleRow r in dc.rows select r.reference, [d1.reference],
            "February is not March's");
    test:assertEquals(scoring:planMonth(dc, settings, ()), (), "40 is below the threshold");

    // February was never decided: it stays open (listed for the next run to decide), and nothing in it closes.
    string[] undecided = check repo.openMonths(utcAt("1991-01-01T00:00:00Z"), march.'start);
    test:assertTrue(undecided.indexOf("1991-02") is int, "a month no run decided stays open");
    test:assertEquals(check ledgerStatus(db, d0.reference), ["HELD", ()]);
    test:assertEquals(check ledgerStatus(db, d1.reference), ["HELD", ()]);
    // The screen's figure is the conversion's: carol's March counts 150 (her reversed 30 nets out).
    test:assertEquals(check scoring:convertibleMonthPoints(db, carol, march, ()), 150);
    test:assertEquals(check scoring:convertibleMonthPoints(db, dan, march, ()), 40);

    // March decided: carol has an issue, dan none. Dan's March closes; carol's issue keeps hers until it settles.
    scoring:CoinRun run = check repo.openRun(check itPeriod(), utcAt("1991-04-05T00:00:00Z"));
    check repo.skipNoWallet(pc, run.id, utcAt("1991-04-05T00:00:00Z"));
    // Eve's March turns up between the run's planning and its expiry (her rows weren't planned): the expiry checks
    // the threshold again in its own transaction and spares her.
    string eve = check newEmployee(db, "month-eve");
    types:LedgerEntry e1 = check scoring:adjustPoints(ledger, eve, 120, "it", po, (), (), utcAt("1991-03-15T10:00:00Z"));
    // Fred qualified but the cap left nothing for him: recorded as deferred, so his month stays open too.
    string fred = check newEmployee(db, "month-fred");
    types:LedgerEntry f1 = check scoring:adjustPoints(ledger, fred, 100, "it", po, (), (), utcAt("1991-03-16T10:00:00Z"));
    scoring:CoinPlan pf = <scoring:CoinPlan>scoring:planMonth(<scoring:CoinCandidate>find(check repo.candidates(march, ()),
        fred), settings, ());
    pf.walletAddress = "0xfred";
    check repo.deferQualified(pf, run.id, utcAt("1991-04-05T00:00:00Z"));
    check repo.deferQualified(pf, run.id, utcAt("1991-04-05T00:00:01Z"));
    test:assertEquals(check count(db, `SELECT count(*)::int FROM scoring_coin_issue WHERE employee_id = ${fred}
        AND status = 'FAILED' AND last_error_code = 'DEFERRED' AND attempts = 0 AND next_attempt_at IS NULL`), 1,
        "one deferred issue, no back-off");
    int closed = check repo.expireMonth(march, run.id, [], {thresholdPoints: 100, verifiedSince: ()},
            utcAt("1991-04-05T00:00:00Z"));
    test:assertTrue(closed >= 1);
    test:assertEquals(check ledgerStatus(db, e1.reference), ["HELD", ()], "qualified at the expiry: kept");
    test:assertEquals(check ledgerStatus(db, f1.reference), ["HELD", ()], "deferred: kept");
    scoring:CoinIssue fredPaid = check repo.begin(pf, run.id, utcAt("1991-05-05T00:00:00Z"));
    test:assertEquals(fredPaid.attempts, 1, "a deferral is taken up by the next run");
    test:assertEquals(check ledgerStatus(db, d1.reference), ["HELD", "EXP-1991-03"]);
    test:assertEquals(check ledgerStatus(db, c1.reference), ["HELD", ()], "a skipped issue keeps the month open");
    test:assertEquals(check ledgerStatus(db, april.reference), ["HELD", ()], "April is not decided");
    test:assertTrue(check count(db, `SELECT count(*)::int FROM audit_log WHERE action = 'CoinPointsExpired'
        AND after->>'bound' = '1991-03'`) >= 1, "the expiry is audited");

    // An expired row is never paid: it is no candidate, and the PO can't settle it either.
    test:assertTrue(find(check repo.candidates(march, ()), dan) is ());
    error? settled = ledger.updateSettlement(d1.reference, (), utcAt("1991-04-06T00:00:00Z"));
    test:assertTrue(settled is types:DomainError && settled.detail().code == types:ERR_ALREADY_PAID);
    scoring:PointsSummary danPoints = check scoring:pointsSummaryOf(db, dan);
    test:assertEquals([danPoints.held, danPoints.expired], [50, 40], "March closed; February, undecided, is kept");
    // A PO reverses dan's closed row: the correction is recorded, but it never converts (its row never will).
    types:LedgerEntry danRev = check scoring:reverseEntry(ledger, d1.reference, "it", po, (), utcAt("1991-04-07T00:00:00Z"));
    test:assertTrue(find(check repo.candidates(march, ()), dan) is (), "the reversal of a closed row is no candidate");
    test:assertEquals(check scoring:convertibleMonthPoints(db, dan, march, ()), 0);
    test:assertEquals(check ledgerStatus(db, danRev.reference), ["HELD", ()]);

    // Carol qualified but had no wallet: her March is never closed. It stays open for every later run.
    string[] later = check repo.openMonths(utcAt("1991-01-01T00:00:00Z"), utcAt("1991-05-01T00:00:00Z"));
    test:assertTrue(later.indexOf("1991-03") is int, "a qualified person's month stays open until paid");
    test:assertEquals(check ledgerStatus(db, c1.reference), ["HELD", ()]);
    test:assertEquals(check ledgerStatus(db, rev.reference), ["HELD", ()]);
    // In May she has a wallet: the same issue is retried (same reference) and her March is paid.
    test:assertEquals((check repo.findRun(run.period) ?: {id: "", period: ""}).id, run.id);
    pc.walletAddress = "0xcarol";
    scoring:CoinIssue retried = check repo.begin(pc, run.id, utcAt("1991-05-05T00:00:00Z"));
    check repo.markSent(retried, "tx-month-" + carol, utcAt("1991-05-05T00:00:00Z"));
    test:assertEquals(check ledgerStatus(db, c1.reference), ["PAID", retried.reference]);
    test:assertEquals(check ledgerStatus(db, rev.reference), ["PAID", retried.reference], "the pair is paid together");
    test:assertEquals(check ledgerStatus(db, april.reference), ["HELD", ()]);
    check db.close();
}

@test:Config {groups: ["integration"], enable: itEnabled}
function testTheCatchUpIsRecordedOnceAndClosesEarlierPoints() returns error? {
    postgresql:Client db = check jobs();
    string po = check newEmployee(db, "catch-po");
    string fay = check newEmployee(db, "catch-fay");
    string gus = check newEmployee(db, "catch-gus");
    string hal = check newEmployee(db, "catch-hal");
    string ivy = check newEmployee(db, "catch-ivy");
    scoring:PgLedgerRepository ledger = new (db, poActor(po));
    scoring:PgCoinRepository repo = new (db);
    // The catch-up run is one row for the whole database, and this test finishes it: a rerun against the same database
    // starts it again, so the carries below count in until this run's catch-up decides them.
    _ = check db->execute(`UPDATE scoring_coin_run SET status = 'RUNNING', stop_reason = NULL
        WHERE period = ${scoring:CATCH_UP_PERIOD}`);
    // The shared database's cutover sits in 1985, before every other test's rows, and never moves once recorded.
    time:Utc cutover = utcAt("1985-01-01T00:00:00Z");
    scoring:CatchUp first = check repo.openCatchUp(cutover, utcAt("1985-01-05T00:00:00Z"));
    test:assertEquals(first.coversBefore, cutover);
    scoring:CatchUp again = check repo.openCatchUp(utcAt("2026-11-01T00:00:00Z"), utcAt("2026-12-05T00:00:00Z"));
    test:assertEquals([again.id, again.coversBefore], [first.id, cutover], "recorded once, never moved");

    types:LedgerEntry f1 = check scoring:adjustPoints(ledger, fay, 150, "it", po, (), (), utcAt("1984-05-10T10:00:00Z"));
    types:LedgerEntry g1 = check scoring:adjustPoints(ledger, gus, 60, "it", po, (), (), utcAt("1984-06-10T10:00:00Z"));
    types:LedgerEntry h1 = check scoring:adjustPoints(ledger, hal, 40, "it", po, (), (), utcAt("1984-07-10T10:00:00Z"));
    // Gus's last paid conversion under the block rule left 50 points carried.
    scoring:CoinRun old = check repo.openRun(check itPeriod(), utcAt("1984-08-01T00:00:00Z"));
    scoring:CoinIssue blocks = check repo.begin({employeeId: gus, pointsIn: 150, carryIn: 0, coins: 10, carryOut: 50,
        blockPoints: 100, blockCoins: 10, references: [], walletAddress: "0xgus", rule: scoring:RULE_BLOCKS}, old.id,
        utcAt("1984-08-01T00:00:00Z"));
    check repo.markSent(blocks, "tx-old-" + gus, utcAt("1984-08-01T00:00:00Z"));
    // Ivy's left 60 carried, and she has nothing else: the catch-up closes it under the target.
    scoring:CoinIssue ivyBlocks = check repo.begin({employeeId: ivy, pointsIn: 160, carryIn: 0, coins: 10, carryOut: 60,
        blockPoints: 100, blockCoins: 10, references: [], walletAddress: "0xivy", rule: scoring:RULE_BLOCKS}, old.id,
        utcAt("1984-08-01T00:00:00Z"));
    check repo.markSent(ivyBlocks, "tx-old-" + ivy, utcAt("1984-08-01T00:00:00Z"));

    scoring:CoinCandidate[] all = check repo.catchUpCandidates(cutover, ());
    scoring:CoinCandidate fc = <scoring:CoinCandidate>find(all, fay);
    scoring:CoinCandidate gc = <scoring:CoinCandidate>find(all, gus);
    test:assertEquals(from scoring:ConvertibleRow r in fc.rows select r.reference, [f1.reference]);
    test:assertEquals([gc.carryIn, gc.rows.length()], [50, 1], "the old carry counts in");
    scoring:CoinSettings settings = {walletsEnabled: true};
    scoring:CoinPlan pf = <scoring:CoinPlan>scoring:planCatchUp(fc, settings, ());
    scoring:CoinPlan pg = <scoring:CoinPlan>scoring:planCatchUp(gc, settings, ());
    test:assertEquals([pf.coins, pg.coins, pg.carryIn], [15d, 11d, 50], "60 + 50 carried = 110 points");
    test:assertEquals(scoring:planCatchUp(<scoring:CoinCandidate>find(all, hal), settings, ()), (), "40 is under the target");

    pf.walletAddress = "0xfay";
    pg.walletAddress = "0xgus";
    scoring:CoinIssue fi = check repo.begin(pf, first.id, utcAt("1985-01-05T00:00:00Z"));
    test:assertTrue(fi.reference.startsWith(scoring:CATCH_UP_REFERENCE_PREFIX));
    scoring:CoinIssue gi = check repo.begin(pg, first.id, utcAt("1985-01-05T00:00:00Z"));
    test:assertEquals(check count(db, `SELECT count(*)::int FROM scoring_coin_issue
        WHERE id = CAST(${gi.id} AS uuid) AND rule = 'CATCH_UP' AND carry_in = 50`), 1);
    check repo.markSent(fi, "tx-catch-" + fay, utcAt("1985-01-05T00:00:00Z"));
    test:assertEquals((check scoring:coinSummaryOf(db, gus)).legacyCarry, 50, "the old carry isn't converted yet");
    check repo.markSent(gi, "tx-catch-" + gus, utcAt("1985-01-05T00:00:00Z"));
    test:assertEquals((check scoring:coinSummaryOf(db, gus)).legacyCarry, 0, "the catch-up paid it");
    test:assertEquals(check ledgerStatus(db, g1.reference), ["PAID", gi.reference]);

    // Everyone the catch-up decided: what is left closes as earlier points.
    int closed = check repo.expireCatchUp(first.id, cutover, [], {thresholdPoints: 100, verifiedSince: ()},
            utcAt("1985-01-05T00:00:00Z"));
    test:assertTrue(closed >= 1);
    test:assertEquals(check ledgerStatus(db, h1.reference), ["HELD", scoring:EXPIRED_EARLIER]);
    test:assertTrue(find(check repo.catchUpCandidates(cutover, ()), fay) is (), "paid once");
    // Earlier points that turn up after the window are not closed unseen: later runs decide them by the catch-up rule.
    types:LedgerEntry late = check scoring:adjustPoints(ledger, hal, 500, "it", po, (), (), utcAt("1984-09-10T10:00:00Z"));
    scoring:CoinCandidate hc = <scoring:CoinCandidate>find(check repo.catchUpCandidates(cutover, ()), hal);
    string[] halRows = from scoring:ConvertibleRow r in hc.rows select r.reference;
    test:assertEquals(halRows, [late.reference]);
    // Once DONE, the catch-up stays DONE: a later pass that stops can't reopen what it closed.
    _ = check repo.finishRun(first.id, scoring:RUN_DONE, (), utcAt("1985-01-05T00:00:00Z"));
    _ = check repo.finishRun(first.id, scoring:RUN_STOPPED, scoring:STOP_INSUFFICIENT_BALANCE,
            utcAt("1985-01-06T00:00:00Z"));
    test:assertEquals(check count(db, `SELECT count(*)::int FROM scoring_coin_run WHERE id = CAST(${first.id} AS uuid)
        AND status = 'DONE' AND stop_reason IS NULL`), 1);
    // Ivy's carry closed under the target with nothing of hers left open: it doesn't come back, for planning or for
    // the expiry's own check.
    test:assertTrue(find(check repo.catchUpCandidates(cutover, ()), ivy) is (), "a closed carry stays closed");
    test:assertEquals(check count(db, `SELECT count(*)::int FROM scoring_coin_issue i
        JOIN scoring_coin_run r ON r.id = i.run_id WHERE r.period = ${scoring:CATCH_UP_PERIOD} AND i.employee_id = ${ivy}`),
        0, "closed without an issue");
    // Jo's 70 earlier points are kept (not assessed: the directory didn't list her), so her 40 carried stay counted
    // after the catch-up is DONE, and a later pass sees 110.
    string jo = check newEmployee(db, "catch-jo");
    types:LedgerEntry j1 = check scoring:adjustPoints(ledger, jo, 70, "it", po, (), (), utcAt("1984-09-10T10:00:00Z"));
    scoring:CoinIssue joBlocks = check repo.begin({employeeId: jo, pointsIn: 140, carryIn: 0, coins: 10, carryOut: 40,
        blockPoints: 100, blockCoins: 10, references: [], walletAddress: "0xjo", rule: scoring:RULE_BLOCKS}, old.id,
        utcAt("1984-08-01T00:00:00Z"));
    check repo.markSent(joBlocks, "tx-old-" + jo, utcAt("1984-08-01T00:00:00Z"));
    _ = check repo.expireCatchUp(first.id, cutover, [hal, jo], {thresholdPoints: 200, verifiedSince: ()},
            utcAt("1985-01-06T00:00:00Z"));
    test:assertEquals(check ledgerStatus(db, j1.reference), ["HELD", ()], "kept, not closed");
    scoring:CoinCandidate jc = <scoring:CoinCandidate>find(check repo.catchUpCandidates(cutover, ()), jo);
    test:assertEquals([jc.carryIn, jc.rows.length()], [40, 1], "the kept rows keep the carry counted");
    check db.close();
}

function itPeriod() returns string|error {
    int n = check int:fromHexString(uniq().substring(0, 4));
    return string `2092-${(n / 100 % 100).toString().padZero(2)}-${(n % 100).toString().padZero(2)}`;
}

@test:Config {groups: ["integration"], enable: itEnabled}
function testSettledIssueWalletsAreMasked() returns error? {
    postgresql:Client db = check jobs();
    string carol = check newEmployee(db, "coin-carol");
    scoring:PgCoinRepository repo = new (db);
    int n = check int:fromHexString(uniq().substring(0, 4));
    string period = string `2092-${(n / 100 % 100).toString().padZero(2)}-${(n % 100).toString().padZero(2)}`;
    scoring:CoinRun run = check repo.openRun(period, time:utcNow());
    _ = check db->execute(`
        INSERT INTO scoring_coin_issue (run_id, employee_id, points_in, carry_in, coins, carry_out, block_points,
            block_coins, wallet_address, reference, transfer_reference, status, attempts, sent_at, created_at, updated_at)
        VALUES (CAST(${run.id} AS uuid), ${carol}, 100, 0, 10, 0, 100, 10, '0xcarol0000cccc', ${scoring:newCoinReference()},
            ${"tx-mask-" + carol}, 'SENT', 1, now() - interval '40 days', now() - interval '40 days',
            now() - interval '40 days')`);
    test:assertTrue(check scoring:maskSettledIssueWallets(db, 30) >= 1);
    string masked = check db->queryRow(`SELECT wallet_address FROM scoring_coin_issue
        WHERE run_id = CAST(${run.id} AS uuid) AND employee_id = ${carol}`);
    test:assertEquals(masked, "0xcaro…cccc", "settled and older than the retention: masked");
    test:assertEquals(check scoring:maskSettledIssueWallets(db, 30) >= 0, true);
    string still = check db->queryRow(`SELECT wallet_address FROM scoring_coin_issue
        WHERE run_id = CAST(${run.id} AS uuid) AND employee_id = ${carol}`);
    test:assertEquals(still, "0xcaro…cccc", "masking twice changes nothing");
}
