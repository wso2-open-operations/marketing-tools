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


// Read side of C1 for the published API (M5): the employee's campaign shares and own posts, and the PO share-health
// tile.
// Reads the `sharing` views, and `messaging_outbox` for when the current request was actually queued.
// Commentary is never read here.

import amplify_common.types;

import ballerina/time;
import ballerinax/postgresql;

# One campaign share as the employee sees it (`GET /me/shares`).
public type ShareView record {|
    # Share request id
    string id;
    # Campaign
    string campaignId;
    # Share kind
    types:ShareKind kind;
    # Derived status
    ShareStatus status;
    # Why it failed, if it did
    types:FailureReason? failureReason;
    # Request rounds
    int attempts;
    # First request
    time:Utc requestedAt;
    # Published fact
    time:Utc? publishedAt;
    # Failed fact
    time:Utc? failedAt;
|};

# `last_error_code` of an own post LinkedIn refused with its photo (amplify-jobs): the photo may have expired.
public const PHOTO_REFUSED = "PHOTO_REFUSED";

# One own post as the employee sees it (`GET /me/own-posts`). The text isn't kept once it is published.
public type OwnPostView record {|
    # Share request id
    string id;
    # Derived status
    ShareStatus status;
    # Why it failed, if it did
    types:FailureReason? failureReason;
    # When it was written
    time:Utc requestedAt;
    # Published fact
    time:Utc? publishedAt;
    # Failed fact
    time:Utc? failedAt;
    # The post on LinkedIn, once published
    types:PostUrn? postUrn;
    # Whether it has a photo
    boolean hasPhoto = false;
    # How many photos it has
    int photoCount = 0;
    # Whether LinkedIn refused it with its photo (the photo may have expired): post it again
    boolean photoRefused = false;
    # What it is about (a `campaign_category` code), `()` for one written before categories
    string? categoryCode = ();
|};

type OwnPostViewRow record {|
    string id;
    string status;
    string? failure_reason;
    time:Utc requested_at;
    time:Utc? published_at;
    time:Utc? failed_at;
    string? post_urn;
    boolean has_photo;
    int photo_count;
    boolean photo_refused;
    string? category_code;
|};

# PO dashboard tile 7.
public type ShareHealth record {|
    # Still queued, with its current request made in the window (a retry counts at the retry time)
    int queued;
    # Published in the window
    int published;
    # Failed in the window
    int failed;
    # Failed in the window, by reason
    map<int> failedByReason;
|};

type ShareViewRow record {|
    string id;
    string campaign_id;
    string kind;
    string status;
    string? failure_reason;
    int attempts;
    time:Utc requested_at;
    time:Utc? published_at;
    time:Utc? failed_at;
|};

# The employee's shares, newest first (at most `limit`).
#
# + db - Client
# + employeeId - Signed-in employee
# + 'limit - Most rows
# + return - Shares, or an error
public isolated function sharesOf(postgresql:Client db, types:EmployeeId employeeId, int 'limit = 100)
        returns ShareView[]|error {
    stream<ShareViewRow, error?> rows = db->query(`
        SELECT id::text AS id, campaign_id::text AS campaign_id, kind, status, failure_reason, attempts, requested_at,
               published_at, failed_at
        FROM sharing_share_request_v WHERE employee_id = ${employeeId} AND kind <> 'OWN_POST'
        ORDER BY requested_at DESC LIMIT ${'limit}`);
    return from ShareViewRow r in rows
        select {
            id: r.id,
            campaignId: r.campaign_id,
            kind: check r.kind.ensureType(),
            status: check r.status.ensureType(),
            failureReason: check r.failure_reason.ensureType(),
            attempts: r.attempts,
            requestedAt: r.requested_at,
            publishedAt: r.published_at,
            failedAt: r.failed_at
        };
}

# The employee's own posts written in Amplify, newest first (at most `limit`).
#
# + db - Client
# + employeeId - Signed-in employee
# + 'limit - Most rows
# + return - Own posts, or an error
public isolated function ownPostsOf(postgresql:Client db, types:EmployeeId employeeId, int 'limit = 50)
        returns OwnPostView[]|error {
    stream<OwnPostViewRow, error?> rows = db->query(`
        SELECT sr.id::text AS id, sr.status, sr.failure_reason, sr.requested_at, sr.published_at, sr.failed_at,
               e.activity_urn AS post_urn, b.images IS NOT NULL AS has_photo,
               coalesce(jsonb_array_length(b.images), 0) AS photo_count,
               coalesce(b.last_error_code = ${PHOTO_REFUSED}, false) AS photo_refused, b.category_code
        FROM sharing_share_request_v sr
        JOIN sharing_share_request b ON b.id = sr.id
        LEFT JOIN sharing_engagement e ON e.id = sr.engagement_id
        WHERE sr.employee_id = ${employeeId} AND sr.kind = 'OWN_POST'
        ORDER BY sr.requested_at DESC LIMIT ${'limit}`);
    return from OwnPostViewRow r in rows
        select {
            id: r.id,
            status: check r.status.ensureType(),
            failureReason: check r.failure_reason.ensureType(),
            requestedAt: r.requested_at,
            publishedAt: r.published_at,
            failedAt: r.failed_at,
            postUrn: r.post_urn,
            hasPhoto: r.has_photo,
            photoCount: r.photo_count,
            photoRefused: r.photo_refused,
            categoryCode: r.category_code
        };
}

# Own posts the employee wrote since `since` that didn't fail: what `own_post.weekly_limit` counts.
#
# + db - Client
# + employeeId - Employee
# + since - Window start
# + return - The count, or an error
public isolated function ownPostsSince(postgresql:Client db, types:EmployeeId employeeId, time:Utc since)
        returns int|error {
    string sinceText = time:utcToString(since);
    return db->queryRow(`
        SELECT count(*)::int FROM sharing_share_request
        WHERE employee_id = ${employeeId} AND kind = 'OWN_POST' AND failed_at IS NULL
          AND requested_at > CAST(${sinceText} AS timestamptz)`);
}

# Share health since `since` (tile 7): every failure reason is present, 0 when none.
#
# `requested_at` is the first request and a retry (ADR-015) reuses the row without moving it, so "queued in
# the window" counts the current attempt instead: its `RepostRequested:<id>:<attempts>` outbox row, which a
# retry writes again with the retry time.
#
# + db - Client
# + since - Window start
# + return - Counts, or an error
public isolated function shareHealth(postgresql:Client db, time:Utc since) returns ShareHealth|error {
    string sinceText = time:utcToString(since);
    record {|int queued; int published; int failed;|} totals = check db->queryRow(`
        SELECT count(*) FILTER (WHERE sr.status = 'QUEUED' AND EXISTS (
                   SELECT 1 FROM messaging_outbox o
                   WHERE o.idempotency_key = 'RepostRequested:' || sr.id::text || ':' || sr.attempts::text
                     AND o.created_at >= CAST(${sinceText} AS timestamptz)))::int AS queued,
               count(*) FILTER (WHERE sr.published_at >= CAST(${sinceText} AS timestamptz))::int AS published,
               count(*) FILTER (WHERE sr.failed_at >= CAST(${sinceText} AS timestamptz))::int AS failed
        FROM sharing_share_request_v sr`);
    map<int> failedByReason = {NEEDS_RECONNECT: 0, PROVIDER_REJECTED: 0, RETRIES_EXHAUSTED: 0};
    stream<record {|string reason; int n;|}, error?> rows = db->query(`
        SELECT failure_reason AS reason, count(*)::int AS n FROM sharing_share_request_v
        WHERE failed_at >= CAST(${sinceText} AS timestamptz) GROUP BY failure_reason`);
    check from var r in rows
        do {
            failedByReason[r.reason] = r.n;
        };
    return {queued: totals.queued, published: totals.published, failed: totals.failed, failedByReason};
}

# How many shares were published since a time (amplify-jobs' daily and hourly LinkedIn caps). One count, kept
# apart from `shareHealth` so the caps don't depend on the dashboard tile's query.
#
# + db - Client
# + since - Start of the window
# + return - Shares with `published_at` at or after `since`, or an error
public isolated function countPublishedSince(postgresql:Client db, time:Utc since) returns int|error {
    string sinceText = time:utcToString(since);
    return db->queryRow(`
        SELECT count(*)::int FROM sharing_share_request
        WHERE published_at >= CAST(${sinceText} AS timestamptz)`);
}

# When the employee's latest share was published (amplify-jobs paces each employee's posts on it).
#
# + db - Client
# + employeeId - Employee
# + return - The latest `published_at`, `()` if none was published, or an error
public isolated function lastPublishedAt(postgresql:Client db, types:EmployeeId employeeId) returns time:Utc|error? {
    record {|time:Utc? at;|} row = check db->queryRow(`
        SELECT max(published_at) AS at FROM sharing_share_request WHERE employee_id = ${employeeId}`);
    return row.at;
}

# When the engagement sync last read LinkedIn: the latest cursor save over every post, finder and the page's share
# notifications (`sharing_sync_cursor.last_run_at`). A run that found nothing new on a finder still saves the share
# notification window, so this moves with every run that reached LinkedIn.
#
# + db - Client
# + return - The time, `()` when the sync never ran, or an error
public isolated function lastSyncAt(postgresql:Client db) returns time:Utc|error? {
    time:Utc? last = check db->queryRow(`
        SELECT max(last_run_at) FROM sharing_sync_cursor WHERE provider_api = ${types:COMMUNITY_MANAGEMENT}`);
    return last;
}
