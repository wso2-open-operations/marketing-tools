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


// Read use cases behind the resources (S1 lists, S4 leaderboards.md views, the PO dashboard of
// po-dashboard.md, S5 settings). Visibility is decided here from the caller's grants and the server-side
// roster, never from request data.

import amplify_api.auth;
import amplify_common.linkedin;
import amplify_common.types;
import amplify_domain.announcements;
import amplify_domain.campaign;
import amplify_domain.connection;
import amplify_domain.external_sharing;
import amplify_domain.identity;
import amplify_domain.recognition;
import amplify_domain.reporting;
import amplify_domain.scoring;
import amplify_domain.sharing;
import amplify_domain.store;

import ballerina/crypto;
import ballerina/http;
import ballerina/log;
import ballerina/time;
import ballerinax/postgresql;

// ---- S1 ---------------------------------------------------------------------------------------------

isolated function listCampaigns(auth:Principal p, string? correlationId, string status, string? window, string? tag,
        int page, int size) returns json|ProblemResponse {
    do {
        if page < 0 || page > 10000 || size < 1 || size > campaign:MAX_PAGE_SIZE {
            return badRequest("page must be 0-10000 and size 1-50", correlationId);
        }
        check maxLen(tag, 50, "tag");
        string wanted = status.toLowerAscii();
        if !can(p, auth:CAN_CAMPAIGN) && wanted != "open" {
            return badRequest("Only open campaigns can be listed", correlationId);
        }
        campaign:CampaignStatus[] statuses = [];
        match wanted {
            "open" => {
                statuses = [campaign:OPEN];
            }
            "scheduled" => {
                statuses = [campaign:SCHEDULED];
            }
            "closed" => {
                statuses = [campaign:CLOSED];
            }
            "archived" => {
                statuses = [campaign:ARCHIVED];
            }
            "all" => {
                statuses = [];
            }
            _ => {
                return badRequest("status must be open, scheduled, closed, archived or all", correlationId);
            }
        }
        int? windowDays = ();
        if window is string {
            if !re `[0-9]{1,3}d`.isFullMatch(window) {
                return badRequest("window must look like 14d", correlationId);
            }
            int days = check int:fromString(window.substring(0, window.length() - 1));
            if days < 1 || days > 365 {
                return badRequest("window must be 1d-365d", correlationId);
            }
            windowDays = days;
        } else if wanted == "open" {
            windowDays = (check loadSettings()).postsWindowDays;
        }
        time:Utc now = time:utcNow();
        string? tagFilter = tag is string && tag.trim().length() > 0 ? tag.trim().toLowerAscii() : ();
        campaign:CampaignPage result = check campaignPage({statuses, windowDays, tag: tagFilter, page, size}, now);
        return {
            items: from campaign:Campaign c in result.items select campaignDto(c, now).toJson(),
            page,
            size,
            total: result.total
        };
    } on fail error e {
        return failure(e, correlationId, "List campaigns");
    }
}

isolated function getCampaign(auth:Principal p, string? correlationId, string id) returns CampaignDto|ProblemResponse {
    do {
        campaign:Campaign? c = check (check campaignRepository(actorOf(p, correlationId))).findById(check uuidOf(id, "id"));
        time:Utc now = time:utcNow();
        if c is () || (!can(p, auth:CAN_CAMPAIGN) && !campaign:isOpen(c, now)) {
            return notFound("Campaign not found", correlationId);
        }
        return campaignDto(c, now);
    } on fail error e {
        return failure(e, correlationId, "Get campaign");
    }
}

// ---- S4 -----------------------------------------------------------------------------------------------

isolated function checkPeriod(string period) returns types:DomainError? {
    if !re `ALL|[0-9]{4}-(0[1-9]|1[0-2])|[0-9]{4}-Q[1-4]`.isFullMatch(period) {
        return types:domainError(VALIDATION_FAILED, "period must be ALL, YYYY-MM or YYYY-Qn");
    }
    return ();
}

type PersonalDto record {|
    string employeeId;
    int? points;
    int? rank;
    int? previousRank;
    int? pointsToNextRank;
    int? pointsToTopN;
    boolean inTopN;
    string? lastActivityAt;
|};

isolated function personal(types:EmployeeId employeeId, recognition:Standing? s, int topN) returns PersonalDto => s is ()
    ? {employeeId, points: (), rank: (), previousRank: (), pointsToNextRank: (), pointsToTopN: (), inTopN: false,
        lastActivityAt: ()}
    : {employeeId, points: s.totalPoints, rank: s.rank, previousRank: s.previousRank,
        pointsToNextRank: s.pointsToNextRank, pointsToTopN: s.pointsToTopN, inTopN: s.rank > 0 && s.rank <= topN,
        lastActivityAt: tsOpt(s.lastActivityAt)};

# The caller's standing for a period. Only `ALL` is stored; a month (`YYYY-MM`) is ranked on the fly from the monthly
# totals, as the Top amplifiers board does (the current month from the same cached totals), so the Celebrate tile
# and the board agree. Other periods (`YYYY-Qn`) read the stored standing.
#
# + employeeId - Caller
# + period - `ALL`, `YYYY-MM` or `YYYY-Qn` (already checked)
# + topN - `leaderboard.top_n`, for `pointsToTopN`
# + now - Current time
# + return - The standing, `()` when the caller has no points in the period, or an error
isolated function standingFor(types:EmployeeId employeeId, string period, int topN, time:Utc now)
        returns recognition:Standing|error? {
    time:Utc? monthStart = monthStartFromKey(period);
    if monthStart is () {
        return standingOf(employeeId, period);
    }
    recognition:EmployeeTotal[] totals = monthStart == recognition:monthStartOf(now)
        ? (check monthlyTotals(now)).totals
        : check monthlyTotalsRead(monthStart);
    foreach recognition:Standing s in recognition:rankStandings(period, totals, {}, topN) {
        if s.employeeId == employeeId {
            return s.totalPoints > 0 ? s : ();
        }
    }
    return ();
}

# My Team availability (openapi `Leaderboard.teamStatus`, `TeamPage.teamStatus`).
type TeamStatus "OK"|"NO_TEAM"|"UNAVAILABLE";

# Team page scope (openapi `TeamPage.scope`).
type TeamScope "TEAM"|"COMPANY";

# Roster lookup that never fails the response: `[roster, teamStatus]`.
#
# + p - Caller
# + correlationId - Correlation id
# + return - Roster and `OK` / `NO_TEAM` / `UNAVAILABLE`
isolated function rosterStatus(auth:Principal p, string? correlationId) returns [Roster?, TeamStatus] {
    if !rosterConfigured() {
        // Not configured (D13 pending): a known state, logged once at startup, not on every read.
        return [(), "UNAVAILABLE"];
    }
    Roster|error? roster = rosterOf(p.email, correlationId);
    if roster is error {
        log:printWarn("Team roster unavailable", reason = roster.message(), correlationId = correlationId);
        return [(), "UNAVAILABLE"];
    }
    if roster is () {
        return [(), "NO_TEAM"];
    }
    return [roster, "OK"];
}

# The part of the leaderboard ETag that names the viewer and their team. The body is per viewer (`me`,
# `myTeam`), so an ETag of only the standings let a browser revalidate one user's cached copy for another
# (a 304 then shows the first user's position to the second). Hashed so the header carries no ids.
#
# + employeeId - Viewer
# + roster - Viewer's roster, if any
# + return - 16 hex characters
isolated function viewerTag(string employeeId, Roster? roster) returns string {
    string team = roster is Roster ? string `${roster.teamName}:${roster.emails.length()}:${roster.houses.toString()}` : "";
    byte[] digest = crypto:hashSha256(string `${employeeId}|${team}`.toBytes());
    return digest.toBase16().substring(0, 16);
}

# `Cache-Control` of a leaderboard that can be revalidated with its ETag. `no-cache`: the browser revalidates on
# every use, so new points show on the next request after they are awarded, and an unchanged board costs a 304
# (one version read).
const string LEADERBOARD_CACHE = "private, no-cache";

isolated function leaderboard(auth:Principal p, string? correlationId, string period, string? ifNoneMatch)
        returns http:Response|ProblemResponse {
    do {
        check checkPeriod(period);
        int version = check standingVersion(period);
        // Looked up before the 304 check (memory-cached, so cheap): the team is part of what the body shows.
        var [roster, teamStatus] = rosterStatus(p, correlationId);
        string etag = string `"${period}:${version}:${viewerTag(p.employeeId, roster)}"`;
        if ifNoneMatch == etag {
            // RFC 9110 §15.4.5: a 304 carries the ETag and Cache-Control the 200 would have sent.
            http:Response notModified = new;
            notModified.statusCode = http:STATUS_NOT_MODIFIED;
            notModified.setHeader("ETag", etag);
            cacheable(notModified, LEADERBOARD_CACHE);
            return notModified;
        }
        Settings settings = check loadSettings();
        recognition:Standing[] top = check topStandings(period, settings.topN);
        recognition:Standing? mine = check standingOf(p.employeeId, period);
        json myTeam = ();
        if roster is Roster {
            // The whole team from the directory, joined to the standings: a member with no points, or who
            // never signed in, is a row with 0 points, no employeeId and no companyRank.
            recognition:RosterPage team = check rosterPageOf(period, membersOf(roster), (), recognition:SORT_RANK, 0, 1000);
            myTeam = {
                teamName: roster.teamName,
                headcount: roster.emails.length(),
                activeCount: team.activeCount,
                entries: from recognition:RosterEntry e in team.items
                    select {
                        employeeId: e.employeeId,
                        displayName: e.displayName,
                        email: e.email,
                        points: e.totalPoints,
                        houseName: roster.houses[e.email.toLowerAscii()],
                        teamRank: e.teamRank,
                        companyRank: e.rank,
                        isMe: e.email.toLowerAscii() == p.email.trim().toLowerAscii()
                    }
            };
        }
        // ~700 bytes: past the JDK 21 writer's 512-char window, so it goes through `jsonBody` (M11b).
        http:Response res = check jsonBody({
            period,
            topN: settings.topN,
            generatedAt: ts(time:utcNow()),
            company: from recognition:Standing s in top
                select {employeeId: s.employeeId, displayName: s.displayName, email: s.email,
                    points: s.totalPoints, rank: s.rank, previousRank: s.previousRank},
            me: personal(p.employeeId, mine, settings.topN).toJson(),
            myTeam,
            teamStatus
        });
        if teamStatus == "UNAVAILABLE" && rosterConfigured() {
            // A body degraded by a roster outage must not be revalidated: its ETag only tracks the standings,
            // so a 304 would pin the missing My Team until the next points change. The next call asks the
            // roster again. (No roster configured is a stable state: that body keeps its ETag.)
            res.setHeader("Cache-Control", "no-store");
        } else {
            res.setHeader("ETag", etag);
            cacheable(res, LEADERBOARD_CACHE);
        }
        return res;
    } on fail error e {
        return failure(e, correlationId, "Leaderboard");
    }
}

isolated function myPoints(auth:Principal p, string? correlationId, string period) returns json|ProblemResponse {
    do {
        check checkPeriod(period);
        Settings settings = check loadSettings();
        recognition:Standing? mine = check standingFor(p.employeeId, period, settings.topN, time:utcNow());
        recognition:MonthPoints[] monthly = check monthlyPoints(p.employeeId);
        scoring:PointsSummary summary = check pointsSummary(p.employeeId);
        scoring:CoinSummary coinSummaryRow = check coinSummary(p.employeeId);
        time:Utc now = time:utcNow();
        // This month's progress to the Coins threshold counts what the conversion will count, not the leaderboard's
        // month (which includes action-required rows and puts a reversal in its own month).
        int monthPoints = check coinMonthPoints(p.employeeId, settings, now);
        return {period, standing: personal(p.employeeId, mine, settings.topN).toJson(), monthly: monthly.toJson(),
            coins: coinsOf(settings, summary, coinSummaryRow, monthPoints, now)};
    } on fail error e {
        return failure(e, correlationId, "My points");
    }
}

# A standings-only page (the people with points) in the roster page's shape, for when the directory
# cannot supply the roster.
#
# + t - Standings page
# + return - The same rows; every one has an employee id and a rank, all of them are active
isolated function rosterPageFrom(recognition:TeamPage t) returns recognition:RosterPage => {
    items: from recognition:TeamEntry e in t.items
        select {
            employeeId: e.standing.employeeId,
            displayName: e.standing.displayName,
            email: e.standing.email,
            totalPoints: e.standing.totalPoints,
            rank: e.standing.rank,
            previousRank: e.standing.previousRank,
            lastActivityAt: e.standing.lastActivityAt,
            teamRank: e.teamRank
        },
    total: t.total,
    activeCount: t.total
};

isolated function teamView(auth:Principal p, string? correlationId, string period, string? q, string sort, int page,
        int size) returns json|ProblemResponse {
    do {
        check checkPeriod(period);
        check maxLen(q, 100, "q");
        if page < 0 || page > 10000 || size < 1 || size > 100 {
            return badRequest("page must be 0-10000 and size 1-100", correlationId);
        }
        recognition:TeamSort orderBy;
        if sort == "rank" {
            orderBy = recognition:SORT_RANK;
        } else if sort == "points" {
            orderBy = recognition:SORT_POINTS;
        } else if sort == "name" {
            orderBy = recognition:SORT_NAME;
        } else {
            return badRequest("sort must be rank, points or name", correlationId);
        }
        Settings settings = check loadSettings();
        boolean company = can(p, auth:CAN_ADJUST_POINTS) || settings.teamVisibility == "COMPANY";
        TeamStatus teamStatus = "OK";
        int? headcount = ();
        string? search = q is string && q.trim().length() > 0 ? q.trim() : ();
        recognition:RosterPage result;
        if company {
            // Everyone the directory lists, points or not. Directory down: the people with points, flagged
            // `UNAVAILABLE`. No directory configured: the people with points, as before.
            DirectoryIndex|error index = rosterConfigured() ? directoryIndex(correlationId) : error("not configured");
            if index is DirectoryIndex {
                recognition:RosterMember[] everyone = everyoneIn(index);
                headcount = everyone.length();
                result = check rosterPageOf(period, everyone, search, orderBy, page, size);
            } else {
                if rosterConfigured() {
                    log:printWarn("Company list falls back to people with points: directory unavailable",
                            reason = index.message(), correlationId = correlationId);
                    teamStatus = "UNAVAILABLE";
                }
                result = rosterPageFrom(check teamPageOf(period, (), search, orderBy, page, size));
            }
        } else {
            var [roster, status] = rosterStatus(p, correlationId);
            teamStatus = status;
            if roster is Roster {
                headcount = roster.emails.length();
                result = check rosterPageOf(period, membersOf(roster), search, orderBy, page, size);
            } else {
                // No roster: the caller still sees themselves, never the company.
                result = rosterPageFrom(check teamPageOf(period, [p.email], search, orderBy, page, size));
            }
        }
        boolean adjuster = can(p, auth:CAN_ADJUST_POINTS);
        return {
            period,
            scope: <TeamScope>(company ? "COMPANY" : "TEAM"),
            page,
            size,
            total: result.total,
            teamStatus,
            summary: {headcount, activeCount: result.activeCount},
            entries: from recognition:RosterEntry e in result.items
                select {
                    employeeId: e.employeeId,
                    displayName: e.displayName,
                    email: e.email,
                    points: e.totalPoints,
                    rank: e.rank,
                    teamRank: e.teamRank,
                    previousRank: e.previousRank,
                    lastActivityAt: tsOpt(e.lastActivityAt),
                    actions: {canAdjust: adjuster, canReverse: adjuster}
                }
        };
    } on fail error e {
        return failure(e, correlationId, "Team page");
    }
}

isolated function history(auth:Principal p, string? correlationId, string employeeId, int page, int size)
        returns json|ProblemResponse {
    do {
        types:EmployeeId|types:DomainError target = types:parseEmployeeId(employeeId);
        if target is types:DomainError {
            // A path parameter: 400 like every other malformed path, not the 422 of a body field.
            return badRequest("employeeId is not a valid employee id", correlationId);
        }
        if page < 0 || page > 10000 || size < 1 || size > 100 {
            return badRequest("page must be 0-10000 and size 1-100", correlationId);
        }
        if target != p.employeeId && !can(p, auth:CAN_ADJUST_POINTS) {
            // Own, own team or `CAN_ADJUST_POINTS` only (ADR-035 section 3). `team.visibility = COMPANY` widens the
            // Team page, never this: another person's dated ledger carries adjustment and reversal reasons.
            var [roster, _] = rosterStatus(p, correlationId);
            string? email = check standingEmailOf(target);
            boolean allowed = roster is Roster && email is string && roster.emails.indexOf(email.toLowerAscii()) !is ();
            if !allowed {
                return forbidden(TEAM_SCOPE, correlationId, "You can only see your team's history");
            }
        }
        scoring:TimelinePage result = check ledgerTimeline(target, page, size);
        boolean adjuster = can(p, auth:CAN_ADJUST_POINTS);
        boolean own = target == p.employeeId;
        // Totals, settlement and reversals are the owner's and the PO team's only: a teammate sees the rows and
        // points, never a colleague's balance or which rows are under review (threat model 5.4). Their queries
        // run only when the answer carries them.
        boolean full = own || adjuster;
        types:LedgerEntry[] entries = from scoring:TimelineEntry t in result.items
            where t is types:LedgerEntry select t;
        map<string> reversals = full ? check reversalsAmong(from types:LedgerEntry e in entries select e.reference) : {};
        map<string> titles = check campaignTitles(campaignIdsOf(entries));
        map<string> ownPostUrns = check ownPostUrnsOf(ownPostEngagementIds(entries));
        // LinkedIn's totals on the person's post (#2673): the owner's and the PO team's, like settlement.
        map<reporting:PostMetrics> metrics = full ? check postMetricsOf(engagementIdsOf(entries)) : {};
        json[] items = [];
        foreach scoring:TimelineEntry t in result.items {
            if t is types:LedgerEntry {
                items.push(historyItem(adjuster ? ledgerDto(t).toJson() : own ? ledgerDtoForSelf(t)
                    : ledgerDtoForTeammate(t), t, reversals, titles, full, ownPostUrns, metrics));
            } else {
                items.push(conversionItem(t, full));
            }
        }
        if !full {
            return {employeeId: target, page, size, total: result.total, items};
        }
        scoring:PointsSummary summary = check pointsSummary(target);
        return {employeeId: target, page, size, total: result.total, totalPoints: summary.total,
            heldPoints: heldOf(summary), items};
    } on fail error e {
        return failure(e, correlationId, "Points history");
    }
}

// ---- PO dashboard (po-dashboard.md) ----------------------------------------------------------------

isolated map<[json, decimal]> dashboardCache = {};

# `Cache-Control` of the PO dashboard (it is cached 60 s server side too).
const string DASHBOARD_CACHE_CONTROL = "private, max-age=60";

# Most months the PO dashboard cache holds.
const int DASHBOARD_CACHE_MAX = 24;

# Entries in the PO dashboard cache (test seam).
#
# + return - Count
isolated function dashboardCacheSize() returns int {
    lock {
        return dashboardCache.length();
    }
}

isolated function poDashboard(string? correlationId, string? month) returns http:Response|ProblemResponse {
    do {
        time:Utc now = time:utcNow();
        string m = month ?: time:utcToString(now).substring(0, 7);
        if !re `[0-9]{4}-(0[1-9]|1[0-2])`.isFullMatch(m) {
            return badRequest("month must be YYYY-MM", correlationId);
        }
        decimal mono = time:monotonicNow();
        lock {
            [json, decimal]? hit = dashboardCache[m];
            if hit is [json, decimal] && mono - hit[1] < 60d {
                return check jsonBody(hit[0].clone(), DASHBOARD_CACHE_CONTROL);
            }
        }
        Settings settings = check loadSettings();
        json body = check dashboardData(m, settings.reviewSlaHours, now);
        lock {
            // Any YYYY-MM is a key: drop expired entries before adding, and cap the map, so a PO paging
            // through months can't grow it without bound.
            foreach [string, [json, decimal]] [k, v] in dashboardCache.entries() {
                if mono - v[1] >= 60d {
                    _ = dashboardCache.remove(k);
                }
            }
            if dashboardCache.length() >= DASHBOARD_CACHE_MAX {
                dashboardCache.removeAll();
            }
            dashboardCache[m] = [body.clone(), mono];
        }
        return check jsonBody(body, DASHBOARD_CACHE_CONTROL);
    } on fail error e {
        return failure(e, correlationId, "PO dashboard");
    }
}

# Computes the eight tiles in one database transaction (test seam).
#
# + month - `YYYY-MM`
# + slaHours - `po.review_sla_hours`
# + now - Current time
# + return - The dashboard body, or an error
isolated function dashboardData(string month, int slaHours, time:Utc now) returns json|error {
    final postgresql:Client pg = check db();
    final readonly & time:Utc at = now.cloneReadOnly();
    // One gated transaction (R-13), so the tiles read together.
    return (check store:inTransactionValue(() => dashboardTx(pg, month, slaHours, at))).ensureType();
}

isolated function dashboardTx(postgresql:Client pg, string month, int slaHours, time:Utc now) returns json|error {
    json body = ();
    time:Utc monthStart = check time:utcFromString(month + "-01T00:00:00Z");
    int y = check int:fromString(month.substring(0, 4));
    int mo = check int:fromString(month.substring(5, 7));
    string next = mo == 12 ? string `${y + 1}-01` : string `${y}-${mo + 1 < 10 ? "0" : ""}${mo + 1}`;
    time:Utc monthEnd = check time:utcFromString(next + "-01T00:00:00Z");
    // Review throughput and share health are about now: this calendar month, whatever month the page shows.
    time:Utc windowStart = recognition:monthStartOf(now);
    transaction {
        external_sharing:ReviewQueue queue = check external_sharing:reviewQueue(pg, slaHours, now);
        external_sharing:ReviewThroughput throughput = check external_sharing:reviewThroughput(pg, windowStart);
        int actionRequired = check scoring:actionRequiredCount(pg);
        scoring:ActionPoints[] byAction = check scoring:pointsByAction(pg, monthStart, monthEnd);
        recognition:RecognitionTotals totals = check recognition:recognitionTotals(pg, month + "-01", now);
        connection:ConnectionCounts connections = check connection:connectionCounts(pg);
        campaign:Campaign[] recent = check campaign:dashboardCampaigns(pg, 30, 20, now);
        string[] ids = from campaign:Campaign c in recent select c.id;
        map<recognition:CampaignNumbers> numbers = check recognition:campaignNumbers(pg, ids);
        map<announcements:AnnouncementStatus> cards = check announcements:statusesOf(pg, ids);
        sharing:ShareHealth health = check sharing:shareHealth(pg, windowStart);
        types:LedgerEntry[] corrections = check scoring:recentCorrections(pg, 10);
        check commit;
        body = {
            asOf: ts(now),
            month,
            reviewQueue: {pending: queue.pending, oldestPendingAt: tsOpt(queue.oldestPendingAt), overSla: queue.overSla,
                slaHours},
            reviewThroughput: {windowStart: ts(windowStart), approved: throughput.approved, rejected: throughput.rejected,
                amplified: throughput.amplified, medianHoursToDecision: throughput.medianHoursToDecision},
            actionRequired: {count: actionRequired},
            points: {monthTotal: totals.monthTotal, allTimeTotal: totals.allTimeTotal, byAction: byAction.toJson()},
            participation: {
                connections: connections.toJson(),
                employeesWithPoints: totals.employeesWithPoints,
                activeLast30Days: totals.activeLast30Days
            },
            campaigns: from campaign:Campaign c in recent
                let recognition:CampaignNumbers? n = numbers[c.id]
                select {
                    campaignId: c.id,
                    title: c.title,
                    isPriority: c.isPriority,
                    status: campaign:campaignStatus(c, now),
                    opensAt: ts(c.opensAt),
                    closesAt: ts(c.closesAt),
                    reposters: n is () ? 0 : n.reposters,
                    externalSharesApproved: n is () ? 0 : n.externalSharesApproved,
                    points: n is () ? 0 : n.points,
                    announcement: cards[c.id]
                },
            shareHealth: {windowStart: ts(windowStart), queued: health.queued, published: health.published, failed: health.failed,
                failedByReason: health.failedByReason.toJson()},
            recentCorrections: from types:LedgerEntry e in corrections
                select {
                    reference: e.reference,
                    'type: e.sourceType,
                    employeeId: e.employeeId,
                    email: (),
                    points: e.points,
                    reason: e.reason,
                    actorId: e.actorId,
                    createdAt: ts(e.createdAt)
                }
        };
    }
    return body;
}

// ---- S5 Admin ------------------------------------------------------------------------------------------

isolated function settingsBody(readonly & string[]? only = ()) returns json|error {
    store:Setting[] rows = check settingRows();
    json[] settings = from store:Setting s in rows
        where isVisibleSetting(s.key) && (only is () || only.indexOf(s.key) !is ())
        select {key: s.key, value: s.value, version: s.version, updatedBy: s.updatedBy, updatedAt: ts(s.updatedAt)};
    if only is string[] {
        return {settings};
    }
    // The admin view: whether the Coins service is set up beside the "Send Coins to wallets" switch. Read from the
    // client in memory; no call to the Coins service.
    return {settings, coins: coinsConnection().toJson()};
}

isolated function changeSettings(auth:Principal p, string? correlationId, SettingChangesBody body,
        readonly & string[]? allowedKeys = ()) returns json|ProblemResponse {
    do {
        if body.changes.length() == 0 || body.changes.length() > 20 {
            return badRequest("Send 1-20 changes", correlationId);
        }
        store:SettingChange[] changes = [];
        boolean topNChanged = false;
        foreach SettingChangeBody c in body.changes {
            if allowedKeys is string[] && allowedKeys.indexOf(c.key) is () {
                // The PO team's endpoint: switches, limits and schedules are changed by an admin. The key is not
                // echoed back (it may not exist at all).
                return forbidden(ROLE_NOT_PERMITTED, correlationId, "Not a PO-editable setting");
            }
            [string, string]? problemOf = checkSettingChange(c.key, c.value);
            if problemOf is [string, string] {
                return unprocessable(problemOf[0], problemOf[1], correlationId);
            }
            topNChanged = topNChanged || c.key == SETTING_TOP_N;
            changes.push({key: c.key, value: c.value, expectedVersion: c.version});
        }
        store:SettingChange[]|string checked = withCoinRateChecked(changes, check settingRows());
        if checked is string {
            return unprocessable(INVALID_SETTING, checked, correlationId);
        }
        changes = checked;
        check saveSettings(actorOf(p, correlationId), changes);
        if topNChanged {
            // points_to_top_n is precomputed: a new top N needs a rebuild (leaderboards.md).
            _ = triggerJobs("/maintenance/rebuild-recognition", correlationId);
        }
        json saved = check settingsBody(allowedKeys);
        if touchesSchedule(from store:SettingChange c in changes select c.key) {
            // After the commit: the database is the source of truth; a scheduler outage leaves PENDING (ADR-026).
            SchedulerSyncResult synced = syncScheduler((), correlationId);
            auditSync(actorOf(p, correlationId), synced);
            if saved is map<json> {
                saved["schedulerSync"] = synced.status;
            }
        }
        return saved;
    } on fail error e {
        return failure(e, correlationId, "Change settings");
    }
}

isolated function listAnnouncements(auth:Principal p, string? correlationId, string status) returns json|ProblemResponse {
    do {
        announcements:AnnouncementStatus? filter = ();
        match status {
            "QUEUED" => {
                filter = announcements:QUEUED;
            }
            "SENT" => {
                filter = announcements:SENT;
            }
            "FAILED" => {
                filter = announcements:FAILED;
            }
            "ALL" => {
                filter = ();
            }
            _ => {
                return badRequest("status must be QUEUED, SENT, FAILED or ALL", correlationId);
            }
        }
        announcements:Announcement[] rows = check (check announcementRepository(actorOf(p, correlationId))).list(filter, 200);
        return {items: from announcements:Announcement a in rows select announcementDto(a).toJson()};
    } on fail error e {
        return failure(e, correlationId, "List announcements");
    }
}

isolated function reviewList(string? correlationId, string status, int page, int size) returns json|ProblemResponse {
    do {
        if page < 0 || page > 10000 || size < 1 || size > 100 {
            return badRequest("page must be 0-10000 and size 1-100", correlationId);
        }
        external_sharing:ExternalShareStatus? filter = ();
        if status != "ALL" {
            external_sharing:ExternalShareStatus|error s = status.ensureType();
            if s is error {
                return badRequest("status must be PENDING, APPROVED, REJECTED, AMPLIFIED or ALL", correlationId);
            }
            filter = s;
        }
        external_sharing:ExternalSharePage result = check claimsForReview(filter, page, size);
        map<identity:EmployeeMatch> people = check employeesIn(from var c in result.items select c.employeeId);
        json[] items = from var c in result.items select withClaimant(externalShareDto(c).toJson(), people[c.employeeId]);
        return {items, page, size, total: result.total};
    } on fail error e {
        return failure(e, correlationId, "Review list");
    }
}

# Ledger rows waiting for the PO team (`GET /po/points/action-required`, CAN_ADJUST_POINTS): rows a PO held back and
# rows the pre-coin verification could not check (V027), oldest first, with who they belong to and why. The PO clears
# one with `POST /po/points/{reference}/settlement` or reverses it.
#
# + correlationId - Correlation id
# + page - Zero-based page
# + size - Page size
# + return - `{items, page, size, total}`, or problem details
isolated function actionRequiredList(string? correlationId, int page, int size) returns json|ProblemResponse {
    do {
        if page < 0 || page > 10000 || size < 1 || size > 100 {
            return badRequest("page must be 0-10000 and size 1-100", correlationId);
        }
        scoring:LedgerPage result = check actionRequiredRows(page, size);
        map<identity:EmployeeMatch> people = check employeesIn(from types:LedgerEntry e in result.items
            select e.employeeId);
        map<string> reversals = check reversalsAmong(from types:LedgerEntry e in result.items select e.reference);
        map<string> titles = check campaignTitles(campaignIdsOf(result.items));
        json[] items = from types:LedgerEntry e in result.items
            select withClaimant(historyItem(ledgerDto(e).toJson(), e, reversals, titles), people[e.employeeId]);
        return {items, page, size, total: result.total};
    } on fail error e {
        return failure(e, correlationId, "Action required list");
    }
}

# People who have used Amplify, by name or work email (`GET /po/people`, CAN_ADJUST_POINTS).
#
# + correlationId - Correlation id
# + q - Search text
# + 'limit - Most results
# + return - `{items}`, or problem details
isolated function peopleSearch(string? correlationId, string q, int 'limit) returns json|ProblemResponse {
    do {
        string text = q.trim();
        if text.length() < identity:SEARCH_MIN_LENGTH || text.length() > 100 {
            return badRequest("q must be 2 to 100 characters", correlationId);
        }
        if 'limit < 1 || 'limit > identity:SEARCH_MAX_RESULTS {
            return badRequest(string `limit must be 1-${identity:SEARCH_MAX_RESULTS}`, correlationId);
        }
        identity:EmployeeMatch[] found = check searchPeople(text, 'limit);
        return {items: found.toJson()};
    } on fail error e {
        return failure(e, correlationId, "Search people");
    }
}

# The engagements of the `OWN_POST` rows of a page of ledger rows.
#
# + rows - Ledger rows
# + return - Engagement ids, each once
isolated function ownPostEngagementIds(types:LedgerEntry[] rows) returns string[] {
    string[] ids = [];
    foreach types:LedgerEntry e in rows {
        string? id = e.sourceId;
        if e.action == types:OWN_POST && e.sourceType == types:ENGAGEMENT && id is string && ids.indexOf(id) is () {
            ids.push(id);
        }
    }
    return ids;
}

# The engagements a page of ledger rows came from (`source_type` ENGAGEMENT: reposts, shares, own posts).
#
# + rows - Ledger rows
# + return - Engagement ids, each once
isolated function engagementIdsOf(types:LedgerEntry[] rows) returns string[] {
    string[] ids = [];
    foreach types:LedgerEntry e in rows {
        string? id = e.sourceId;
        if e.sourceType == types:ENGAGEMENT && id is string && ids.indexOf(id) is () {
            ids.push(id);
        }
    }
    return ids;
}

# Distinct campaign ids of a page of ledger rows.
#
# + rows - Ledger rows
# + return - Campaign ids, each once
isolated function campaignIdsOf(types:LedgerEntry[] rows) returns string[] {
    string[] ids = [];
    foreach types:LedgerEntry e in rows {
        string? id = e.campaignId;
        if id is string && ids.indexOf(id) is () {
            ids.push(id);
        }
    }
    return ids;
}

# A history row with what the screens show next to it: the post's title, whether a later row reversed it, and
# where it stands for Coins (`HELD` counts toward the next conversion, `PAID` became Coins, `ACTION_REQUIRED`
# waits for the PO team).
#
# + base - The row as the caller may see it
# + e - Ledger row
# + reversals - Reversed reference -> reversal reference
# + titles - Campaign id -> title
# + full - Whether the caller is the owner or the PO team (settlement and reversals are theirs only)
# + ownPostUrns - Engagement id -> LinkedIn post, for `OWN_POST` rows (`ownPostUrl`)
# + metrics - Engagement id -> the post's latest LinkedIn analytics reading (`shareMetrics`, owner and PO team only)
# + return - The row
isolated function historyItem(json base, types:LedgerEntry e, map<string> reversals, map<string> titles,
        boolean full = true, map<string> ownPostUrns = {}, map<reporting:PostMetrics> metrics = {}) returns json {
    map<json> row = <map<json>>base;
    string? campaignId = e.campaignId;
    row["campaignTitle"] = campaignId is string ? titles[campaignId] : ();
    string? sourceId = e.sourceId;
    if e.action == types:OWN_POST {
        row["ownPostUrl"] = sourceId is string ? linkedInPostUrl(ownPostUrns[sourceId]) : ();
    }
    row["kind"] = HISTORY_LEDGER;
    if full {
        row["reversedBy"] = reversals[e.reference];
        row["settlement"] = settlementOf(e.status, e.coinReference);
        reporting:PostMetrics? m = e.sourceType == types:ENGAGEMENT && sourceId is string ? metrics[sourceId] : ();
        if m is reporting:PostMetrics {
            row["shareMetrics"] = m.toJson();
        }
        // The one-time catch-up's rows (points earned before the monthly rule): converted, or closed under the target.
        if isEarlierPoints(e.coinReference) {
            row["earlierPoints"] = true;
        }
    }
    return row;
}

# A history row for one Coins conversion (ADR-048): `800 points -> 80 Coins`, `SENT` or `IN_PROGRESS` while the transfer
# is not confirmed (PENDING or UNKNOWN). The transfer reference is for the person and the PO team only.
#
# + c - The conversion
# + withTransfer - Whether to include the Coins service's transfer reference
# + return - The row
isolated function conversionItem(scoring:CoinConversion c, boolean withTransfer) returns json => {
    kind: HISTORY_COIN_CONVERSION,
    reference: c.reference,
    employeeId: c.employeeId,
    createdAt: ts(c.at),
    points: c.points,
    coins: c.coins,
    conversionStatus: c.status == scoring:COIN_SENT ? CONVERSION_SENT : CONVERSION_IN_PROGRESS,
    transferReference: withTransfer ? c.transferReference : ()
};

# The Coins rate after these changes, checked as a pair against the stored rows (never a cached copy): a block
# never becomes more Coins than it has points. A new rate applies at the next conversion to every held point
# (only whole blocks convert), so a typo here would reach everyone. When only one of the two keys changes, the
# other goes into the same save unchanged at the version just read, so `store:updateSettings` refuses the save
# (409) if someone changed it meanwhile: two one-key edits can never combine into a pair nobody checked.
#
# + changes - The changes asked for
# + rows - The stored settings, read just now
# + return - The changes to save (with the other coin key pinned), or the problem
isolated function withCoinRateChecked(store:SettingChange[] changes, store:Setting[] rows)
        returns store:SettingChange[]|string {
    final string[] pair = [SETTING_COIN_BLOCK_POINTS, SETTING_COIN_BLOCK_COINS];
    string[] touched = from store:SettingChange c in changes where pair.indexOf(c.key) !is () select c.key;
    if touched.length() == 0 {
        return changes;
    }
    Settings defaults = {};
    map<decimal> rate = {[SETTING_COIN_BLOCK_POINTS]: <decimal>defaults.coinBlockPoints,
        [SETTING_COIN_BLOCK_COINS]: defaults.coinBlockCoins};
    store:SettingChange[] pins = [];
    foreach store:Setting r in rows {
        if pair.indexOf(r.key) is () {
            continue;
        }
        decimal? v = coinAmountOf(r.value);
        if v is decimal {
            rate[r.key] = v;
        }
        if touched.indexOf(r.key) is () {
            pins.push({key: r.key, value: r.value, expectedVersion: r.version});
        }
    }
    foreach store:SettingChange c in changes {
        decimal? v = coinAmountOf(c.value);
        if pair.indexOf(c.key) !is () && v is decimal {
            rate[c.key] = v;
        }
    }
    decimal points = rate.get(SETTING_COIN_BLOCK_POINTS);
    decimal coins = rate.get(SETTING_COIN_BLOCK_COINS);
    if coins > points {
        return string `A block of ${points} points can't become ${coins} Coins (at most 1 Coin per point)`;
    }
    return [...changes, ...pins];
}

# Where a row stands: `HELD` and `PAID` by name; `EXPIRED` when its month closed without it converting (`EXP-`
# mark, V043: never paid); no status (or any status added later) waits for the PO team, so a new status never shows as
# "counts toward next Coins" by accident.
#
# + status - Ledger status
# + coinReference - The row's coin reference
# + return - `HELD`, `PAID`, `EXPIRED` or `ACTION_REQUIRED`
isolated function settlementOf(types:LedgerStatus? status, string? coinReference = ()) returns string {
    if status == types:PAID {
        return "PAID";
    }
    if coinReference is string && coinReference.startsWith(scoring:EXPIRED_PREFIX) {
        return "EXPIRED";
    }
    if status == types:HELD {
        return "HELD";
    }
    return "ACTION_REQUIRED";
}

# Whether a row's coin reference is the one-time catch-up's: converted (`CNV-EARLIER-…`) or closed (`EXP-EARLIER`).
#
# + coinReference - The row's coin reference
# + return - True for the catch-up's rows
isolated function isEarlierPoints(string? coinReference) returns boolean =>
    coinReference is string
        && (coinReference.startsWith(scoring:CATCH_UP_REFERENCE_PREFIX) || coinReference == scoring:EXPIRED_EARLIER);

# Points not yet paid out, never below 0 (a reversal of already-paid points can take the raw sum negative; it
# reduces the next conversion instead).
#
# + summary - Points summary
# + return - Held points, at least 0
isolated function heldOf(scoring:PointsSummary summary) returns int => summary.held < 0 ? 0 : summary.held;

# A review item with who sent it (name and work email), when they are known.
#
# + base - The claim as JSON
# + person - The claimant, `()` if not found
# + return - The item
isolated function withClaimant(json base, identity:EmployeeMatch? person) returns json {
    map<json> row = <map<json>>base;
    row["employeeName"] = person is () ? () : person.displayName;
    row["employeeEmail"] = person is () ? () : person.email;
    return row;
}

# The Coins block of `GET /me/points` (monthly rule, V043): the rate, the threshold, this month's points against it,
# when this month converts, whether wallets are on, what the conversion has sent, what closed months left unconverted
# and the captured wallet (masked). A month whose points reach the threshold converts in full; nothing carries over.
#
# + settings - Settings
# + summary - The caller's points summary
# + coinRow - The caller's conversions and wallet
# + monthPoints - This UTC month's points as the conversion counts them (`scoring:convertibleMonthPoints`)
# + now - Time
# + return - The block
isolated function coinsOf(Settings settings, scoring:PointsSummary summary, scoring:CoinSummary coinRow,
        int monthPoints, time:Utc now) returns json {
    int held = heldOf(summary);
    string? address = coinRow.walletAddress;
    time:Utc? capturedAt = coinRow.walletCapturedAt;
    int threshold = settings.coinMonthThreshold;
    int counted = int:max(0, monthPoints);
    return {
        walletsEnabled: settings.coinWalletsEnabled,
        rule: scoring:RULE_MONTHLY_THRESHOLD,
        blockPoints: settings.coinBlockPoints,
        blockCoins: settings.coinBlockCoins,
        schedule: "MONTHLY",
        thresholdPoints: threshold,
        monthPoints: counted,
        pointsToThreshold: int:max(0, threshold - counted),
        conversionDay: settings.coinConversionDay,
        nextConversionOn: scoring:nextConversionDate(now, settings.coinConversionDay),
        heldPoints: held,
        // An old block-rule carry is PAID in the ledger but never became Coins: not converted until the catch-up
        // pays it (and never, if the catch-up closed it below the threshold).
        convertedPoints: int:max(0, summary.paid - coinRow.legacyCarry),
        expiredPoints: int:max(0, summary.expired),
        // Older screens: nothing carries any more, and "toward next" is this month's progress to the threshold.
        carryPoints: 0,
        pointsTowardNext: int:min(counted, threshold),
        coinsReceived: coinRow.coinsReceived,
        wallet: address is string && capturedAt is time:Utc ? walletDto(address, capturedAt) : ()
    };
}

# Current point values per action (`GET /point-values`, every employee): what each activity earns today.
#
# + correlationId - Correlation id
# + return - `{values: {ACTION: points}}`, or problem details
isolated function pointValues(string? correlationId) returns json|ProblemResponse {
    do {
        scoring:PointRule[] rules = check pointRulesNow();
        time:Utc now = time:utcNow();
        map<json> values = {};
        foreach scoring:PointRule r in rules {
            if values.hasKey(r.action) {
                continue;
            }
            scoring:PointRule|types:DomainError current = scoring:ruleInForce(rules, r.action, now);
            if current is scoring:PointRule {
                values[r.action] = current.points;
            } else {
                // Only future versions, say: the screen shows no value, so leave a trace of why.
                log:printWarn("No point rule in force", action = r.action, correlationId = correlationId);
            }
        }
        return {values};
    } on fail error e {
        return failure(e, correlationId, "Point values");
    }
}

// ---- Own posts (ADR-051) ----------------------------------------------------------------------------

# `GET /me/own-posts`: the caller's own posts and the rules a new one must meet, with the weekly limit used.
#
# + employeeId - Caller
# + correlationId - Correlation id
# + return - `{items, rules}`, or problem details
isolated function myOwnPosts(types:EmployeeId employeeId, string? correlationId) returns json|ProblemResponse {
    do {
        Settings settings = check loadSettings();
        sharing:OwnPostView[] posts = check ownPostsOf(employeeId);
        int used = check ownPostsSince(employeeId, time:utcAddSeconds(time:utcNow(), -604800));
        OwnPostRulesDto rules = {
            weeklyLimit: settings.ownPostWeeklyLimit,
            usedThisWeek: used,
            minLength: settings.ownPostMinLength,
            maxLength: sharing:COMMENTARY_MAX_LENGTH,
            requiredText: types:trimToNil(settings.ownPostRequiredText),
            maxPhotos: settings.ownPostMaxPhotos,
            maxMentions: settings.mentionMaxPerPost,
            photoMaxBytes: linkedin:PHOTO_MAX_BYTES,
            photoTypes: [linkedin:PHOTO_JPEG, linkedin:PHOTO_PNG],
            altTextMaxLength: linkedin:PHOTO_ALT_TEXT_MAX_LENGTH
        };
        return {items: from sharing:OwnPostView v in posts select ownPostViewDto(v).toJson(), rules: rules.toJson()};
    } on fail error e {
        return failure(e, correlationId, "My own posts");
    }
}
