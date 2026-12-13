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


import amplify_common.linkedin;

import ballerina/test;

// Tags (ADR-052): resolved again at publish, so only colleagues who still allow tagging are linked.
@test:Config
function tagsResolveOnlyForColleaguesWhoStillAllowIt() returns error? {
    World w = harness();
    w.mem.putTaggable({employeeId: "emp-jane", memberUrn: "urn:li:person:jane1", displayName: "Jane Perera",
        memberName: "Jane P. Perera"});
    string text = "Thanks @[Jane Perera](amplify:person:emp-jane), @[Sam Silva](amplify:person:emp-sam) and "
        + "@[Choreo Labs](amplify:org) #ChoreoLabs";

    map<linkedin:MentionTarget> withPage = check mentionTargets(w.mem, text, "Choreo Labs", "urn:li:organization:1477");
    test:assertEquals(withPage, {
        "person:emp-jane": {name: "Jane P. Perera", urn: "urn:li:person:jane1"},
        "org": {name: "Choreo Labs", urn: "urn:li:organization:1477"}
    }, "Sam withdrew consent (not taggable): left out, written as plain text");
    test:assertEquals(linkedin:withMentions(text, withPage, true),
            "Thanks @[Jane P. Perera](urn:li:person:jane1), Sam Silva and @[Choreo Labs](urn:li:organization:1477) "
            + "{hashtag|\\#|ChoreoLabs}");

    map<linkedin:MentionTarget> noPage = check mentionTargets(w.mem, text, " ", "urn:li:organization:1477");
    test:assertFalse(noPage.hasKey("org"), "no page name configured: the page tag is plain text");
    test:assertEquals((check mentionTargets(w.mem, (), "Choreo Labs", "urn:li:organization:1477")).length(), 0);
    test:assertEquals((check mentionTargets(w.mem, "no tags", "Choreo Labs", "urn:li:organization:1477")).length(), 0);
}

// A tag never fails the post: when the lookup fails, people are written as their names; the page is still linked.
@test:Config
function tagLookupFailurePostsPlainNames() returns error? {
    World w = harness();
    w.mem.putTaggable({employeeId: "emp-jane", memberUrn: "urn:li:person:jane1", displayName: "Jane Perera",
        memberName: ()});
    w.mem.failTaggable();
    string text = "Thanks @[Jane Perera](amplify:person:emp-jane) and @[Choreo Labs](amplify:org)";
    map<linkedin:MentionTarget> targets = check mentionTargets(w.mem, text, "Choreo Labs", "urn:li:organization:1477");
    test:assertEquals(targets, {"org": {name: "Choreo Labs", urn: "urn:li:organization:1477"}});
    test:assertEquals(linkedin:withMentions(text, targets, true),
            "Thanks Jane Perera and @[Choreo Labs](urn:li:organization:1477)");
}
