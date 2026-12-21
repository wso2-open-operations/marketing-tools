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

// Release switch for phases 2 to 4 (ADR-049). The code for every phase ships in one image; this decides
// whether the phase 2-4 routes answer. Off unless configured, so a deployment nobody touched stays phase 1.

import ballerina/http;

# Phase 2-4 routes and settings answer only when true. Staging sets it; production leaves it unset until
# go-live (`BAL_CONFIG_VAR_PHASE3ENABLED`).
configurable boolean phase3Enabled = false;

# The "How did you hear about Amplify?" question and the Influence board (#2576) answer when this is true, even
# with `phase3Enabled` off, so they can go live before the rest of phases 2-4 (`BAL_CONFIG_VAR_REFERRALENABLED`).
# `phase3Enabled` turns them on as well.
configurable boolean referralEnabled = false;

# Route prefixes (path segments, `*` matches one segment) that belong to phases 2-4. A path matches when it
# starts with every segment of one prefix.
final readonly & string[][] PHASE3_ROUTES = [
    ["admin", "linkedin-page"], // page connection (phase 4)
    ["me", "connections", "reach"], // reach consent (phase 4)
    ["me", "native-intents"], // native repost states (phase 4)
    ["campaigns", "*", "native-intent"], // native repost click (phase 4)
    ["me", "coins"], // Coins wallet (phase 2)
    ["po", "people"], // PO people search (phase 3)
    ["po", "points", "action-required"], // action required list (phase 4)
    ["po", "points", "*", "remove"], // remove invalid activity (phase 4)
    ["po", "points", "*", "settlement"], // clear "action required" (phase 3)
    ["po", "settings"], // PO business settings (phase 3)
    ["own-posts"], // write your own post (phase 3, ADR-051)
    ["dashboards", "own-posts"], // Own posts board and CSV (phase 3)
    ["me", "own-posts"], // your own posts (phase 3, ADR-051)
    ["me", "mention-consent"], // tagging consent (ADR-052)
    ["mentions"], // who can be tagged (ADR-052)
    ["point-values"] // point values for employees (phase 3)
];

# Route prefixes of the referral question and the Influence board (#2576). They answer when either switch is on.
final readonly & string[][] REFERRAL_ROUTES = [
    ["me", "referral"], // how you heard about Amplify
    ["referral"], // the Who was it? picker
    ["dashboards", "influence"] // Influence board
];

# Setting keys (exact, or a prefix ending in `.`) that belong to phases 2-4. `PUT /admin/settings` refuses
# a change to any of them while the switch is off (`isSwitchedOffSetting`).
final readonly & string[] PHASE3_SETTINGS = [
    "coin.", "engagement.", "reach.", "housekeeping.",
    "own_post.", "dashboards.min_group_size",
    "sharing.native_repost_default", "sharing.max_posts_per_day", "sharing.max_posts_per_hour",
    "sharing.spread_minutes", "sharing.publish_gap_minutes"
];

# Whether a request path is a phase 2-4 route.
#
# + path - Request path segments
# + return - True when it starts with one of `PHASE3_ROUTES`
isolated function isPhase3Route(string[] path) returns boolean => startsWithAny(path, PHASE3_ROUTES);

# Whether a request path is a referral route (#2576).
#
# + path - Request path segments
# + return - True when it starts with one of `REFERRAL_ROUTES`
isolated function isReferralRoute(string[] path) returns boolean => startsWithAny(path, REFERRAL_ROUTES);

# Whether a path starts with every segment of one of the prefixes (`*` matches one segment).
#
# + path - Request path segments
# + prefixes - Route prefixes
# + return - True on the first prefix that matches
isolated function startsWithAny(string[] path, readonly & string[][] prefixes) returns boolean {
    foreach string[] prefix in prefixes {
        if path.length() < prefix.length() {
            continue;
        }
        boolean matches = true;
        foreach int i in 0 ..< prefix.length() {
            if prefix[i] != "*" && prefix[i] != path[i] {
                matches = false;
                break;
            }
        }
        if matches {
            return true;
        }
    }
    return false;
}

# Whether a setting key belongs to phases 2-4.
#
# + key - Setting key
# + return - True for a key in, or under a prefix of, `PHASE3_SETTINGS`
isolated function isPhase3Setting(string key) returns boolean {
    foreach string entry in PHASE3_SETTINGS {
        if entry.endsWith(".") ? key.startsWith(entry) : key == entry {
            return true;
        }
    }
    return false;
}

# Answers 404 for a phase 2-4 route while `phase3Enabled` is off, and for a referral route while both
# `phase3Enabled` and `referralEnabled` are off, before authentication, so the route looks like one that does not
# exist. Every other request passes.
isolated service class Phase3RouteGate {
    *http:RequestInterceptor;

    private final boolean enabled;
    private final boolean referralOn;

    isolated function init(boolean enabled = phase3Enabled, boolean referral = referralEnabled) {
        self.enabled = enabled;
        self.referralOn = enabled || referral;
    }

    isolated resource function 'default [string... path](http:RequestContext ctx, http:Request req)
            returns http:NextService|http:NotFound|error? {
        boolean blocked = isReferralRoute(path) ? !self.referralOn : !self.enabled && isPhase3Route(path);
        if !blocked {
            return ctx.next();
        }
        return notFound("No such resource", correlationIdOf(req));
    }
}

# Whether a change to a setting is refused because its phase is off. `checkSettingChange` answers it as an
# unknown key (`UNKNOWN_SETTING`), so a mistaken change can't turn Coins, the engagement sync or reach on.
#
# + key - Setting key
# + enabled - `phase3Enabled` (injectable for tests)
# + return - True when the key is a phase 2-4 setting and the switch is off
isolated function isSwitchedOffSetting(string key, boolean enabled = phase3Enabled) returns boolean =>
    !enabled && isPhase3Setting(key);
