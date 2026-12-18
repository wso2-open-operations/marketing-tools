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

// PostgreSQL implementation of `ShareRepository` (schema `sharing` only). Commentary is never audited.

import amplify_common.events;
import amplify_common.linkedin;
import amplify_common.types;
import amplify_domain.store;

import ballerina/lang.runtime;
import ballerina/time;
import ballerinax/postgresql;

const string SHARE_TABLE = "sharing_share_request";

type ShareRow record {|
    string id;
    string? campaign_id;
    string employee_id;
    string provider;
    string provider_api;
    string? target_resource_urn;
    string kind;
    string? commentary;
    string? images;
    string? category_code;
    time:Utc requested_at;
    time:Utc? published_at;
    time:Utc? failed_at;
    string? failure_reason;
    int attempts;
    string? last_error_code;
    string? engagement_id;
    int version;
|};

# `ShareRepository` over PostgreSQL.
public isolated class PgShareRepository {
    *ShareRepository;

    private final postgresql:Client db;
    private final store:Actor & readonly actor;

    # + db - Shared client (`amplify_api` or `amplify_jobs`)
    # + actor - Who the writes are for (audit)
    public isolated function init(postgresql:Client db, store:Actor actor = store:SYSTEM) {
        self.db = db;
        self.actor = actor.cloneReadOnly();
    }

    public isolated function findByCampaignAndEmployee(string campaignId, types:EmployeeId employeeId) returns ShareRequest|error? {
        ShareRow|error row = self.db->queryRow(`
            SELECT id::text AS id, campaign_id::text AS campaign_id, employee_id, provider, provider_api,
                   target_resource_urn, kind, commentary, images::text AS images, category_code, requested_at, published_at,
                   failed_at, failure_reason,
                   attempts, last_error_code, engagement_id::text AS engagement_id, version
            FROM sharing_share_request
            WHERE campaign_id = CAST(${campaignId} AS uuid) AND employee_id = ${employeeId}`);
        return toShare(row);
    }

    # Finds a request by id (amplify-jobs, for an own post, which has no campaign).
    #
    # + id - Share request id
    # + return - The request, `()` if none, or an error
    public isolated function findById(string id) returns ShareRequest|error? {
        ShareRow|error row = self.db->queryRow(`
            SELECT id::text AS id, campaign_id::text AS campaign_id, employee_id, provider, provider_api,
                   target_resource_urn, kind, commentary, images::text AS images, category_code, requested_at, published_at,
                   failed_at, failure_reason,
                   attempts, last_error_code, engagement_id::text AS engagement_id, version
            FROM sharing_share_request
            WHERE id = CAST(${id} AS uuid)`);
        return toShare(row);
    }

    public isolated function insertOwnPost(ShareRequest request, events:OutboxEvent[] outbox, int weeklyLimit)
            returns error? {
        final readonly & ShareRequest r = request.cloneReadOnly();
        final readonly & events:OutboxEvent[] queued = outbox.cloneReadOnly();
        return store:inTransaction(isolated function () returns error? => self.insertOwnPostTx(r, queued, weeklyLimit));
    }

    private isolated function insertOwnPostTx(ShareRequest r, events:OutboxEvent[] outbox, int weeklyLimit)
            returns error? {
        transaction {
            check self.checkOwnPostLimits(r, weeklyLimit);
            check self.insertRow(r, outbox);
            check commit;
        }
    }

    // Under a per-employee advisory lock, so a second request from the same person waits until the first commits and
    // then sees its row (any replica): the same text still waiting to be posted is refused (a double click; the portal
    // can't send an Idempotency-Key), then the employee's own posts that didn't fail in the 7 days before
    // `r.requestedAt` are counted. A failed post doesn't count: it never reached LinkedIn.
    private isolated transactional function checkOwnPostLimits(ShareRequest r, int weeklyLimit) returns error? {
        check lockOwnPosts(self.db, r.employeeId);
        boolean waiting = check self.db->queryRow(`
            SELECT EXISTS (SELECT 1 FROM sharing_share_request
                           WHERE employee_id = ${r.employeeId} AND kind = 'OWN_POST' AND published_at IS NULL
                             AND failed_at IS NULL AND commentary = ${r.commentary})`);
        if waiting {
            fail ownPostAlreadyQueued();
        }
        if weeklyLimit <= 0 {
            return;
        }
        time:Utc since = time:utcAddSeconds(r.requestedAt, -OWN_POST_WINDOW_SECONDS);
        int posted = check self.db->queryRow(`
            SELECT count(*)::int FROM sharing_share_request
            WHERE employee_id = ${r.employeeId} AND kind = 'OWN_POST' AND failed_at IS NULL
              AND requested_at > CAST(${store:ts(since)} AS timestamptz)`);
        if posted >= weeklyLimit {
            fail weeklyLimitReached(weeklyLimit);
        }
    }

    public isolated function hasShareOf(types:EmployeeId employeeId, string provider, string resourceUrn)
            returns boolean|error {
        int shares = check self.db->queryRow(`
            SELECT count(*)::int FROM sharing_engagement
            WHERE provider = ${provider} AND target_resource_urn = ${resourceUrn} AND employee_id = ${employeeId}
              AND action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY')`);
        return shares > 0;
    }

    public isolated function insert(ShareRequest request, events:OutboxEvent[] outbox) returns error? {
        final readonly & ShareRequest r = request.cloneReadOnly();
        final readonly & events:OutboxEvent[] queued = outbox.cloneReadOnly();
        error? result = store:inTransaction(isolated function () returns error? => self.insertTx(r, queued));
        if result is error && store:isUniqueViolation(result, "share_request_campaign_employee_uk") {
            return existingShareError(self.db, r);
        }
        return result;
    }

    public isolated function update(ShareRequest request, int expectedVersion, events:OutboxEvent[] outbox) returns error? {
        final readonly & ShareRequest r = request.cloneReadOnly();
        final readonly & events:OutboxEvent[] queued = outbox.cloneReadOnly();
        return store:inTransaction(isolated function () returns error? => self.updateTx(r, expectedVersion, queued));
    }

    private isolated function updateTx(ShareRequest request, int expectedVersion, events:OutboxEvent[] outbox)
            returns error? {
        transaction {
            check self.updateRow(request, expectedVersion, outbox);
            check commit;
        }
    }

    # Stores a publish (jobs, `RepostRequested` handler): the engagement fact, then the published request
    # (commentary cleared) and `EngagementRecorded`, in one transaction. A second publish of the same
    # activity or resource hits the engagement unique keys and changes nothing.
    #
    # + result - From `markPublished`
    # + expectedVersion - Version read before the change
    # + return - `VERSION_CONFLICT`, or another error
    public isolated function recordPublish(PublishResult result, int expectedVersion) returns error? {
        final readonly & PublishResult r = result.cloneReadOnly();
        return store:inTransaction(isolated function () returns error? => self.recordPublishTx(r, expectedVersion));
    }

    private isolated function recordPublishTx(PublishResult result, int expectedVersion) returns error? {
        Engagement e = result.engagement;
        transaction {
            // The sync's native reshare and this publish check the same post for the same employee under different
            // job locks, maybe on two replicas: both take this lock first, so the second sees the first's row.
            check lockShareGroup(self.db, e.provider, e.targetResourceUrn, e.employeeId);
            // One share award per post: a share or repost of it the employee already has (a native reshare the
            // engagement sync found first, for example) covers this publish. It is settled like a duplicate publish:
            // linked to that engagement, PUBLISHED, with no new engagement and no `EngagementRecorded`.
            string|error covering = self.db->queryRow(`
                SELECT id::text FROM sharing_engagement
                WHERE provider = ${e.provider} AND target_resource_urn = ${e.targetResourceUrn}
                  AND employee_id = ${e.employeeId}
                  AND action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY')
                ORDER BY observed_at
                LIMIT 1`);
            if covering is string {
                check self.updateRow(check asDuplicatePublish(result, covering), expectedVersion, []);
            } else if !store:isNoRows(covering) {
                fail covering;
            } else {
                _ = check self.db->execute(`
                INSERT INTO sharing_engagement (id, provider, provider_api, origin, target_resource_urn, campaign_id,
                    actor_member_urn, employee_id, action, activity_urn, occurred_at, observed_at, last_verified_at,
                    deleted_at)
                VALUES (CAST(${e.id} AS uuid), ${e.provider}, ${e.providerApi}, ${e.origin}, ${e.targetResourceUrn},
                    CAST(${e.campaignId} AS uuid), ${e.actorMemberUrn}, ${e.employeeId}, ${e.action}, ${e.activityUrn},
                    CAST(${store:ts(e.occurredAt)} AS timestamptz), CAST(${store:ts(e.observedAt)} AS timestamptz), CAST(${store:ts(e.lastVerifiedAt)} AS timestamptz), CAST(${store:ts(e.deletedAt)} AS timestamptz))`);
                check self.updateRow(result.request, expectedVersion, result.outbox);
            }
            check commit;
        }
    }

    # Settles a publish that `recordPublish` refused with an engagement unique violation: links the request to
    # this employee's engagement already stored (same target and action, or the same activity) and marks it
    # `PUBLISHED`, with no new engagement and no event (`asDuplicatePublish`). Without this the request
    # stayed `QUEUED` for good and the employee couldn't ask again (domain review H-5).
    #
    # + result - From `markPublished` (the attempt that hit the unique key)
    # + expectedVersion - Version read before the change
    # + return - True when settled, false when this employee has no matching engagement (an activity URN
    # held by someone else is never borrowed; the caller fails the request),
    # `VERSION_CONFLICT`, or another error
    public isolated function recordDuplicatePublish(PublishResult result, int expectedVersion) returns boolean|error {
        final readonly & PublishResult r = result.cloneReadOnly();
        return (check store:inTransactionValue(() => self.recordDuplicatePublishTx(r, expectedVersion))).ensureType();
    }

    private isolated function recordDuplicatePublishTx(PublishResult result, int expectedVersion) returns boolean|error {
        Engagement e = result.engagement;
        boolean settled = false;
        transaction {
            string|error existing = self.db->queryRow(`
                SELECT id::text FROM sharing_engagement
                WHERE provider = ${e.provider} AND employee_id = ${e.employeeId}
                  AND ((target_resource_urn = ${e.targetResourceUrn}
                        AND action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY'))
                       OR activity_urn = ${e.activityUrn})
                ORDER BY observed_at
                LIMIT 1`);
            if existing is error {
                if !store:isNoRows(existing) {
                    fail existing;
                }
            } else {
                check self.updateRow(check asDuplicatePublish(result, existing), expectedVersion, []);
                settled = true;
            }
            check commit;
        }
        return settled;
    }

    private isolated transactional function updateRow(ShareRequest r, int expectedVersion, events:OutboxEvent[] outbox)
            returns error? {
        // The row is read and locked in the same statement that changes it, so the audit row records the state before the
        // change on every PostgreSQL version (`RETURNING old.*` needs 18).
        record {|string kind; int attempts; time:Utc? published_at; time:Utc? failed_at;|}|error old = self.db->queryRow(`
            WITH prev AS (
                SELECT id, kind AS old_kind, attempts AS old_attempts, published_at AS old_published_at,
                       failed_at AS old_failed_at
                FROM sharing_share_request
                WHERE id = CAST(${r.id} AS uuid) AND version = ${expectedVersion}
                FOR UPDATE)
            UPDATE sharing_share_request
            SET kind = ${r.kind}, commentary = ${r.commentary}, images = CAST(${photosJson(r.photos)} AS jsonb), published_at = CAST(${store:ts(r.publishedAt)} AS timestamptz),
                failed_at = CAST(${store:ts(r.failedAt)} AS timestamptz), failure_reason = ${r.failureReason}, attempts = ${r.attempts},
                last_error_code = ${r.lastErrorCode}, engagement_id = CAST(${r.engagementId} AS uuid),
                version = ${r.version}
            FROM prev
            WHERE sharing_share_request.id = prev.id
            RETURNING prev.old_kind AS kind, prev.old_attempts AS attempts, prev.old_published_at AS published_at,
                      prev.old_failed_at AS failed_at`);
        if old is error {
            return store:isNoRows(old) ? store:versionConflict("share") : old;
        }
        _ = check store:writeOutbox(self.db, outbox, self.actor.correlationId);
        ShareStatus before = old.published_at !is () ? PUBLISHED : old.failed_at !is () ? FAILED : QUEUED;
        check store:writeAudit(self.db, store:auditOf(self.actor, auditAction(r, outbox), SHARE_TABLE, r.id,
                {kind: r.kind, attempts: r.attempts, status: shareStatus(r)}, (),
                {kind: old.kind, attempts: old.attempts, status: before}));
    }

    private isolated function insertTx(ShareRequest r, events:OutboxEvent[] outbox) returns error? {
        transaction {
            check self.insertRow(r, outbox);
            check commit;
        }
    }

    private isolated transactional function insertRow(ShareRequest r, events:OutboxEvent[] outbox) returns error? {
        _ = check self.db->execute(`
            INSERT INTO sharing_share_request (id, campaign_id, employee_id, provider, provider_api,
                target_resource_urn, kind, commentary, images, category_code, requested_at, published_at, failed_at,
                failure_reason, attempts, last_error_code, engagement_id, version)
            VALUES (CAST(${r.id} AS uuid), CAST(${r.campaignId} AS uuid), ${r.employeeId}, ${r.provider},
                ${r.providerApi}, ${r.targetResourceUrn}, ${r.kind}, ${r.commentary}, CAST(${photosJson(r.photos)} AS jsonb), ${r.categoryCode}, CAST(${store:ts(r.requestedAt)} AS timestamptz),
                CAST(${store:ts(r.publishedAt)} AS timestamptz), CAST(${store:ts(r.failedAt)} AS timestamptz), ${r.failureReason}, ${r.attempts}, ${r.lastErrorCode},
                CAST(${r.engagementId} AS uuid), ${r.version})`);
        _ = check store:writeOutbox(self.db, outbox, self.actor.correlationId);
        check store:writeAudit(self.db, store:auditOf(self.actor, events:REPOST_REQUESTED, SHARE_TABLE, r.id,
                {campaignId: r.campaignId, kind: r.kind}));
    }
}

# The own-post lock stayed busy: another of the employee's posts is being saved (another replica). Retryable; the
# API answers 503.
public type OwnPostLockBusy distinct error;

# The window `own_post.weekly_limit` counts over: 7 days, rolling.
const decimal OWN_POST_WINDOW_SECONDS = 604800;

# Advisory lock class for the own-post weekly limit (two-key form: this class and a hash of the employee id), apart
# from the own-post daily limit's class (4242103) and the single-key locks.
const int OWN_POST_LOCK_CLASS = 4242104;

# Longest wait for the own-post lock, seconds: its holder keeps it for one count and one insert.
const decimal OWN_POST_LOCK_WAIT_SECONDS = 2;

# Takes the transaction-scoped own-post lock for one employee, released at commit or rollback. Polls
# `pg_try_advisory_xact_lock` rather than blocking, for the same reason as `store:lockRecognition` (R-13).
#
# + db - Client, inside the caller's transaction
# + employeeId - Employee
# + return - `OwnPostLockBusy` when the lock stays busy for `OWN_POST_LOCK_WAIT_SECONDS`, or another error
isolated transactional function lockOwnPosts(postgresql:Client db, types:EmployeeId employeeId) returns error? {
    decimal waited = 0;
    decimal pause = 0.005;
    while true {
        boolean acquired = check db->queryRow(
            `SELECT pg_try_advisory_xact_lock(CAST(${OWN_POST_LOCK_CLASS} AS int), hashtext(${employeeId}))`);
        if acquired {
            return;
        }
        if waited >= OWN_POST_LOCK_WAIT_SECONDS {
            return error OwnPostLockBusy("Another of your posts is being saved; retry");
        }
        runtime:sleep(pause);
        waited += pause;
        pause = pause < 0.1d ? pause * 2 : 0.1d;
    }
}

isolated function auditAction(ShareRequest request, events:OutboxEvent[] outbox) returns string =>
    outbox.length() > 0 ? outbox[0].eventType : string `Share${shareStatus(request)}`;

# The error for the request already stored for this campaign and employee, chosen by its state and not by
# the insert conflict: a `PUBLISHED` row reports `SHARE_ALREADY_PUBLISHED`, anything else
# `SHARE_ALREADY_QUEUED`. A `FAILED` row is retried through `retryShare`, so a conflict on it is a
# concurrent request. If the state can't be read it reports `SHARE_ALREADY_QUEUED`: refusing the duplicate
# is right either way.
#
# + db - Client, after the insert transaction rolled back
# + request - The request whose insert conflicted
# + return - The domain error to report
isolated function existingShareError(postgresql:Client db, ShareRequest request) returns types:DomainError {
    string|error status = db->queryRow(`
        SELECT status FROM sharing_share_request_v
        WHERE campaign_id = CAST(${request.campaignId} AS uuid) AND employee_id = ${request.employeeId}`);
    if status is string && status == "PUBLISHED" {
        return types:domainError(types:ERR_SHARE_ALREADY_PUBLISHED, "You already shared this campaign");
    }
    return types:domainError(types:ERR_SHARE_ALREADY_QUEUED, "You already asked to share this campaign");
}

# An own post's photos as stored in `images` (V036): `[{imageUrn, altText?}]`, `NULL` for none.
#
# + photos - Photos
# + return - The JSON text, or `()` when there are none
isolated function photosJson(linkedin:PostPhoto[] photos) returns string? {
    if photos.length() == 0 {
        return ();
    }
    json[] items = [];
    foreach linkedin:PostPhoto p in photos {
        string? alt = p.altText;
        items.push(alt is string ? {imageUrn: p.imageUrn, altText: alt} : {imageUrn: p.imageUrn});
    }
    return items.toJsonString();
}

# `images` read back.
#
# + text - The column as text, `()` for none
# + return - The photos, or an error for a malformed value
isolated function photosOf(string? text) returns linkedin:PostPhoto[]|error {
    if text is () {
        return [];
    }
    return (check text.fromJsonString()).cloneWithType();
}

isolated function toShare(ShareRow|error row) returns ShareRequest|error? {
    if row is error {
        return store:isNoRows(row) ? () : row;
    }
    string? reason = row.failure_reason;
    return {
        id: row.id,
        campaignId: row.campaign_id,
        employeeId: row.employee_id,
        provider: check row.provider.ensureType(),
        providerApi: check row.provider_api.ensureType(),
        targetResourceUrn: row.target_resource_urn,
        kind: check row.kind.ensureType(),
        commentary: row.commentary,
        photos: check photosOf(row.images),
        categoryCode: row.category_code,
        requestedAt: row.requested_at,
        publishedAt: row.published_at,
        failedAt: row.failed_at,
        failureReason: reason is () ? () : check reason.ensureType(),
        attempts: row.attempts,
        lastErrorCode: row.last_error_code,
        engagementId: row.engagement_id,
        version: row.version
    };
}

# Serializes the "one share award per post" check (an employee's shares and reposts of one post) between the publish
# and the engagement sync: a transaction-level advisory lock on (provider, post, employee), released at commit.
#
# + db - Client, inside the caller's transaction
# + provider - Provider
# + targetUrn - The campaign post
# + employeeId - Employee
# + return - An error on failure
isolated transactional function lockShareGroup(postgresql:Client db, string provider, string targetUrn,
        string employeeId) returns error? {
    string key = string `amplify:share:${provider}|${targetUrn}|${employeeId}`;
    int _ = check db->queryRow(`SELECT 1 FROM (SELECT pg_advisory_xact_lock(hashtextextended(${key}, 0))) l`);
}

