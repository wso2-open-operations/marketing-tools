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

// Read endpoints on the read fakes (read_fakes.bal) and the fake people directory: S4 leaderboard / team /
// history / points visibility and degradation (leaderboards.md, ADR-019), ETag and Cache-Control, the
// `jsonBody` encoding of every large read (M11b), the PO dashboard cache, list validation, `/ready`.

import amplify_common.types;
import amplify_domain.reporting;
import amplify_domain.scoring;
import amplify_domain.store;

import ballerina/http;
import ballerina/test;
import ballerina/time;

function rvToken(string sub, string email = sub + "@wso2.com", string[] groups = []) returns string|error =>
    mint({sub, email, name: sub, groups});

function setSetting(string key, json value) {
    readonly & store:Setting row = {key, value: value.cloneReadOnly(), version: 1, updatedBy: "test",
        updatedAt: [1760000000, 0]};
    lock {
        fakeSettingRows = [row];
    }
}

function clearSettings() {
    lock {
        fakeSettingRows = [];
    }
}

function header(http:Response res, string name) returns string? {
    string|http:HeaderNotFoundError v = res.getHeader(name);
    return v is string ? v : ();
}

# The body is exactly what the runtime's standard encoder writes for the same value (M11b byte identity).
#
# + res - Response
# + return - An error on mismatch
function assertStandardJson(http:Response res) returns error? {
    test:assertEquals(res.getContentType(), "application/json");
    string text = check res.getTextPayload();
    json parsed = check text.fromJsonString();
    test:assertEquals(text, parsed.toJsonString(), "jsonBody bytes = the standard JSON encoder's bytes");
}

// ---- /leaderboard ------------------------------------------------------------------------------------

@test:Config {groups: ["reads"]}
function testLeaderboardEtagCacheControlAndRevalidation() returns error? {
    clearSettings();
    string token = check rvToken("rv-a");
    http:Response first = check send("GET", "/leaderboard", (), token);
    test:assertEquals(first.statusCode, 200);
    check assertShape(first, "Leaderboard");
    check assertStandardJson(first);
    json body = check first.getJsonPayload();
    test:assertEquals(check body.teamStatus, "OK");
    test:assertEquals(check body.topN, 3);
    test:assertEquals((<json[]>check body.company).length(), 3);
    json[] mine = <json[]>check body.myTeam.entries;
    test:assertEquals(mine.length(), 3, "the whole team, rv+plus has no standing row");
    test:assertEquals(check body.myTeam.activeCount, 2);
    test:assertEquals(check body.myTeam.headcount, 3);
    test:assertEquals(check mine[2].employeeId, (), "no standing, no employee id");
    test:assertEquals(check mine[2].points, 0);
    test:assertEquals(check mine[2].companyRank, (), "no standing, no company rank");
    test:assertEquals(check mine[2].isMe, false);
    test:assertEquals(check mine[0].isMe, true);
    test:assertEquals(check mine[2].displayName, "R rv+p", "the directory's name");
    test:assertEquals(check body.me.rank, 3);
    test:assertTrue(check body.me.inTopN);
    string etag = check first.getHeader("ETag");
    test:assertTrue(etag.startsWith("\"ALL:"), etag);
    test:assertEquals(header(first, "Cache-Control"), "private, no-cache");
    test:assertEquals(header(first, "Vary"), "Authorization");

    http:Response revalidated = check send("GET", "/leaderboard", (), token, {"If-None-Match": etag});
    test:assertEquals(revalidated.statusCode, 304);
    test:assertEquals(header(revalidated, "ETag"), etag, "a 304 carries the ETag (RFC 9110)");
    test:assertEquals(header(revalidated, "Cache-Control"), "private, no-cache");

    // The body is per viewer: another user presenting this ETag (a shared browser cache after switching
    // accounts) must get their own 200, never a 304 that would show this user's position.
    http:Response other = check send("GET", "/leaderboard", (), check rvToken("rv-b"), {"If-None-Match": etag});
    test:assertEquals(other.statusCode, 200, "a 304 across viewers would show the wrong 'me'");
    test:assertNotEquals(header(other, "ETag"), etag);
    test:assertEquals(check (check other.getJsonPayload()).me.employeeId, "rv-b");

    bumpStandingVersion();
    http:Response changed = check send("GET", "/leaderboard", (), token, {"If-None-Match": etag});
    test:assertEquals(changed.statusCode, 200, "new standings, new ETag");
    test:assertNotEquals(header(changed, "ETag"), etag);

    http:Response bad = check send("GET", "/leaderboard?period=2026-13", (), token);
    test:assertEquals(bad.statusCode, 400);
    test:assertEquals(check codeIn(bad), "VALIDATION_FAILED");
}

@test:Config {groups: ["reads"]}
function testLeaderboardRosterDegradation() returns error? {
    http:Response noTeam = check send("GET", "/leaderboard", (), check rvToken("rv-noteam"));
    test:assertEquals(noTeam.statusCode, 200);
    json body = check noTeam.getJsonPayload();
    test:assertEquals(check body.teamStatus, "NO_TEAM");
    test:assertEquals(check body.myTeam, ());
    test:assertTrue(header(noTeam, "ETag") is string, "NO_TEAM is a real answer, safe to revalidate");

    setDirectory("down");
    http:Response down = check send("GET", "/leaderboard", (), check rvToken("rv-a"));
    test:assertEquals(down.statusCode, 200, "the roster is non-fatal (ADR-024)");
    check assertShape(down, "Leaderboard");
    test:assertEquals(check (check down.getJsonPayload()).teamStatus, "UNAVAILABLE");
    test:assertEquals(header(down, "ETag"), (), "a degraded body has no ETag, so it is never pinned by a 304");
    test:assertEquals(header(down, "Cache-Control"), "no-store");

    setDirectory("garbled");
    http:Response garbled = check send("GET", "/leaderboard", (), check rvToken("rv-a"));
    test:assertEquals(check (check garbled.getJsonPayload()).teamStatus, "UNAVAILABLE",
            "a malformed directory body degrades like an outage");
    setDirectory("gqlerror");
    http:Response gqlError = check send("GET", "/leaderboard", (), check rvToken("rv-a"));
    test:assertEquals(check (check gqlError.getJsonPayload()).teamStatus, "UNAVAILABLE",
            "a GraphQL errors answer degrades like an outage");
    setDirectory("ok");
}

@test:Config {groups: ["reads"]}
function testDirectoryIsReadAPageAtATime() returns error? {
    setDirectory("ok");
    http:Client c = check new ("http://localhost:9591/people/graphql");
    DirectoryRecord[] first = check fetchDirectoryPage(c, {}, 2, 0);
    DirectoryRecord[] second = check fetchDirectoryPage(c, {}, 2, 2);
    DirectoryRecord[] past = check fetchDirectoryPage(c, {}, 2, 10);
    test:assertEquals(first.length(), 2);
    test:assertEquals(second.length(), 2, "four rows in the fake: two pages of two");
    test:assertEquals(past.length(), 0, "past the end is an empty page");
    test:assertEquals(first[0].department, "Rivers");
    test:assertEquals(first[0].businessUnit, "Water");
    test:assertEquals(first[0].house, (), "the fake has no house for this person");
}

@test:Config {groups: ["reads"]}
function testDirectoryFetchedOnceAndCached() returns error? {
    setDirectory("ok");
    _ = takeDirectoryFetches();
    foreach [string, string] [id, email] in [["rv-a", "rv-a@wso2.com"], ["rv-plus", "rv+plus@wso2.com"],
            ["rv-b", "rv-b@wso2.com"]] {
        http:Response res = check send("GET", "/leaderboard", (), check rvToken(id, email));
        test:assertEquals(check (check res.getJsonPayload()).teamStatus, "OK", email);
    }
    test:assertEquals(takeDirectoryFetches(), 1, "one directory call serves every viewer");

    setDirectory("down");
    http:Response cold = check send("GET", "/leaderboard", (), check rvToken("rv-a"));
    test:assertEquals(check (check cold.getJsonPayload()).teamStatus, "UNAVAILABLE",
            "nothing cached and the directory down: UNAVAILABLE");

    setDirectory("ok");
    _ = check send("GET", "/leaderboard", (), check rvToken("rv-a"));
    expireDirectoryCache();
    lock {
        directoryMode = "down";
    }
    http:Response stale = check send("GET", "/leaderboard", (), check rvToken("rv-b"));
    test:assertEquals(check (check stale.getJsonPayload()).teamStatus, "OK",
            "an expired index is still served while a refresh fails (teams change rarely)");
    setDirectory("ok");
}

@test:Config {groups: ["reads"]}
function testFailedDirectoryRefreshIsNotCached() returns error? {
    setDirectory("ok");
    _ = check send("GET", "/leaderboard", (), check rvToken("rv-a"));
    expireDirectoryCache();
    lock {
        directoryMode = "down";
    }
    _ = takeDirectoryFetches();
    foreach int i in 0 ..< 3 {
        http:Response res = check send("GET", "/leaderboard", (), check rvToken("rv-a"));
        test:assertEquals(check (check res.getJsonPayload()).teamStatus, "OK", "the old teams keep being served");
    }
    test:assertEquals(takeDirectoryFetches(), 3,
            "the outage is not cached for the TTL: every call asks the directory again");
    lock {
        directoryMode = "ok";
    }
    _ = check send("GET", "/leaderboard", (), check rvToken("rv-a"));
    test:assertEquals(takeDirectoryFetches(), 1, "recovered: one fetch");
    _ = check send("GET", "/leaderboard", (), check rvToken("rv-a"));
    test:assertEquals(takeDirectoryFetches(), 0, "and the fresh result is cached again");
}

// ---- /team ------------------------------------------------------------------------------------------

@test:Config {groups: ["reads"]}
function testTeamPageVisibility() returns error? {
    clearSettings();
    http:Response team = check send("GET", "/team", (), check rvToken("rv-b"));
    test:assertEquals(team.statusCode, 200);
    check assertShape(team, "TeamPage");
    check assertStandardJson(team);
    json body = check team.getJsonPayload();
    test:assertEquals(check body.scope, "TEAM");
    test:assertEquals(check body.teamStatus, "OK");
    test:assertEquals(check body.summary.headcount, 3);
    json[] entries = <json[]>check body.entries;
    test:assertEquals(entries.map(e => e.email), ["rv-a@wso2.com", "rv-b@wso2.com", "rv+plus@wso2.com"],
            "the whole team, zero points included, never the company");
    test:assertEquals(check entries[2].employeeId, (), "a member with no standing row has no employee id");
    test:assertEquals(check entries[2].points, 0);
    test:assertEquals(check entries[2].rank, ());
    test:assertEquals(check body.summary.activeCount, 2, "headcount 3, two with points");
    test:assertEquals(check (<json[]>check body.entries)[0].actions.canAdjust, false);

    http:Response alone = check send("GET", "/team", (), check rvToken("lb-1"));
    json aloneBody = check alone.getJsonPayload();
    test:assertEquals(check aloneBody.teamStatus, "NO_TEAM");
    test:assertEquals((from json e in <json[]>check aloneBody.entries select (check e.employeeId).toString()), ["lb-1"],
            "no roster: the caller sees themselves");

    http:Response po = check send("GET", "/team", (), check rvToken("po-team", groups = [PO_GROUP]));
    json poBody = check po.getJsonPayload();
    test:assertEquals(check poBody.scope, "COMPANY");
    test:assertEquals(check poBody.total, 4, "everyone the directory lists, points or not");
    test:assertEquals(check poBody.summary.headcount, 4);
    test:assertEquals(check poBody.summary.activeCount, 2, "rv-a and rv-b are the listed people with points");

    // Directory down (nothing cached): the company view falls back to the people with points, flagged.
    setDirectory("down");
    json degraded = check (check send("GET", "/team", (), check rvToken("po-team", groups = [PO_GROUP]))).getJsonPayload();
    test:assertEquals(check degraded.teamStatus, "UNAVAILABLE");
    test:assertEquals(check degraded.total, 6, "standings only");
    test:assertEquals(check degraded.summary.headcount, ());
    setDirectory("ok");
    test:assertEquals(check (<json[]>check poBody.entries)[0].actions.canReverse, true);

    setSetting("team.visibility", "COMPANY");
    json wide = check (check send("GET", "/team", (), check rvToken("rv-b"))).getJsonPayload();
    test:assertEquals(check wide.scope, "COMPANY", "team.visibility = COMPANY widens it for everyone");
    clearSettings();

    string token = check rvToken("rv-b");
    foreach string query in ["sort=bogus", "size=101", "size=0", "page=-1", "page=10001", "period=ALLX",
            "q=" + "x".padEnd(101, "x")] {
        http:Response bad = check send("GET", "/team?" + query, (), token);
        test:assertEquals(bad.statusCode, 400, query);
        test:assertEquals(check codeIn(bad), "VALIDATION_FAILED", query);
    }
}

// ---- /team/{employeeId}/history -----------------------------------------------------------------------

@test:Config {groups: ["reads"]}
function testHistoryScope() returns error? {
    clearSettings();
    string me = check rvToken("rv-a");
    http:Response own = check send("GET", "/team/rv-a/history", (), me);
    test:assertEquals(own.statusCode, 200);
    check assertShape(own, "PointsHistory");
    check assertStandardJson(own);

    map<json> ownBody = <map<json>>(check own.getJsonPayload());
    test:assertTrue(ownBody.hasKey("totalPoints") && ownBody.hasKey("heldPoints"), "the owner sees their totals");

    http:Response mate = check send("GET", "/team/rv-b/history", (), me);
    test:assertEquals(mate.statusCode, 200, "a member of the caller's team");
    check assertShape(mate, "PointsHistory");
    map<json> mateBody = <map<json>>(check mate.getJsonPayload());
    test:assertFalse(mateBody.hasKey("totalPoints"), "a teammate never sees a colleague's totals");
    test:assertFalse(mateBody.hasKey("heldPoints"));
    json[] mateItems = <json[]>mateBody["items"];
    test:assertTrue(mateItems.length() > 0, "the fixture gives the teammate rows to check");
    foreach json item in mateItems {
        map<json> row = <map<json>>item;
        foreach string hidden in ["settlement", "reversedBy", "status", "actorId"] {
            test:assertFalse(row.hasKey(hidden), hidden + " is the owner's and the PO's only");
        }
    }

    http:Response stranger = check send("GET", "/team/lb-1/history", (), me);
    test:assertEquals(stranger.statusCode, 403);
    test:assertEquals(check codeIn(stranger), "TEAM_SCOPE");

    setDirectory("down");
    http:Response rosterDown = check send("GET", "/team/rv-b/history", (), check rvToken("rv-a"));
    test:assertEquals(rosterDown.statusCode, 403, "no roster never widens: only the caller's own history");
    setDirectory("ok");

    http:Response po = check send("GET", "/team/lb-1/history", (), check rvToken("po-hist", groups = [PO_GROUP]));
    test:assertEquals(po.statusCode, 200, "PO reads any row");
    map<json> poBody = <map<json>>(check po.getJsonPayload());
    test:assertTrue(poBody.hasKey("totalPoints") && poBody.hasKey("heldPoints"), "the PO team sees the totals");

    // Widening the Team page to the company does not open anyone's ledger history (ADR-035 section 3).
    setSetting("team.visibility", "COMPANY");
    http:Response widened = check send("GET", "/team/lb-1/history", (), me);
    test:assertEquals(widened.statusCode, 403);
    test:assertEquals(check codeIn(widened), "TEAM_SCOPE");
    clearSettings();

    http:Response badId = check send("GET", "/team/bad!id/history", (), me);
    test:assertEquals(badId.statusCode, 400, "a malformed path id is 400, as openapi says (was 422)");
    test:assertEquals(check codeIn(badId), "VALIDATION_FAILED");
    http:Response badSize = check send("GET", "/team/rv-a/history?size=0", (), me);
    test:assertEquals(badSize.statusCode, 400);
}

// ---- /me, /me/points, /ready ----------------------------------------------------------------------------

@test:Config {groups: ["reads"]}
function testMeAndPointsShapesAndNoStore() returns error? {
    string token = check rvToken("rv-a", groups = [ADMIN_GROUP, PO_GROUP, MARKETING_GROUP]);
    http:Response me = check send("GET", "/me", (), token);
    test:assertEquals(me.statusCode, 200);
    check assertShape(me, "Me");
    check assertStandardJson(me);
    test:assertEquals(header(me, "Cache-Control"), "no-store", "personal data is never cached by default");

    http:Response points = check send("GET", "/me/points", (), token);
    test:assertEquals(points.statusCode, 200);
    check assertShape(points, "MyPoints");
    check assertStandardJson(points);
    // The month's progress is the conversion's count (the seam), not the leaderboard's monthly totals (30 this month).
    json body = check points.getJsonPayload();
    test:assertEquals([check body.coins.monthPoints, check body.coins.pointsToThreshold], [CONVERTIBLE_MONTH_POINTS,
            100 - CONVERTIBLE_MONTH_POINTS]);
    test:assertEquals((check send("GET", "/me/points?period=2026-Q5", (), token)).statusCode, 400);

    http:Response anon = check api->get("/me");
    test:assertEquals(anon.statusCode, 401);
    test:assertEquals(header(anon, "Cache-Control"), "no-store");
}

@test:Config {groups: ["reads"]}
function testReadyReportsEveryBreakerPerContract() returns error? {
    setDbUp(true);
    http:Response ready = check testClient->get("/ready");
    test:assertEquals(ready.statusCode, 200);
    check assertShape(ready, "ReadyStatus");
    json breakers = check (check ready.getJsonPayload()).breakers;
    test:assertEquals(check breakers.jobs, "NOT_CONFIGURED", "no jobsUrl: not a closed breaker");
    test:assertEquals(check breakers.roster, "CLOSED");
    test:assertEquals(check breakers.linkedinOAuth, "NOT_CONFIGURED");
    test:assertEquals(check breakers.database, "CLOSED");
}

// ---- /po/dashboard -------------------------------------------------------------------------------------

@test:Config {groups: ["reads"]}
function testDashboardCacheIsBoundedAndCacheable() returns error? {
    string po = check rvToken("po-dash", groups = [PO_GROUP]);
    http:Response bad = check send("GET", "/po/dashboard?month=2026-1", (), po);
    test:assertEquals(bad.statusCode, 400);

    http:Response first = check send("GET", "/po/dashboard?month=2001-01", (), po);
    test:assertEquals(first.statusCode, 200);
    check assertStandardJson(first);
    test:assertEquals(header(first, "Cache-Control"), "private, max-age=60");
    test:assertEquals(header(first, "Vary"), "Authorization");
    int builds = dashboardBuildCount();
    http:Response cached = check send("GET", "/po/dashboard?month=2001-01", (), po);
    test:assertEquals(check cached.getJsonPayload(), check first.getJsonPayload());
    test:assertEquals(dashboardBuildCount(), builds, "served from the 60 s cache");
    test:assertEquals(header(cached, "Cache-Control"), "private, max-age=60");

    foreach int i in 1 ... 30 {
        string month = string `20${i < 13 ? "02" : "03"}-${(i - 1) % 12 + 1 < 10 ? "0" : ""}${(i - 1) % 12 + 1}`;
        http:Response res = check send("GET", "/po/dashboard?month=" + month, (), po);
        test:assertEquals(res.statusCode, 200, month);
    }
    test:assertTrue(dashboardCacheSize() <= 24, string `cache holds ${dashboardCacheSize()} months`);
}

// ---- Lists ---------------------------------------------------------------------------------------------

@test:Config {groups: ["reads"], dependsOn: [testRegisterCampaignIsIdempotentAndShaped]}
function testListValidationAndShapes() returns error? {
    string po = check rvToken("po-list", groups = [PO_GROUP]);
    string emp = check rvToken("rv-list");
    foreach string query in ["status=bogus", "window=abc", "window=0d", "window=366d", "size=51", "size=0",
            "page=-1", "tag=" + "t".padEnd(51, "t")] {
        http:Response bad = check send("GET", "/campaigns?" + query, (), po);
        test:assertEquals(bad.statusCode, 400, query);
    }
    http:Response archived = check send("GET", "/campaigns?status=archived", (), po);
    test:assertEquals(archived.statusCode, 200);
    check assertShape(archived, "CampaignPage");
    http:Response list = check send("GET", "/campaigns?window=30d&tag=Kubernetes", (), emp);
    test:assertEquals(list.statusCode, 200);
    check assertStandardJson(list);

    http:Response review = check send("GET", "/po/external-shares?status=ALL", (), po);
    test:assertEquals(review.statusCode, 200);
    check assertShape(review, "ExternalSharePage");
    test:assertEquals((check send("GET", "/po/external-shares?status=bogus", (), po)).statusCode, 400);
    test:assertEquals((check send("GET", "/po/external-shares?size=101", (), po)).statusCode, 400);

    http:Response mine = check send("GET", "/me/external-shares", (), emp);
    check assertShape(mine, "ExternalShareList");
    http:Response shares = check send("GET", "/me/shares", (), emp);
    check assertShape(shares, "ShareList");

    string admin = check rvToken("adm-list", groups = [ADMIN_GROUP]);
    http:Response settings = check send("GET", "/admin/settings", (), admin);
    test:assertEquals(settings.statusCode, 200);
    check assertShape(settings, "SettingList");
    test:assertEquals((check send("GET", "/admin/announcements?status=bogus", (), admin)).statusCode, 400);
    http:Response rules = check send("GET", "/po/point-rules", (), po);
    check assertShape(rules, "PointRuleList");
    check assertStandardJson(rules);
}

@test:Config {groups: ["reads"]}
function testLeaderboardWithoutRosterConfiguredKeepsItsEtag() returns error? {
    setRosterOff(true);
    http:Response res = check send("GET", "/leaderboard", (), check rvToken("rv-a"));
    setRosterOff(false);
    test:assertEquals(res.statusCode, 200);
    test:assertEquals(check (check res.getJsonPayload()).teamStatus, "UNAVAILABLE");
    test:assertTrue(header(res, "ETag") is string, "no roster configured is a stable answer: still revalidated");
    test:assertEquals(header(res, "Cache-Control"), "private, no-cache");
}

// ---- /headcount, /leaderboard/groups, /leaderboard/people (ADR-035) -----------------------------------

@test:Config {groups: ["reads"]}
function testHeadcountIsCountedOnceAndKeptForAWeek() returns error? {
    setDirectory("ok");
    _ = takeDirectoryFetches();
    string token = check rvToken("lb-1");
    http:Response first = check send("GET", "/headcount", (), token);
    test:assertEquals(first.statusCode, 200);
    check assertShape(first, "Headcount");
    json body = check first.getJsonPayload();
    test:assertEquals(check body.total, 4);
    test:assertEquals(check body.businessUnits, [{name: "Water", headcount: 3}, {name: "Land", headcount: 1}]);
    test:assertEquals(check body.teams, [{key: "Water/Rivers/", name: "Rivers", businessUnit: "Water", headcount: 3}]);

    _ = check send("GET", "/headcount", (), check rvToken("rv-b"));
    test:assertEquals(takeDirectoryFetches(), 1, "one directory call serves every caller for the week");

    // A week later the directory is read again; if it is down the last count keeps serving.
    expireHeadcountCache();
    lock {
        directoryMode = "down";
    }
    http:Response stale = check send("GET", "/headcount", (), token);
    test:assertEquals(stale.statusCode, 200);
    test:assertEquals(check (check stale.getJsonPayload()).total, 4, "a failed refresh keeps the last count");

    setDirectory("down");
    http:Response none = check send("GET", "/headcount", (), token);
    test:assertEquals(none.statusCode, 503, "never counted and the directory is down");
    test:assertEquals(check codeIn(none), "DEPENDENCY_UNAVAILABLE");
    setDirectory("ok");
}

@test:Config {groups: ["reads"]}
function testGroupBoardsRankTeamsAndBusinessUnits() returns error? {
    setDirectory("ok");
    string token = check rvToken("lb-1");
    http:Response teams = check send("GET", "/leaderboard/groups", (), token);
    test:assertEquals(teams.statusCode, 200);
    check assertShape(teams, "LeaderboardGroups");
    check assertStandardJson(teams);
    json body = check teams.getJsonPayload();
    test:assertEquals(check body.'by, "TEAM");
    test:assertEquals(check body.totals, {headcount: 3, participants: 2, points: 450});
    json[] entries = <json[]>check body.entries;
    test:assertEquals(entries.length(), 1);
    test:assertEquals(check entries[0].points, 450, "rv-a 300 + rv-b 150");
    test:assertEquals(check entries[0].participants, 2);
    test:assertEquals(check entries[0].headcount, 3);
    test:assertEquals(check body.unassigned, {participants: 4, points: 1200}, "lb-1, lb-2, lb-3 and rv-c aren't in the directory");

    json bus = check (check send("GET", "/leaderboard/groups?by=BU", (), token)).getJsonPayload();
    json[] buEntries = <json[]>check bus.entries;
    test:assertEquals(buEntries.map(e => checkpanic e.name), ["Water", "Land"], "ranked by points, BUs with none listed");
    test:assertEquals(buEntries.map(e => checkpanic e.rank), [1, 2]);

    json water = check (check send("GET", "/leaderboard/groups?by=TEAM&bu=Water", (), token)).getJsonPayload();
    test:assertEquals((<json[]>check water.entries).length(), 1);
    json land = check (check send("GET", "/leaderboard/groups?by=TEAM&bu=Land", (), token)).getJsonPayload();
    test:assertEquals((<json[]>check land.entries).length(), 0, "a BU with no teams");

    json houses = check (check send("GET", "/leaderboard/groups?by=HOUSE", (), token)).getJsonPayload();
    json[] houseEntries = <json[]>check houses.entries;
    test:assertEquals(houseEntries.length(), 0, "the HR Entity query does not ask for house yet");

    foreach string query in ["sort=bogus", "dir=sideways", "by=bogus", "period=ALLX", "by=BU&bu=Water", "by=HOUSE&bu=Water", "bu=" + "x".padEnd(101, "x")] {
        http:Response bad = check send("GET", "/leaderboard/groups?" + query, (), token);
        test:assertEquals(bad.statusCode, 400, query);
    }
    test:assertEquals((check send("GET", "/leaderboard/groups?bu=Nope", (), token)).statusCode, 404);

    setDirectory("down");
    http:Response down = check send("GET", "/leaderboard/groups", (), token);
    test:assertEquals(down.statusCode, 503);
    setDirectory("ok");
}

@test:Config {groups: ["reads"]}
function testPeopleBoardsAreOpenToEveryEmployee() returns error? {
    clearSettings();
    setDirectory("ok");
    // Company: any employee, even one the directory doesn't know, sees everyone (team.visibility doesn't gate it).
    http:Response company = check send("GET", "/leaderboard/people", (), check rvToken("lb-3"));
    test:assertEquals(company.statusCode, 200);
    check assertShape(company, "LeaderboardPeople");
    check assertStandardJson(company);
    json body = check company.getJsonPayload();
    test:assertEquals(check body.scope, "COMPANY");
    test:assertEquals(check body.total, 6);
    test:assertEquals(check body.summary.headcount, 4, "the cached employee count");
    json[] everyone = <json[]>check body.entries;
    test:assertEquals(everyone.map(e => checkpanic e.employeeId), ["lb-1", "lb-2", "rv-a", "lb-3", "rv-b", "rv-c"]);

    // Own team by default, another team by key, own BU by default.
    string token = check rvToken("rv-b");
    json team = check (check send("GET", "/leaderboard/people?scope=TEAM", (), token)).getJsonPayload();
    test:assertEquals(check team.team, "Water/Rivers/");
    test:assertEquals(check team.teamName, "Rivers");
    test:assertEquals(check team.businessUnit, "Water");
    test:assertEquals((<json[]>check team.entries).map(e => checkpanic e.employeeId), ["rv-a", "rv-b"]);
    test:assertEquals(check team.summary, {headcount: 3, participants: 2});
    json byKey = check (check send("GET", "/leaderboard/people?scope=TEAM&team=Water%2FRivers%2F", (), check rvToken("lb-1"))).getJsonPayload();
    test:assertEquals((<json[]>check byKey.entries).length(), 2, "a team by key, for someone outside it");
    json bu = check (check send("GET", "/leaderboard/people?scope=BU", (), token)).getJsonPayload();
    test:assertEquals(check bu.businessUnit, "Water");
    test:assertEquals((<json[]>check bu.entries).length(), 2);
    test:assertEquals(check bu.summary, {headcount: 3, participants: 2});

    // Not in the directory: needs bu / team.
    http:Response noBu = check send("GET", "/leaderboard/people?scope=BU", (), check rvToken("lb-1"));
    test:assertEquals(noBu.statusCode, 404);
    test:assertEquals((check send("GET", "/leaderboard/people?scope=TEAM&team=Nope", (), token)).statusCode, 404);
    test:assertEquals((check send("GET", "/leaderboard/people?scope=BU&bu=Nope", (), token)).statusCode, 404);

    foreach string query in ["scope=ALL", "sort=rank", "size=101", "size=0", "page=-1", "period=ALLX",
            "q=" + "x".padEnd(101, "x")] {
        http:Response bad = check send("GET", "/leaderboard/people?" + query, (), token);
        if query == "sort=rank" {
            test:assertEquals(bad.statusCode, 200, "unknown query names are ignored");
        } else {
            test:assertEquals(bad.statusCode, 400, query);
        }
    }

    setDirectory("down");
    test:assertEquals((check send("GET", "/leaderboard/people?scope=TEAM", (), token)).statusCode, 503);
    test:assertEquals((check send("GET", "/leaderboard/people", (), token)).statusCode, 200,
            "the company board needs no directory");
    setDirectory("ok");
}

// ---- history rows for someone who is not a PO (threat model 6.4) ------------------------------------------------

@test:Config {groups: ["reads"]}
function testHistoryHidesPoReasonAndIdFromTeammates() returns error? {
    types:LedgerEntry adjustment = {
        reference: "ADJ-1", employeeId: "rv-b", campaignId: (), sourceType: types:ADJUSTMENT, sourceId: (),
        action: (), points: -5, ruleId: (), reversesReference: (), reason: "Duplicate claim, HR looking at conduct",
        actorId: "po-0001", correlationId: (), createdAt: [1760000000, 0], status: (), statusChangedAt: (),
        paidAt: (), coinReference: ()
    };
    json row = ledgerDtoForTeammate(adjustment);
    map<json> shown = <map<json>>row;
    test:assertFalse(shown.hasKey("actorId"), "the PO's employee id stays internal");
    test:assertEquals(shown["reason"], PO_ADJUSTMENT_LABEL, "a fixed label, never the PO's free text");
    test:assertEquals(shown["points"], -5);

    types:LedgerEntry reversal = adjustment.clone();
    reversal.sourceType = types:REVERSAL;
    reversal.reversesReference = "AMP-1";
    test:assertEquals((<map<json>>ledgerDtoForTeammate(reversal))["reason"], PO_ADJUSTMENT_LABEL);

    types:LedgerEntry award = adjustment.clone();
    award.sourceType = types:ENGAGEMENT;
    award.reason = ();
    award.actorId = types:SYSTEM_ACTOR;
    test:assertEquals((<map<json>>ledgerDtoForTeammate(award))["reason"], ());

    // A colleague's verification state stays with the owner and the PO team: UNVERIFIABLE says "under review".
    types:LedgerEntry checking = award.clone();
    checking.verification = types:UNVERIFIABLE;
    checking.verifiedAt = [1760000100, 0];
    checking.verificationReason = "NO_TOKEN";
    map<json> forMate = <map<json>>ledgerDtoForTeammate(checking);
    foreach string hidden in ["status", "verification", "verifiedAt", "verificationReason"] {
        test:assertFalse(forMate.hasKey(hidden), hidden + " is the owner's and the PO's only");
    }
    test:assertEquals((<map<json>>ledgerDtoForSelf(checking))["verificationReason"], "NO_TOKEN", "the owner sees it");

    // A PO still sees everything.
    map<json> forPo = <map<json>>ledgerDto(adjustment).toJson();
    test:assertEquals(forPo["actorId"], "po-0001");
    test:assertEquals(forPo["reason"], "Duplicate claim, HR looking at conduct");
}

@test:Config {groups: ["reads"]}
function testARemovedActivityReadsNeutrallyToEveryoneButThePo() {
    types:LedgerEntry removal = {
        reference: "REV-1", employeeId: "rv-c", campaignId: (), sourceType: types:REVERSAL, sourceId: (),
        action: types:REPOST, points: -10, ruleId: (), reversesReference: "AMP-1", reason: "Spam or abuse: bot ring",
        actorId: "po-0001", correlationId: (), createdAt: [1760000000, 0], status: types:HELD, statusChangedAt: (),
        paidAt: (), coinReference: (), removalReason: types:REMOVAL_SPAM
    };
    map<json> forPo = <map<json>>ledgerDto(removal).toJson();
    test:assertEquals(forPo["removalReason"], "SPAM", "the PO team sees the reason code");
    test:assertEquals(forPo["reason"], "Spam or abuse: bot ring");
    map<json> forSelf = <map<json>>ledgerDtoForSelf(removal);
    test:assertEquals(forSelf["reason"], REMOVED_ACTIVITY_LABEL, "the person sees a neutral label");
    test:assertEquals(forSelf["removalReason"], ());
    test:assertFalse(forSelf.hasKey("actorId"));
    test:assertEquals(forSelf["points"], -10);
    map<json> forTeammate = <map<json>>ledgerDtoForTeammate(removal);
    test:assertEquals(forTeammate["reason"], REMOVED_ACTIVITY_LABEL);
    test:assertEquals(forTeammate["removalReason"], ());

    types:LedgerEntry plain = removal.clone();
    plain.removalReason = ();
    plain.reason = "Wrong campaign";
    test:assertEquals((<map<json>>ledgerDtoForSelf(plain))["reason"], "Wrong campaign", "a plain reversal is unchanged");
}

@test:Config {groups: ["reads"]}
function testOwnHistoryShowsTheReasonAndWhereItStands() returns error? {
    // A plain employee reading their own history: the PO's reason is theirs to read, the PO's id is not.
    http:Response own = check send("GET", "/team/history-self/history", (), check employee("history-self"));
    test:assertEquals(own.statusCode, 200);
    check assertShape(own, "PointsHistory");
    json body = check own.getJsonPayload();
    test:assertEquals(check body.totalPoints, 10, "all-time points come from the server, not the page");
    json first = (<json[]>(check body.items))[0];
    map<json> row = <map<json>>first;
    test:assertEquals(row["reason"], "Welcome bonus");
    test:assertFalse(row.hasKey("actorId"), "the PO's id stays internal");
    test:assertEquals(row["settlement"], "ACTION_REQUIRED");
    test:assertEquals(row["reversedBy"], ());
}

@test:Config {groups: ["reads"]}
function testMyPointsCarriesTheCoinsBlock() returns error? {
    http:Response res = check send("GET", "/me/points", (), check employee("coins-reader"));
    test:assertEquals(res.statusCode, 200);
    check assertShape(res, "MyPoints");
    json coins = check (check res.getJsonPayload()).coins;
    test:assertEquals(check coins.walletsEnabled, false, "wallets stay off until the Coins API exists");
    test:assertEquals(check coins.blockPoints, 100);
    test:assertEquals(check coins.blockCoins, 10);
    test:assertEquals(check coins.schedule, "MONTHLY");
    test:assertEquals(check coins.coinsReceived, 0);
}

@test:Config {groups: ["reads"]}
function testPointValuesAreForEveryEmployee() returns error? {
    http:Response res = check send("GET", "/point-values", (), check employee("values-reader"));
    test:assertEquals(res.statusCode, 200);
    json values = check (check res.getJsonPayload()).values;
    test:assertTrue(values is map<json> && values.length() > 0, values.toString());
}

@test:Config
function testReviewItemsAndHistoryRowsCarryWhatTheScreensShow() {
    map<json> named = <map<json>>withClaimant({id: "c1"},
        {employeeId: "e1", displayName: "Avery Perera", email: "avery@wso2.com"});
    test:assertEquals(named["employeeName"], "Avery Perera");
    test:assertEquals(named["employeeEmail"], "avery@wso2.com");
    map<json> unknown = <map<json>>withClaimant({id: "c2"}, ());
    test:assertEquals(unknown["employeeName"], (), "an unknown claimant is null, never a guess");

    types:LedgerEntry paid = {
        reference: "R1", employeeId: "e1", campaignId: "camp-1", sourceType: types:ENGAGEMENT, action: types:REPOST,
        points: 2, reason: (), reversesReference: (), actorId: "system", createdAt: [1760000000, 0], status: types:PAID,
        sourceId: (), ruleId: (), correlationId: (), statusChangedAt: (), paidAt: [1760000100, 0], coinReference: "C-1"
    };
    map<json> row = <map<json>>historyItem({reference: "R1"}, paid, {"R1": "REV-1"}, {"camp-1": "Big launch"});
    test:assertEquals(row["campaignTitle"], "Big launch");
    test:assertEquals(row["reversedBy"], "REV-1");
    test:assertEquals(row["settlement"], "PAID");
    types:LedgerEntry held = paid.clone();
    held.reference = "R2";
    held.campaignId = ();
    held.status = types:HELD;
    map<json> heldRow = <map<json>>historyItem({reference: "R2"}, held, {}, {});
    test:assertEquals(heldRow["settlement"], "HELD");
    test:assertEquals(heldRow["campaignTitle"], ());
    test:assertEquals(campaignIdsOf([paid, paid, held]), ["camp-1"], "each campaign once");

    types:LedgerEntry measured = paid.clone();
    measured.reference = "R3";
    measured.sourceId = "eng-9";
    reporting:PostMetrics reading = {impressions: 10, membersReached: 8, reactions: 4, comments: 1, reshares: 0,
        measuredOn: "2026-12-18"};
    map<json> measuredRow = <map<json>>historyItem({reference: "R3"}, measured, {}, {}, true, {}, {"eng-9": reading});
    test:assertEquals(measuredRow["shareMetrics"], reading.toJson());
    map<json> teammateRow = <map<json>>historyItem({reference: "R3"}, measured, {}, {}, false, {}, {"eng-9": reading});
    test:assertFalse(teammateRow.hasKey("shareMetrics"), "the counts are the owner's and the PO team's");
    types:LedgerEntry adjustment = measured.clone();
    adjustment.sourceType = types:ADJUSTMENT;
    test:assertFalse((<map<json>>historyItem({}, adjustment, {}, {}, true, {}, {"eng-9": reading})).hasKey("shareMetrics"),
            "only rows that came from an engagement");
    test:assertEquals(engagementIdsOf([measured, measured, held, adjustment]), ["eng-9"],
            "engagement rows only, each once");
}

@test:Config
function testATeammateSeesNoSettlementOrBalance() {
    types:LedgerEntry e = {
        reference: "R9", employeeId: "e1", campaignId: (), sourceType: types:ENGAGEMENT, action: types:REPOST,
        points: 2, reason: (), reversesReference: (), actorId: "system", createdAt: [1760000000, 0], status: (),
        sourceId: (), ruleId: (), correlationId: (), statusChangedAt: (), paidAt: (), coinReference: ()
    };
    map<json> row = <map<json>>historyItem(ledgerDtoForTeammate(e), e, {"R9": "REV-9"}, {}, false);
    test:assertFalse(row.hasKey("settlement"), "under review is the owner's and the PO's to see");
    test:assertFalse(row.hasKey("reversedBy"));
    test:assertFalse(row.hasKey("status"));
    test:assertEquals(row["points"], 2, "the points themselves stay visible");

    test:assertEquals(settlementOf(types:HELD), "HELD");
    test:assertEquals(settlementOf(types:PAID), "PAID");
    test:assertEquals(settlementOf(()), "ACTION_REQUIRED");
    test:assertEquals(heldOf({total: 10, held: -5, paid: 15, actionRequired: 0}), 0, "a reversal of paid points never shows as negative");
}

@test:Config
function testTheCoinsRateIsCheckedAsAPair() {
    store:Setting[] rows = [
        {key: "coin.block_points", value: 100, updatedBy: "po", updatedAt: [1760000000, 0], version: 4},
        {key: "coin.block_coins", value: 10, updatedBy: "po", updatedAt: [1760000000, 0], version: 7}
    ];
    store:SettingChange[]|string ok = withCoinRateChecked([{key: "coin.block_coins", value: 100, expectedVersion: 7}], rows);
    test:assertEquals(ok, [{key: "coin.block_coins", value: 100, expectedVersion: 7},
        {key: "coin.block_points", value: 100, expectedVersion: 4}],
        "the untouched key is saved unchanged at the version read, so a concurrent edit to it is a 409");
    test:assertTrue(withCoinRateChecked([{key: "coin.block_coins", value: 101, expectedVersion: 7}], rows) is string);
    test:assertTrue(withCoinRateChecked([{key: "coin.block_points", value: 9, expectedVersion: 4}], rows) is string,
            "shrinking the block below its Coins is caught too");
    store:SettingChange[] both = [{key: "coin.block_points", value: 20, expectedVersion: 4},
        {key: "coin.block_coins", value: 20, expectedVersion: 7}];
    test:assertEquals(withCoinRateChecked(both, rows), both, "both in one save: nothing to pin");
    store:SettingChange[] other = [{key: "leaderboard.top_n", value: 5, expectedVersion: 1}];
    test:assertEquals(withCoinRateChecked(other, rows), other, "other keys are left alone");
    test:assertTrue(withCoinRateChecked([{key: "coin.block_coins", value: 101, expectedVersion: 1}], []) is string,
            "no stored rows: checked against the defaults (100 points)");
}

@test:Config
function testAFractionalCoinsRateIsAccepted() {
    // 1 point = 0.01 Coins
    test:assertEquals(checkSettingChange("coin.block_points", 1), ());
    test:assertEquals(checkSettingChange("coin.block_coins", 0.01d), ());
    test:assertEquals(checkSettingChange("coin.block_coins", 2.5d), ());
    test:assertEquals(checkSettingChange("coin.block_coins", 10), (), "whole Coins still work");
    test:assertTrue(checkSettingChange("coin.block_coins", 0.005d) is [string, string], "finer than a cent");
    test:assertTrue(checkSettingChange("coin.block_coins", 0) is [string, string]);
    test:assertTrue(checkSettingChange("coin.block_coins", 1000.01d) is [string, string], "above the most");
    test:assertTrue(checkSettingChange("coin.block_coins", "0.01") is [string, string], "a number, not text");
    test:assertTrue(checkSettingChange("coin.block_points", 0) is [string, string]);
    test:assertTrue(checkSettingChange("coin.block_points", 1.5d) is [string, string], "points stay whole");

    store:Setting[] rows = [
        {key: "coin.block_points", value: 100, updatedBy: "po", updatedAt: [1760000000, 0], version: 4},
        {key: "coin.block_coins", value: 10, updatedBy: "po", updatedAt: [1760000000, 0], version: 7}
    ];
    store:SettingChange[] cents = [{key: "coin.block_points", value: 1, expectedVersion: 4},
        {key: "coin.block_coins", value: 0.01d, expectedVersion: 7}];
    test:assertEquals(withCoinRateChecked(cents, rows), cents, "1 point = 0.01 Coins is at most 1 Coin per point");
    test:assertTrue(withCoinRateChecked([{key: "coin.block_points", value: 1, expectedVersion: 4},
        {key: "coin.block_coins", value: 1.01d, expectedVersion: 7}], rows) is string, "more than 1 Coin per point");
    store:Setting[] stored = [
        {key: "coin.block_points", value: 1, updatedBy: "po", updatedAt: [1760000000, 0], version: 5},
        {key: "coin.block_coins", value: 0.01d, updatedBy: "po", updatedAt: [1760000000, 0], version: 8}
    ];
    test:assertEquals(settingsOf(stored).coinBlockCoins, 0.01d, "a stored fractional rate is read back");
    test:assertTrue(withCoinRateChecked([{key: "coin.block_points", value: 2, expectedVersion: 5}], stored)
        is store:SettingChange[], "the stored 0.01 counts in the pair check");
}

@test:Config
function testCoinsAreThisMonthAgainstTheThreshold() returns error? {
    Settings s = {coinBlockPoints: 100, coinBlockCoins: 10, coinMonthThreshold: 100, coinConversionDay: 5};
    scoring:CoinSummary none = {coinsReceived: 0, walletAddress: (), walletCapturedAt: ()};
    time:Utc dec18 = check time:utcFromString("2026-12-18T10:00:00Z");
    map<json> c = <map<json>>coinsOf(s, {total: 1240, held: 1240, paid: 0, actionRequired: 0}, none, 60, dec18);
    test:assertEquals([c["rule"], c["thresholdPoints"], c["monthPoints"], c["pointsToThreshold"]],
            ["MONTHLY_THRESHOLD", 100, 60, 40], "60 points this month: 40 to go");
    test:assertEquals([c["conversionDay"], c["nextConversionOn"], c["schedule"]], [5, "2027-01-05", "MONTHLY"]);
    test:assertEquals([c["carryPoints"], c["pointsTowardNext"]], [0, 60], "older screens: no carry, this month's progress");
    test:assertEquals(c["wallet"], (), "no wallet captured");
    map<json> reached = <map<json>>coinsOf(s, {total: 300, held: 150, paid: 150, actionRequired: 0, expired: 40},
        {coinsReceived: 15, walletAddress: "0x12ab34cd56ef9f3c", walletCapturedAt: [1796090400, 0]}, 150, dec18);
    test:assertEquals([reached["pointsToThreshold"], reached["pointsTowardNext"]], [0, 100], "the threshold is reached");
    test:assertEquals([reached["convertedPoints"], reached["expiredPoints"], reached["coinsReceived"]], [150, 40, 15d]);
    test:assertEquals(reached["wallet"], {walletAddress: "0x12ab…9f3c", capturedAt: "2026-12-01T02:00:00Z"});
    map<json> negative = <map<json>>coinsOf(s, {total: -5, held: -5, paid: 0, actionRequired: 0}, none, -5, dec18);
    test:assertEquals([negative["monthPoints"], negative["pointsToThreshold"]], [0, 100],
            "a reversal can't make the month negative");
    // A block-rule payout of 150 points at 100 = 10 Coins: all 150 rows PAID, 50 carried. Until the catch-up pays the
    // carry, only 100 points became Coins.
    map<json> legacy = <map<json>>coinsOf(s, {total: 150, held: 0, paid: 150, actionRequired: 0},
        {coinsReceived: 10, walletAddress: (), walletCapturedAt: (), legacyCarry: 50}, 0, dec18);
    test:assertEquals(legacy["convertedPoints"], 100, "the old carry is not converted yet");
}

@test:Config
function testAnExpiredRowSettlesAsExpired() {
    test:assertEquals(settlementOf(types:HELD, "EXP-2026-11"), "EXPIRED");
    test:assertEquals(settlementOf((), "EXP-2026-11"), "EXPIRED", "an action-required row of a closed month too");
    test:assertEquals(settlementOf(types:HELD, "CNV-1"), "HELD", "being converted");
    test:assertEquals(settlementOf(types:PAID, "CNV-1"), "PAID");
    test:assertEquals(settlementOf(()), "ACTION_REQUIRED");
    test:assertTrue(isEarlierPoints("CNV-EARLIER-0192"), "converted by the catch-up");
    test:assertTrue(isEarlierPoints("EXP-EARLIER"), "closed by the catch-up");
    test:assertEquals(settlementOf(types:HELD, "EXP-EARLIER"), "EXPIRED");
    test:assertFalse(isEarlierPoints("CNV-0192") || isEarlierPoints("EXP-2026-11") || isEarlierPoints(()));
}

// Activity's "Post" column showed "—" for an own post: the row now carries the post on LinkedIn.
@test:Config {groups: ["reads"]}
function testAnOwnPostHistoryRowLinksToThePost() returns error? {
    clearSettings();
    http:Response res = check send("GET", "/team/own-poster/history", (), check rvToken("own-poster"));
    test:assertEquals(res.statusCode, 200);
    check assertShape(res, "PointsHistory");
    json[] items = <json[]>(check (check res.getJsonPayload()).items);
    map<json> own = <map<json>>items[0];
    test:assertEquals(own["action"], "OWN_POST");
    test:assertEquals(own["ownPostUrl"], "https://www.linkedin.com/feed/update/urn:li:ugcPost:7400000000000000002");
    test:assertFalse((<map<json>>items[1]).hasKey("ownPostUrl"), "other rows carry no ownPostUrl");
    test:assertEquals(own["shareMetrics"], {impressions: 800, membersReached: 500, reactions: 42, comments: 7, reshares: 3,
        measuredOn: "2026-12-17"}, "LinkedIn's totals on the own post (#2673)");
    test:assertFalse((<map<json>>items[1]).hasKey("shareMetrics"), "no reading, no shareMetrics block");
}

// ---- /leaderboard/team (Celebrate team board, this month; the PO team and admins pick any team) ----------------

function teamBoardAudits() returns store:AuditEntry[] {
    store:AuditEntry[] all;
    lock {
        all = syncAudit.clone();
    }
    return from store:AuditEntry a in all where a.action == TEAM_BOARD_VIEWED select a;
}

@test:Config {groups: ["reads"]}
function testTeamBoardIsThisMonthAndOwnTeamUnlessPoOrAdmin() returns error? {
    clearSettings();
    clearAudits();
    setDirectory("ok");
    string thisMonth = monthOf(time:utcNow());

    http:Response own = check send("GET", "/leaderboard/team", (), check rvToken("rv-b"));
    test:assertEquals(own.statusCode, 200);
    check assertShape(own, "TeamLeaderboard");
    check assertStandardJson(own);
    test:assertEquals(header(own, "Cache-Control"), "private, no-cache");
    json body = check own.getJsonPayload();
    test:assertEquals(check body.period, thisMonth, "the current UTC month by default");
    test:assertEquals(check body.teamStatus, "OK");
    test:assertEquals(check body.team, "Water/Rivers/");
    test:assertEquals(check body.teamName, "Rivers");
    test:assertEquals(check body.businessUnit, "Water");
    test:assertEquals(check body.headcount, 3);
    json[] entries = <json[]>check body.entries;
    test:assertEquals(entries.length(), 3, "the whole roster");
    test:assertEquals(entries.filter(e => checkpanic e.isMe == true).map(e => checkpanic e.employeeId), ["rv-b"]);
    test:assertEquals((check send("GET", "/leaderboard/team?team=Water%2FRivers%2F", (), check rvToken("rv-b"))).statusCode,
            200, "naming your own team is fine");
    test:assertEquals(check (check (check send("GET", "/leaderboard/team?period=2026-11", (), check rvToken("rv-b")))
            .getJsonPayload()).period, "2026-11");

    // Someone outside the directory has no team, and can't ask for another one without the grant.
    json noTeam = check (check send("GET", "/leaderboard/team", (), check rvToken("lb-1"))).getJsonPayload();
    test:assertEquals(check noTeam.teamStatus, "NO_TEAM");
    test:assertEquals(check noTeam.entries, []);
    _ = takeDenials();
    http:Response other = check send("GET", "/leaderboard/team?team=Water%2FRivers%2F", (), check rvToken("lb-1"));
    test:assertEquals(other.statusCode, 403);
    test:assertEquals(check codeIn(other), "TEAM_SCOPE");
    store:AuditEntry[] refused = takeDenials().filter(d => d.reason == "TEAM_SCOPE");
    test:assertEquals(refused.length(), 1, "the refusal writes a DENIED audit row");
    test:assertEquals(refused[0].outcome, "DENIED");
    test:assertEquals(refused[0].entityId, "GET /leaderboard/team");

    // The PO team and admins see any team by key; each such read is audited, your own team's is not.
    test:assertEquals(teamBoardAudits().length(), 0, "own-team reads are not audited");
    foreach string group in [PO_GROUP, ADMIN_GROUP] {
        http:Response picked = check send("GET", "/leaderboard/team?team=Water%2FRivers%2F", (),
                check rvToken("lb-1", groups = [group]));
        test:assertEquals(picked.statusCode, 200, group);
        json p = check picked.getJsonPayload();
        test:assertEquals((<json[]>check p.entries).length(), 3, group);
        test:assertEquals((<json[]>check p.entries).filter(e => checkpanic e.isMe == true).length(), 0, group);
        test:assertEquals((check send("GET", "/leaderboard/team?team=Nope", (), check rvToken("lb-1", groups = [group])))
                .statusCode, 404, group);
    }
    store:AuditEntry[] audits = teamBoardAudits();
    test:assertEquals(audits.length(), 2, "one per PO / admin read of another team");
    test:assertEquals(audits[0].entityId, "Water/Rivers/");

    // A department key from /leaderboard/groups?by=TEAM: the department across every BU. Your own is fine and not
    // audited; another person's needs the grant, and a PO / admin read is audited under the department key.
    http:Response dept = check send("GET", "/leaderboard/team?team=rivers", (), check rvToken("rv-b"));
    test:assertEquals(dept.statusCode, 200, "your own department");
    check assertShape(dept, "TeamLeaderboard");
    json d = check dept.getJsonPayload();
    test:assertEquals(check d.team, "rivers");
    test:assertEquals(check d.teamName, "RIVERS", "upper case, like the groups board");
    test:assertEquals(check d.businessUnit, "Water", "one BU");
    test:assertEquals(check d.headcount, 3);
    test:assertEquals(teamBoardAudits().length(), 2, "your own department is not audited");
    test:assertEquals((check send("GET", "/leaderboard/team?team=rivers", (), check rvToken("lb-1"))).statusCode, 403,
            "someone else's department without the grant");
    http:Response poDept = check send("GET", "/leaderboard/team?team=RIVERS", (), check rvToken("lb-1", groups = [PO_GROUP]));
    test:assertEquals(poDept.statusCode, 200, "department keys match case-insensitively");
    test:assertEquals(check (check poDept.getJsonPayload()).team, "rivers");
    store:AuditEntry[] deptAudits = teamBoardAudits();
    test:assertEquals(deptAudits.length(), 3);
    test:assertEquals(deptAudits[2].entityId, "rivers");

    foreach string query in ["period=ALL", "period=2026-13", "period=2026-Q1", "team=" + "x".padEnd(201, "x")] {
        http:Response bad = check send("GET", "/leaderboard/team?" + query, (), check rvToken("rv-b"));
        test:assertEquals(bad.statusCode, 400, query);
    }

    // Directory down: your own board degrades to UNAVAILABLE; another team is still refused without the grant.
    setDirectory("down");
    json down = check (check send("GET", "/leaderboard/team", (), check rvToken("rv-a"))).getJsonPayload();
    test:assertEquals(check down.teamStatus, "UNAVAILABLE");
    test:assertEquals((check send("GET", "/leaderboard/team?team=Water%2FRivers%2F", (), check rvToken("lb-2"))).statusCode,
            403);
    setDirectory("ok");
}
