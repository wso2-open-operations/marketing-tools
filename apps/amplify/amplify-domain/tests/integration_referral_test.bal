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

// How people heard about Amplify against PostgreSQL (V038, #2576): the first answer stands, a named colleague must
// be an Amplify user, the picker never offers the caller, and the Influence board counts answers and influencers.

import amplify_common.types;
import amplify_domain.identity;

import ballerina/test;
import ballerina/time;
import ballerinax/postgresql;

function amplifyUser(postgresql:Client db, string emp, string name) returns error? {
    _ = check db->execute(`INSERT INTO identity_employee (employee_id, email, display_name)
                           VALUES (${emp}, ${emp + "@example.com"}, ${name})`);
}

@test:Config {groups: ["integration"], enable: itEnabled}
function testReferralFirstAnswerStands() returns error? {
    postgresql:Client db = check api();
    string tag = uniq();
    string me = "refme-" + tag;
    string jordan = "refjordan-" + tag;
    check amplifyUser(db, me, "Ref Me " + tag);
    check amplifyUser(db, jordan, "Ref Jordan " + tag);

    test:assertEquals(check identity:referralAnswerOf(db, me), (), "not asked yet");
    identity:ReferralAnswer|error unknown = identity:saveReferralAnswer(db, me, identity:CHANNEL_COLLEAGUE,
            "nobody-" + tag, (), time:utcNow());
    test:assertTrue(unknown is types:DomainError && unknown.detail().code == identity:ERR_REFERRER_UNKNOWN,
            "the colleague must be an Amplify user");

    identity:ReferralAnswer first = check identity:saveReferralAnswer(db, me, identity:CHANNEL_COLLEAGUE, jordan,
            (), time:utcNow());
    test:assertEquals([first.channel, first.referrerId], [identity:CHANNEL_COLLEAGUE, jordan]);
    identity:ReferralAnswer again = check identity:saveReferralAnswer(db, me, identity:CHANNEL_SKIPPED, (), (),
            time:utcNow());
    test:assertEquals([again.channel, again.referrerId], [identity:CHANNEL_COLLEAGUE, jordan], "the first answer stands");
    int audits = check db->queryRow(`SELECT count(*)::int FROM audit_log
                                     WHERE action = ${identity:REFERRAL_ANSWERED} AND entity_id = ${me}`);
    test:assertEquals(audits, 1, "one audit row, for the answer that was saved");
}

@test:Config {groups: ["integration"], enable: itEnabled}
function testColleaguePickerAndInfluenceReport() returns error? {
    postgresql:Client db = check api();
    string tag = uniq();
    string star = "refstar-" + tag;
    string a = "refa-" + tag;
    string b = "refb-" + tag;
    check amplifyUser(db, star, "Qwz Star " + tag);
    check amplifyUser(db, a, "Qwz Alpha " + tag);
    check amplifyUser(db, b, "Qwz Beta " + tag);

    identity:Colleague[] found = check identity:searchColleagues(db, "qwz", star);
    string[] ids = from identity:Colleague c in found select c.employeeId;
    test:assertTrue(ids.indexOf(a) is int && ids.indexOf(b) is int, "colleagues found by name");
    test:assertTrue(ids.indexOf(star) is (), "never the caller");
    test:assertEquals(check identity:searchColleagues(db, "q", star), [], "one character is too short");

    time:Utc since = time:utcAddSeconds(time:utcNow(), -60);
    _ = check identity:saveReferralAnswer(db, a, identity:CHANNEL_COLLEAGUE, star, (), time:utcNow());
    _ = check identity:saveReferralAnswer(db, b, identity:CHANNEL_COLLEAGUE, star, (), time:utcNow());
    _ = check identity:saveReferralAnswer(db, star, identity:CHANNEL_SKIPPED, (), (), time:utcNow());
    identity:InfluenceReport report = check identity:influenceReport(db, since, 100);
    identity:Influencer[] mine = report.influencers.filter(i => i.employeeId == star);
    test:assertEquals(mine.length(), 1);
    test:assertEquals(mine[0].namedBy, 2);
    test:assertEquals(mine[0].displayName, "Qwz Star " + tag);
    test:assertTrue(report.skipped >= 1, "skips counted apart");
    test:assertEquals(report.channels.length(), identity:REFERRAL_CHANNELS.length(), "every channel listed");

    // The board's cap and the export's none.
    identity:InfluenceReport one = check identity:influenceReport(db, since, 1);
    test:assertEquals(one.influencers.length(), 1, "the limit caps the list");
    identity:InfluenceReport all = check identity:influenceReport(db, since, ());
    test:assertTrue(all.influencers.length() >= report.influencers.length(), "no limit lists every influencer");
    test:assertEquals(all.influencers.filter(i => i.employeeId == star).length(), 1);
}
