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
import amplify_domain.identity;

import ballerina/http;
import ballerina/test;
import ballerina/time;

final auth:Principal & readonly ASKED = {employeeId: "e-asked", email: "a@example.com", displayName: "A", roles: [],
    grants: [auth:EMPLOYEE], issuer: "test"};

final identity:InfluenceReport & readonly SAMPLE_INFLUENCE = {
    newUsers: 48,
    answered: 36,
    skipped: 4,
    channels: [{channel: "COLLEAGUE", count: 21}, {channel: "NOVERA", count: 11},
        {channel: "MANAGER", count: 3}, {channel: "OTHER", count: 1}, {channel: "SKIPPED", count: 4}],
    influencers: [{employeeId: "e-jordan", displayName: "Jordan Lee", email: "jordan@example.com", namedBy: 6,
        shares: 11, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"}]
};

@test:Mock {functionName: "influenceOf"}
isolated function fakeInfluence(time:Utc since) returns identity:InfluenceReport|error => SAMPLE_INFLUENCE;

// Twelve influencers, so the export shows it lists more than the board's ten; one name starts with "=".
final identity:InfluenceReport & readonly MANY_INFLUENCERS = {
    newUsers: 0,
    answered: 0,
    skipped: 0,
    channels: [],
    influencers: [
        {employeeId: "e-1", displayName: "=HYPERLINK(\"x\")", email: "one@example.com", namedBy: 9, shares: 3,
            firstNamedOn: "2026-12-17", lastNamedOn: "2026-12-19"},
        {employeeId: "e-2", displayName: "Lee, Jordan", email: "two@example.com", namedBy: 8, shares: 20, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"},
        {employeeId: "e-3", displayName: "C", email: (), namedBy: 7, shares: 0, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"},
        {employeeId: "e-4", displayName: "D", email: "d@example.com", namedBy: 6, shares: 1, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"},
        {employeeId: "e-5", displayName: "E", email: "e@example.com", namedBy: 5, shares: 1, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"},
        {employeeId: "e-6", displayName: "F", email: "f@example.com", namedBy: 4, shares: 1, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"},
        {employeeId: "e-7", displayName: "G", email: "g@example.com", namedBy: 3, shares: 1, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"},
        {employeeId: "e-8", displayName: "H", email: "h@example.com", namedBy: 2, shares: 1, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"},
        {employeeId: "e-9", displayName: "I", email: "i@example.com", namedBy: 1, shares: 5, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"},
        {employeeId: "e-10", displayName: "J", email: "j@example.com", namedBy: 1, shares: 4, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"},
        {employeeId: "e-11", displayName: "K", email: "k@example.com", namedBy: 1, shares: 2, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"},
        {employeeId: "e-12", displayName: "L", email: "l@example.com", namedBy: 1, shares: 0, firstNamedOn: "2026-12-18", lastNamedOn: "2026-12-18"}
    ]
};

@test:Mock {functionName: "allInfluenceOf"}
isolated function fakeAllInfluence(time:Utc since) returns identity:InfluenceReport|error => MANY_INFLUENCERS;

@test:Config
function influenceCsvListsEveryInfluencerInOrder() {
    string csv = influenceCsv(MANY_INFLUENCERS.influencers);
    string[] lines = re `\r\n`.split(csv);
    test:assertEquals(lines[0], "rank,name,email,named_by,their_shares,first_named_on,last_named_on");
    test:assertEquals(lines.length(), 14, "header, 12 rows, and the empty string after the last CRLF");
    test:assertEquals(lines[13], "", "ends with CRLF");
    test:assertEquals(lines[1], "1,\"'=HYPERLINK(\"\"x\"\")\",one@example.com,9,3,2026-12-17,2026-12-19",
            "a formula is defused and quoted; named on two days: first and latest");
    test:assertEquals(lines[2], "2,\"Lee, Jordan\",two@example.com,8,20,2026-12-18,2026-12-18", "a comma is quoted; named on one day");
    test:assertEquals(lines[3], "3,C,,7,0,2026-12-18,2026-12-18", "no email: an empty cell");
    test:assertEquals(lines[12], "12,L,l@example.com,1,0,2026-12-18,2026-12-18", "past the board's ten, rank is the row");
}

@test:Config
function influenceCsvNameCarriesPeriodAndDate() {
    test:assertEquals(influenceCsvName(30, [1765929600, 0]), "amplify-influence-30d-2025-12-17.csv");
}

@test:Config
function influenceExportChecksThePeriodAndDownloads() returns error? {
    http:Response|ProblemResponse|error tooLong = dashboardInfluenceExport("corr-1", 367);
    test:assertTrue(tooLong is http:BadRequest);
    http:Response|ProblemResponse|error none = dashboardInfluenceExport("corr-1", 0);
    test:assertTrue(none is http:BadRequest);
    http:Response|ProblemResponse|error ok = dashboardInfluenceExport("corr-1", 90);
    test:assertTrue(ok is http:Response);
    if ok is http:Response {
        test:assertTrue(ok.getContentType().startsWith("text/csv"));
        string disposition = check ok.getHeader("Content-Disposition");
        test:assertTrue(re `attachment; filename="amplify-influence-90d-\d{4}-\d{2}-\d{2}\.csv"`.isFullMatch(disposition),
                disposition);
        string body = check ok.getTextPayload();
        test:assertTrue(body.startsWith("rank,name,email,named_by,their_shares,first_named_on,last_named_on\r\n"));
        test:assertTrue(body.includes("12,L,l@example.com,1,0,2026-12-18,2026-12-18"), "every influencer, not the top 10");
    }
}

@test:Config
function influenceExportNeedsTheExportGrant() {
    auth:Rule? rule = auth:findRule("GET", ["dashboards", "influence", "export"]);
    test:assertTrue(rule is auth:Rule);
    if rule is auth:Rule {
        test:assertEquals(rule.requires, auth:CAN_EXPORT);
        test:assertFalse(auth:isAllowed(rule, [auth:EMPLOYEE, auth:CAN_DASHBOARD]), "the board alone isn't enough");
        test:assertTrue(auth:isAllowed(rule, [auth:EMPLOYEE, auth:CAN_EXPORT]));
    }
}

@test:Config
function influenceBoardLeavesSkipsOutOfTheChannels() returns error? {
    json board = influenceBoard(SAMPLE_INFLUENCE, 30, [1760000000, 0]);
    test:assertEquals(check board.newUsers, 48);
    test:assertEquals(check board.answered, 36);
    test:assertEquals(check board.skipped, 4);
    test:assertEquals(check board.namedColleague, 21);
    json[] channels = <json[]>check board.channels;
    test:assertEquals(channels.length(), 4, "SKIPPED is counted apart, not as a channel");
    test:assertEquals(check channels[0].channel, "COLLEAGUE");
    test:assertEquals(check channels[0].pct, 58.3d, "21 of 36 answers");
    json[] people = <json[]>check board.influencers;
    test:assertEquals(check people[0].displayName, "Jordan Lee");
    test:assertEquals(check people[0].team, (), "no directory: no team, never an email");
    test:assertFalse(board.toJsonString().includes("jordan@example.com"), "the email never leaves the server");
}

@test:Config
function influenceBoardChecksThePeriod() returns error? {
    http:Response|ProblemResponse|error tooLong = dashboardInfluence("corr-1", 367);
    test:assertTrue(tooLong is http:BadRequest);
    http:Response|ProblemResponse|error none = dashboardInfluence("corr-1", 0);
    test:assertTrue(none is http:BadRequest);
    http:Response|ProblemResponse|error ok = dashboardInfluence("corr-1", 30);
    test:assertTrue(ok is http:Response);
    if ok is http:Response {
        json body = check ok.getJsonPayload();
        test:assertEquals(check body.days, 30);
        test:assertEquals(check body.newUsers, 48);
    }
}

@test:Config
function colleaguePickerNeedsTwoToFiftyCharacters() {
    test:assertTrue(referralColleagues(ASKED, "corr-1", ()) is http:BadRequest);
    test:assertTrue(referralColleagues(ASKED, "corr-1", " j ") is http:BadRequest, "trimmed, one character");
    string long = "";
    foreach int _ in 0 ... 50 {
        long += "j";
    }
    test:assertTrue(referralColleagues(ASKED, "corr-1", long) is http:BadRequest);
}

@test:Config
function notAskedYetIsAnEmptyAnswer() returns error? {
    json body = check referralBody((), true);
    test:assertEquals(check body.answered, false, "a newcomer with no answer is asked");
    test:assertEquals(check body.newcomer, true);
    test:assertEquals(check body.channel, ());
}

@test:Config
function someoneWhoUsedAmplifyBeforeIsNeverAsked() returns error? {
    json body = check referralBody((), false);
    test:assertEquals(check body.answered, true, "not a newcomer: the portal doesn't ask");
    test:assertEquals(check body.newcomer, false);
    test:assertEquals(check body.channel, (), "nothing was answered");
}

@test:Config
function aNewcomersAnswerIsAnswered() returns error? {
    identity:ReferralAnswer stored = {channel: identity:CHANNEL_SKIPPED, referrerId: (), otherText: (),
        answeredAt: time:utcNow()};
    json body = check referralBody(stored, true);
    test:assertEquals(check body.answered, true);
    test:assertEquals(check body.newcomer, true);
    test:assertEquals(check body.channel, identity:CHANNEL_SKIPPED);
}

@test:Config
function newcomersAreFirstSeenOnOrAfterTheCutoff() returns error? {
    time:Utc cutoff = check time:utcFromString("2026-12-17T00:00:00Z");
    test:assertTrue(isNewcomer(cutoff, cutoff), "first seen at the cutoff is new");
    test:assertTrue(isNewcomer(time:utcAddSeconds(cutoff, 60), cutoff));
    test:assertFalse(isNewcomer(time:utcAddSeconds(cutoff, -1), cutoff), "a second before is not");
    test:assertTrue(isNewcomer((), cutoff), "never seen yet is new");
}

@test:Config
function theDefaultCutoffIsGoLive() returns error? {
    test:assertEquals(check referralNewFromUtc(), check time:utcFromString("2026-12-17T00:00:00Z"));
}

// Phase 1 users were first seen long before the cutoff; anyone else here is new.
@test:Mock {functionName: "employeeFirstSeen"}
isolated function fakeFirstSeen(string employeeId) returns time:Utc?|error {
    if employeeId == "e-phase1" {
        return check time:utcFromString("2026-10-20T08:00:00Z");
    }
    return employeeId == "e-new" ? time:utcNow() : ();
}

@test:Config
function callerIsNewcomerByFirstSeen() returns error? {
    test:assertFalse(check callerIsNewcomer("e-phase1"), "used Amplify in phase 1");
    test:assertTrue(check callerIsNewcomer("e-new"), "first seen today");
    test:assertTrue(check callerIsNewcomer("e-unknown"), "no employee row yet");
}
