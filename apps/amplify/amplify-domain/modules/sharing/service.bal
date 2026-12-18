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

import amplify_common.linkedin;
import amplify_common.types;

import ballerina/time;

// ---- Derived status -------------------------------------------------------------------------------

# Share status from its facts, as `share_request_v` computes it.
#
# + request - Share request
# + return - `PUBLISHED` if published; `FAILED` if failed; else `QUEUED`
public isolated function shareStatus(ShareRequest request) returns ShareStatus {
    if request.publishedAt !is () {
        return PUBLISHED;
    }
    if request.failedAt !is () {
        return FAILED;
    }
    return QUEUED;
}

// ---- Aggregate rules (pure) -----------------------------------------------------------------------

# Builds a new share request. The campaign must be open and the connection usable.
#
# + campaign - Campaign snapshot
# + connection - Connection snapshot, `()` if the employee never connected
# + command - The request
# + id - New UUIDv7
# + now - Current time
# + minOwnWords - Words of their own the thoughts need (see `ownWordCount`); 0 = no check
# + return - The request (attempt 1), or a domain error
public isolated function newShareRequest(CampaignSnapshot campaign, ConnectionSnapshot? connection, ShareCommand command,
        string id, time:Utc now, int minOwnWords = COMMENTARY_MIN_OWN_WORDS_OFF)
        returns ShareRequest|types:DomainError {
    check ensureShareable(campaign, connection);
    string? commentary = check validCommentary(command.kind, command.commentary, campaign, minOwnWords);
    return {
        id,
        campaignId: campaign.id,
        employeeId: command.employeeId,
        provider: campaign.provider,
        providerApi: types:SHARE_ON_LINKEDIN,
        targetResourceUrn: campaign.resourceUrn,
        kind: command.kind,
        commentary,
        requestedAt: now,
        publishedAt: (),
        failedAt: (),
        failureReason: (),
        attempts: 1,
        lastErrorCode: (),
        engagementId: (),
        version: 1
    };
}

# Retries a failed request on the same row (C2, ADR-015): clears `failedAt` and `failureReason`, takes the
# new kind and commentary, bumps `attempts` and `version`. Only a `FAILED` request can be retried, and only
# with an open campaign and a usable connection.
#
# + request - Failed request
# + campaign - Campaign snapshot
# + connection - Connection snapshot
# + command - The new request
# + minOwnWords - Words of their own the thoughts need (see `ownWordCount`); 0 = no check
# + return - The re-queued request, or a domain error
public isolated function retryShare(ShareRequest request, CampaignSnapshot campaign, ConnectionSnapshot? connection,
        ShareCommand command, int minOwnWords = COMMENTARY_MIN_OWN_WORDS_OFF)
        returns ShareRequest|types:DomainError {
    ShareStatus status = shareStatus(request);
    if status == PUBLISHED {
        return types:domainError(types:ERR_SHARE_ALREADY_PUBLISHED, "You already shared this campaign");
    }
    if status == QUEUED {
        return types:domainError(types:ERR_SHARE_ALREADY_QUEUED, "Your share is already on its way");
    }
    check ensureShareable(campaign, connection);
    ShareRequest retried = request.clone();
    retried.kind = command.kind;
    retried.commentary = check validCommentary(command.kind, command.commentary, campaign, minOwnWords);
    retried.failedAt = ();
    retried.failureReason = ();
    retried.lastErrorCode = ();
    retried.attempts = request.attempts + 1;
    retried.version = request.version + 1;
    return retried;
}

# Builds a new own post (ADR-051): the employee's own text, published by Amplify as a new LinkedIn post. The text
# must meet the PO team's rules and the connection must be usable. No campaign, no target.
#
# + connection - Connection snapshot, `()` if the employee never connected
# + command - The post
# + rules - `own_post.*` settings
# + id - New UUIDv7
# + now - Current time
# + return - The queued own post (attempt 1), or a domain error
public isolated function newOwnPost(ConnectionSnapshot? connection, OwnPostCommand command, OwnPostRules rules,
        string id, time:Utc now) returns ShareRequest|types:DomainError {
    if connection is () || !connection.usable {
        return types:domainError(types:ERR_CONNECTION_NEEDS_RECONNECT, "Connect your LinkedIn account first");
    }
    string text = check validOwnPostText(command.text, rules);
    linkedin:PostPhoto[] photos = check validOwnPostPhotos(command.photos, rules);
    return {
        id,
        campaignId: (),
        employeeId: command.employeeId,
        provider: types:LINKEDIN,
        providerApi: types:SHARE_ON_LINKEDIN,
        targetResourceUrn: (),
        kind: types:OWN_POST,
        commentary: text,
        photos,
        categoryCode: command.categoryCode,
        requestedAt: now,
        publishedAt: (),
        failedAt: (),
        failureReason: (),
        attempts: 1,
        lastErrorCode: (),
        engagementId: (),
        version: 1
    };
}

# An own post's text, trimmed, or why it can't be posted.
#
# + raw - The text as sent
# + rules - `own_post.*` settings
# + return - The text, or `POST_TEXT_REQUIRED` / `POST_TEXT_TOO_LONG` / `POST_TEXT_TOO_SHORT` /
# `POST_TEXT_MISSING_REQUIRED`
public isolated function validOwnPostText(string raw, OwnPostRules rules) returns string|types:DomainError {
    string? text = types:trimToNil(raw);
    if text is () {
        return types:domainError(types:ERR_POST_TEXT_REQUIRED, "Write your post first");
    }
    // Tags count as the names readers see, not the tokens behind them (ADR-052).
    string shown = types:visibleText(text);
    if shown.length() > COMMENTARY_MAX_LENGTH || text.length() > STORED_TEXT_MAX_LENGTH {
        return types:domainError(types:ERR_POST_TEXT_TOO_LONG,
                string `Your post must be at most ${COMMENTARY_MAX_LENGTH} characters`);
    }
    if rules.minLength > 0 && shown.length() < rules.minLength {
        return types:domainError(types:ERR_POST_TEXT_TOO_SHORT,
                string `Write at least ${rules.minLength} characters`);
    }
    string? required = types:trimToNil(rules.requiredText);
    if required is string && !types:lowerCase(shown).includes(types:lowerCase(required)) {
        return types:domainError(types:ERR_POST_TEXT_MISSING_REQUIRED, string `Include ${required} in your post`);
    }
    return text;
}

# An own post's photos, trimmed, or why they can't be posted: at most `rules.maxPhotos` (and LinkedIn's 20), each an
# image id Amplify uploaded, used once, with alt text of at most `linkedin:PHOTO_ALT_TEXT_MAX_LENGTH` characters.
#
# + raw - The photos as sent, in order
# + rules - `own_post.*` settings
# + return - The photos, or `INVALID_PHOTO`
public isolated function validOwnPostPhotos(linkedin:PostPhoto[] raw, OwnPostRules rules)
        returns linkedin:PostPhoto[]|types:DomainError {
    // `rules.maxPhotos` is already 0 to `linkedin:PHOTOS_MAX`: amplify-api clamps the setting (one rule).
    int max = rules.maxPhotos;
    if raw.length() > 0 && max <= 0 {
        return types:domainError(types:ERR_INVALID_PHOTO, "Photos can't be added to posts right now");
    }
    if raw.length() > max {
        return types:domainError(types:ERR_INVALID_PHOTO, max == 1 ? "You can add 1 photo to a post"
            : string `You can add up to ${max} photos to a post`);
    }
    linkedin:PostPhoto[] photos = [];
    map<boolean> seen = {};
    foreach linkedin:PostPhoto p in raw {
        string urn = p.imageUrn.trim();
        if !linkedin:isImageUrn(urn) {
            return types:domainError(types:ERR_INVALID_PHOTO, "A photo isn't one Amplify uploaded");
        }
        if seen.hasKey(urn) {
            return types:domainError(types:ERR_INVALID_PHOTO, "The same photo is added twice");
        }
        seen[urn] = true;
        string? alt = types:trimToNil(p.altText);
        if alt is string && alt.length() > linkedin:PHOTO_ALT_TEXT_MAX_LENGTH {
            return types:domainError(types:ERR_INVALID_PHOTO,
                    string `Alt text must be at most ${linkedin:PHOTO_ALT_TEXT_MAX_LENGTH} characters`);
        }
        photos.push({imageUrn: urn, altText: alt});
    }
    return photos;
}

# The refusal when the employee has used the week's own posts.
#
# + weeklyLimit - The limit
# + return - `WEEKLY_LIMIT_REACHED`
public isolated function weeklyLimitReached(int weeklyLimit) returns types:DomainError =>
    types:domainError(types:ERR_WEEKLY_LIMIT_REACHED,
        string `You can post up to ${weeklyLimit} of your own posts in 7 days through Amplify. Try again in a few days.`);

# The refusal when the same own post is still waiting to be posted (a double click).
#
# + return - `SHARE_ALREADY_QUEUED` (the API answers 409 `DUPLICATE_ACTION`)
public isolated function ownPostAlreadyQueued() returns types:DomainError =>
    types:domainError(types:ERR_SHARE_ALREADY_QUEUED, "This post is already on its way to LinkedIn");

# Guard the job runs right before calling LinkedIn, so a rerun never posts twice.
#
# + request - Share request
# + return - `SHARE_ALREADY_PUBLISHED` or `SHARE_NOT_QUEUED` unless it is `QUEUED`
public isolated function ensurePublishable(ShareRequest request) returns types:DomainError? {
    ShareStatus status = shareStatus(request);
    if status == PUBLISHED {
        return types:domainError(types:ERR_SHARE_ALREADY_PUBLISHED, "Already published");
    }
    if status == FAILED {
        return types:domainError(types:ERR_SHARE_NOT_QUEUED, "The request failed; it must be retried first");
    }
    return ();
}

# Records a successful publish: sets `publishedAt`, clears the commentary (privacy), links the engagement
# and builds the engagement fact plus `EngagementRecorded`.
#
# + request - Queued request
# + activityUrn - `x-restli-id` LinkedIn returned
# + actorMemberUrn - Member who posted
# + engagementId - New UUIDv7 for the engagement
# + now - Current time
# + return - The result, or a domain error if the request isn't queued
public isolated function markPublished(ShareRequest request, types:PostUrn activityUrn, types:MemberUrn actorMemberUrn,
        string engagementId, time:Utc now) returns PublishResult|types:DomainError {
    check ensurePublishable(request);
    ShareRequest published = request.clone();
    published.publishedAt = now;
    published.commentary = ();
    published.photos = from linkedin:PostPhoto photo in request.photos select {imageUrn: photo.imageUrn};
    published.engagementId = engagementId;
    published.version = request.version + 1;
    Engagement engagement = {
        id: engagementId,
        provider: request.provider,
        providerApi: request.providerApi,
        origin: types:IN_APP,
        // An own post has no target: the engagement is on the post itself.
        targetResourceUrn: request.targetResourceUrn ?: activityUrn,
        campaignId: request.campaignId,
        actorMemberUrn,
        employeeId: request.employeeId,
        action: request.kind,
        activityUrn,
        occurredAt: now,
        observedAt: now,
        lastVerifiedAt: (),
        deletedAt: ()
    };
    return {request: published, engagement, outbox: [engagementRecordedEvent(engagement)]};
}

# Settles a publish whose engagement was already recorded (the engagement unique keys fired: an earlier
# round already posted this target for this employee, or the same activity came back twice). The post went
# out, so the request is `PUBLISHED` and points at the engagement that already exists; no new engagement
# and no `EngagementRecorded`, so nothing is scored twice.
#
# + result - From `markPublished`
# + existingEngagementId - Id of the engagement already stored
# + return - The request to store, with no events, or an error
public isolated function asDuplicatePublish(PublishResult result, string existingEngagementId)
        returns ShareRequest|error {
    // `cloneWithType` makes a mutable copy even when `result` is read-only (it is, inside the gate);
    // `clone()` of a read-only value is the same read-only value.
    ShareRequest request = check result.request.cloneWithType();
    request.engagementId = existingEngagementId;
    return request;
}

# Records a failed publish.
#
# + request - Queued request
# + reason - Why
# + errorCode - Provider error code, if any
# + now - Current time
# + return - The failed request, or a domain error if it isn't queued
public isolated function markFailed(ShareRequest request, types:FailureReason reason, string? errorCode, time:Utc now)
        returns ShareRequest|types:DomainError {
    check ensurePublishable(request);
    ShareRequest failed = request.clone();
    failed.failedAt = now;
    failed.failureReason = reason;
    failed.lastErrorCode = errorCode;
    failed.version = request.version + 1;
    if request.kind == types:OWN_POST {
        // A failed own post is final: the employee writes it again from scratch (the portal never shows the old
        // text), so its words go now, as on publish and erasure. The image ids stay for "Your posts".
        failed.commentary = ();
        failed.photos = from linkedin:PostPhoto photo in request.photos select {imageUrn: photo.imageUrn};
    }
    return failed;
}

# Reaction to `ConnectionRevoked` / `ConnectionRemoved`: an unpublished, queued request fails with
# `NEEDS_RECONNECT`. Published and already failed requests are left alone.
#
# + request - Share request
# + now - Current time
# + return - The failed request, or `()` when nothing changes
public isolated function failForLostConnection(ShareRequest request, time:Utc now) returns ShareRequest? {
    ShareRequest|types:DomainError failed = markFailed(request, types:NEEDS_RECONNECT, (), now);
    return failed is ShareRequest ? failed : ();
}

// ---- Use cases ------------------------------------------------------------------------------------

# Requests a share (`POST /campaigns/{id}/shares`). One row per campaign per employee: a new request
# inserts it, a request after `FAILED` retries the same row, anything else is refused.
#
# + repo - Share repository
# + campaign - Campaign snapshot
# + connection - Connection snapshot
# + command - The request
# + now - Current time
# + minOwnWords - Words of their own the thoughts need (see `ownWordCount`); 0 = no check
# + return - The queued request, a domain error, or a repository error
public isolated function requestShare(ShareRepository repo, CampaignSnapshot campaign, ConnectionSnapshot? connection,
        ShareCommand command, time:Utc now, int minOwnWords = COMMENTARY_MIN_OWN_WORDS_OFF)
        returns ShareRequest|error {
    ShareRequest? existing = check repo.findByCampaignAndEmployee(campaign.id, command.employeeId);
    // One share award per post: a native reshare the engagement sync already recorded covers it, so the in-app share
    // would only post a second copy on LinkedIn for no points.
    if (existing is () || existing.publishedAt is ())
            && check repo.hasShareOf(command.employeeId, campaign.provider, campaign.resourceUrn) {
        return types:domainError(types:ERR_SHARE_ALREADY_PUBLISHED, "You already shared this post on LinkedIn");
    }
    if existing is ShareRequest {
        ShareRequest retried = check retryShare(existing, campaign, connection, command, minOwnWords);
        check repo.update(retried, existing.version, [repostRequestedEvent(retried)]);
        return retried;
    }
    ShareRequest request = check newShareRequest(campaign, connection, command, types:newUuidV7(), now, minOwnWords);
    check repo.insert(request, [repostRequestedEvent(request)]);
    return request;
}

# Posts the employee's own text (`POST /own-posts`, ADR-051). Each call is a new post; at most
# `rules.weeklyLimit` that didn't fail in any 7 days.
#
# + repo - Share repository
# + connection - Connection snapshot
# + command - The post
# + rules - `own_post.*` settings
# + now - Current time
# + return - The queued own post, a domain error (incl. `WEEKLY_LIMIT_REACHED`), or a repository error
public isolated function requestOwnPost(ShareRepository repo, ConnectionSnapshot? connection, OwnPostCommand command,
        OwnPostRules rules, time:Utc now) returns ShareRequest|error {
    ShareRequest request = check newOwnPost(connection, command, rules, types:newUuidV7(), now);
    check repo.insertOwnPost(request, [repostRequestedEvent(request)], rules.weeklyLimit);
    return request;
}

// ---- Helpers --------------------------------------------------------------------------------------

isolated function ensureShareable(CampaignSnapshot campaign, ConnectionSnapshot? connection) returns types:DomainError? {
    if !campaign.open {
        return types:domainError(types:ERR_CAMPAIGN_NOT_OPEN, "This campaign isn't open for sharing");
    }
    if connection is () || !connection.usable {
        return types:domainError(types:ERR_CONNECTION_NEEDS_RECONNECT, "Connect your LinkedIn account first");
    }
    return ();
}

isolated function validCommentary(types:ShareKind kind, string? raw, CampaignSnapshot campaign, int minOwnWords)
        returns string?|types:DomainError {
    string? commentary = types:trimToNil(raw);
    if types:hasCommentary(kind) {
        if commentary is () {
            return types:domainError(types:ERR_COMMENTARY_REQUIRED, "Add your thoughts, or choose a plain repost");
        }
        if types:visibleText(commentary).length() > COMMENTARY_MAX_LENGTH
                || commentary.length() > STORED_TEXT_MAX_LENGTH {
            return types:domainError(types:ERR_COMMENTARY_TOO_LONG,
                    string `Your thoughts must be at most ${COMMENTARY_MAX_LENGTH} characters`);
        }
        // The bonus is for the employee's own words: thoughts that only repeat the post (its title pasted in, as a
        // script did) don't earn it.
        if minOwnWords > 0 && ownWordCount(commentary, campaign) < minOwnWords {
            return types:domainError(types:ERR_COMMENTARY_NOT_OWN_WORDS,
                    string `Add at least ${minOwnWords} words of your own; words copied from the post don't count`);
        }
        return commentary;
    }
    if commentary !is () {
        return types:domainError(types:ERR_COMMENTARY_NOT_ALLOWED, "A plain repost has no commentary");
    }
    return ();
}

# Distinct words in `thoughts` that are not in the campaign title or summary. Case (in any script), punctuation and
# links don't matter; hashtags and @-mentions in the thoughts aren't words at all; and one-character words (`a`, `5`
# in `5.1`) don't count. So pasting the title back, a row of hashtags or repeating a word earns nothing.
#
# + thoughts - The employee's words
# + campaign - Campaign snapshot (title and summary)
# + return - How many distinct words of their own the thoughts have
public isolated function ownWordCount(string thoughts, CampaignSnapshot campaign) returns int =>
    ownWordCountOf(thoughts, campaign.title, campaign.summary);

# `ownWordCount` from the post's title and summary alone (the engagement sync has no `CampaignSnapshot`).
#
# + thoughts - The employee's words
# + title - The post's title
# + summary - The post's summary
# + return - How many distinct words of their own the thoughts have
public isolated function ownWordCountOf(string thoughts, string title, string? summary) returns int {
    map<boolean> post = wordsOf(title);
    foreach string word in wordsOf(summary).keys() {
        post[word] = true;
    }
    int own = 0;
    // Whole `#tag` and `@name` tokens go first: their text isn't the employee's thoughts. In the post, a hashtag's
    // word still counts as the post's (wordsOf drops only the `#`), so `Choreo Labs` stays copied after `#ChoreoLabs`.
    // A tag is someone's name, not the employee's words: tokens go first, whole.
    string untagged = re `@\[[^\[\]\r\n]{1,100}\]\(amplify:[^)\s]{1,300}\)`.replaceAll(thoughts, " ");
    foreach string word in wordsOf(re `[#@]\S*`.replaceAll(untagged, " ")).keys() {
        if !post.hasKey(word) {
            own += 1;
        }
    }
    return own;
}

# Distinct words of `text`: lower-cased in any script, links removed, split on anything that isn't a letter or a digit,
# one-character words left out.
#
# + text - Text, or `()`
# + return - The words, as map keys
isolated function wordsOf(string? text) returns map<boolean> {
    map<boolean> words = {};
    if text is () {
        return words;
    }
    string withoutLinks = re `https?://\S+`.replaceAll(types:lowerCase(text), " ");
    foreach string word in re `[^\p{L}\p{N}]+`.split(withoutLinks) {
        if word.length() > 1 {
            words[word] = true;
        }
    }
    return words;
}
