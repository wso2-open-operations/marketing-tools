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

import amplify_api.auth;
import amplify_domain.reporting;

import ballerina/http;
import ballerina/test;
import ballerina/time;

// Three own posts: one written in Amplify and measured, one written in Amplify but never measured (removed), one
// approved submission (never measured; the author's name starts with "=" and the category has a comma).
final reporting:OwnPostRow[] & readonly SAMPLE_OWN_POSTS = [
    {reference: "eng-1", employeeId: "e-ann", name: "Ann Perera", postedAt: [1766300000, 0], categoryCode: "EVENT",
        categoryLabel: "Event", postUrl: "https://www.linkedin.com/feed/update/urn:li:share:1", status: "ACTIVE",
        points: 10, metrics: {impressions: 840, membersReached: 500, reactions: 12, comments: 3, reshares: 2,
            measuredOn: "2026-12-20"}},
    {reference: "eng-2", employeeId: "e-ann", name: "Ann Perera", postedAt: [1766200000, 0], categoryCode: (),
        categoryLabel: (), postUrl: (), status: "REMOVED", points: 0, metrics: ()},
    {reference: "ext-1", employeeId: "e-bob", name: "=Bob", postedAt: [1766100000, 0], categoryCode: "PRODUCT",
        categoryLabel: "Product, launches", postUrl: "https://www.linkedin.com/posts/bob-123", status: "ACTIVE",
        points: 25, metrics: ()}
];

@test:Mock {functionName: "ownPostStatsSince"}
isolated function fakeOwnPostStats(time:Utc since, int 'limit) returns reporting:OwnPostRow[]|error =>
    SAMPLE_OWN_POSTS.slice(0, int:min('limit, SAMPLE_OWN_POSTS.length()));

@test:Config
function ownPostsBoardListsEveryPostWithTotals() returns error? {
    json board = ownPostsBoard(SAMPLE_OWN_POSTS, 30, [1766400000, 0]);
    test:assertEquals(check board.windowDays, 30);
    test:assertEquals(check board.asOf, time:utcToString([1766400000, 0]));
    json totals = check board.totals;
    test:assertEquals(check totals.ownPosts, 3);
    test:assertEquals(check totals.authors, 2, "two people");
    test:assertEquals(check totals.measured, 1, "only the measured post counts toward the LinkedIn totals");
    test:assertEquals(check totals.reactions, 12);
    test:assertEquals(check totals.comments, 3);
    test:assertEquals(check totals.reshares, 2);
    test:assertEquals(check totals.impressions, 840);
    test:assertEquals(check totals.membersReached, 500);
    test:assertEquals(check totals.points, 35);
    json[] items = <json[]>check board.items;
    test:assertEquals(items.length(), 3);
    test:assertEquals(check items[0].reference, "eng-1");
    test:assertEquals(check items[0].employeeId, "e-ann");
    test:assertEquals(check items[0].name, "Ann Perera");
    test:assertEquals(check items[0].publishedAt, time:utcToString([1766300000, 0]));
    test:assertEquals(check items[0].categoryCode, "EVENT");
    test:assertEquals(check items[0].categoryLabel, "Event");
    test:assertEquals(check items[0].linkedinUrl, "https://www.linkedin.com/feed/update/urn:li:share:1");
    test:assertEquals(check items[0].status, "ACTIVE");
    test:assertEquals(check items[0].points, 10);
    json metrics = check items[0].metrics;
    test:assertEquals(metrics, {reactions: 12, comments: 3, reshares: 2, impressions: 840, membersReached: 500,
        capturedOn: "2026-12-20"});
    test:assertEquals(check items[1].metrics, (), "never measured: null, not zeros");
    test:assertEquals(check items[1].linkedinUrl, ());
    test:assertEquals(check items[1].status, "REMOVED");
}

@test:Config
function ownPostsBoardWithNoPostsIsZeros() returns error? {
    json board = ownPostsBoard([], 7, [1766400000, 0]);
    test:assertEquals(check board.totals, {ownPosts: 0, authors: 0, measured: 0, reactions: 0, comments: 0, reshares: 0,
        impressions: 0, membersReached: 0, points: 0});
    test:assertEquals(check board.items, []);
}

@test:Config
function ownPostsCsvHasOneRowPerPostAndGuardsText() {
    string csv = ownPostsCsv(SAMPLE_OWN_POSTS);
    string[] lines = re `\r\n`.split(csv);
    test:assertEquals(lines[0], "author,published_at,category,link,status,points,reactions,comments,reshares,"
        + "impressions,members_reached,measured_on");
    test:assertEquals(lines[1], string `Ann Perera,${time:utcToString([1766300000, 0])},Event,`
        + "https://www.linkedin.com/feed/update/urn:li:share:1,ACTIVE,10,12,3,2,840,500,2026-12-20");
    test:assertEquals(lines[2], string `Ann Perera,${time:utcToString([1766200000, 0])},,,REMOVED,0,,,,,,`,
        "never measured: the LinkedIn columns stay empty");
    test:assertEquals(lines[3], string `'=Bob,${time:utcToString([1766100000, 0])},"Product, launches",`
        + "https://www.linkedin.com/posts/bob-123,ACTIVE,25,,,,,,", "formula guard and quoting");
    test:assertTrue(csv.endsWith("\r\n"));
    test:assertEquals(lines.length(), 5, "header, three rows, and the empty piece after the last CRLF");
}

@test:Config
function ownPostsCsvNameCarriesWindowAndDate() {
    test:assertEquals(ownPostsCsvName(30, [1765929600, 0]), "amplify-own-posts-30d-2025-12-17.csv");
}

@test:Config
function ownPostsBoardChecksTheWindow() returns error? {
    test:assertTrue(dashboardOwnPosts("corr-1", 0) is http:BadRequest);
    test:assertTrue(dashboardOwnPosts("corr-1", 366) is http:BadRequest);
    http:Response|ProblemResponse|error ok = dashboardOwnPosts("corr-1", 365);
    test:assertTrue(ok is http:Response);
    if ok is http:Response {
        json body = check ok.getJsonPayload();
        test:assertEquals(check body.windowDays, 365);
        json totals = check body.totals;
        test:assertEquals(check totals.ownPosts, 3);
        test:assertEquals(check ok.getHeader("Cache-Control"), "private, max-age=60");
    }
}

@test:Config
function ownPostsExportChecksTheWindowAndDownloads() returns error? {
    test:assertTrue(dashboardOwnPostsExport("corr-1", 0) is http:BadRequest);
    test:assertTrue(dashboardOwnPostsExport("corr-1", 366) is http:BadRequest);
    http:Response|ProblemResponse|error ok = dashboardOwnPostsExport("corr-1", 90);
    test:assertTrue(ok is http:Response);
    if ok is http:Response {
        test:assertTrue(ok.getContentType().startsWith("text/csv"));
        string disposition = check ok.getHeader("Content-Disposition");
        test:assertTrue(re `attachment; filename="amplify-own-posts-90d-\d{4}-\d{2}-\d{2}\.csv"`.isFullMatch(disposition),
                disposition);
        string body = check ok.getTextPayload();
        test:assertTrue(body.startsWith("author,published_at,"));
        test:assertTrue(body.includes("'=Bob"));
    }
}

@test:Config
function ownPostsExportRefusesAWindowItWouldCut() {
    reporting:OwnPostRow[] full = [];
    foreach int _ in 0 ..< OWN_POSTS_CSV_LIMIT {
        full.push(SAMPLE_OWN_POSTS[0]);
    }
    // Exactly the limit: every post fits, so the CSV goes out.
    test:assertFalse(ownPostsExportTooLarge(full));
    // One past the limit (the export reads limit + 1): the CSV would be cut, so it is refused.
    full.push(SAMPLE_OWN_POSTS[1]);
    test:assertTrue(ownPostsExportTooLarge(full));
    test:assertFalse(ownPostsExportTooLarge([]));
}

@test:Config
function ownPostsBoardNeedsTheDashboardGrantAndTheCsvTheExportGrant() {
    auth:Rule? board = auth:findRule("GET", ["dashboards", "own-posts"]);
    test:assertTrue(board is auth:Rule);
    if board is auth:Rule {
        test:assertEquals(board.requires, auth:CAN_DASHBOARD);
        test:assertFalse(auth:isAllowed(board, [auth:EMPLOYEE]));
        test:assertTrue(auth:isAllowed(board, [auth:EMPLOYEE, auth:CAN_DASHBOARD]));
    }
    auth:Rule? export = auth:findRule("GET", ["dashboards", "own-posts", "export"]);
    test:assertTrue(export is auth:Rule);
    if export is auth:Rule {
        test:assertEquals(export.requires, auth:CAN_EXPORT);
        test:assertFalse(auth:isAllowed(export, [auth:EMPLOYEE, auth:CAN_DASHBOARD]), "the board alone isn't enough");
        test:assertTrue(auth:isAllowed(export, [auth:EMPLOYEE, auth:CAN_EXPORT]));
    }
}

@test:Config
function ownPostsBoardIsAPhase3Route() {
    test:assertTrue(isPhase3Route(["dashboards", "own-posts"]));
    test:assertTrue(isPhase3Route(["dashboards", "own-posts", "export"]));
    test:assertFalse(isPhase3Route(["dashboards", "campaigns"]));
}
