// Copyright (c) 2026 WSO2 LLC. (https://www.wso2.com).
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
// KIND, either express or implied. See the License for the
// specific language governing permissions and limitations
// under the License.

import ballerina/test;

@test:Config
function mentionTokensAreFoundWithTheirLabelAndRef() {
    string text = "Thanks @[Jane Perera](amplify:person:emp-1) and @[Choreo Labs](amplify:org)!";
    MentionToken[] tokens = mentionTokens(text);
    test:assertEquals(tokens.length(), 2);
    test:assertEquals([tokens[0].label, tokens[0].ref], ["Jane Perera", "person:emp-1"]);
    test:assertEquals([tokens[1].label, tokens[1].ref], ["Choreo Labs", "org"]);
    test:assertEquals(mentionedEmployee(tokens[0].ref), "emp-1");
    test:assertEquals(mentionedEmployee(tokens[1].ref), ());
}

@test:Config
function onlyAmplifyTokensCount() {
    test:assertEquals(mentionTokens("@[Jane](urn:li:person:abc) @[x](https://e.com) @Jane").length(), 0,
            "a LinkedIn urn, a link or a bare @name is plain text");
    test:assertEquals(mentionTokens("@[](amplify:person:a)").length(), 0, "an empty label");
    test:assertEquals(mentionTokens("@[Jane](amplify:team:a)").length(), 0, "an unknown kind");
}

@test:Config
function visibleTextShowsTheLabels() {
    test:assertEquals(visibleText("Hi @[Jane Perera](amplify:person:emp-1), see #ChoreoLabs"),
            "Hi Jane Perera, see #ChoreoLabs");
    test:assertEquals(visibleText("no tags"), "no tags");
}

@test:Config
function aNameBecomesAValidLabel() {
    test:assertEquals(mentionLabel("  Jane [JP]\nPerera "), "Jane JP Perera");
    test:assertEquals(mentionLabel(" [] "), ());
    string long = "";
    foreach int _ in 0 ..< 101 {
        long += "a";
    }
    string? label = mentionLabel(long);
    test:assertEquals(label is string ? label.length() : 0, MENTION_LABEL_MAX_LENGTH);
    test:assertEquals(mentionTokens(string `@[${label ?: ""}](amplify:person:e)`).length(), 1,
            "a 101-character name still makes a token");
}

@test:Config
function labelsBecomeThePublishedNames() {
    string text = "Hi @[Choreo](amplify:person:emp-1) and @[Sam](amplify:person:emp-2) @[x](amplify:org)";
    test:assertEquals(withMentionLabels(text, {"person:emp-1": "Jane Perera", "org": "Choreo Labs"}),
            "Hi @[Jane Perera](amplify:person:emp-1) and @[Sam](amplify:person:emp-2) @[Choreo Labs](amplify:org)");
    test:assertEquals(visibleText(withMentionLabels(text, {"person:emp-1": "Jane Perera"})), "Hi Jane Perera and Sam x");
}
