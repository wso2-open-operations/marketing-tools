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


import amplify_common.types;

import ballerina/test;

final map<MentionTarget> JANE = {"person:emp-1": {name: "Jane Perera", urn: "urn:li:person:abc123"}};

@test:Config
function aResolvedMentionBecomesALinkedInMention() {
    test:assertEquals(withMentions("Thanks @[Jane P](amplify:person:emp-1)!", JANE),
            "Thanks @[Jane Perera](urn:li:person:abc123)!", "the name Amplify holds, not the typed label");
    test:assertEquals(withMentions("@[Choreo Labs](amplify:org) #ChoreoLabs", {"org": {name: "Choreo Labs",
            urn: "urn:li:organization:1477"}}, true), "@[Choreo Labs](urn:li:organization:1477) {hashtag|\\#|ChoreoLabs}");
}

@test:Config
function anUnresolvedMentionIsPlainText() {
    test:assertEquals(withMentions("Hi @[Sam](amplify:person:emp-2)", JANE), "Hi Sam",
            "consent withdrawn or not linked: the name only, no link");
    test:assertEquals(withMentions("Hi @[Sam](amplify:person:emp-1)", {"person:emp-1": {name: "Sam", urn: "bad"}}),
            "Hi Sam", "a target with a bad urn is never linked");
}

@test:Config
function aTypedLinkedInMentionStaysEscaped() {
    test:assertEquals(withMentions("@[Boss](urn:li:person:x)", JANE), "\\@\\[Boss\\]\\(urn:li:person:x\\)");
}

@test:Config
function aRepostCarriesTheMentions() returns error? {
    json body = buildPostPayload({authorUrn: "urn:li:person:me", kind: types:REPOST_COMMENTARY,
        targetUrn: "urn:li:share:1", commentary: "Great work @[Jane](amplify:person:emp-1) #team", mentions: JANE});
    test:assertEquals(check body.commentary, "Great work @[Jane Perera](urn:li:person:abc123) \\#team");
}

// Right after a tag, `#` follows the name (readers see `Jane Perera#Choreo`): not a hashtag. After a space it is.
@test:Config
function aHashRightAfterATagIsNotAHashtag() {
    test:assertEquals(withMentions("@[Jane](amplify:person:emp-1)#Choreo", JANE, true),
            "@[Jane Perera](urn:li:person:abc123)\\#Choreo");
    test:assertEquals(withMentions("@[Jane](amplify:person:emp-1)##Choreo and #Labs", JANE, true),
            "@[Jane Perera](urn:li:person:abc123)\\#\\#Choreo and {hashtag|\\#|Labs}");
    test:assertEquals(withMentions("@[Jane](amplify:person:emp-1) #Choreo", JANE, true),
            "@[Jane Perera](urn:li:person:abc123) {hashtag|\\#|Choreo}");
    test:assertEquals(withMentions("#Team @[Jane](amplify:person:emp-1)", JANE, true),
            "{hashtag|\\#|Team} @[Jane Perera](urn:li:person:abc123)", "a hashtag before any tag still works");
}
