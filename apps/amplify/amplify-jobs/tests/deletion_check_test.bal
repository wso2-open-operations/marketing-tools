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

// `POST /engagement/recheck` wiring on fakes (ADR-053): the switch, the Coins window, the budget and what a check
// marks. The rules themselves are covered in amplify_domain.scoring (verification_test.bal).

import amplify_common.types;
import amplify_domain.connection;
import amplify_domain.scoring;

import ballerina/test;
import ballerina/time;

// Three days after VERIFY_T0 (2026-12-01 01:00 UTC, a monthly conversion day's Coins window).
final time:Utc RECHECK_T0 = time:utcAddSeconds(VERIFY_T0, 3 * 86400);

@test:Config
function testDeletionCheckReversesAndNeverFlags() returns error? {
    [connection:LinkedInConnection, connection:StoredToken] [m, mt] = check memberOf("emp-v", RECHECK_T0);
    FakeVerifyLedger ledger = new ([row("AMP-post", "e-post"), row("AMP-gone", "e-gone"),
        row("AMP-none", "e-none", "emp-none")]);
    FakeVerifyStore st = new ({}, ledger, [
        verifyEngagementOf("e-post", types:REPOST, "urn:li:share:8001"),
        verifyEngagementOf("e-gone", types:REPOST_COMMENTARY, "urn:li:share:gone1"),
        verifyEngagementOf("e-none", types:REPOST, "urn:li:share:8003", "emp-none")
    ], [m], (), [mt]);
    scoring:DeletionCheckReport r = <scoring:DeletionCheckReport>check runDeletionCheck(st, {}, new FakeMemberPosts(),
            (), syncCipher, "cid-r", RECHECK_T0);
    test:assertEquals([r.status, r.checked, r.verified, r.removed], [scoring:VERIFY_DONE, 3, 1, 1]);
    test:assertEquals(r.skippedByReason, {"NO_TOKEN": 1});
    test:assertEquals(ledger.marked(), {"AMP-post": "VERIFIED", "AMP-gone": "REVERSED"},
            "a row that can't be checked is not made action required");
}

@test:Config
function testDeletionCheckSwitchWindowAndConfiguration() returns error? {
    FakeVerifyLedger ledger = new ([row("AMP-1", "e-1")]);
    FakeVerifyStore st = new ({}, ledger, [], [], (), []);
    test:assertEquals(check runDeletionCheck(st, {enabled: false}, new FakeMemberPosts(), (), syncCipher, (),
            RECHECK_T0), <VerifySkipped>{reason: RECHECK_OFF});
    test:assertEquals(check runDeletionCheck(st, {walletsEnabled: true}, new FakeMemberPosts(), (), syncCipher, (),
            VERIFY_T0), <VerifySkipped>{reason: COINS_WINDOW});
    test:assertEquals(check runDeletionCheck(st, {}, (), (), syncCipher, (), RECHECK_T0),
            <VerifySkipped>{reason: "NOT_CONFIGURED"});
    test:assertEquals(ledger.marked(), {});
}

@test:Config
function testDeletionCheckStopsAtItsOwnBudget() returns error? {
    [connection:LinkedInConnection, connection:StoredToken] [m, mt] = check memberOf("emp-v", RECHECK_T0);
    FakeVerifyLedger ledger = new ([row("AMP-1", "e-1"), row("AMP-2", "e-2")]);
    FakeVerifyStore st = new ({}, ledger, [
        verifyEngagementOf("e-1", types:REPOST, "urn:li:share:1"),
        verifyEngagementOf("e-2", types:REPOST, "urn:li:share:2")
    ], [m], (), [mt]);
    FakeMemberPosts member = new;
    scoring:DeletionCheckReport r = <scoring:DeletionCheckReport>check runDeletionCheck(st, {dailyBudget: 1}, member,
            (), syncCipher, (), RECHECK_T0);
    test:assertEquals([r.status, r.stopReason, r.checked], [scoring:VERIFY_STOPPED, scoring:VERIFY_STOP_BUDGET, 1]);
    test:assertEquals(member.log().length(), 1, "the check's own budget, below the verification's 1000");
}

@test:Config
function testCoinsWindowAndRecheckSettings() {
    time:Utc monthly = VERIFY_T0; // 1 Dec 01:00
    test:assertTrue(inCoinsWindow("MONTHLY", monthly));
    test:assertTrue(inCoinsWindow("MONTHLY", time:utcAddSeconds(monthly, -600)), "00:50");
    test:assertFalse(inCoinsWindow("MONTHLY", time:utcAddSeconds(monthly, -660)), "00:49");
    test:assertFalse(inCoinsWindow("MONTHLY", time:utcAddSeconds(monthly, 7200)), "03:00");
    test:assertFalse(inCoinsWindow("MONTHLY", RECHECK_T0), "the 4th");
    test:assertTrue(inCoinsWindow("DAILY", RECHECK_T0), "every day");
    test:assertFalse(inCoinsWindow("WEEKLY", RECHECK_T0), "2026-12-04 is a Friday");
    test:assertTrue(inCoinsWindow("WEEKLY", time:utcAddSeconds(VERIFY_T0, 6 * 86400)), "2026-12-07 is a Monday");

    RecheckSettings s = toRecheckSettings([
        setting("engagement.recheck_enabled", false), setting("engagement.recheck_interval_minutes", 1),
        setting("engagement.recheck_window_days", 3), setting("engagement.recheck_max_per_run", 10),
        setting("engagement.recheck_daily_call_budget", 50), setting("coin.wallets_enabled", true),
        setting("coin.schedule", "WEEKLY"), setting("engagement.daily_call_budget", 100),
        setting("coin.verify_member_daily_call_budget", 500)
    ]);
    test:assertEquals(s, {enabled: false, intervalMinutes: 1, windowDays: 3, maxPerRun: 10, dailyBudget: 50,
        walletsEnabled: true, coinSchedule: "WEEKLY", pageBudget: 100, memberBudget: 500});
    test:assertEquals(toRecheckSettings([setting("engagement.recheck_interval_minutes", 0),
        setting("engagement.recheck_daily_call_budget", "x")]), <RecheckSettings>{});
    test:assertTrue(schedulerMayCall("POST", ["engagement", "recheck"]));
    test:assertTrue(isPhase3Job("POST", ["engagement", "recheck"]));
}
