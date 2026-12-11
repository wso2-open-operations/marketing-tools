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

// Release switch for phases 2 to 4 (ADR-049), same as amplify-api's. While it is off the phase 2-4 jobs answer
// `SKIPPED` without touching the database or LinkedIn, so a scheduler job turned on by mistake (a setting such as
// `coin.wallets_enabled`) still does nothing, and the scheduler sees a success instead of logging failures.

import ballerina/http;
import ballerina/log;

# Phase 2-4 jobs run only when true. Staging sets it; production leaves it unset until go-live
# (`BAL_CONFIG_VAR_PHASE3ENABLED`).
configurable boolean phase3Enabled = false;

# Reason a phase 2-4 job reports while the switch is off.
const string PHASE3_DISABLED = "PHASE3_DISABLED";

# Body of a skipped phase 2-4 job.
type Phase3Skipped record {|
    # Always `SKIPPED`
    string status = "SKIPPED";
    # Always `PHASE3_DISABLED`
    string reason = PHASE3_DISABLED;
|};

# Whether a call is one of the phase 2-4 jobs: `POST /engagement/sync`, `/engagement/recheck`, `/reach/refresh`,
# `/coins/verify` and `/coins/convert`.
#
# + method - HTTP method
# + path - Request path segments
# + return - True for those five
isolated function isPhase3Job(string method, string[] path) returns boolean {
    if method != http:POST || path.length() != 2 {
        return false;
    }
    return (path[0] == "engagement" && (path[1] == "sync" || path[1] == "recheck"))
        || (path[0] == "reach" && path[1] == "refresh")
        || (path[0] == "coins" && (path[1] == "verify" || path[1] == "convert"));
}

# Answers 200 `SKIPPED` for a phase 2-4 job while the switch is off. Runs after the key check, so an unkeyed
# caller still gets 401.
isolated service class Phase3JobGate {
    *http:RequestInterceptor;

    private final boolean enabled;

    isolated function init(boolean enabled = phase3Enabled) {
        self.enabled = enabled;
    }

    isolated resource function 'default [string... path](http:RequestContext ctx, http:Request req)
            returns http:NextService|http:Ok|error? {
        if self.enabled || !isPhase3Job(req.method, path) {
            return ctx.next();
        }
        log:printInfo("Phase 2-4 job skipped: the release switch is off", route = req.method + " /" +
                string:'join("/", ...path));
        return <http:Ok>{body: <Phase3Skipped>{}};
    }
}
