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

// Outbox handlers (plan M6). Each one is idempotent: it re-reads the aggregate and does nothing when the
// work is already done, so a rerun, a stale-lock release or a duplicate trigger never posts twice or
// awards twice (the ledger reference and the engagement unique keys are the last line).

import amplify_common.crypto;
import amplify_common.events;
import amplify_common.linkedin;
import amplify_common.resilience;
import amplify_common.types;
import amplify_domain.announcements;
import amplify_domain.campaign;
import amplify_domain.connection;
import amplify_domain.scoring;
import amplify_domain.sharing;
import amplify_domain.store;

import ballerina/log;
import ballerina/time;

# What one handler call sees.
type HandlerContext record {|
    Store store;
    store:OutboxRow row;
    string correlationId;
    RunSettings settings;
    RunConfig config;
    NoveraPort? novera;
    linkedin:ProviderAdapter? linkedIn;
    crypto:TokenCipher? cipher;
    LinkedInBudget budget;
    # True when a RETRY now would exhaust `maxAttempts`: the handler records the domain failure instead
    boolean finalAttempt;
    time:Utc now;
|};

# LinkedIn posts this run may still make (per-run and per-day ceilings).
isolated class LinkedInBudget {
    private int remaining;
    private int usedCount = 0;

    isolated function init(int remaining) {
        self.remaining = remaining < 0 ? 0 : remaining;
    }

    # Takes one post from the budget.
    #
    # + return - False when the ceiling is reached
    isolated function take() returns boolean {
        lock {
            if self.remaining <= 0 {
                return false;
            }
            self.remaining -= 1;
            self.usedCount += 1;
            return true;
        }
    }

    isolated function used() returns int {
        lock {
            return self.usedCount;
        }
    }
}

# Routes a row to its handler. Unexpected errors become RETRY (FAIL on the last attempt).
#
# + ctx - Context
# + return - Outcome
isolated function dispatch(HandlerContext ctx) returns Outcome {
    Outcome|error outcome = route(ctx);
    if outcome is error {
        error safe = resilience:loggable(outcome);
        log:printError(string `Handler error for outbox ${ctx.row.id} (${ctx.row.eventType})`, safe,
                correlationId = ctx.correlationId);
        string note = string `${ctx.row.eventType} handler error: ${safe.message()}`;
        return ctx.finalAttempt ? failed(note) : retryLater(note);
    }
    return outcome;
}

isolated function route(HandlerContext ctx) returns Outcome|error {
    match ctx.row.eventType {
        events:CAMPAIGN_REGISTERED => {
            return handleCampaignRegistered(ctx, check ctx.row.payload.cloneWithType());
        }
        events:REPOST_REQUESTED => {
            return handleRepostRequested(ctx, check ctx.row.payload.cloneWithType());
        }
        events:ENGAGEMENT_RECORDED => {
            return handleEngagementRecorded(ctx, check ctx.row.payload.cloneWithType());
        }
        events:ACTIVITY_REMOVED => {
            return handleActivityRemoved(ctx, check ctx.row.payload.cloneWithType());
        }
        events:EXTERNAL_SHARE_APPROVED|events:EXTERNAL_SHARE_AMPLIFIED => {
            // amplify-api already wrote the award in the decision's transaction (ADR-024 item 1). Scoring
            // again here would only hit `ON CONFLICT DO NOTHING`, so the row is acknowledged as is.
            return done("scored by amplify-api in the decision transaction (ADR-024)");
        }
    }
    // Every other event (CampaignAnnounced, ConnectionReady/Revoked/Removed, RepostFailed, Points*,
    // ExternalShareSubmitted/Rejected) has no phase 1 subscriber.
    return done("no phase 1 subscriber");
}

// ---- CampaignRegistered → Novera announcement (M6a, B8) ----------------------------------------------
//
// At most one card per campaign (owner decision 2026-11-03: Novera does not dedupe on `Idempotency-Key`, so Amplify
// must). The attempt marker (`announcement.attempted_at`) is saved before Novera is called and cleared only when
// the call definitely sent nothing. A queued row that still carries it on a later run (a crash after the call, a
// lost answer, or a failed save after Novera accepted) may already have reached Novera: it is failed as
// "Delivery unknown" for a person to check, never sent again automatically. The admin retry is that person's
// decision to send again and clears the marker.

isolated function handleCampaignRegistered(HandlerContext ctx, events:CampaignRegistered event) returns Outcome|error {
    if !ctx.settings.announcementsEnabled {
        return deferFor(ctx.config.deferSeconds, "announcements.enabled is off");
    }
    // Novera is the one announcement channel. Off (`AMPLIFY_ON_NOVERA=false`) or not configured: the row waits.
    NoveraPort? novera = ctx.novera;
    if novera is () {
        return deferFor(ctx.config.deferSeconds, "Novera is off or not configured");
    }
    // A card never goes out without its button: no link configured, the row waits too.
    if ctx.config.noveraButtonUrl.trim() == "" {
        return deferFor(ctx.config.deferSeconds, "Novera button URL is not configured");
    }
    campaign:Campaign? c = check ctx.store.campaign(event.campaignId);
    if c is () {
        return done("campaign not found");
    }
    campaign:CampaignStatus status = campaign:campaignStatus(c, ctx.now);
    if status == campaign:ARCHIVED || status == campaign:CLOSED {
        return done(string `campaign ${status}, not announced`);
    }
    if status == campaign:SCHEDULED {
        decimal waitSeconds = time:utcDiffSeconds(c.opensAt, ctx.now);
        return deferFor(waitSeconds < 1d ? 1d : waitSeconds, "campaign not open yet");
    }

    announcements:Announcement? existing = check ctx.store.announcement(c.id);
    announcements:Announcement queued;
    if existing is () {
        queued = check announcements:queueAnnouncement((), c.id, ctx.row.id, ctx.now);
        check ctx.store.insertAnnouncement(queued);
    } else {
        announcements:AnnouncementStatus current = announcements:announcementStatus(existing);
        if current == announcements:SENT {
            return done("already announced");
        }
        if current == announcements:FAILED {
            // The admin retry resets the outbox row's attempts, so it is claimed as attempt 1. A FAILED announcement
            // on a later attempt is this row coming back after its failure was saved but the row wasn't finished (a
            // crash or a failed outbox write): sending now could be a second card.
            if ctx.row.attempts > 1 {
                return failed("announcement already failed; waiting for an admin retry");
            }
            // FAILED and re-queued by the admin retry (ADR-024 item 2): the person decided to send again, so the
            // failure and the attempt marker are cleared.
            queued = check announcements:retryAnnouncement(existing);
        } else if announcements:hasUnfinishedAttempt(existing) {
            // An earlier attempt may have reached Novera: never send a second card on a guess.
            announcements:Announcement unknown = check announcements:markDeliveryUnknown(existing, ctx.now);
            check ctx.store.saveAnnouncement(unknown, []);
            log:printWarn("Novera announcement delivery unknown; manual check needed", outboxId = ctx.row.id,
                    correlationId = ctx.correlationId);
            return failed(unknown.lastError ?: announcements:DELIVERY_UNKNOWN);
        } else {
            queued = existing;
        }
    }

    announcements:CampaignCardSource campaignSource = {campaignId: c.id, title: c.title, summary: c.summary,
        imageUrl: c.imageUrl, isPriority: c.isPriority};
    announcements:NoveraNotification|types:DomainError notification = announcements:buildNoveraNotification(
            campaignSource, ctx.config.noveraButtonUrl, ctx.config.cardAvatarUrl, ctx.config.defaultImageUrl,
            withReference = ctx.config.noveraSeenStatsEnabled);
    if notification is types:DomainError {
        // Start-up validation refuses a bad template, so this is only a guard: nothing is sent.
        return deferFor(ctx.config.deferSeconds, "Novera button URL is invalid");
    }

    // The marker is durable before the call. If it can't be saved, nothing was sent and the row simply retries.
    announcements:Announcement attempted = check announcements:markAttempted(queued, ctx.now);
    error? marked = ctx.store.saveAnnouncement(attempted, []);
    if marked is error {
        log:printWarn("Novera attempt marker could not be saved; nothing sent", 'error = resilience:loggable(marked),
                correlationId = ctx.correlationId);
        return retryLater("attempt marker could not be saved; nothing sent");
    }
    // The stored key goes out on every attempt, in case Novera ever honours `Idempotency-Key`.
    string|NoveraError? accepted = novera.notify(notification, attempted.idempotencyKey, ctx.correlationId);
    if accepted is NoveraError {
        NoveraErrorDetail d = accepted.detail();
        string note = string `Novera ${d.code} (HTTP ${d.httpStatus.toString()})`;
        if d.delivered == "UNKNOWN" {
            // The request may have reached Novera (no answer, or a 5xx other than 503): no automatic retry.
            announcements:Announcement unknown = check announcements:markDeliveryUnknown(attempted, ctx.now,
                    string `${note}, the card may have gone out`);
            check ctx.store.saveAnnouncement(unknown, []);
            log:printWarn("Novera announcement delivery unknown; manual check needed", outboxId = ctx.row.id,
                    correlationId = ctx.correlationId);
            return failed(unknown.lastError ?: note);
        }
        // Definitely not sent: clear the marker so the retry (or the admin retry) may send.
        announcements:Announcement cleared = check announcements:clearAttempt(attempted);
        if d.retryable && !ctx.finalAttempt {
            check ctx.store.saveAnnouncement(cleared, []);
            return retryLater(note);
        }
        check ctx.store.saveAnnouncement(check announcements:markFailed(cleared, note, ctx.now), []);
        return failed(note);
    }
    // Novera answers 202 before it sends, so there is no message name: a stable marker stands in, with Novera's
    // broadcast id when it returned one (the key for its seen count). If this save fails, the row retries and finds
    // the attempt marker (case "delivery unknown"), so there is no second card.
    announcements:Announcement done = check announcements:markSent(attempted,
        string `${announcements:NOVERA_SPACE}:${c.id}`, ctx.now, accepted);
    check ctx.store.saveAnnouncement(done, [announcements:campaignAnnouncedEvent(done)]);
    return {kind: DONE, note: "announced"};
}

// ---- RepostRequested → LinkedIn (C1, B9, B14) ------------------------------------------------------
//
// A campaign share, or an employee's own post (kind `OWN_POST`, ADR-051): no campaign, so it is found by its id, is
// re-checked on its own (`ownPostMismatch`), has no campaign spread, and its post is the employee's text alone.
// Pacing, the ceilings, the in-flight marker and the failure handling are the same.

isolated function handleRepostRequested(HandlerContext ctx, events:RepostRequested event) returns Outcome|error {
    if !ctx.settings.sharingEnabled {
        return deferFor(ctx.config.deferSeconds, "sharing.enabled is off");
    }
    linkedin:ProviderAdapter? linkedIn = ctx.linkedIn;
    crypto:TokenCipher? cipher = ctx.cipher;
    if linkedIn is () || cipher is () {
        return deferFor(ctx.config.deferSeconds, "LinkedIn or token keys not configured");
    }
    string? campaignId = event.campaignId;
    sharing:ShareRequest? share = campaignId is string ? check ctx.store.share(campaignId, event.employeeId)
        : check ctx.store.shareById(event.shareRequestId);
    if share is () {
        return done("share request not found");
    }
    if share.attempts != event.attempts {
        return done("superseded by a newer request round");
    }
    if sharing:ensurePublishable(share) is types:DomainError {
        // Already published (a rerun) or already failed: never post twice.
        return done(string `share already ${sharing:shareStatus(share)}`);
    }
    if share.lastErrorCode == PUBLISH_IN_FLIGHT {
        // A previous attempt wrote the in-flight marker and never cleared it: LinkedIn may already have the
        // post. Posting again could duplicate it, so fail the row for an operator to reconcile by hand.
        return failed("a previous publish attempt may already have posted; manual review required");
    }
    // The row is all the worker gets, so it re-checks it against its campaign before anything else (security
    // review: a database writer, or a compromised amplify-api, could otherwise queue a share of any post with any
    // text under an employee's name). amplify-api checked the same when the employee asked.
    campaign:Campaign? c = ();
    string? commentary;
    if campaignId is string {
        if !isOrganizationUrn(ctx.config.organizationUrn) {
            // A configuration gap, not the employee's fault: wait for it to be fixed, as an empty client id does.
            log:printWarn("wso2OrganizationUrn is not set to a company page URN; shares wait",
                    correlationId = ctx.correlationId);
            return deferFor(ctx.config.deferSeconds, "company page not configured (wso2OrganizationUrn)");
        }
        campaign:Campaign? found = check ctx.store.campaign(campaignId);
        string? mismatch = shareMismatch(share, found, ctx.config.organizationUrn);
        if mismatch is string || found is () {
            string reason = mismatch ?: "campaign not found";
            log:printWarn("Share request does not match its campaign; not posting", reason = reason,
                    shareId = share.id, campaignId = campaignId, correlationId = ctx.correlationId);
            return failShare(ctx, share, types:PROVIDER_REJECTED, SHARE_CHECK_FAILED, reason);
        }
        c = found;
        // The same value the check passed: the posted text is the trimmed commentary (amplify-api stores it trimmed).
        commentary = types:hasCommentary(share.kind) ? types:trimToNil(share.commentary) : ();
    } else {
        // An own post has no campaign to check against: its row must be an own post with its text, as amplify-api
        // stores it. Its words are the employee's own (ADR-051), so there is nothing else to compare.
        string? mismatch = ownPostMismatch(share, event.employeeId);
        if mismatch is string {
            log:printWarn("Own post request is malformed; not posting", reason = mismatch, shareId = share.id,
                    correlationId = ctx.correlationId);
            return failShare(ctx, share, types:PROVIDER_REJECTED, SHARE_CHECK_FAILED, mismatch);
        }
        commentary = types:trimToNil(share.commentary);
    }
    // Spread (pacing.bal): each share waits for its own point in the campaign's spread window, so a burst of shares
    // right after an announcement reaches LinkedIn as a trickle. Waiting doesn't use up an attempt. An own post has
    // no campaign and no spread.
    decimal spreadDelay = spreadDelaySeconds(c is () ? () : c.opensAt, ctx.now, ctx.config.spreadSeconds, share.id);
    if spreadDelay > 0d {
        return deferFor(spreadDelay, store:PACED_NOTE_PREFIX + "waiting for this share's turn in the campaign's spread");
    }
    // Pacing (pacing.bal): one post per employee per gap. Runs never overlap and handle rows one by one, so the
    // post an earlier row of this run made is already committed here. Waiting doesn't use up an attempt.
    decimal paceDelay = paceDelaySeconds(check ctx.store.lastPublishedAt(event.employeeId), ctx.now,
            ctx.config.publishGapSeconds, ctx.config.publishJitterSeconds, share.id);
    if paceDelay > 0d {
        return deferFor(paceDelay, store:PACED_NOTE_PREFIX + "this employee's previous post went out less than the gap ago");
    }

    connection:LinkedInConnection? conn = check ctx.store.connection(event.employeeId);
    if conn is () || !connection:canShare(conn, ctx.now, ctx.settings.reminderDays) {
        return failShare(ctx, share, types:NEEDS_RECONNECT, (), "connection not usable");
    }
    connection:TokenRef? ref = conn.currentToken;
    connection:StoredToken? token = ref is () ? () : check ctx.store.token(ref);
    if token is () {
        return failShare(ctx, share, types:NEEDS_RECONNECT, (), "token row gone");
    }

    // Plaintext lives only in this frame, only for the call. Never logged.
    string|error bearer = connection:openToken(cipher, token);
    if bearer is error {
        log:printError("Token could not be decrypted (key ring?)", bearer, correlationId = ctx.correlationId);
        return ctx.finalAttempt ? failShare(ctx, share, types:RETRIES_EXHAUSTED, "TOKEN_KEY", "token key missing")
            : retryLater("token could not be decrypted");
    }
    resealOnUse(ctx, cipher, token);
    // Tags are resolved again now: a colleague who withdrew consent or unlinked since the post was written is written
    // as their name, as plain text. The post itself never fails over a tag (ADR-052).
    map<linkedin:MentionTarget> mentions = check mentionTargets(ctx.store, commentary, linkedinOrgName,
            wso2OrganizationUrn);
    // Taken only right before the call, so a share that never reaches LinkedIn doesn't use up the ceiling.
    if !ctx.budget.take() {
        return deferFor(ctx.config.deferSeconds, "LinkedIn post ceiling reached");
    }
    // Durable marker before the external call. If this attempt dies after the post (a crash, or a failed
    // record write), the next run sees it and fails the row for manual review instead of posting again.
    sharing:ShareRequest inFlight = withInFlight(share);
    check ctx.store.updateShare(inFlight, share.version, []);
    types:PostUrn|linkedin:ProviderError posted = linkedIn.publishShare(bearer, {
        authorUrn: conn.memberUrn,
        kind: share.kind,
        targetUrn: share.targetResourceUrn,
        targetUrl: c is () ? () : c.resourceUrl,
        // LinkedIn requires `content.article.title` on SHARE* posts (RC-03): the campaign's own title, not the
        // generic default.
        targetTitle: c is () ? () : c.title,
        commentary,
        // An own post's photos, uploaded to LinkedIn by amplify-api when the employee submitted (ADR-051).
        photos: share.kind == types:OWN_POST ? share.photos : [],
        mentions,
        correlationId: ctx.correlationId
    });
    if posted is linkedin:ProviderError {
        return handleLinkedInFailure(ctx, inFlight, conn, posted);
    }
    // The post is out: the published result clears the marker.
    sharing:ShareRequest publishedSource = withoutInFlight(inFlight);
    sharing:PublishResult result = check sharing:markPublished(publishedSource, posted, conn.memberUrn,
            types:newUuidV7(), ctx.now);
    error? saved = ctx.store.recordPublish(result, inFlight.version);
    if saved is error {
        if store:isUniqueViolation(saved) {
            // The post went out, but this employee's engagement for the target was already recorded (an earlier
            // round). Settle the request on that engagement instead of leaving it QUEUED for good (H-5).
            if check ctx.store.recordDuplicatePublish(result, inFlight.version) {
                return done("published; engagement already recorded");
            }
            return failShare(ctx, publishedSource, types:PROVIDER_REJECTED, "DUPLICATE_ENGAGEMENT",
                    "engagement unique key without a matching engagement");
        }
        // LinkedIn accepted the post but the record could not be written. Retrying would post again: the
        // in-flight marker stays, so the next run fails the row for manual review.
        log:printError("Published to LinkedIn but the share record could not be written; not retrying",
                resilience:loggable(saved), correlationId = ctx.correlationId);
        return failed("published to LinkedIn but the share record could not be written; manual review required");
    }
    return {kind: DONE, note: "published"};
}

# Re-seals a token row written under an older key, right after it opened (key rotation, common H4). Best
# effort: a failure is logged without token material and never fails the share; the maintenance pass
# (`POST /maintenance/partitions`) picks up whatever is left.
#
# + ctx - Context
# + cipher - Token cipher
# + token - The row that just opened
isolated function resealOnUse(HandlerContext ctx, crypto:TokenCipher cipher, connection:StoredToken token) {
    crypto:SealedToken|error? resealed = connection:resealToken(cipher, token);
    if resealed is () {
        return;
    }
    if resealed is error {
        log:printWarn("Key rotation: the row could not be re-sealed on use", correlationId = ctx.correlationId);
        return;
    }
    boolean|error updated = ctx.store.updateSeal(token, resealed);
    if updated is error {
        log:printWarn("Key rotation: re-seal on use failed; the maintenance pass retries",
                'error = resilience:loggable(updated), correlationId = ctx.correlationId);
    }
}

isolated function handleLinkedInFailure(HandlerContext ctx, sharing:ShareRequest share,
        connection:LinkedInConnection conn, linkedin:ProviderError err) returns Outcome|error {
    linkedin:ProviderErrorDetail d = err.detail();
    string note = string `LinkedIn ${d.code} (HTTP ${d.httpStatus.toString()})`;
    // The call returned an error, so it did not post: clear the in-flight marker before the row is retried or
    // failed (a retry must not read it as "may already have posted").
    sharing:ShareRequest cleared = check clearInFlight(ctx, share);
    if d.code == linkedin:UNAUTHORIZED {
        // Token expired or revoked: the connection needs a reconnect (B9) and this share fails with it.
        connection:ConnectionChange|types:DomainError change = connection:revoke(conn, ctx.now);
        if change is connection:ConnectionChange {
            check ctx.store.saveConnection(change, conn.version);
        }
        return failShare(ctx, cleared, types:NEEDS_RECONNECT, d.code, note);
    }
    // `OUTCOME_UNKNOWN` (timeout, dropped connection, 502/504) is not `retryable` in the adapter because the post may
    // be live, but the owner's decision (board thread 36, 2026-11-01) is that a lost answer leaves the row pending
    // and the outbox retries (ADR-025). The window that accepts: LinkedIn took the post and only the answer was lost,
    // so the retry can post a second time. The marker covers the other case, a failed record write after a
    // *received* acceptance, which is never retried.
    if d.retryable || d.code == linkedin:OUTCOME_UNKNOWN {
        // 429, 5xx, timeout or open breaker: the share stays QUEUED (B14) and the outbox retries.
        return ctx.finalAttempt ? failShare(ctx, cleared, types:RETRIES_EXHAUSTED, d.code, note) : retryLater(note);
    }
    if d.code == linkedin:REJECTED && share.photos.length() > 0 {
        // LinkedIn refused a post with a photo: most likely the uploaded image is gone (it expires if it isn't used).
        // The employee posts it again, which uploads the photo again.
        return failShare(ctx, cleared, types:PROVIDER_REJECTED, sharing:PHOTO_REFUSED,
                note + "; photo refused, it may have expired: post it again");
    }
    int? serviceCode = d.serviceErrorCode;
    return failShare(ctx, cleared, types:PROVIDER_REJECTED, serviceCode is int ? serviceCode.toString() : d.code, note);
}

# Clears the in-flight marker after LinkedIn answered with an error (so it did not post), so a retry or a
# failure can write the share row again.
#
# + ctx - Context
# + share - The share row carrying the marker
# + return - The share with the marker cleared and the next version, or an error when the write failed
isolated function clearInFlight(HandlerContext ctx, sharing:ShareRequest share) returns sharing:ShareRequest|error {
    sharing:ShareRequest cleared = withoutInFlight(share);
    check ctx.store.updateShare(cleared, share.version, []);
    return cleared;
}

# A copy of the share row carrying the in-flight marker and the next version.
#
# + share - The share row as read
# + return - The copy to write before the call
isolated function withInFlight(sharing:ShareRequest share) returns sharing:ShareRequest {
    sharing:ShareRequest copy = {...share};
    copy.lastErrorCode = PUBLISH_IN_FLIGHT;
    copy.version = share.version + 1;
    return copy;
}

# A copy of the share row with the marker cleared, at the same version (it was written by the marker step).
#
# + share - The share row carrying the marker
# + return - The copy to write
isolated function withoutInFlight(sharing:ShareRequest share) returns sharing:ShareRequest {
    sharing:ShareRequest copy = {...share};
    copy.lastErrorCode = ();
    return copy;
}

# Whether a configured value is a LinkedIn company page URN.
#
# + urn - The value
# + return - True for `urn:li:organization:<id>`
isolated function isOrganizationUrn(string urn) returns boolean =>
    urn.startsWith("urn:li:organization:") && urn.length() > "urn:li:organization:".length();

# Why a queued share must not be posted, or `()` when it still matches its campaign: the campaign exists, belongs to
# the configured company page and is not archived, the share targets the campaign's own post, it was requested inside
# the campaign window (a share asked for while open may go out after the close, because of pacing and the ceilings),
# and its commentary fits its kind. The reasons carry no personal data.
#
# + share - Queued share request
# + c - Its campaign, `()` when the row is gone
# + organizationUrn - The configured company page
# + return - The reason, or `()`
isolated function shareMismatch(sharing:ShareRequest share, campaign:Campaign? c, string organizationUrn) returns string? {
    if c is () {
        return "campaign not found";
    }
    if c.ownerUrn != organizationUrn {
        return "campaign is not owned by the configured page";
    }
    if c.archivedAt !is () {
        return "campaign archived";
    }
    if share.targetResourceUrn != c.resourceUrn {
        return "target is not the campaign's post";
    }
    if types:isBefore(share.requestedAt, c.opensAt) || !types:isBefore(share.requestedAt, c.closesAt) {
        return "requested outside the campaign window";
    }
    string? commentary = types:trimToNil(share.commentary);
    if types:hasCommentary(share.kind) {
        if commentary is () {
            return "commentary missing";
        }
        if tooLong(commentary) {
            return "commentary too long";
        }
    } else if commentary !is () {
        return "commentary on a plain repost";
    }
    return ();
}

# True when text is over LinkedIn's limit as readers see it (tags count as their names), or over what is stored.
#
# + text - Text with tag tokens
# + return - True when too long
isolated function tooLong(string text) returns boolean =>
    types:visibleText(text).length() > sharing:COMMENTARY_MAX_LENGTH || text.length() > sharing:STORED_TEXT_MAX_LENGTH;

# Why an own post's row can't be posted as it is (the worker's re-check, ADR-051): it must be the event's employee's
# own post (it is found by id alone, and the connection used is the event's employee's), with no campaign and no
# target, and carry its text within LinkedIn's limit.
#
# + share - The row
# + employeeId - The event's employee
# + return - The reason, or `()` when it can be posted
isolated function ownPostMismatch(sharing:ShareRequest share, types:EmployeeId employeeId) returns string? {
    if share.employeeId != employeeId {
        return "own post belongs to another employee";
    }
    if share.kind != types:OWN_POST {
        return "not an own post";
    }
    if share.campaignId !is () || share.targetResourceUrn !is () {
        return "own post with a campaign or target";
    }
    string? text = types:trimToNil(share.commentary);
    if text is () {
        return "own post text missing";
    }
    if tooLong(text) {
        return "own post text too long";
    }
    if share.photos.length() > linkedin:PHOTOS_MAX {
        return "own post has too many photos";
    }
    foreach linkedin:PostPhoto photo in share.photos {
        if !linkedin:isImageUrn(photo.imageUrn) {
            return "own post photo is not a LinkedIn image";
        }
    }
    return ();
}

isolated function failShare(HandlerContext ctx, sharing:ShareRequest share, types:FailureReason reason, string? code,
        string note) returns Outcome|error {
    sharing:ShareRequest failedShare = check sharing:markFailed(share, reason, code, ctx.now);
    check ctx.store.updateShare(failedShare, share.version, [sharing:repostFailedEvent(failedShare)]);
    return done(string `share failed: ${reason} (${note})`);
}

// ---- ActivityRemoved → engagement flagged invalid (C1) ----------------------------------------------
//
// The backstop of "Remove invalid activity" (ADR-010 amendment 2026-11-26): amplify-api flags the engagement right
// after the reversal, so this is usually a no-op. When that flag failed, this one sets it. An engagement that no longer
// exists (never expected: engagements are never deleted) fails the row for a person to look at.

isolated function handleActivityRemoved(HandlerContext ctx, events:ActivityRemoved event) returns Outcome|error {
    boolean|error flagged = ctx.store.markEngagementInvalid(event);
    if flagged is types:DomainError {
        return failed(string `engagement not flagged: ${flagged.message()}`);
    }
    return done(check flagged ? "engagement flagged invalid" : "engagement already flagged invalid");
}

// ---- EngagementRecorded → points (C2) + recognition (B12) -------------------------------------------

isolated function handleEngagementRecorded(HandlerContext ctx, events:EngagementRecorded event) returns Outcome|error {
    time:Utc occurredAt = check time:utcFromString(event.occurredAt);
    scoring:PointRule[] rules = check ctx.store.pointRules();
    // Priced at the rule in force when the engagement happened (plan M6).
    scoring:LedgerAppend|types:DomainError award = scoring:awardForEngagement(rules, {
        engagementId: event.engagementId,
        provider: event.provider,
        targetResourceUrn: event.targetResourceUrn,
        employeeId: event.employeeId,
        action: event.action,
        campaignId: event.campaignId
    }, ctx.correlationId, occurredAt);
    if award is types:DomainError {
        return failed(string `not scored: ${award.message()}`);
    }
    // `ON CONFLICT DO NOTHING` on the reference + recognition upkeep, one transaction (B12).
    boolean inserted = check ctx.store.appendLedger(award);
    return done(inserted ? "points awarded" : "already awarded");
}

# The LinkedIn mentions for the tags in a post's text: colleagues who can still be tagged, by their LinkedIn name and
# member URN, and the company page when its LinkedIn name is configured. A tag missing from the result is written as
# plain text, and so is every person tag when the lookup fails.
#
# + st - Store
# + text - The post's text or the repost's thoughts, with mention tokens
# + orgName - The page's exact LinkedIn name, empty = not linked
# + orgUrn - The page's organization URN
# + return - Targets by token ref, or an error
isolated function mentionTargets(Store st, string? text, string orgName, string orgUrn)
        returns map<linkedin:MentionTarget>|error {
    map<linkedin:MentionTarget> targets = {};
    if text is () {
        return targets;
    }
    types:MentionToken[] tokens = types:mentionTokens(text);
    if tokens.length() == 0 {
        return targets;
    }
    string[] ids = [];
    boolean page = false;
    foreach types:MentionToken token in tokens {
        string? employee = types:mentionedEmployee(token.ref);
        if employee is string && ids.indexOf(employee) is () {
            ids.push(employee);
        } else if token.ref == types:MENTION_ORG {
            page = true;
        }
    }
    // A tag never fails the post (ADR-052): when the lookup fails, every person tag is written as their name.
    connection:MentionableMember[] members = [];
    connection:MentionableMember[]|error found = st.mentionables(ids);
    if found is error {
        log:printError("Could not look up who can be tagged; tags are posted as plain names", found,
                tags = ids.length());
    } else {
        members = found;
    }
    foreach connection:MentionableMember m in members {
        string? name = connection:mentionName(m);
        if name is string {
            targets[types:MENTION_PERSON + ":" + m.employeeId] = {name, urn: m.memberUrn};
        }
    }
    string? pageName = types:trimToNil(orgName);
    if page && pageName is string {
        targets[types:MENTION_ORG] = {name: pageName, urn: orgUrn};
    }
    return targets;
}
