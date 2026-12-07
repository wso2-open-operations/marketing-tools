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

// Past months' leaderboard for admins: month validation, ranking like the Celebrate board, the audit row, access.

import amplify_api.auth;
import amplify_domain.recognition;
import amplify_domain.store;

import ballerina/http;
import ballerina/test;
import ballerina/time;

final time:Utc DEC_4 = checkpanic time:utcFromString("2026-12-04T09:00:00Z");

final auth:Principal & readonly HISTORY_ADMIN = {employeeId: "adm-1", email: "adm@wso2.com", displayName: "Admin",
    roles: [ADMIN_GROUP], grants: [auth:EMPLOYEE, auth:CAN_ADMIN], issuer: "test"};

function at(string iso) returns time:Utc => checkpanic time:utcFromString(iso);

function monthAudits() returns store:AuditEntry[] {
    store:AuditEntry[] all;
    lock {
        all = syncAudit.clone();
    }
    return from store:AuditEntry a in all where a.action == LEADERBOARD_MONTH_VIEWED select a;
}

function clearAudits() {
    lock {
        syncAudit = [];
    }
}

@test:Config
function testMalformedMonthsAreRejected() {
    foreach string bad in ["2026-13", "2026-00", "2026-1", "26-11", "2026-11-01", "abcd-ef", "", "2026/11"] {
        test:assertEquals(closedMonthStart(bad, DEC_4), "month must be YYYY-MM", bad);
    }
}

@test:Config
function testOnlyClosedMonthsInsideTheWindowAreServed() {
    test:assertEquals(closedMonthStart("2026-11", DEC_4), at("2026-11-01T00:00:00Z"));
    test:assertEquals(closedMonthStart("2026-10", DEC_4), at("2026-10-01T00:00:00Z"));
    test:assertTrue(closedMonthStart("2026-12", DEC_4) is string, "this month is still running");
    test:assertTrue(closedMonthStart("2027-01", DEC_4) is string, "a future month");
    test:assertEquals(closedMonthStart("2026-09", DEC_4), "history starts at 2026-10");
    // On the 1st at midnight last month has just closed.
    test:assertEquals(closedMonthStart("2026-11", at("2026-12-01T00:00:00Z")), at("2026-11-01T00:00:00Z"));
    test:assertTrue(closedMonthStart("2026-11", at("2026-11-30T23:59:59Z")) is string);
    // Year boundary.
    test:assertEquals(closedMonthStart("2026-12", at("2027-01-01T00:00:00Z")), at("2026-12-01T00:00:00Z"));
}

@test:Config
function testAMonthIsRankedLikeTheCelebrateBoardAndAudited() returns error? {
    clearAudits();
    setMonthTotals([
        {employeeId: "e1", displayName: "Blake", email: "b@wso2.com", totalPoints: 20, lastActivityAt: at("2026-11-20T10:00:00Z")},
        {employeeId: "e2", displayName: "Avery", email: "a@wso2.com", totalPoints: 30, lastActivityAt: at("2026-11-25T10:00:00Z")},
        // Tied with e1 on 20, reached them earlier: listed first, same rank.
        {employeeId: "e3", displayName: "Casey", email: "c@wso2.com", totalPoints: 20, lastActivityAt: at("2026-11-10T10:00:00Z")},
        {employeeId: "e4", displayName: "Former participant", email: "", totalPoints: 5, lastActivityAt: ()}
    ]);
    http:Response|ProblemResponse res = monthBoard(HISTORY_ADMIN, "cid-1", "2026-11", DEC_4);
    setMonthTotals(());
    if res !is http:Response {
        test:assertFail("expected 200");
    }
    map<json> body = check (check res.getJsonPayload()).ensureType();
    test:assertEquals(body["month"], "2026-11");
    test:assertEquals(body["monthStart"], "2026-11-01T00:00:00Z");
    test:assertEquals(body["monthEnd"], "2026-12-01T00:00:00Z");
    test:assertEquals(body["people"], 4);
    json[] entries = check body["entries"].ensureType();
    test:assertEquals(entries, <json[]>[
        {rank: 1, displayName: "Avery", email: "a@wso2.com", points: 30, reachedAt: "2026-11-25T10:00:00Z"},
        {rank: 2, displayName: "Casey", email: "c@wso2.com", points: 20, reachedAt: "2026-11-10T10:00:00Z"},
        {rank: 2, displayName: "Blake", email: "b@wso2.com", points: 20, reachedAt: "2026-11-20T10:00:00Z"},
        {rank: 3, displayName: "Former participant", email: (), points: 5, reachedAt: ()}
    ]);
    // Same order and ranks as the Celebrate board's ranking.
    recognition:Standing[] celebrate = recognition:rankStandings("MONTH", [
        {employeeId: "e1", displayName: "Blake", email: "b@wso2.com", totalPoints: 20, lastActivityAt: at("2026-11-20T10:00:00Z")},
        {employeeId: "e3", displayName: "Casey", email: "c@wso2.com", totalPoints: 20, lastActivityAt: at("2026-11-10T10:00:00Z")}
    ]);
    test:assertEquals(celebrate.map(s => s.displayName), ["Casey", "Blake"]);
    test:assertFalse((check res.getTextPayload()).includes("employeeId"), "no employee ids in the response");
    store:AuditEntry[] audits = monthAudits();
    test:assertEquals(audits.length(), 1);
    test:assertEquals(audits[0].entityId, "2026-11");
    test:assertEquals(audits[0].actorId, "adm-1");
    test:assertEquals(audits[0].correlationId, "cid-1");
    test:assertEquals(audits[0].after, {people: 4});
}

@test:Config
function testAnEmptyMonthAnswersNoEntries() returns error? {
    clearAudits();
    setMonthTotals([]);
    http:Response|ProblemResponse res = monthBoard(HISTORY_ADMIN, (), "2026-10", DEC_4);
    setMonthTotals(());
    if res !is http:Response {
        test:assertFail("expected 200");
    }
    map<json> body = check (check res.getJsonPayload()).ensureType();
    test:assertEquals(body["people"], 0);
    test:assertEquals(body["entries"], <json[]>[]);
    test:assertEquals(monthAudits().length(), 1);
}

@test:Config
function testAnInvalidMonthIsA400AndNotAudited() {
    clearAudits();
    http:Response|ProblemResponse res = monthBoard(HISTORY_ADMIN, "cid-2", "2026-12", DEC_4);
    if res !is http:BadRequest {
        test:assertFail("expected 400");
    }
    test:assertEquals((<Problem>res?.body).code, INVALID_MONTH);
    test:assertEquals(monthAudits().length(), 0);
}

@test:Config
function testAFailedLedgerReadIsA503WithoutRawErrors() returns error? {
    clearAudits();
    setMonthTotals(());
    http:Response|ProblemResponse res = monthBoard(HISTORY_ADMIN, "cid-3", "2026-11", DEC_4);
    if res is http:Response || res is http:BadRequest {
        test:assertFail("expected a problem response");
    }
    test:assertFalse(res.toString().includes("no database in this test"), "raw error never reaches the caller");
    test:assertEquals(monthAudits().length(), 0);
}

@test:Config
function testOnlyAdminsReachTheRoute() returns error? {
    setDbUp(true);
    setMonthTotals([total("e1", 7)]);
    string employee = check mint({sub: "lm-emp", email: "lm-emp@wso2.com", name: "Emp", groups: []});
    http:Response denied = check send("GET", "/admin/leaderboard/months/2026-10", (), employee);
    string admin = check mint({sub: "lm-adm", email: "lm-adm@wso2.com", name: "Adm", groups: [ADMIN_GROUP]});
    http:Response ok = check send("GET", "/admin/leaderboard/months/2026-10", (), admin);
    http:Response bad = check send("GET", "/admin/leaderboard/months/2026-1x", (), admin);
    setMonthTotals(());
    test:assertEquals(denied.statusCode, 403);
    test:assertEquals(ok.statusCode, 200);
    test:assertEquals(check ok.getHeader("Cache-Control"), "no-store");
    test:assertEquals(bad.statusCode, 400);
    test:assertEquals(check codeIn(bad), INVALID_MONTH);
}
