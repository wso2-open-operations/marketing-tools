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

import ballerina/http;
import ballerina/test;

// The test service runs with the switch on (tests/Config.toml), so the phase 2-4 endpoints can be tested. Copies of
// the gate in front of a catch-all show both states: off answers 404 before authentication, on passes through.
listener http:Listener gateOnListener = new (19597);

service http:InterceptableService /gateoff on gateOnListener {
    public function createInterceptors() returns Phase3RouteGate => new (false);

    resource function 'default [string... path]() returns string => "passed";
}

final http:Client gateOffClient = check new ("http://localhost:19597/gateoff");

service http:InterceptableService /gateon on gateOnListener {
    public function createInterceptors() returns Phase3RouteGate => new (true);

    resource function 'default [string... path]() returns string => "passed";
}

final http:Client gateOnClient = check new ("http://localhost:19597/gateon");

service http:InterceptableService /referralonly on gateOnListener {
    public function createInterceptors() returns Phase3RouteGate => new (false, true);

    resource function 'default [string... path]() returns string => "passed";
}

final http:Client referralOnlyClient = check new ("http://localhost:19597/referralonly");

// Every referral route family (#2576).
final readonly & [string, string][] REFERRAL_SAMPLES = [
    ["GET", "/me/referral"],
    ["PUT", "/me/referral"],
    ["GET", "/referral/colleagues?q=ann"],
    ["GET", "/dashboards/influence?days=30"],
    ["GET", "/dashboards/influence/export?days=30"]
];

// One sample of every gated route family.
final readonly & [string, string][] PHASE3_SAMPLES = [
    ["GET", "/dashboards/own-posts"],
    ["GET", "/dashboards/own-posts/export"],
    ["GET", "/admin/linkedin-page"],
    ["POST", "/admin/linkedin-page/connect/start"],
    ["GET", "/me/connections/reach"],
    ["DELETE", "/me/connections/reach"],
    ["GET", "/me/native-intents"],
    ["POST", "/campaigns/0190d1e4-0000-7000-8000-000000000001/native-intent"],
    ["POST", "/me/coins/wallet"],
    ["GET", "/po/people?q=ann"],
    ["GET", "/po/points/action-required"],
    ["POST", "/po/points/ref-1/remove"],
    ["POST", "/po/points/ref-1/settlement"],
    ["GET", "/po/settings"],
    ["PUT", "/po/settings"],
    ["GET", "/point-values"]
];

@test:Config
function testPhase3RoutesAreNotFoundWhileTheSwitchIsOff() returns error? {
    foreach [string, string] [method, path] in PHASE3_SAMPLES {
        // No token: the gate answers before authentication, so the route looks absent rather than protected.
        http:Response res = check gateOffClient->execute(method, path, method == "GET" || method == "DELETE" ? () : {});
        test:assertEquals(res.statusCode, 404, string `${method} ${path}`);
        test:assertEquals(check codeIn(res), "NOT_FOUND", string `${method} ${path}`);
    }
}

@test:Config
function testPhase1RoutesAreNotGated() returns error? {
    // Phase 1 neighbours of the gated prefixes still reach authentication (401 without a token).
    foreach [string, string] [method, path] in [["GET", "/me"], ["GET", "/me/points"], ["GET", "/me/shares"],
            ["POST", "/po/points/ref-1/reverse"], ["POST", "/po/points/adjustments"], ["GET", "/po/point-rules"],
            ["GET", "/admin/settings"], ["POST", "/campaigns/x/shares"]] {
        http:Response res = check testClient->execute(method, path, method == "GET" ? () : {});
        test:assertEquals(res.statusCode, 401, string `${method} ${path}`);
    }
    string admin = check mint({groups: [ADMIN_GROUP]});
    http:Response me = check send("GET", "/admin/settings", (), admin);
    test:assertEquals(me.statusCode, 200);
}

@test:Config
function testReferralRoutesFollowTheirOwnSwitch() returns error? {
    foreach [string, string] [method, path] in REFERRAL_SAMPLES {
        json? body = method == "GET" ? () : {};
        // Both switches off: absent.
        http:Response bothOff = check gateOffClient->execute(method, path, body);
        test:assertEquals(bothOff.statusCode, 404, string `${method} ${path} with both off`);
        // Referral on, phase 3 off: the referral routes answer.
        http:Response referralOn = check referralOnlyClient->execute(method, path, body);
        test:assertEquals(referralOn.statusCode, 200, string `${method} ${path} with referral on`);
    }
    // Referral on does not open phases 2-4.
    foreach [string, string] [method, path] in PHASE3_SAMPLES {
        http:Response res = check referralOnlyClient->execute(method, path,
                method == "GET" || method == "DELETE" ? () : {});
        test:assertEquals(res.statusCode, 404, string `${method} ${path} with referral on`);
    }
}

@test:Config
function testPhase3RoutesPassWhenTheSwitchIsOn() returns error? {
    foreach [string, string] [method, path] in [...PHASE3_SAMPLES, ...REFERRAL_SAMPLES] {
        http:Response res = check gateOnClient->execute(method, path, method == "GET" || method == "DELETE" ? () : {});
        test:assertEquals(res.statusCode, 200, string `${method} ${path}`);
    }
}

@test:Config
function testPhase3SettingsAreRefusedWhileTheSwitchIsOff() {
    foreach string key in ["coin.wallets_enabled", "engagement.sync_enabled", "reach.enabled",
            "sharing.native_repost_default", "sharing.max_posts_per_hour", "own_post.weekly_limit", "own_post.required_text"] {
        test:assertTrue(isSwitchedOffSetting(key, false), key + " is refused while the switch is off");
        test:assertFalse(isSwitchedOffSetting(key, true), key + " is not refused for the switch once it is on");
    }
}

@test:Config
function testPhase3RouteAndSettingMatching() {
    test:assertTrue(isPhase3Route(["po", "points", "abc", "remove"]));
    test:assertFalse(isPhase3Route(["po", "points", "abc", "reverse"]));
    test:assertFalse(isPhase3Route(["po", "points"]));
    test:assertTrue(isPhase3Route(["campaigns", "id", "native-intent"]));
    test:assertFalse(isPhase3Route(["campaigns", "id", "shares"]));
    test:assertFalse(isPhase3Route(["me", "connections"]));
    test:assertTrue(isReferralRoute(["me", "referral"]));
    test:assertTrue(isReferralRoute(["referral", "colleagues"]));
    test:assertTrue(isReferralRoute(["dashboards", "influence"]));
    test:assertFalse(isReferralRoute(["dashboards", "participation"]));
    test:assertFalse(isPhase3Route(["me", "referral"]));
    test:assertTrue(isPhase3Setting("coin.block_points"));
    test:assertTrue(isPhase3Setting("sharing.spread_minutes"));
    test:assertFalse(isPhase3Setting("sharing.enabled"));
    test:assertFalse(isPhase3Setting("leaderboard.top_n"));
    test:assertTrue(isSwitchedOffSetting("reach.enabled", false));
    test:assertFalse(isSwitchedOffSetting("reach.enabled", true));
    test:assertFalse(isSwitchedOffSetting("leaderboard.top_n", false));
}
