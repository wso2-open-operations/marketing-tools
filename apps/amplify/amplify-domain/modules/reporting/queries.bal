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


// The dashboard queries. Pure SQL over views and tables the API role can already read; each one is a small
// indexed aggregate at pilot volume (~830 employees, tens of campaigns). A repost is an engagement with a share
// action (REPOST, REPOST_COMMENTARY, SHARE, SHARE_COMMENTARY): the reactions and comments the engagement sync records
// (V025) are counted on their own and never as reposts. Reach is the latest reading of each in-app share's own post
// (`sharing_engagement_metric`, V028), only for employees who connected Reach, so it is approximate.

import amplify_domain.store;

import ballerina/sql;
import ballerina/time;
import ballerinax/postgresql;

# Campaigns live now.
public type LiveCounts record {|
    # Open now
    int live;
    # Open now and flagged priority
    int livePriority;
    # Open now and closing within seven days
    int closingWithin7Days;
|};

# One campaign and what was recorded against it.
public type CampaignRow record {|
    # Campaign id
    string campaignId;
    # Title
    string title;
    # Category code
    string categoryCode;
    # Category label (the code when the category is gone)
    string categoryLabel;
    # Priority flag
    boolean isPriority;
    # SCHEDULED, OPEN, CLOSED or ARCHIVED
    string status;
    # Opens
    time:Utc opensAt;
    # Closes
    time:Utc closesAt;
    # Active engagements recorded against the campaign
    int reposts;
    # Of those, reposts with the employee's own commentary (`REPOST_COMMENTARY`, `SHARE_COMMENTARY`)
    int repostsWithCommentary;
    # Reactions on the campaign post the engagement sync recorded (employees only)
    int reactions = 0;
    # Comments on the campaign post the engagement sync recorded (employees only)
    int comments = 0;
    # Impressions of the employees' reposts, latest reading of each (approximate: Reach-connected employees only)
    int impressions = 0;
    # Members the employees' reposts reached, summed over the reposts' latest readings (approximate)
    int membersReached = 0;
    # Reposts with a reading
    int measuredReposts = 0;
    # Reactions on the employees' reposts, summed over the reposts' latest readings (approximate, totals only)
    int postReactions = 0;
    # Comments on the employees' reposts (latest readings, approximate)
    int postComments = 0;
    # Reshares of the employees' reposts (latest readings, approximate)
    int postReshares = 0;
|};

# Reactions, comments and reach of the engagements in one period.
public type EngagementTotals record {|
    # Reactions recorded
    int reactions;
    # Comments recorded
    int comments;
    # Impressions of the period's reposts (latest reading of each)
    int impressions;
    # Members the period's reposts reached (sum of the latest readings; the same person may count twice)
    int membersReached;
    # Reposts with a reading
    int measuredReposts;
    # Reactions on the period's measured posts, own posts included (sum of the latest readings)
    int postReactions = 0;
    # Comments on the period's measured posts (sum of the latest readings)
    int postComments = 0;
    # Reshares of the period's measured posts (sum of the latest readings)
    int postReshares = 0;
|};

# Connections by derived state.
public type ConnectionBreakdown record {|
    # Working
    int active;
    # Inside the reminder window
    int expiring;
    # Token past its expiry
    int expired;
    # Needs reconnect for another reason (revoked, token missing)
    int revoked;
|};

# A campaign's announcement as the outbox sees it.
public type Delivery record {|
    # `QUEUED`, `SENT` or `FAILED` (a campaign without an announcement row is left out)
    string status;
    # Outbox attempts so far while queued
    int? attempts;
    # When the card went out
    time:Utc? sentAt;
    # DMs Novera sent the card to, from its last seen count (V023); `()` until counted
    int? recipients = ();
    # Of those, people who have read their chat past the card; `()` until counted
    int? seen = ();
    # When Novera last counted
    time:Utc? seenCheckedAt = ();
|};

# Reposts in one calendar month.
public type MonthCount record {|
    # First day of the month, `YYYY-MM-DD` (UTC)
    string monthStart;
    # Active engagements
    int reposts;
|};

# Reposts per category.
public type CategoryCount record {|
    # Code
    string code;
    # Label
    string label;
    # Active engagements (reposts plus reposts with comments)
    int reposts;
    # Of those, with the employee's own commentary
    int repostsWithCommentary;
|};

# People at each step of the participation funnel.
public type ParticipationCounts record {|
    # Not removed, any state
    int connected;
    # Token past its expiry
    int expired;
    # At least one active engagement
    int reposted;
    # An engagement in the last 30 days
    int active30Days;
|};

# Announcements of campaigns that opened in a window.
public type CardCounts record {|
    # Campaigns that opened in the window
    int total;
    # Card sent
    int sent;
    # Not sent yet, still retrying or waiting
    int queued;
    # Gave up after the retries (admin retry needed)
    int failed;
    # Queued with at least one failed attempt
    int retrying;
|};

# Open campaigns, counted.
#
# + db - Client
# + return - Counts, or an error
public isolated function liveCounts(postgresql:Client db) returns LiveCounts|error {
    return db->queryRow(`
        SELECT count(*)::int AS live,
               count(*) FILTER (WHERE is_priority)::int AS "livePriority",
               count(*) FILTER (WHERE closes_at <= now() + interval '7 days')::int AS "closingWithin7Days"
        FROM campaign_v WHERE status = 'OPEN'`);
}

# Active engagements in a time range.
#
# + db - Client
# + from - Start, inclusive
# + to - End, exclusive
# + return - Count, or an error
public isolated function repostsBetween(postgresql:Client db, time:Utc 'from, time:Utc to) returns int|error {
    string a = time:utcToString('from);
    string b = time:utcToString(to);
    return db->queryRow(`
        SELECT count(*)::int FROM sharing_engagement_v
        WHERE status = 'ACTIVE' AND action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY')
          AND occurred_at >= CAST(${a} AS timestamptz) AND occurred_at < CAST(${b} AS timestamptz)`);
}

# Campaigns that are open or opened in the last `days`, with their repost counts (not archived).
#
# + db - Client
# + days - Look-back
# + limit - Most rows
# + now - Current time
# + return - Campaigns, priority first then newest, or an error
public isolated function campaignRows(postgresql:Client db, int days, int 'limit, time:Utc now) returns CampaignRow[]|error {
    string since = time:utcToString(time:utcAddSeconds(now, -86400d * <decimal>days));
    stream<record {|
        string id;
        string title;
        string category_code;
        string category_label;
        boolean is_priority;
        string status;
        time:Utc opens_at;
        time:Utc closes_at;
        int reposts;
        int with_commentary;
        int reactions;
        int comments;
        int impressions;
        int members_reached;
        int measured;
        int post_reactions;
        int post_comments;
        int post_reshares;
    |}, error?> rows = db->query(`
        SELECT c.id::text AS id, c.title, c.category_code, COALESCE(cat.label, c.category_code) AS category_label,
               c.is_priority, c.status, c.opens_at, c.closes_at, COALESCE(e.n, 0)::int AS reposts, COALESCE(e.c, 0)::int AS with_commentary,
               COALESCE(e.reactions, 0)::int AS reactions, COALESCE(e.comments, 0)::int AS comments,
               COALESCE(r.impressions, 0)::int AS impressions, COALESCE(r.members_reached, 0)::int AS members_reached,
               COALESCE(r.measured, 0)::int AS measured, COALESCE(r.reactions, 0)::int AS post_reactions,
               COALESCE(r.comments, 0)::int AS post_comments, COALESCE(r.reshares, 0)::int AS post_reshares
        FROM campaign_v c
        LEFT JOIN campaign_category cat ON cat.code = c.category_code
        LEFT JOIN (SELECT campaign_id, count(*) FILTER (WHERE action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY')) AS n,
                          count(*) FILTER (WHERE action IN ('REPOST_COMMENTARY', 'SHARE_COMMENTARY')) AS c,
                          count(*) FILTER (WHERE action = 'REACTION') AS reactions,
                          count(*) FILTER (WHERE action = 'COMMENT') AS comments
                   FROM sharing_engagement_v WHERE status = 'ACTIVE'
                   GROUP BY campaign_id) e ON e.campaign_id = c.id
        LEFT JOIN (SELECT e.campaign_id, sum(m.impressions) AS impressions, sum(m.members_reached) AS members_reached,
                          count(*) AS measured, sum(m.reactions) AS reactions, sum(m.comments) AS comments,
                          sum(m.reshares) AS reshares
                   FROM (SELECT DISTINCT ON (engagement_id) engagement_id, impressions, members_reached, reactions,
                                comments, reshares
                         FROM sharing_engagement_metric ORDER BY engagement_id, captured_on DESC) m
                   JOIN sharing_engagement_v e ON e.id = m.engagement_id AND e.status = 'ACTIVE'
                   GROUP BY e.campaign_id) r ON r.campaign_id = c.id
        WHERE c.archived_at IS NULL AND c.status IN ('OPEN', 'CLOSED')
          AND (c.status = 'OPEN' OR c.opens_at >= CAST(${since} AS timestamptz))
        ORDER BY c.is_priority DESC, c.opens_at DESC, c.id
        LIMIT ${'limit}`);
    return from var r in rows
        select {
            campaignId: r.id,
            title: r.title,
            categoryCode: r.category_code,
            categoryLabel: r.category_label,
            isPriority: r.is_priority,
            status: r.status,
            opensAt: r.opens_at,
            closesAt: r.closes_at,
            reposts: r.reposts,
            repostsWithCommentary: r.with_commentary,
            reactions: r.reactions,
            comments: r.comments,
            impressions: r.impressions,
            membersReached: r.members_reached,
            measuredReposts: r.measured,
            postReactions: r.post_reactions,
            postComments: r.post_comments,
            postReshares: r.post_reshares
        };
}

# Connections by state. `expired` is the token being past its expiry; `revoked` is every other reason the
# derived state says reconnect.
#
# + db - Client
# + return - Counts, or an error
public isolated function connectionBreakdown(postgresql:Client db) returns ConnectionBreakdown|error {
    return db->queryRow(`
        SELECT count(*) FILTER (WHERE status = 'ACTIVE')::int AS active,
               count(*) FILTER (WHERE status = 'EXPIRING')::int AS expiring,
               count(*) FILTER (WHERE status = 'NEEDS_RECONNECT' AND access_expires_at <= now())::int AS expired,
               count(*) FILTER (WHERE status = 'NEEDS_RECONNECT' AND access_expires_at > now())::int AS revoked
        FROM connection_member_connection_v WHERE status <> 'REMOVED'`);
}

# Announcement delivery by campaign: the card's state and how many times the outbox has tried.
#
# + db - Client
# + campaignIds - Campaigns
# + return - Delivery by campaign id (campaigns without an announcement row are left out), or an error
public isolated function deliveryOf(postgresql:Client db, string[] campaignIds) returns map<Delivery>|error {
    string ids = store:arrayLiteral(campaignIds);
    stream<record {|string campaign_id; string status; int? attempts; time:Utc? sent_at; int? novera_recipients;
            int? novera_seen; time:Utc? novera_checked_at;|}, error?> rows = db->query(`
        SELECT a.campaign_id::text AS campaign_id, a.status, o.attempts, a.sent_at, a.novera_recipients,
               a.novera_seen, a.novera_checked_at
        FROM announcement_v a
        LEFT JOIN messaging_outbox o ON o.id = a.outbox_id
        WHERE a.campaign_id = ANY (CAST(${ids} AS uuid[]))`);
    map<Delivery> result = {};
    check from var r in rows
        do {
            result[r.campaign_id] = {status: r.status, attempts: r.status == "QUEUED" ? r.attempts : (), sentAt: r.sent_at,
                recipients: r.novera_recipients, seen: r.novera_seen, seenCheckedAt: r.novera_checked_at};
        };
    return result;
}

# Cards for campaigns that opened in a window: sent, still queued (and retrying), or failed for good.
#
# + db - Client
# + since - Window start
# + return - Counts, or an error
public isolated function cardCounts(postgresql:Client db, time:Utc since) returns CardCounts|error {
    string s = time:utcToString(since);
    return db->queryRow(`
        SELECT count(*)::int AS total,
               count(*) FILTER (WHERE a.status = 'SENT')::int AS sent,
               count(*) FILTER (WHERE a.status = 'FAILED')::int AS failed,
               count(*) FILTER (WHERE a.status IS DISTINCT FROM 'SENT' AND a.status IS DISTINCT FROM 'FAILED')::int AS queued,
               count(*) FILTER (WHERE a.status = 'QUEUED' AND COALESCE(o.attempts, 0) > 0)::int AS retrying
        FROM campaign_v c
        LEFT JOIN announcement_v a ON a.campaign_id = c.id
        LEFT JOIN messaging_outbox o ON o.id = a.outbox_id
        WHERE c.archived_at IS NULL AND c.opens_at <= now() AND c.opens_at >= CAST(${s} AS timestamptz)`);
}

# A campaign's reposts by day since it opened (day 1 = the first 24 hours), days 1 to `days`.
#
# + db - Client
# + campaignId - Campaign
# + days - Number of days
# + return - One count per day, zero-filled, or an error
public isolated function repostsByDay(postgresql:Client db, string campaignId, int days) returns int[]|error {
    stream<record {|int day; int n;|}, error?> rows = db->query(`
        SELECT (floor(extract(epoch FROM (e.occurred_at - c.opens_at)) / 86400)::int + 1) AS day, count(*)::int AS n
        FROM sharing_engagement_v e
        JOIN campaign c ON c.id = e.campaign_id
        WHERE e.status = 'ACTIVE' AND e.action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY') AND e.campaign_id = CAST(${campaignId} AS uuid)
        GROUP BY 1`);
    int[] counts = [];
    foreach int _ in 0 ..< days {
        counts.push(0);
    }
    check from var r in rows
        do {
            if r.day >= 1 && r.day <= days {
                counts[r.day - 1] = r.n;
            }
        };
    return counts;
}

# Reposts by category since a time.
#
# + db - Client
# + since - Start
# + return - Categories with reposts, most first, or an error
public isolated function repostsByCategory(postgresql:Client db, time:Utc since) returns CategoryCount[]|error {
    string s = time:utcToString(since);
    stream<record {|string code; string label; int n; int commented;|}, error?> rows = db->query(`
        SELECT c.category_code AS code, COALESCE(cat.label, c.category_code) AS label, count(*)::int AS n,
               count(*) FILTER (WHERE e.action IN ('REPOST_COMMENTARY', 'SHARE_COMMENTARY'))::int AS commented
        FROM sharing_engagement_v e
        JOIN campaign c ON c.id = e.campaign_id
        LEFT JOIN campaign_category cat ON cat.code = c.category_code
        WHERE e.status = 'ACTIVE' AND e.action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY') AND e.occurred_at >= CAST(${s} AS timestamptz)
        GROUP BY c.category_code, cat.label
        ORDER BY n DESC, label`);
    return from var r in rows
        select {code: r.code, label: r.label, reposts: r.n, repostsWithCommentary: r.commented};
}

# People at each step of the participation funnel.
#
# + db - Client
# + return - Counts, or an error
public isolated function participationCounts(postgresql:Client db) returns ParticipationCounts|error {
    return db->queryRow(`
        SELECT (SELECT count(*) FROM connection_member_connection_v WHERE status <> 'REMOVED')::int AS connected,
               (SELECT count(*) FROM connection_member_connection_v
                WHERE status = 'NEEDS_RECONNECT' AND access_expires_at <= now())::int AS expired,
               (SELECT count(DISTINCT employee_id) FROM sharing_engagement_v
                WHERE status = 'ACTIVE' AND action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY'))::int AS reposted,
               (SELECT count(DISTINCT employee_id) FROM sharing_engagement_v
                WHERE status = 'ACTIVE' AND action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY')
                  AND occurred_at >= now() - interval '30 days')::int AS "active30Days"`);
}

# Reposts per calendar month (UTC) for the last `months` months, zero-filled, oldest first.
#
# + db - Client
# + months - Number of months
# + return - One row per month, or an error
public isolated function monthlyReposts(postgresql:Client db, int months) returns MonthCount[]|error {
    stream<record {|string month_start; int n;|}, error?> rows = db->query(`
        SELECT to_char(m.month_start, 'YYYY-MM-DD') AS month_start, count(e.id)::int AS n
        FROM generate_series(date_trunc('month', now() AT TIME ZONE 'UTC') - make_interval(months => CAST(${months - 1} AS int)),
                             date_trunc('month', now() AT TIME ZONE 'UTC'), interval '1 month') AS m(month_start)
        LEFT JOIN sharing_engagement_v e
               ON e.status = 'ACTIVE' AND e.action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY')
              AND date_trunc('month', e.occurred_at AT TIME ZONE 'UTC') = m.month_start
        GROUP BY m.month_start ORDER BY m.month_start`);
    return from var r in rows
        select {monthStart: r.month_start, reposts: r.n};
}

# People with at least one active engagement.
#
# + db - Client
# + return - Count, or an error
public isolated function repostingPeople(postgresql:Client db) returns int|error {
    return db->queryRow(`SELECT count(DISTINCT employee_id)::int FROM sharing_engagement_v
                         WHERE status = 'ACTIVE' AND action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY')`);
}

# Points awarded in a month (employee_points_monthly).
#
# + db - Client
# + month - `YYYY-MM-01`
# + return - Points this month, or an error
public isolated function pointsInMonth(postgresql:Client db, string month) returns int|error {
    return db->queryRow(`
        SELECT COALESCE(sum(points), 0)::int FROM recognition_employee_points_monthly
        WHERE month = CAST(${month} AS date)`);
}

# Points awarded this calendar month and year (UTC), summed from the ledger (reversals and
# adjustments included, so it matches the standings).
public type PointsAwarded record {|
    # Since the 1st, UTC
    int month;
    # Since 1 January, UTC
    int year;
|};

# Points awarded this month and year.
#
# + db - Client
# + return - Sums, or an error
public isolated function pointsAwarded(postgresql:Client db) returns PointsAwarded|error {
    return db->queryRow(`
        SELECT COALESCE(sum(points) FILTER (WHERE created_at >= date_trunc('month', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'), 0)::int AS month,
               COALESCE(sum(points) FILTER (WHERE created_at >= date_trunc('year', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'), 0)::int AS year
        FROM scoring_points_ledger
        WHERE created_at >= date_trunc('year', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'`);
}

# Active reposts with the employee's own commentary in a time range.
#
# + db - Client
# + from - Start, inclusive
# + to - End, exclusive
# + return - Count, or an error
public isolated function commentaryRepostsBetween(postgresql:Client db, time:Utc 'from, time:Utc to) returns int|error {
    string a = time:utcToString('from);
    string b = time:utcToString(to);
    return db->queryRow(`
        SELECT count(*)::int FROM sharing_engagement_v
        WHERE status = 'ACTIVE' AND action IN ('REPOST_COMMENTARY', 'SHARE_COMMENTARY')
          AND occurred_at >= CAST(${a} AS timestamptz) AND occurred_at < CAST(${b} AS timestamptz)`);
}

# A campaign's card as Marketing posted it: the text and picture the popup shows.
public type CampaignCard record {|
    # Short text under the title
    string? summary;
    # Picture
    string? imageUrl;
    # Link to the post on LinkedIn
    string? resourceUrl;
    # LinkedIn resource URN (the link is built from it when there is no URL)
    string resourceUrn;
|};

# One person who reposted a campaign.
public type Reposter record {|
    # Employee id
    string employeeId;
    # Name as Amplify recorded it (the id when it never did; the UI looks the person up in the directory)
    string displayName;
    # Work email, the key to the people directory
    string? email;
    # Whether the repost carries the employee's own comment
    boolean withCommentary;
|};

# A campaign's card.
#
# + db - Client
# + campaignId - Campaign
# + return - The card, `()` when the campaign is gone, or an error
public isolated function campaignCard(postgresql:Client db, string campaignId) returns CampaignCard?|error {
    stream<CampaignCard, error?> rows = db->query(`
        SELECT summary, image_url AS "imageUrl", resource_url AS "resourceUrl", resource_urn AS "resourceUrn"
        FROM campaign WHERE id = CAST(${campaignId} AS uuid)`);
    CampaignCard[] found = check from CampaignCard r in rows
        select r;
    return found.length() > 0 ? found[0] : ();
}

# Everyone with an active repost of a campaign, plain reposts and reposts with comments, by name.
#
# + db - Client
# + campaignId - Campaign
# + return - One row per person and action, or an error
public isolated function campaignReposters(postgresql:Client db, string campaignId) returns Reposter[]|error {
    stream<record {|string employee_id; string display_name; string? email; boolean commented;|}, error?> rows = db->query(`
        SELECT e.employee_id, COALESCE(p.display_name, st.display_name, e.employee_id) AS display_name,
               COALESCE(p.email::text, st.email::text) AS email,
               e.action IN ('REPOST_COMMENTARY', 'SHARE_COMMENTARY') AS commented
        FROM sharing_engagement_v e
        LEFT JOIN identity_employee p ON p.employee_id = e.employee_id
        LEFT JOIN recognition_standing st ON st.employee_id = e.employee_id AND st.period_key = 'ALL'
        WHERE e.status = 'ACTIVE' AND e.action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY') AND e.campaign_id = CAST(${campaignId} AS uuid)
        ORDER BY lower(COALESCE(p.display_name, st.display_name, e.employee_id)), e.employee_id
        LIMIT 2000`);
    return from var r in rows
        select {employeeId: r.employee_id, displayName: r.display_name, email: r.email, withCommentary: r.commented};
}

# One person's part in a campaign, for the Post detail table: their repost, whether they reacted to or commented
# on the campaign post (the sync records at most one of each per person), and the latest LinkedIn totals on their
# repost when they connected Reach (#2676: Reach consent covers the dashboard roles seeing these per person).
public type CampaignMember record {|
    # Employee id
    string employeeId;
    # Name as Amplify recorded it (the id when it never did; the UI looks the person up in the directory)
    string displayName;
    # Work email, the people directory key; only for people who reposted (the population the board already listed),
    # `()` for someone who only reacted or commented
    string? email;
    # REPOST, REPOST_COMMENTARY, SHARE or SHARE_COMMENTARY (the one with comments when there are both); `()` when the
    # person only reacted or commented
    string? action;
    # The person's own post (the activity URN of the repost `action` names), `()` when not known
    string? postUrn;
    # Reacted to the campaign post
    boolean reacted;
    # Commented on the campaign post
    boolean commented;
    # LinkedIn's latest totals on the person's repost (the one `action` names), `()` when it has no reading (no Reach
    # connection, or not measured yet)
    PostMetrics? shareMetrics = ();
|};

# Most people `campaignMembers` returns.
public const int CAMPAIGN_MEMBERS_CAP = 2000;

# The people with an active engagement on a campaign, and whether the list was cut at the cap.
public type CampaignMembers record {|
    # One row per person: everyone who reposted first, then those who only reacted or commented, each by name
    CampaignMember[] members;
    # More people engaged than `CAMPAIGN_MEMBERS_CAP`
    boolean truncated;
|};

# Everyone with an active engagement on a campaign (a repost, a reaction or a comment), one row each. Reposters come
# first, so the cap never drops a reposter for someone who only reacted; then by name. Capped at
# `CAMPAIGN_MEMBERS_CAP`.
#
# + db - Client
# + campaignId - Campaign
# + return - The rows and whether they were cut, or an error
public isolated function campaignMembers(postgresql:Client db, string campaignId) returns CampaignMembers|error {
    stream<record {|string employee_id; string display_name; string? email; string? action; string? post_urn;
            boolean reacted; boolean commented; int? impressions; int? members_reached; int? reactions;
            int? comments; int? reshares; string? measured_on;|}, error?> rows = db->query(`
        WITH per AS (
            SELECT e.employee_id,
                   (array_agg(e.action ORDER BY e.action IN ('REPOST_COMMENTARY', 'SHARE_COMMENTARY') DESC, e.occurred_at)
                        FILTER (WHERE e.action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY')))[1] AS action,
                   (array_agg(e.activity_urn ORDER BY e.action IN ('REPOST_COMMENTARY', 'SHARE_COMMENTARY') DESC, e.occurred_at)
                        FILTER (WHERE e.action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY')))[1] AS post_urn,
                   (array_agg(e.id ORDER BY e.action IN ('REPOST_COMMENTARY', 'SHARE_COMMENTARY') DESC, e.occurred_at)
                        FILTER (WHERE e.action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY')))[1] AS engagement_id,
                   bool_or(e.action = 'REACTION') AS reacted,
                   bool_or(e.action = 'COMMENT') AS commented
            FROM sharing_engagement_v e
            WHERE e.status = 'ACTIVE' AND e.campaign_id = CAST(${campaignId} AS uuid)
              AND e.action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY', 'REACTION', 'COMMENT')
            GROUP BY e.employee_id)
        SELECT per.employee_id, COALESCE(p.display_name, st.display_name, per.employee_id) AS display_name,
               CASE WHEN per.action IS NOT NULL THEN COALESCE(p.email::text, st.email::text) END AS email,
               per.action, per.post_urn, per.reacted, per.commented,
               lm.impressions, lm.members_reached, lm.reactions, lm.comments, lm.reshares, lm.measured_on
        FROM per
        LEFT JOIN LATERAL (SELECT m.impressions, m.members_reached, m.reactions, m.comments, m.reshares,
                                  to_char(m.captured_on, 'YYYY-MM-DD') AS measured_on
                           FROM sharing_engagement_metric m
                           WHERE m.engagement_id = per.engagement_id
                           ORDER BY m.captured_on DESC LIMIT 1) lm ON true
        LEFT JOIN identity_employee p ON p.employee_id = per.employee_id
        LEFT JOIN recognition_standing st ON st.employee_id = per.employee_id AND st.period_key = 'ALL'
        ORDER BY per.action IS NULL, lower(COALESCE(p.display_name, st.display_name, per.employee_id)), per.employee_id
        LIMIT ${CAMPAIGN_MEMBERS_CAP + 1}`);
    CampaignMember[] members = check from var r in rows
        select {employeeId: r.employee_id, displayName: r.display_name, email: r.email, action: r.action,
            postUrn: r.post_urn, reacted: r.reacted, commented: r.commented, shareMetrics: postMetricsRow(r)};
    boolean truncated = members.length() > CAMPAIGN_MEMBERS_CAP;
    return {members: truncated ? members.slice(0, CAMPAIGN_MEMBERS_CAP) : members, truncated};
}

# A member row's reading, when it has one (the metric columns are all set or all null).
#
# + r - The row's metric columns
# + return - The reading, or `()`
isolated function postMetricsRow(record {int? impressions; int? members_reached; int? reactions; int? comments;
        int? reshares; string? measured_on;} r) returns PostMetrics? {
    int? impressions = r.impressions;
    int? membersReached = r.members_reached;
    int? reactions = r.reactions;
    int? comments = r.comments;
    int? reshares = r.reshares;
    string? measuredOn = r.measured_on;
    if impressions is () || membersReached is () || reactions is () || comments is () || reshares is ()
            || measuredOn is () {
        return ();
    }
    return {impressions, membersReached, reactions, comments, reshares, measuredOn};
}

# One line of the raw-data export: a fact the dashboards count, in a fixed set of columns.
public type ExportRow record {|
    # `ENGAGEMENT`, `SHARE_REQUEST`, `POINTS`, `CAMPAIGN` or `CONNECTION`
    string recordType;
    # When it happened (UTC, ISO 8601)
    string occurredAt;
    # Campaign id, when the fact belongs to one
    string? campaignId;
    # Campaign title
    string? campaignTitle;
    # Campaign category label
    string? category;
    # Campaign priority flag
    boolean? isPriority;
    # Employee id
    string? employeeId;
    # Employee name
    string? employeeName;
    # Employee email
    string? employeeEmail;
    # Repost kind or points action
    string? action;
    # State of the row (ACTIVE, DELETED, PUBLISHED, FAILED, QUEUED, HELD, OPEN, SENT, ACTIVE and so on)
    string? status;
    # Points, for ledger rows
    int? points;
    # Anything else worth a column: failure reason, source type, closing time, token expiry
    string? detail;
    # Reactions on the campaign post (CAMPAIGN rows)
    int? reactions = ();
    # Comments on the campaign post (CAMPAIGN rows)
    int? comments = ();
    # Members reached: the share's latest reading (ENGAGEMENT rows) or the campaign's reposts summed (CAMPAIGN rows);
    # approximate, Reach-connected employees only
    int? reach = ();
    # LinkedIn's reaction total on the employee's post: the share's or own post's latest reading (ENGAGEMENT rows) or
    # the campaign's reposts summed (CAMPAIGN rows); approximate, like `reach`
    int? postReactions = ();
    # LinkedIn's comment total on the employee's post (as `postReactions`)
    int? postComments = ();
    # LinkedIn's reshare total of the employee's post (as `postReactions`)
    int? postReshares = ();
|};

# The raw rows behind every board for a date range, oldest first: engagements, share attempts, points ledger
# rows, campaigns opened and connections made. `from` is inclusive, `to` exclusive, both UTC.
#
# + db - Client
# + from - First moment
# + to - First moment not included
# + return - Rows, or an error
public isolated function exportRows(postgresql:Client db, time:Utc 'from, time:Utc to) returns ExportRow[]|error {
    string a = time:utcToString('from);
    string b = time:utcToString(to);
    stream<ExportRow, error?> rows = db->query(`
        WITH latest AS (
            SELECT DISTINCT ON (engagement_id) engagement_id, members_reached, reactions, comments, reshares
            FROM sharing_engagement_metric ORDER BY engagement_id, captured_on DESC)
        SELECT x."recordType", x."occurredAt", x."campaignId", x."campaignTitle", x.category, x."isPriority", x."employeeId",
               x."employeeName", x."employeeEmail", x.action, x.status, x.points, x.detail, x.reactions, x.comments, x.reach,
               x."postReactions", x."postComments", x."postReshares"
        FROM (
            SELECT 'ENGAGEMENT' AS "recordType", to_char(e.occurred_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') AS "occurredAt",
                   e.campaign_id::text AS "campaignId", c.title AS "campaignTitle", COALESCE(cat.label, c.category_code) AS category,
                   c.is_priority AS "isPriority", e.employee_id AS "employeeId", p.display_name AS "employeeName",
                   p.email::text AS "employeeEmail", e.action, e.status, NULL::int AS points, NULL::text AS detail,
                   NULL::int AS reactions, NULL::int AS comments, lt.members_reached AS reach,
                   lt.reactions AS "postReactions", lt.comments AS "postComments", lt.reshares AS "postReshares",
                   e.occurred_at AS sort_at
            FROM sharing_engagement_v e
            LEFT JOIN latest lt ON lt.engagement_id = e.id
            LEFT JOIN campaign c ON c.id = e.campaign_id
            LEFT JOIN campaign_category cat ON cat.code = c.category_code
            LEFT JOIN identity_employee p ON p.employee_id = e.employee_id
            WHERE e.occurred_at >= CAST(${a} AS timestamptz) AND e.occurred_at < CAST(${b} AS timestamptz)
          UNION ALL
            SELECT 'SHARE_REQUEST', to_char(s.requested_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
                   s.campaign_id::text, c.title, COALESCE(cat.label, c.category_code), c.is_priority,
                   s.employee_id, p.display_name, p.email::text, s.kind, s.status, NULL, s.failure_reason, NULL, NULL, NULL,
                   NULL, NULL, NULL, s.requested_at
            FROM sharing_share_request_v s
            LEFT JOIN campaign c ON c.id = s.campaign_id
            LEFT JOIN campaign_category cat ON cat.code = c.category_code
            LEFT JOIN identity_employee p ON p.employee_id = s.employee_id
            WHERE s.requested_at >= CAST(${a} AS timestamptz) AND s.requested_at < CAST(${b} AS timestamptz)
          UNION ALL
            SELECT 'POINTS', to_char(l.created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
                   l.campaign_id::text, c.title, COALESCE(cat.label, c.category_code), c.is_priority,
                   l.employee_id, p.display_name, p.email::text, l.action, l.status, l.points, l.source_type, NULL, NULL, NULL,
                   NULL, NULL, NULL, l.created_at
            FROM scoring_points_ledger l
            LEFT JOIN campaign c ON c.id = l.campaign_id
            LEFT JOIN campaign_category cat ON cat.code = c.category_code
            LEFT JOIN identity_employee p ON p.employee_id = l.employee_id
            WHERE l.created_at >= CAST(${a} AS timestamptz) AND l.created_at < CAST(${b} AS timestamptz)
          UNION ALL
            SELECT 'CAMPAIGN', to_char(c.opens_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
                   c.id::text, c.title, COALESCE(cat.label, c.category_code), c.is_priority,
                   NULL, NULL, NULL, NULL, c.status, NULL,
                   'closes ' || to_char(c.closes_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') || '; card ' || COALESCE(a.status, 'NONE'),
                   COALESCE(ce.reactions, 0)::int, COALESCE(ce.comments, 0)::int, ce.reach::int,
                   ce.post_reactions::int, ce.post_comments::int, ce.post_reshares::int, c.opens_at
            FROM campaign_v c
            LEFT JOIN campaign_category cat ON cat.code = c.category_code
            LEFT JOIN announcement_v a ON a.campaign_id = c.id
            LEFT JOIN (SELECT e.campaign_id, count(*) FILTER (WHERE e.action = 'REACTION') AS reactions,
                              count(*) FILTER (WHERE e.action = 'COMMENT') AS comments, sum(lt.members_reached) AS reach,
                              sum(lt.reactions) AS post_reactions, sum(lt.comments) AS post_comments,
                              sum(lt.reshares) AS post_reshares
                       FROM sharing_engagement_v e
                       LEFT JOIN latest lt ON lt.engagement_id = e.id
                       WHERE e.status = 'ACTIVE'
                       GROUP BY e.campaign_id) ce ON ce.campaign_id = c.id
            WHERE c.opens_at >= CAST(${a} AS timestamptz) AND c.opens_at < CAST(${b} AS timestamptz)
          UNION ALL
            SELECT 'CONNECTION', to_char(m.connected_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
                   NULL, NULL, NULL, NULL, m.employee_id, p.display_name, p.email::text, NULL, m.status, NULL,
                   'token expires ' || to_char(m.access_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
                   NULL, NULL, NULL, NULL, NULL, NULL, m.connected_at
            FROM connection_member_connection_v m
            LEFT JOIN identity_employee p ON p.employee_id = m.employee_id
            WHERE m.connected_at >= CAST(${a} AS timestamptz) AND m.connected_at < CAST(${b} AS timestamptz)
        ) x
        ORDER BY x.sort_at, x."recordType", x."employeeId"
        LIMIT 200000`);
    return from ExportRow r in rows
        select r;
}

# One person's name and what they reposted, for the person popup on the dashboards.
public type PersonPost record {|
    # Campaign id
    string campaignId;
    # Title
    string title;
    # Category code
    string categoryCode;
    # Category label
    string categoryLabel;
    # Priority flag
    boolean isPriority;
    # Opens
    time:Utc opensAt;
    # Closes
    time:Utc closesAt;
    # 1 when the person reposted it plainly
    int reposts;
    # 1 when the person reposted it with their own comment
    int repostsWithCommentary;
    # Points the person earned on it, from the ledger (reversals and adjustments on the post included)
    int points;
|};

# A person as Amplify knows them.
public type PersonIdentity record {|
    # Employee id
    string employeeId;
    # Name (the id when Amplify never recorded one)
    string displayName;
    # Work email
    string? email;
|};

# A person's name and email, `()` when Amplify has never seen the id.
#
# + db - Client
# + employeeId - Employee id
# + return - The person, `()`, or an error
public isolated function personIdentity(postgresql:Client db, string employeeId) returns PersonIdentity?|error {
    stream<PersonIdentity, error?> rows = db->query(`
        SELECT x.employee_id AS "employeeId", COALESCE(p.display_name, st.display_name, x.employee_id) AS "displayName",
               COALESCE(p.email::text, st.email::text) AS email
        FROM (SELECT ${employeeId}::text AS employee_id) x
        LEFT JOIN identity_employee p ON p.employee_id = x.employee_id
        LEFT JOIN recognition_standing st ON st.employee_id = x.employee_id AND st.period_key = 'ALL'
        WHERE p.employee_id IS NOT NULL OR st.employee_id IS NOT NULL
           OR EXISTS (SELECT 1 FROM sharing_engagement_v e WHERE e.employee_id = x.employee_id)`);
    PersonIdentity[] found = check from PersonIdentity r in rows
        select r;
    return found.length() > 0 ? found[0] : ();
}

# The posts a person has an active repost of, newest first.
#
# + db - Client
# + employeeId - Employee id
# + return - One row per campaign, or an error
public isolated function personPosts(postgresql:Client db, string employeeId) returns PersonPost[]|error {
    stream<record {|string id; string title; string category_code; string category_label; boolean is_priority;
            time:Utc opens_at; time:Utc closes_at; int plain; int commented; int points;|}, error?> rows = db->query(`
        SELECT c.id::text AS id, c.title, c.category_code, COALESCE(cat.label, c.category_code) AS category_label,
               c.is_priority, c.opens_at, c.closes_at,
               count(*) FILTER (WHERE e.action NOT IN ('REPOST_COMMENTARY', 'SHARE_COMMENTARY'))::int AS plain,
               count(*) FILTER (WHERE e.action IN ('REPOST_COMMENTARY', 'SHARE_COMMENTARY'))::int AS commented,
               COALESCE(max(pts.points), 0)::int AS points
        FROM sharing_engagement_v e
        JOIN campaign c ON c.id = e.campaign_id
        LEFT JOIN campaign_category cat ON cat.code = c.category_code
        LEFT JOIN (SELECT campaign_id, sum(points) AS points FROM scoring_points_ledger
                   WHERE employee_id = ${employeeId} AND campaign_id IS NOT NULL GROUP BY campaign_id) pts
               ON pts.campaign_id = c.id
        WHERE e.status = 'ACTIVE' AND e.action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY') AND e.employee_id = ${employeeId}
        GROUP BY c.id, c.title, c.category_code, cat.label, c.is_priority, c.opens_at, c.closes_at
        ORDER BY c.opens_at DESC, c.id
        LIMIT 200`);
    return from var r in rows
        select {
            campaignId: r.id, title: r.title, categoryCode: r.category_code, categoryLabel: r.category_label,
            isPriority: r.is_priority, opensAt: r.opens_at, closesAt: r.closes_at, reposts: r.plain,
            repostsWithCommentary: r.commented, points: r.points
        };
}

# One own post a person wrote in Amplify and Amplify published (ADR-051), for the person popup.
public type PersonOwnPost record {|
    # When it was published
    time:Utc publishedAt;
    # The post on LinkedIn (`activity_urn` of its `OWN_POST` engagement), `()` when not recorded
    string? postUrn;
    # Photos attached (V036 `images`)
    int photoCount;
|};

# A person's published own posts that are still active (not deleted on LinkedIn, not removed by the PO), newest
# first. Never the text: it is cleared once published.
#
# + db - Client
# + employeeId - Employee id
# + return - Posts, at most 200, or an error
public isolated function personOwnPosts(postgresql:Client db, string employeeId) returns PersonOwnPost[]|error {
    stream<record {|time:Utc occurred_at; string? activity_urn; int photo_count;|}, error?> rows = db->query(`
        SELECT e.occurred_at, e.activity_urn, COALESCE(jsonb_array_length(r.images), 0)::int AS photo_count
        FROM sharing_engagement_v e
        LEFT JOIN sharing_share_request r ON r.engagement_id = e.id
        WHERE e.status = 'ACTIVE' AND e.action = 'OWN_POST' AND e.employee_id = ${employeeId}
        ORDER BY e.occurred_at DESC, e.id
        LIMIT 200`);
    return from var r in rows
        select {publishedAt: r.occurred_at, postUrn: r.activity_urn, photoCount: r.photo_count};
}

# The LinkedIn post of each own-post engagement among `engagementIds` (the ledger rows of `OWN_POST` point to their
# engagement), for the history's "Your post" link.
#
# + db - Client
# + engagementIds - Engagement ids (uuids as text); others are ignored
# + return - Engagement id -> post URN, only for `OWN_POST` engagements that recorded one
public isolated function ownPostUrnsOf(postgresql:Client db, string[] engagementIds) returns map<string>|error {
    map<string> found = {};
    if engagementIds.length() == 0 {
        return found;
    }
    stream<record {|string id; string activity_urn;|}, error?> rows = db->query(sql:queryConcat(`
        SELECT id::text AS id, activity_urn FROM sharing_engagement
        WHERE action = 'OWN_POST' AND activity_urn IS NOT NULL AND id::text IN (`,
            sql:arrayFlattenQuery(engagementIds), `)`));
    check from var r in rows
        do {
            found[r.id] = r.activity_urn;
        };
    return found;
}

# The latest LinkedIn analytics reading of one of an employee's posts (a share or an own post), for their history.
public type PostMetrics record {|
    # Times the post was shown
    int impressions;
    # Unique members it reached
    int membersReached;
    # Reactions on it
    int reactions;
    # Comments on it
    int comments;
    # Reshares of it
    int reshares;
    # UTC day of the reading, `YYYY-MM-DD`
    string measuredOn;
|};

# The latest reading of each of these engagements' posts (Reach-connected employees' shares and own posts).
#
# + db - Client
# + engagementIds - Engagement ids (a page of history)
# + return - Engagement id -> its latest reading, only for engagements with one
public isolated function postMetricsOf(postgresql:Client db, string[] engagementIds) returns map<PostMetrics>|error {
    map<PostMetrics> found = {};
    if engagementIds.length() == 0 {
        return found;
    }
    stream<record {|string id; *PostMetrics;|}, error?> rows = db->query(sql:queryConcat(`
        SELECT DISTINCT ON (engagement_id) engagement_id::text AS id, impressions, members_reached AS "membersReached",
               reactions, comments, reshares, to_char(captured_on, 'YYYY-MM-DD') AS "measuredOn"
        FROM sharing_engagement_metric
        WHERE engagement_id::text IN (`, sql:arrayFlattenQuery(engagementIds), `)
        ORDER BY engagement_id, captured_on DESC`));
    check from var r in rows
        do {
            found[r.id] = {impressions: r.impressions, membersReached: r.membersReached, reactions: r.reactions,
                comments: r.comments, reshares: r.reshares, measuredOn: r.measuredOn};
        };
    return found;
}

# Points a person earned since the 1st of this month (UTC), from the ledger. Adjustments and reversals count, so it
# matches their standing.
#
# + db - Client
# + employeeId - Employee id
# + return - Points, or an error
public isolated function personPointsThisMonth(postgresql:Client db, string employeeId) returns int|error {
    return db->queryRow(`
        SELECT COALESCE(sum(points), 0)::int FROM scoring_points_ledger
        WHERE employee_id = ${employeeId}
          AND created_at >= date_trunc('month', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'`);
}

# One employee's own post, for the Own posts board and its CSV: written in Amplify and published (an `OWN_POST`
# engagement, ADR-051) or written on LinkedIn and approved by the PO team (an approved own-post submission).
public type OwnPostRow record {|
    # The own post's id: its engagement (written in Amplify) or its submission (approved)
    string reference;
    # Employee id
    string employeeId;
    # Display name, `()` when the person was erased or never named
    string? name;
    # When it was published (written in Amplify) or submitted (approved submission)
    time:Utc postedAt;
    # Category the author chose (V042), `()` when none
    string? categoryCode;
    # The category's label, else its code
    string? categoryLabel;
    # The post on LinkedIn: `https://www.linkedin.com/feed/update/<urn>` or the submitted link; `()` when not recorded
    string? postUrl;
    # `ACTIVE`, or `REMOVED` when deleted on LinkedIn or removed by the PO team
    string status;
    # Points it earned, after any reversal
    int points;
    # LinkedIn's latest reading of the post (Reach-connected authors only); `()` when never measured
    PostMetrics? metrics;
|};

# Own posts since a time, newest first: in-app own posts (with LinkedIn's latest reading when the author connected
# Reach) and approved own-post submissions (never measured: Amplify has no LinkedIn id for them). Points are the net
# of the post's awards and their reversals. Never the post text: it is cleared once published.
#
# + db - Client
# + since - Window start (inclusive)
# + 'limit - Most rows returned
# + return - Rows, or an error
public isolated function ownPostsSince(postgresql:Client db, time:Utc since, int 'limit) returns OwnPostRow[]|error {
    string a = time:utcToString(since);
    stream<record {|string reference; string employee_id; string? name; time:Utc posted_at; string? category_code;
            string? category_label; string? post_url; string status; int points; int? impressions;
            int? members_reached; int? reactions; int? comments; int? reshares; string? measured_on;|}, error?> rows =
        db->query(`
        WITH latest AS (
            SELECT DISTINCT ON (engagement_id) engagement_id, impressions, members_reached, reactions, comments,
                   reshares, captured_on
            FROM sharing_engagement_metric ORDER BY engagement_id, captured_on DESC),
        awards AS (
            SELECT l.source_id, sum(l.points + COALESCE(rv.points, 0)) AS points,
                   bool_or(rv.reference IS NOT NULL) AS reversed
            FROM scoring_points_ledger l
            LEFT JOIN scoring_points_ledger rv ON rv.reverses_reference = l.reference
            WHERE l.source_type IN ('ENGAGEMENT', 'EXTERNAL_SHARE') AND l.action IN ('OWN_POST', 'OWN_POST_AMPLIFIED')
              AND l.source_id IS NOT NULL
            GROUP BY l.source_id)
        SELECT x.reference, x.employee_id, p.display_name AS name, x.posted_at, x.category_code,
               COALESCE(cat.label, x.category_code) AS category_label, x.post_url,
               CASE WHEN x.status = 'ACTIVE' AND NOT COALESCE(aw.reversed, false) THEN 'ACTIVE' ELSE 'REMOVED' END AS status,
               COALESCE(aw.points, 0)::int AS points, lt.impressions, lt.members_reached, lt.reactions, lt.comments,
               lt.reshares, to_char(lt.captured_on, 'YYYY-MM-DD') AS measured_on
        FROM (
            SELECT e.id AS source_id, e.id::text AS reference, e.employee_id, e.occurred_at AS posted_at,
                   r.category_code,
                   CASE WHEN e.activity_urn IS NOT NULL
                        THEN 'https://www.linkedin.com/feed/update/' || e.activity_urn END AS post_url,
                   e.status, e.id AS engagement_id
            FROM sharing_engagement_v e
            LEFT JOIN sharing_share_request r ON r.engagement_id = e.id
            WHERE e.action = 'OWN_POST' AND e.occurred_at >= CAST(${a} AS timestamptz)
          UNION ALL
            SELECT s.id, s.id::text, s.employee_id, s.created_at, NULL, s.evidence_url, 'ACTIVE', NULL
            FROM external_sharing_external_share s
            WHERE s.action = 'OWN_POST' AND s.decision = 'APPROVED' AND s.created_at >= CAST(${a} AS timestamptz)
        ) x
        LEFT JOIN awards aw ON aw.source_id = x.source_id
        LEFT JOIN latest lt ON lt.engagement_id = x.engagement_id
        LEFT JOIN campaign_category cat ON cat.code = x.category_code
        LEFT JOIN identity_employee p ON p.employee_id = x.employee_id
        ORDER BY x.posted_at DESC, x.reference
        LIMIT ${'limit}`);
    return from var r in rows
        let int? impressions = r.impressions
        select {
            reference: r.reference, employeeId: r.employee_id, name: r.name, postedAt: r.posted_at,
            categoryCode: r.category_code, categoryLabel: r.category_label, postUrl: r.post_url, status: r.status,
            points: r.points,
            metrics: impressions is int ? {impressions, membersReached: r.members_reached ?: 0,
                reactions: r.reactions ?: 0, comments: r.comments ?: 0, reshares: r.reshares ?: 0,
                measuredOn: r.measured_on ?: ""} : ()
        };
}

# Reactions, comments and reach of what happened in a time range: reactions and comments recorded in it, and the
# latest readings of the reposts and own posts made in it (own posts are measured since #2673).
#
# + db - Client
# + from - Start, inclusive
# + to - End, exclusive
# + return - Totals, or an error
public isolated function engagementTotalsBetween(postgresql:Client db, time:Utc 'from, time:Utc to)
        returns EngagementTotals|error {
    string a = time:utcToString('from);
    string b = time:utcToString(to);
    return db->queryRow(`
        SELECT count(*) FILTER (WHERE e.action = 'REACTION')::int AS reactions,
               count(*) FILTER (WHERE e.action = 'COMMENT')::int AS comments,
               COALESCE(sum(m.impressions), 0)::int AS impressions,
               COALESCE(sum(m.members_reached), 0)::int AS "membersReached",
               count(m.engagement_id)::int AS "measuredReposts",
               COALESCE(sum(m.reactions), 0)::int AS "postReactions",
               COALESCE(sum(m.comments), 0)::int AS "postComments",
               COALESCE(sum(m.reshares), 0)::int AS "postReshares"
        FROM sharing_engagement_v e
        LEFT JOIN (SELECT DISTINCT ON (engagement_id) engagement_id, impressions, members_reached, reactions, comments,
                          reshares
                   FROM sharing_engagement_metric ORDER BY engagement_id, captured_on DESC) m
               ON m.engagement_id = e.id
              AND e.action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY', 'OWN_POST')
        WHERE e.status = 'ACTIVE'
          AND e.occurred_at >= CAST(${a} AS timestamptz) AND e.occurred_at < CAST(${b} AS timestamptz)`);
}

# Employees with a Reach connection: the "approximate, from N people" note next to reach.
#
# + db - Client
# + return - Count, or an error
public isolated function reachConsenting(postgresql:Client db) returns int|error {
    return db->queryRow(`SELECT count(*)::int FROM connection_member_analytics`);
}

# One employee's participation, for the location breakdown (the API groups people by the directory's location).
public type PersonParticipation record {|
    # Work email, lowercase: the key into the people directory
    string email;
    # A LinkedIn connection that isn't removed
    boolean connected;
    # At least one active repost
    boolean reposted;
    # A repost in the last 30 days
    boolean active30Days;
    # Points since the 1st of this month (UTC), from the ledger
    int pointsThisMonth;
    # Members their reposts reached, summed over each repost's latest reading (approximate)
    int membersReached;
|};

# Every employee Amplify knows who connected, reposted or earned points this month (erased people left out).
#
# + db - Client
# + return - One row per employee, or an error
public isolated function participationByPerson(postgresql:Client db) returns PersonParticipation[]|error {
    stream<PersonParticipation, error?> rows = db->query(`
        WITH reposts AS (
            SELECT employee_id, bool_or(occurred_at >= now() - interval '30 days') AS recent
            FROM sharing_engagement_v WHERE status = 'ACTIVE' AND action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY')
            GROUP BY employee_id),
        points AS (
            SELECT employee_id, sum(points) AS points FROM scoring_points_ledger
            WHERE created_at >= date_trunc('month', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'
            GROUP BY employee_id),
        reach AS (
            SELECT e.employee_id, sum(m.members_reached) AS reached
            FROM (SELECT DISTINCT ON (engagement_id) engagement_id, members_reached
                  FROM sharing_engagement_metric ORDER BY engagement_id, captured_on DESC) m
            JOIN sharing_engagement_v e ON e.id = m.engagement_id AND e.status = 'ACTIVE'
            GROUP BY e.employee_id),
        connected AS (
            SELECT DISTINCT employee_id FROM connection_member_connection_v WHERE status <> 'REMOVED')
        SELECT lower(p.email::text) AS email, (c.employee_id IS NOT NULL) AS connected,
               (r.employee_id IS NOT NULL) AS reposted, COALESCE(r.recent, false) AS "active30Days",
               COALESCE(pt.points, 0)::int AS "pointsThisMonth", COALESCE(rc.reached, 0)::int AS "membersReached"
        FROM identity_employee p
        LEFT JOIN connected c ON c.employee_id = p.employee_id
        LEFT JOIN reposts r ON r.employee_id = p.employee_id
        LEFT JOIN points pt ON pt.employee_id = p.employee_id
        LEFT JOIN reach rc ON rc.employee_id = p.employee_id
        WHERE p.email::text NOT LIKE 'erased-%@amplify.invalid'
          AND (c.employee_id IS NOT NULL OR r.employee_id IS NOT NULL OR pt.employee_id IS NOT NULL)
        LIMIT 100000`);
    return from PersonParticipation r in rows
        select r;
}
