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
    channels: [{channel: "COLLEAGUE", count: 21}, {channel: "NOVERA", count: 7}, {channel: "GOOGLE_CHAT", count: 4},
        {channel: "MANAGER", count: 3}, {channel: "OTHER", count: 1}, {channel: "SKIPPED", count: 4}],
    influencers: [{employeeId: "e-jordan", displayName: "Jordan Lee", email: "jordan@example.com", namedBy: 6,
        shares: 11}]
};

@test:Mock {functionName: "influenceOf"}
isolated function fakeInfluence(time:Utc since) returns identity:InfluenceReport|error => SAMPLE_INFLUENCE;

@test:Config
function influenceBoardLeavesSkipsOutOfTheChannels() returns error? {
    json board = influenceBoard(SAMPLE_INFLUENCE, 30, [1760000000, 0]);
    test:assertEquals(check board.newUsers, 48);
    test:assertEquals(check board.answered, 36);
    test:assertEquals(check board.skipped, 4);
    test:assertEquals(check board.namedColleague, 21);
    json[] channels = <json[]>check board.channels;
    test:assertEquals(channels.length(), 5, "SKIPPED is counted apart, not as a channel");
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
    json body = check referralBody(());
    test:assertEquals(check body.answered, false);
    test:assertEquals(check body.channel, ());
}
