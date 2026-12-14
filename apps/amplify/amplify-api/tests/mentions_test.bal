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

import ballerina/http;
import ballerina/test;
import ballerina/time;

final auth:Principal & readonly TAGGER = {employeeId: "e-tagger", email: "t@example.com", displayName: "T", roles: [],
    grants: [auth:EMPLOYEE], issuer: "test"};

@test:Config
function textWithoutTagsNeedsNoCheck() returns error? {
    test:assertEquals(check checkMentions(TAGGER, (), ()), ());
    test:assertEquals(check checkMentions(TAGGER, "No tags, just #ChoreoLabs and @someone", ()),
            "No tags, just #ChoreoLabs and @someone", "a bare @name is plain text, not a tag: the text as sent");
}

@test:Config
function moreThanFiveTagsIsRefusedBeforeAnyLookup() returns error? {
    string text = "";
    foreach int i in 1 ... 6 {
        text += string `@[P${i}](amplify:person:emp-${i}) `;
    }
    string?|http:UnprocessableEntity refused = check checkMentions(TAGGER, text, "corr-1");
    test:assertTrue(refused is http:UnprocessableEntity);
    if refused is http:UnprocessableEntity {
        json body = refused?.body.toJson();
        test:assertTrue(body.toJsonString().includes("TOO_MANY_MENTIONS"), body.toJsonString());
    }
}

@test:Config
function theTagLimitIsTheSetting() returns error? {
    string text = "";
    foreach int i in 1 ... 4 {
        text += string `@[P${i}](amplify:person:emp-${i}) `;
    }
    string?|http:UnprocessableEntity refused = check checkMentions(TAGGER, text, "corr-1", 3);
    test:assertTrue(refused is http:UnprocessableEntity, "4 tags with mention.max_per_post at 3");
    if refused is http:UnprocessableEntity {
        string body = refused?.body.toJson().toJsonString();
        test:assertTrue(body.includes("TOO_MANY_MENTIONS"), body);
        test:assertTrue(body.includes("Tag at most 3 people or pages"), "the message names the limit in force: " + body);
    }
}

@test:Config
function tagsThatDontFitTheStoredTextAreRefusedAsTags() returns error? {
    // Long ids (the token format allows 255): eight tags beside 2900 visible characters pass 5000 stored.
    string id = "";
    foreach int _ in 0 ..< 250 {
        id += "x";
    }
    string text = "";
    foreach int i in 1 ... 8 {
        text += string `@[P${i}](amplify:person:${id}${i}) `;
    }
    foreach int _ in 0 ..< 2900 {
        text += "a";
    }
    test:assertTrue(text.length() > 5000);
    string?|http:UnprocessableEntity refused = check checkMentions(TAGGER, text, "corr-1", 20);
    test:assertTrue(refused is http:UnprocessableEntity, "within the tag limit, but past the stored length");
    if refused is http:UnprocessableEntity {
        string body = refused?.body.toJson().toJsonString();
        test:assertTrue(body.includes("TOO_MANY_MENTIONS"), body);
        test:assertTrue(body.includes("These tags don't fit with this much text"), body);
    }
}

@test:Config
function theTagLimitSettingIsClampedToOneToTwenty() {
    time:Utc at = [1760000000, 0];
    test:assertEquals(settingsOf([]).mentionMaxPerPost, 5, "not stored: 5");
    test:assertEquals(settingsOf([{key: "mention.max_per_post", value: 8, updatedBy: "po", updatedAt: at, version: 2}])
        .mentionMaxPerPost, 8);
    test:assertEquals(settingsOf([{key: "mention.max_per_post", value: 50, updatedBy: "db", updatedAt: at, version: 1}])
        .mentionMaxPerPost, 20, "above 20: 20");
    test:assertEquals(settingsOf([{key: "mention.max_per_post", value: 0, updatedBy: "db", updatedAt: at, version: 1}])
        .mentionMaxPerPost, 1, "below 1: 1");
    test:assertEquals(settingsOf([{key: "mention.max_per_post", value: "many", updatedBy: "db", updatedAt: at,
        version: 1}]).mentionMaxPerPost, 5, "not a number: the default");
    test:assertTrue(PO_SETTINGS.indexOf("mention.max_per_post") is int, "the PO team changes it");
    test:assertEquals(EDITABLE_SETTINGS["mention.max_per_post"], {kind: "int", min: 1, max: 20, values: []});
}

@test:Config
function theTagQueryIsOneToFiftyCharacters() {
    test:assertTrue(mentionSuggestions(TAGGER, (), ()) is http:BadRequest);
    test:assertTrue(mentionSuggestions(TAGGER, (), "   ") is http:BadRequest);
    string long = "";
    foreach int _ in 0 ..< 51 {
        long += "a";
    }
    test:assertTrue(mentionSuggestions(TAGGER, (), long) is http:BadRequest);
}

@test:Config
function aNegativeConsentVersionIsRefused() {
    test:assertTrue(setMentionConsent(TAGGER, (), {allowed: true, version: -1}) is http:BadRequest);
}

@test:Config
function theTeamComesFromTheDirectoryWhenItCan() {
    DirectoryIndex index = {teamOf: {"jane@example.com": "t1"}, teamNames: {"t1": "Platform"}, members: {}, buOf: {},
        buMembers: {}, houseOf: {}, houseMembers: {}, teamBu: {}, departmentOf: {}, departmentNames: {},
        departmentMembers: {}, departmentBu: {}, total: 1, nameOf: {}, everyone: [], locationOf: {}};
    test:assertEquals(teamFor(index, " Jane@Example.com "), "Platform");
    test:assertEquals(teamFor(index, "sam@example.com"), ());
    test:assertEquals(teamFor(index, ()), ());
    test:assertEquals(teamFor(error("directory down"), "jane@example.com"), (), "no directory: no team, still a tag");
}

@test:Config
function taggingRoutesSitBehindTheReleaseSwitch() {
    test:assertTrue(isPhase3Route(["me", "mention-consent"]));
    test:assertTrue(isPhase3Route(["mentions"]));
}
