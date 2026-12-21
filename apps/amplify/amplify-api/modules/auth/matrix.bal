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

// The activity matrix in code. Mirrors architecture/solution/Phase 1/activity-matrix.md row for row:
// change both together. The interceptor enforces grant × method × route (403); everything in `useCase`
// (state, ownership, kill switches) is checked by the use case behind the resource, never here.

# One row of the matrix.
public type Rule record {|
    # HTTP method, upper case
    string method;
    # Route template; `{name}` matches one path segment
    string path;
    # Grant the caller needs (anyone else gets 403)
    Access requires;
    # Capability this row grants, reported by `GET /me`
    string capability;
    # State and ownership conditions the use case checks (not the interceptor)
    string useCase = "";
    # False while the route has no resource yet: the row keeps the grant in place for when it lands,
    # but `GET /me` does not advertise a capability the UI could not use (it would 404).
    boolean built = true;
|};

// The matrix is three literals joined: one literal of every row trips a Ballerina 2201.13 code-generation bug
// (java.lang.VerifyError in the split module initialiser) once it passes about 65 rows.
final Rule[] & readonly MATRIX_PART_1 = [
    // Identity
    {method: "GET", path: "/me", requires: EMPLOYEE, capability: "me.read", useCase: "Own row only; upserts identity_employee"},
    // S1 Campaign
    {method: "GET", path: "/campaigns", requires: EMPLOYEE, capability: "campaigns.read", useCase: "OPEN only (default window 14d); CAN_CAMPAIGN any status"},
    {method: "GET", path: "/campaigns/{id}", requires: EMPLOYEE, capability: "campaigns.read", useCase: "OPEN campaigns only, else 404; CAN_CAMPAIGN any status"},
    {method: "GET", path: "/tags", requires: EMPLOYEE, capability: "catalog.read"},
    {method: "GET", path: "/categories", requires: EMPLOYEE, capability: "catalog.read"},
    {method: "POST", path: "/campaigns", requires: CAN_CAMPAIGN, capability: "campaigns.manage", useCase: "?shareNow=true also triggers amplify-jobs /runs; closes_at default (C7)"},
    {method: "PATCH", path: "/campaigns/{id}", requires: CAN_CAMPAIGN, capability: "campaigns.manage", useCase: "Not on an archived campaign; optimistic lock"},
    {method: "DELETE", path: "/campaigns/{id}", requires: CAN_CAMPAIGN, capability: "campaigns.manage", useCase: "Soft archive only"},
    // S2 Connection
    {method: "POST", path: "/connections/linkedin/start", requires: EMPLOYEE, capability: "linkedin.connect", useCase: "Own; issues state"},
    {method: "POST", path: "/connections/linkedin/complete", requires: EMPLOYEE, capability: "linkedin.connect", useCase: "Own; state matches, unused, unexpired, same employee"},
    {method: "POST", path: "/connections/linkedin/decline", requires: EMPLOYEE, capability: "linkedin.connect", useCase: "Own; records the decline and an optional LinkedIn profile URL"},
    {method: "DELETE", path: "/connections/linkedin", requires: EMPLOYEE, capability: "linkedin.connect", useCase: "Own; revokes the token at LinkedIn, then deletes it"},
    // C1 Sharing
    {method: "POST", path: "/campaigns/{id}/shares", requires: EMPLOYEE, capability: "shares.create", useCase: "Own; campaign OPEN; connection ACTIVE/EXPIRING; one per campaign (retry reuses row, ADR-015); sharing.enabled"},
    {method: "GET", path: "/me/shares", requires: EMPLOYEE, capability: "shares.read_own"},
    {method: "POST", path: "/campaigns/{id}/native-intent", requires: EMPLOYEE, capability: "shares.native", useCase: "Own; campaign OPEN, else 404; a later click restarts the 24 h look unless detected"},
    {method: "GET", path: "/me/native-intents", requires: EMPLOYEE, capability: "shares.native", useCase: "Own; nativeStatus LOOKING (under 24 h) / DETECTED / NOT_FOUND"},
    // S3 External Sharing
    {method: "POST", path: "/own-posts", requires: EMPLOYEE, capability: "own_posts.write", useCase: "Own; posted as the caller; own_post.* rules, weekly limit (ADR-051)"},
    {method: "POST", path: "/own-posts/photos", requires: EMPLOYEE, capability: "own_posts.write", useCase: "Own; the photo goes to LinkedIn as the caller, only its image id comes back (ADR-051)"},
    {method: "GET", path: "/me/own-posts", requires: EMPLOYEE, capability: "own_posts.read_own"},
    {method: "GET", path: "/me/mention-consent", requires: EMPLOYEE, capability: "mentions.consent_own", useCase: "Own; whether colleagues may tag the caller (opt-in, ADR-052)"},
    {method: "PUT", path: "/me/mention-consent", requires: EMPLOYEE, capability: "mentions.consent_own", useCase: "Own; audited (ADR-052)"},
    {method: "GET", path: "/mentions", requires: EMPLOYEE, capability: "mentions.read", useCase: "Colleagues who allow tagging and are linked, never the caller, plus the company page; names and teams only, never a LinkedIn id or email (ADR-052)"},
    {method: "GET", path: "/me/referral", requires: EMPLOYEE, capability: "referral.own", useCase: "Own; how the caller heard about Amplify (#2576)"},
    {method: "PUT", path: "/me/referral", requires: EMPLOYEE, capability: "referral.own", useCase: "Own; audited, the first answer stands (#2576)"},
    {method: "GET", path: "/referral/colleagues", requires: EMPLOYEE, capability: "referral.colleagues", useCase: "Who was it? picker: Amplify users by name, never the caller; names and teams only, never an email (#2576)"},
    {method: "GET", path: "/me/external-shares", requires: EMPLOYEE, capability: "external_shares.read_own"},
    {method: "GET", path: "/po/external-shares", requires: CAN_REVIEW_SHARES, capability: "external_shares.review"},
    {method: "POST", path: "/po/external-shares/{id}/approve", requires: CAN_REVIEW_SHARES, capability: "external_shares.review", useCase: "Only while PENDING; not own claim"},
    {method: "POST", path: "/po/external-shares/{id}/reject", requires: CAN_REVIEW_SHARES, capability: "external_shares.review", useCase: "Only while PENDING; reason required; not own claim"},
    {method: "POST", path: "/po/external-shares/{id}/amplified", requires: CAN_REVIEW_SHARES, capability: "external_shares.review", useCase: "Only on APPROVED (C4); once"},
    // C2 Scoring
    {method: "GET", path: "/po/point-rules", requires: CAN_POINT_RULES, capability: "point_rules.manage"},
    {method: "POST", path: "/po/point-rules", requires: CAN_POINT_RULES, capability: "point_rules.manage", useCase: "New version; past awards keep their value"},
    {method: "POST", path: "/po/points/adjustments", requires: CAN_ADJUST_POINTS, capability: "points.adjust", useCase: "Reason required; recognition in the same transaction (B12)"},
    {method: "POST", path: "/po/points/{reference}/reverse", requires: CAN_ADJUST_POINTS, capability: "points.adjust", useCase: "Reason required; not already reversed"},
    {method: "POST", path: "/po/points/{reference}/settlement", requires: CAN_ADJUST_POINTS, capability: "points.adjust", useCase: "HELD clears an action-required row (PO_CLEARED, converts without another check); ACTION_REQUIRED holds one back; not own points; PAID is final"},
    {method: "GET", path: "/po/points/action-required", requires: CAN_ADJUST_POINTS, capability: "points.adjust", useCase: "Rows waiting for the PO team, oldest first, with why the pre-coin verification could not check them"},
    {method: "POST", path: "/po/points/{reference}/remove", requires: CAN_ADJUST_POINTS, capability: "points.adjust", useCase: "Remove invalid activity: engagement award only, reason code (note for OTHER), not own, not already reversed; engagement flagged invalid"},
    {method: "GET", path: "/point-values", requires: EMPLOYEE, capability: "point_values.read", useCase: "Current points per action (screens show what each activity earns)"},
    {method: "GET", path: "/po/people", requires: CAN_ADJUST_POINTS, capability: "points.adjust", useCase: "Find a person by name or email for Points & corrections; erased people left out"},
    // S4 Recognition
    {method: "GET", path: "/leaderboard", requires: EMPLOYEE, capability: "leaderboard.read", useCase: "Top N, personal, My Team (ADR-014)"}
];

final Rule[] & readonly MATRIX_PART_2 = [
    {method: "GET", path: "/leaderboard/team", requires: EMPLOYEE, capability: "leaderboard.team.read", useCase: "Celebrate team board, this month by default: own team; another team only with CAN_ADJUST_POINTS or CAN_ADMIN (leaderboard.team.read_any), else 403 TEAM_SCOPE"},
    {method: "GET", path: "/leaderboard/top", requires: EMPLOYEE, capability: "leaderboard.top.read", useCase: "Celebrate top three and My position, this month by default, company wide, monthly totals cached 2 hours (ADR-037)"},
    {method: "GET", path: "/leaderboard/people", requires: EMPLOYEE, capability: "leaderboard.people.read", useCase: "Company, BU or team board; open to every employee (ADR-035)"},
    {method: "GET", path: "/leaderboard/groups", requires: EMPLOYEE, capability: "leaderboard.groups.read", useCase: "Teams or BUs ranked; open to every employee (ADR-035)"},
    {method: "GET", path: "/headcount", requires: EMPLOYEE, capability: "headcount.read", useCase: "Employee count from the people directory, cached 7 days (ADR-035)"},
    {method: "GET", path: "/dashboards/operations", requires: CAN_DASHBOARD, capability: "dashboards.operations.read", useCase: "Operations board (ADR-036)"},
    {method: "GET", path: "/dashboards/campaigns", requires: CAN_DASHBOARD, capability: "dashboards.campaigns.read", useCase: "Campaign performance board"},
    {method: "GET", path: "/dashboards/export", requires: CAN_EXPORT, capability: "dashboards.export.read", useCase: "Raw rows behind the boards for a date range, CSV"},
    {method: "GET", path: "/dashboards/people/{employeeId}", requires: CAN_DASHBOARD, capability: "dashboards.people.read", useCase: "One person's Post Performance popup"},
    {method: "GET", path: "/dashboards/participation", requires: CAN_DASHBOARD, capability: "dashboards.participation.read", useCase: "Participation funnel numbers"},
    {method: "GET", path: "/dashboards/glance", requires: CAN_DASHBOARD, capability: "dashboards.glance.read", useCase: "At a glance numbers"},
    {method: "GET", path: "/dashboards/scorecard", requires: CAN_DASHBOARD, capability: "dashboards.scorecard.read", useCase: "Scorecard against the scorecard.* targets"},
    {method: "GET", path: "/dashboards/influence", requires: CAN_DASHBOARD, capability: "dashboards.influence.read", useCase: "Influence board: channels and who named whom, dashboard users only (#2576)"},
    {method: "GET", path: "/dashboards/influence/export", requires: CAN_EXPORT, capability: "dashboards.influence.export.read", useCase: "Every influencer (rank, name, email, named by, their shares) as CSV; the board shows the top 10 (#2576)"},
    {method: "GET", path: "/dashboards/own-posts", requires: CAN_DASHBOARD, capability: "dashboards.own_posts.read", useCase: "Own posts board: every employee's own posts (written in Amplify, or approved submissions) with points and LinkedIn's latest counts"},
    {method: "GET", path: "/dashboards/own-posts/export", requires: CAN_EXPORT, capability: "dashboards.own_posts.export.read", useCase: "Every own post in the window (author, posted at, category, link, points, LinkedIn counts) as CSV"},
    {method: "GET", path: "/me/points", requires: EMPLOYEE, capability: "points.read_own"},
    {method: "POST", path: "/me/coins/wallet", requires: EMPLOYEE, capability: "coins.wallet", useCase: "Own; the caller's default WSO2 Coins wallet via GET /wallets/me with their own JWT (ADR-048); 404 NO_WALLET, 503 COINS_UNAVAILABLE"},
    {method: "GET", path: "/team", requires: EMPLOYEE, capability: "team.read", useCase: "Roster team or company per ADR-014/ADR-019; CAN_ADJUST_POINTS company"},
    {method: "GET", path: "/team/{employeeId}/history", requires: EMPLOYEE, capability: "team.history.read", useCase: "Without CAN_ADJUST_POINTS: the caller, or a member of the caller's roster team (team.visibility = COMPANY does not widen it, ADR-035), else 403 TEAM_SCOPE (leaderboards.md); CAN_ADJUST_POINTS any (team.history.read_any)"},
    {method: "GET", path: "/po/dashboard", requires: CAN_PO_DASHBOARD, capability: "po.dashboard"},
    {method: "GET", path: "/reports/participation", requires: CAN_REPORTS, capability: "reports.read", useCase: "Phase 2", built: false},
    {method: "GET", path: "/reports/campaigns", requires: CAN_REPORTS, capability: "reports.read", useCase: "Phase 2", built: false},
    // S5 / Admin
    {method: "GET", path: "/admin/announcements", requires: CAN_ADMIN, capability: "admin.announcements"},
    {method: "POST", path: "/admin/announcements/{id}/retry", requires: CAN_ADMIN, capability: "admin.announcements", useCase: "Only while FAILED; announcements.enabled"},
    {method: "POST", path: "/admin/announcements/{id}/send", requires: CAN_ADMIN, capability: "admin.announcements", useCase: "Only for a post with no announcement; announcements.enabled"},
    {method: "GET", path: "/admin/settings", requires: CAN_ADMIN, capability: "admin.settings"},
    {method: "PUT", path: "/admin/settings", requires: CAN_ADMIN, capability: "admin.settings", useCase: "Optimistic lock; every editable key, the PO settings included"},
    {method: "GET", path: "/po/settings", requires: CAN_POINT_RULES, capability: "po.settings", useCase: "Coins rate and schedule, own-post daily limit"},
    {method: "PUT", path: "/po/settings", requires: CAN_POINT_RULES, capability: "po.settings", useCase: "Only PO_SETTINGS keys; optimistic lock; audited"},
    {method: "GET", path: "/admin/linkedin-page", requires: CAN_ADMIN, capability: "admin.linkedin_page", useCase: "Configured page (wso2OrganizationUrn); calls today vs engagement.daily_call_budget"},
    {method: "POST", path: "/admin/linkedin-page/connect/start", requires: CAN_ADMIN, capability: "admin.linkedin_page", useCase: "Issues a COMMUNITY_MANAGEMENT state; page scopes only"},
    {method: "POST", path: "/admin/linkedin-page/connect/complete", requires: CAN_ADMIN, capability: "admin.linkedin_page", useCase: "State is the caller's page state; LinkedIn ADMINISTRATOR of the page, else 403 NOT_PAGE_ADMIN; tokens sealed as ORG; audited"},
    {method: "DELETE", path: "/admin/linkedin-page", requires: CAN_ADMIN, capability: "admin.linkedin_page", useCase: "Revokes at LinkedIn, deletes the tokens, marks revoked; audited"},
    {method: "POST", path: "/admin/scheduler/sync", requires: CAN_ADMIN, capability: "admin.settings", useCase: "Pushes the schedule settings to the scheduler (ADR-026)"},
    {method: "GET", path: "/admin/leaderboard/months/{month}", requires: CAN_ADMIN, capability: "admin.leaderboard.history", useCase: "A closed month's final company leaderboard (YYYY-MM, from leaderboardHistoryFrom); audited"}
];

// Reach connection (post analytics, #1781)
final Rule[] & readonly MATRIX_REACH = [
    {method: "GET", path: "/me/connections/reach", requires: EMPLOYEE, capability: "linkedin.reach", useCase: "Own; Reach connection status"},
    {method: "POST", path: "/me/connections/reach/start", requires: EMPLOYEE, capability: "linkedin.reach", useCase: "Own; issues a REACH state (reach- prefix); r_member_postAnalytics only"},
    {method: "POST", path: "/me/connections/reach/complete", requires: EMPLOYEE, capability: "linkedin.reach", useCase: "Own; state is the caller's REACH state; tokens sealed as MEMBER_ANALYTICS; audited"},
    {method: "DELETE", path: "/me/connections/reach", requires: EMPLOYEE, capability: "linkedin.reach", useCase: "Own; revokes at LinkedIn, deletes the row and its tokens; audited"}
];

# The matrix. First match wins; a route that isn't here is denied (default deny).
public final Rule[] & readonly ACTIVITY_MATRIX = [...MATRIX_PART_1, ...MATRIX_PART_2, ...MATRIX_REACH];

# Capabilities checked inside a use case rather than per route. Reported by `GET /me` so the UI can
# show the right controls.
public final Rule[] & readonly USE_CASE_CAPABILITIES = [
    {method: "GET", path: "/campaigns", requires: CAN_CAMPAIGN, capability: "campaigns.read_any_status"},
    {method: "GET", path: "/team/{employeeId}/history", requires: CAN_ADJUST_POINTS, capability: "team.history.read_any"},
    {method: "GET", path: "/leaderboard/team", requires: CAN_ADJUST_POINTS, capability: "leaderboard.team.read_any"},
    {method: "GET", path: "/leaderboard/team", requires: CAN_ADMIN, capability: "leaderboard.team.read_any"}
];

# Routes that skip authentication: probes only, never published through the proxy.
public final string[] & readonly PUBLIC_PATHS = ["/health", "/ready"];

# Finds the matrix row for a call.
#
# + method - HTTP method
# + segments - Decoded path segments
# + return - The row, or `()` when the route isn't in the matrix
public isolated function findRule(string method, string[] segments) returns Rule? {
    string verb = method.toUpperAscii();
    foreach Rule rule in ACTIVITY_MATRIX {
        if rule.method == verb && matches(rule.path, segments) {
            return rule;
        }
    }
    return ();
}

# Whether the caller's grants allow a row.
#
# + rule - Matrix row
# + grants - The caller's grants (`grantsOf`)
# + return - True when the caller holds the row's grant
public isolated function isAllowed(Rule rule, Access[] grants) returns boolean =>
    grants.indexOf(rule.requires) !is ();

# Capabilities for `GET /me`, derived from the matrix (route rows plus use-case rows).
#
# + grants - The caller's grants (`grantsOf`)
# + return - Distinct capability ids, sorted; rows for routes that are not built yet are left out
public isolated function capabilities(Access[] grants) returns string[] {
    string[] result = [];
    foreach Rule rule in [...ACTIVITY_MATRIX, ...USE_CASE_CAPABILITIES] {
        if rule.built && isAllowed(rule, grants) && result.indexOf(rule.capability) is () {
            result.push(rule.capability);
        }
    }
    return result.sort();
}

# Whether a path is a probe.
#
# + segments - Decoded path segments
# + return - True for `/health` and `/ready`
public isolated function isPublic(string[] segments) returns boolean =>
    segments.length() == 1 && PUBLIC_PATHS.indexOf("/" + segments[0]) !is ();

isolated function matches(string template, string[] segments) returns boolean {
    string[] parts = re `/`.split(template.substring(1));
    if parts.length() != segments.length() {
        return false;
    }
    foreach int i in 0 ..< parts.length() {
        string part = parts[i];
        boolean isParam = part.startsWith("{") && part.endsWith("}");
        if isParam ? segments[i].length() == 0 : part != segments[i] {
            return false;
        }
    }
    return true;
}
