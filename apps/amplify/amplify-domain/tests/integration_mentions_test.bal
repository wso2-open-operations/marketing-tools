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

// Tagging with consent against PostgreSQL (V037, ADR-052): opt-in decisions with their version, and the search and
// resolver only offering colleagues who allow it and whose LinkedIn link is good.

import amplify_common.types;
import amplify_domain.connection;

import ballerina/time;
import ballerina/test;
import ballerinax/postgresql;

function linkedColleague(postgresql:Client db, string emp, string name, boolean? allows, boolean removed = false)
        returns error? {
    _ = check db->execute(`INSERT INTO identity_employee (employee_id, email, display_name)
                           VALUES (${emp}, ${emp + "@example.com"}, ${name})`);
    _ = check db->execute(`
        INSERT INTO connection_member_connection (employee_id, provider, member_urn, provider_api, access_expires_at,
            connected_at, removed_at, member_name)
        VALUES (${emp}, 'linkedin', ${"urn:li:person:" + uniq()}, 'SHARE_ON_LINKEDIN', now() + interval '30 days', now(),
            CASE WHEN ${removed} THEN now() END, ${name + " (LinkedIn)"})`);
    if allows is boolean {
        _ = check connection:setMentionConsent(db, emp, allows, (), time:utcNow());
    }
}

@test:Config {groups: ["integration"], enable: itEnabled}
function testTaggingIsOptInWithAVersion() returns error? {
    postgresql:Client db = check api();
    string emp = "tag-" + uniq();
    connection:MentionConsent none = check connection:mentionConsentOf(db, emp);
    test:assertEquals([none.allowed, none.version], [false, 0], "no decision: not allowed");

    connection:MentionConsent turnedOn = check connection:setMentionConsent(db, emp, true, 0, time:utcNow());
    test:assertEquals([turnedOn.allowed, turnedOn.version], [true, 1]);
    connection:MentionConsent|error stale = connection:setMentionConsent(db, emp, false, 0, time:utcNow());
    test:assertTrue(stale is types:DomainError && stale.detail().code == types:ERR_VERSION_CONFLICT,
            "a first decision after another one");
    connection:MentionConsent off = check connection:setMentionConsent(db, emp, false, 1, time:utcNow());
    test:assertEquals([off.allowed, off.version], [false, 2]);
    connection:MentionConsent|error old = connection:setMentionConsent(db, emp, true, 1, time:utcNow());
    test:assertTrue(old is types:DomainError && old.detail().code == types:ERR_VERSION_CONFLICT, "a stale version");
    connection:MentionConsent last = check connection:setMentionConsent(db, emp, true, (), time:utcNow());
    test:assertEquals([last.allowed, last.version], [true, 3], "no version: the last decision wins");
}

@test:Config {groups: ["integration"], enable: itEnabled}
function testOnlyColleaguesWhoAllowItAreOffered() returns error? {
    postgresql:Client db = check api();
    string tag = uniq();
    string yes = "tagyes-" + tag;
    string no = "tagno-" + tag;
    string undecided = "tagnever-" + tag;
    string gone = "taggone-" + tag;
    string me = "tagme-" + tag;
    check linkedColleague(db, yes, "Zyx Allows " + tag, true);
    check linkedColleague(db, no, "Zyx Declines " + tag, false);
    check linkedColleague(db, undecided, "Zyx Undecided " + tag, ());
    check linkedColleague(db, gone, "Zyx Removed " + tag, true, removed = true);
    check linkedColleague(db, me, "Zyx Caller " + tag, true);

    connection:MentionableMember[] found = check connection:searchMentionable(db, "zyx", me, 50);
    string[] ids = from connection:MentionableMember m in found select m.employeeId;
    test:assertTrue(ids.indexOf(yes) !is (), "consented and linked");
    test:assertTrue(ids.indexOf(no) is (), "declined");
    test:assertTrue(ids.indexOf(undecided) is (), "never decided: opt-in");
    test:assertTrue(ids.indexOf(gone) is (), "link removed");
    test:assertTrue(ids.indexOf(me) is (), "never the caller");
    test:assertEquals((check connection:searchMentionable(db, "100%_", me)).length(), 0, "LIKE characters are literal");

    connection:MentionableMember[] resolved = check connection:mentionableByIds(db, [yes, no, undecided, gone]);
    test:assertEquals(from connection:MentionableMember m in resolved select m.employeeId, [yes]);
    test:assertEquals(connection:mentionName(resolved[0]), "Zyx Allows " + tag + " (LinkedIn)", "the LinkedIn name wins");

    // Withdrawing consent removes them at once.
    _ = check connection:setMentionConsent(db, yes, false, (), time:utcNow());
    test:assertEquals((check connection:mentionableByIds(db, [yes])).length(), 0);
}
