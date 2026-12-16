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

// Turning tagging on fills in a LinkedIn name Amplify doesn't have yet (people linked before V037), best effort.

import amplify_api.auth;
import amplify_common.types;
import amplify_domain.connection;
import amplify_domain.store;

import ballerina/test;
import ballerina/time;

// The tagging row each employee looks like (consent on, link good), by employee; absent = can't be tagged.
isolated map<connection:MentionableMember> mentionableRows = {};
// Names saved, by employee.
isolated map<string> savedNames = {};

@test:Mock {functionName: "storeMentionConsent"}
isolated function mockStoreMentionConsent(types:EmployeeId employeeId, boolean allowed, int? version, time:Utc now,
        store:Actor actor) returns connection:MentionConsent|error =>
    {allowed, decidedAt: now, version: (version ?: 0) + 1};

@test:Mock {functionName: "mentionableSelf"}
isolated function mockMentionableSelf(types:EmployeeId employeeId) returns connection:MentionableMember?|error {
    lock {
        connection:MentionableMember? row = mentionableRows[employeeId];
        return row.clone();
    }
}

@test:Mock {functionName: "saveMemberName"}
isolated function mockSaveMemberName(string employeeId, string? name) returns error? {
    string? clean = types:trimToNil(name);
    if clean is string {
        lock {
            savedNames[employeeId] = clean;
        }
    }
}

function taggable(string employeeId, string? memberName) {
    connection:MentionableMember row = {employeeId, memberUrn: "urn:li:person:" + employeeId,
        displayName: employeeId, memberName, email: employeeId + "@wso2.com"};
    lock {
        mentionableRows[employeeId] = row.clone();
    }
}

function savedName(string employeeId) returns string? {
    lock {
        return savedNames[employeeId];
    }
}

function caller(string employeeId) returns auth:Principal => {employeeId, email: employeeId + "@wso2.com",
    displayName: employeeId, roles: [], grants: [auth:EMPLOYEE], issuer: "test"};

function decide(string employeeId, boolean allowed) returns json|error {
    json|ProblemResponse res = setMentionConsent(caller(employeeId), "cid-name", {allowed});
    if res is json {
        return res;
    }
    return error("refused");
}

@test:Config {groups: ["mentions"]}
function optingInFillsAMissingLinkedInName() returns error? {
    setLinkedInMode("OK");
    // The fake names the member from the token's last six characters: the employee id is six long.
    check connectWithToken("nm-emp", "li-token-named-nm-emp");
    taggable("nm-emp", ());
    json body = check decide("nm-emp", true);
    test:assertEquals(check body.allowed, true);
    test:assertEquals(savedName("nm-emp"), "Named Colleague", "the name LinkedIn gives is kept for tags");
}

@test:Config {groups: ["mentions"]}
function aKnownNameIsNotAskedForAgain() returns error? {
    setLinkedInMode("OK");
    check connectWithToken("nk-emp", "li-token-named-nk-emp");
    taggable("nk-emp", "Already Named");
    int before = userInfoCallCount();
    _ = check decide("nk-emp", true);
    test:assertEquals(userInfoCallCount(), before, "no LinkedIn call when the name is there");
    test:assertEquals(savedName("nk-emp"), ());
}

@test:Config {groups: ["mentions"]}
function optingOutNeverCallsLinkedIn() returns error? {
    setLinkedInMode("OK");
    check connectWithToken("no-emp", "li-token-named-no-emp");
    taggable("no-emp", ());
    int before = userInfoCallCount();
    json body = check decide("no-emp", false);
    test:assertEquals(check body.allowed, false);
    test:assertEquals(userInfoCallCount(), before, "turning tagging off asks LinkedIn nothing");
    test:assertEquals(savedName("no-emp"), ());
}

@test:Config {groups: ["mentions"]}
function aLinkedInFailureStillSavesTheDecision() returns error? {
    setLinkedInMode("OK");
    check connectWithToken("nd-emp", "li-token-down-nd-emp");
    taggable("nd-emp", ());
    json body = check decide("nd-emp", true);
    test:assertEquals(check body.allowed, true, "the decision is saved and answered as usual");
    test:assertEquals(savedName("nd-emp"), (), "no name when LinkedIn couldn't be read");
}

@test:Config {groups: ["mentions"]}
function someoneWhoCantBeTaggedIsNotLookedUp() returns error? {
    setLinkedInMode("OK");
    // No good link: the tagging row isn't there, so there is no token worth opening.
    int before = userInfoCallCount();
    json body = check decide("nl-emp", true);
    test:assertEquals(check body.allowed, true);
    test:assertEquals(userInfoCallCount(), before);
}

@test:Config {groups: ["mentions"]}
function aTokenNamingAnotherMemberIsNotUsed() returns error? {
    setLinkedInMode("OK");
    // The link holds urn:li:person:nx-emp, the token names urn:li:person:zz-emp.
    check connectWithToken("nx-emp", "li-token-named-zz-emp");
    taggable("nx-emp", ());
    _ = check decide("nx-emp", true);
    test:assertEquals(savedName("nx-emp"), (), "a name from another member is never kept");
}
