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
// be an Amplify user, the picker never offers the caller, and the Influence board counts newcomers' answers and
// influencers (people first seen on or after the cutoff, 2026-12-17).

import amplify_common.types;
import amplify_domain.identity;

import ballerina/test;
import ballerina/time;
import ballerinax/postgresql;

function amplifyUser(postgresql:Client db, string emp, string name) returns error? {
    _ = check db->execute(`INSERT INTO identity_employee (employee_id, email, display_name)
                           VALUES (${emp}, ${emp + "@example.com"}, ${name})`);
}

// Someone who used Amplify long before the cutoff (a phase 1 user).
function oldAmplifyUser(postgresql:Client db, string emp, string name) returns error? {
    _ = check db->execute(`INSERT INTO identity_employee (employee_id, email, display_name, first_seen_at, last_seen_at)
                           VALUES (${emp}, ${emp + "@example.com"}, ${name}, now() - interval '400 days', now())`);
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
    time:Utc? seen = check identity:firstSeenOf(db, me);
    test:assertTrue(seen is time:Utc && time:utcDiffSeconds(time:utcNow(), seen) < 300d, "first seen when the row was made");
    test:assertEquals(check identity:firstSeenOf(db, "nobody-" + tag), (), "never seen");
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
    // The newcomer cutoff: an hour ago, so the people made above are newcomers.
    time:Utc newFrom = time:utcAddSeconds(time:utcNow(), -3600);
    _ = check identity:saveReferralAnswer(db, a, identity:CHANNEL_COLLEAGUE, star, (), time:utcNow());
    _ = check identity:saveReferralAnswer(db, b, identity:CHANNEL_COLLEAGUE, star, (), time:utcNow());
    _ = check identity:saveReferralAnswer(db, star, identity:CHANNEL_SKIPPED, (), (), time:utcNow());
    identity:InfluenceReport report = check identity:influenceReport(db, since, newFrom, 100);
    identity:Influencer[] mine = report.influencers.filter(i => i.employeeId == star);
    test:assertEquals(mine.length(), 1);
    test:assertEquals(mine[0].namedBy, 2);
    test:assertEquals(mine[0].displayName, "Qwz Star " + tag);
    test:assertTrue(report.skipped >= 1, "skips counted apart");
    test:assertEquals(report.channels.length(), identity:REFERRAL_CHANNELS.length(), "every channel listed");

    // The board's cap and the export's none.
    identity:InfluenceReport one = check identity:influenceReport(db, since, newFrom, 1);
    test:assertEquals(one.influencers.length(), 1, "the limit caps the list");
    identity:InfluenceReport all = check identity:influenceReport(db, since, newFrom, ());
    test:assertTrue(all.influencers.length() >= report.influencers.length(), "no limit lists every influencer");
    test:assertEquals(all.influencers.filter(i => i.employeeId == star).length(), 1);
}

@test:Config {groups: ["integration"], enable: itEnabled}
function testInfluenceCountsNewcomersOnly() returns error? {
    postgresql:Client db = check api();
    string tag = uniq();
    string star = "refnstar-" + tag;
    string fresh = "refnfresh-" + tag;
    string old = "refnold-" + tag;
    check amplifyUser(db, star, "Nwx Star " + tag);
    check amplifyUser(db, fresh, "Nwx Fresh " + tag);
    check oldAmplifyUser(db, old, "Nwx Old " + tag);
    time:Utc since = time:utcAddSeconds(time:utcNow(), -60);
    time:Utc newFrom = time:utcAddSeconds(time:utcNow(), -3600);

    identity:InfluenceReport before = check identity:influenceReport(db, since, newFrom, ());
    _ = check identity:saveReferralAnswer(db, fresh, identity:CHANNEL_COLLEAGUE, star, (), time:utcNow());
    // A phase 1 user who answers anyway (an old tab): stored, never counted.
    _ = check identity:saveReferralAnswer(db, old, identity:CHANNEL_COLLEAGUE, star, (), time:utcNow());
    identity:InfluenceReport after = check identity:influenceReport(db, since, newFrom, ());

    identity:Influencer[] mine = after.influencers.filter(i => i.employeeId == star);
    test:assertEquals(mine.length(), 1);
    test:assertEquals(mine[0].namedBy, 1, "only the newcomer's answer names them");
    test:assertEquals(after.answered - before.answered, 1, "the old user's answer isn't counted");
    test:assertTrue(after.newUsers >= 2, "newcomers first seen in the period are new users");

    // With the cutoff after everyone above, nobody here is a newcomer.
    identity:InfluenceReport later = check identity:influenceReport(db, since, time:utcAddSeconds(time:utcNow(), 60), ());
    test:assertEquals(later.influencers.filter(i => i.employeeId == star).length(), 0, "no newcomer named them");
    test:assertEquals(later.newUsers, 0, "nobody is first seen after the cutoff yet");
}

@test:Config {groups: ["integration"], enable: itEnabled}
function testInfluenceDatesFirstAndLastNamed() returns error? {
    postgresql:Client db = check api();
    string tag = uniq();
    string star = "refdstar-" + tag;
    string early = "refdearly-" + tag;
    string late = "refdlate-" + tag;
    string single = "refdsingle-" + tag;
    string solo = "refdsolo-" + tag;
    string old = "refdold-" + tag;
    check amplifyUser(db, star, "Dtq Star " + tag);
    check amplifyUser(db, early, "Dtq Early " + tag);
    check amplifyUser(db, late, "Dtq Late " + tag);
    check amplifyUser(db, single, "Dtq Single " + tag);
    check amplifyUser(db, solo, "Dtq Solo " + tag);
    check oldAmplifyUser(db, old, "Dtq Old " + tag);
    time:Utc now = time:utcNow();
    time:Utc since = time:utcAddSeconds(now, -5d * 86400d);
    time:Utc newFrom = time:utcAddSeconds(now, -3600);
    time:Utc twoDaysAgo = time:utcAddSeconds(now, -2d * 86400d);
    time:Utc threeDaysAgo = time:utcAddSeconds(now, -3d * 86400d);

    // Named on two days by newcomers; a phase 1 user's earlier answer must not move the first date.
    _ = check identity:saveReferralAnswer(db, early, identity:CHANNEL_COLLEAGUE, star, (), twoDaysAgo);
    _ = check identity:saveReferralAnswer(db, late, identity:CHANNEL_COLLEAGUE, star, (), now);
    _ = check identity:saveReferralAnswer(db, old, identity:CHANNEL_COLLEAGUE, star, (), threeDaysAgo);
    // Named once: first and last are the same day.
    _ = check identity:saveReferralAnswer(db, single, identity:CHANNEL_COLLEAGUE, solo, (), now);

    identity:InfluenceReport report = check identity:influenceReport(db, since, newFrom, ());
    identity:Influencer[] starRow = report.influencers.filter(i => i.employeeId == star);
    test:assertEquals(starRow.length(), 1);
    test:assertEquals(starRow[0].namedBy, 2, "only the newcomers' answers");
    test:assertEquals(starRow[0].firstNamedOn, time:utcToString(twoDaysAgo).substring(0, 10),
            "first: the earlier newcomer answer, not the phase 1 user's");
    test:assertEquals(starRow[0].lastNamedOn, time:utcToString(now).substring(0, 10), "last: the latest answer");
    identity:Influencer[] soloRow = report.influencers.filter(i => i.employeeId == solo);
    test:assertEquals(soloRow.length(), 1);
    test:assertEquals([soloRow[0].firstNamedOn, soloRow[0].lastNamedOn],
            [time:utcToString(now).substring(0, 10), time:utcToString(now).substring(0, 10)], "named on one day");
}
