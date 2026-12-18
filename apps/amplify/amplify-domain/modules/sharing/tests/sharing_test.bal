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

import amplify_common.events;
import amplify_common.types;

import ballerina/test;
import ballerina/time;

final time:Utc T0 = [1790000000, 0];
final CampaignSnapshot OPEN_CAMPAIGN = {id: "c1", provider: types:LINKEDIN, resourceUrn: "urn:li:share:6999", open: true};
final ConnectionSnapshot ACTIVE_CONNECTION = {memberUrn: "urn:li:person:abc", usable: true};

isolated class InMemoryShares {
    *ShareRepository;
    private map<ShareRequest> rows = {};
    private events:OutboxEvent[] outbox = [];
    private map<boolean> shared = {};

    # Test helper: the employee has a share of the post recorded (a native reshare synced first, for example).
    #
    # + employeeId - Employee
    # + resourceUrn - Post
    isolated function addShareOf(types:EmployeeId employeeId, string resourceUrn) {
        lock {
            self.shared[employeeId + "|" + resourceUrn] = true;
        }
    }

    public isolated function hasShareOf(types:EmployeeId employeeId, string provider, string resourceUrn)
            returns boolean|error {
        lock {
            return self.shared.hasKey(employeeId + "|" + resourceUrn);
        }
    }

    public isolated function findByCampaignAndEmployee(string campaignId, types:EmployeeId employeeId) returns ShareRequest|error? {
        lock {
            return self.rows[campaignId + "|" + employeeId].clone();
        }
    }

    public isolated function insert(ShareRequest request, events:OutboxEvent[] outbox) returns error? {
        string key = keyOf(request);
        lock {
            if self.rows.hasKey(key) {
                return error("unique (campaign_id, employee_id)");
            }
            self.rows[key] = request.clone();
            self.outbox.push(...outbox.clone());
        }
    }

    public isolated function insertOwnPost(ShareRequest request, events:OutboxEvent[] outbox, int weeklyLimit)
            returns error? {
        string key = keyOf(request);
        string employeeId = request.employeeId;
        time:Utc since = time:utcAddSeconds(request.requestedAt, -604800);
        string? text = request.commentary;
        lock {
            foreach ShareRequest r in self.rows {
                if r.employeeId == employeeId && r.kind == types:OWN_POST && r.publishedAt is () && r.failedAt is ()
                        && r.commentary == text {
                    return ownPostAlreadyQueued();
                }
            }
            int posted = 0;
            foreach ShareRequest r in self.rows {
                if r.employeeId == employeeId && r.kind == types:OWN_POST && r.failedAt is ()
                        && types:isBefore(since, r.requestedAt) {
                    posted += 1;
                }
            }
            if weeklyLimit > 0 && posted >= weeklyLimit {
                return weeklyLimitReached(weeklyLimit);
            }
            self.rows[key] = request.clone();
            self.outbox.push(...outbox.clone());
        }
    }

    public isolated function update(ShareRequest request, int expectedVersion, events:OutboxEvent[] outbox) returns error? {
        string key = keyOf(request);
        lock {
            ShareRequest? stored = self.rows[key];
            if stored is () || stored.version != expectedVersion || stored.id != request.id {
                return types:domainError(types:ERR_VERSION_CONFLICT, "stale");
            }
            self.rows[key] = request.clone();
            self.outbox.push(...outbox.clone());
        }
    }

    public isolated function count() returns int {
        lock {
            return self.rows.length();
        }
    }

    public isolated function events() returns events:OutboxEvent[] {
        lock {
            return self.outbox.clone();
        }
    }
}

# A campaign share is keyed by campaign and employee (its unique key); an own post by its id.
isolated function keyOf(ShareRequest r) returns string {
    string? campaignId = r.campaignId;
    return campaignId is string ? campaignId + "|" + r.employeeId : "own|" + r.id;
}

isolated function code(any|error result) returns string {
    if result is types:DomainError {
        return result.detail().code;
    }
    return result is error ? "ERROR" : "OK";
}

function repost() returns ShareCommand => {employeeId: "emp-1", kind: types:REPOST};

function withThoughts(string text = "Great news") returns ShareCommand =>
    {employeeId: "emp-1", kind: types:REPOST_COMMENTARY, commentary: text};

@test:Config
function newRequestIsQueued() returns error? {
    ShareRequest r = check newShareRequest(OPEN_CAMPAIGN, ACTIVE_CONNECTION, withThoughts(" Great news "), "s1", T0);
    test:assertEquals(shareStatus(r), QUEUED);
    test:assertEquals(r.attempts, 1);
    test:assertEquals(r.commentary, "Great news");
    test:assertEquals(r.targetResourceUrn, "urn:li:share:6999");
}

@test:Config
function shareNeedsOpenCampaignAndActiveConnection() {
    CampaignSnapshot closed = {id: "c1", provider: types:LINKEDIN, resourceUrn: "urn:li:share:6999", open: false};
    test:assertEquals(code(newShareRequest(closed, ACTIVE_CONNECTION, repost(), "s1", T0)), types:ERR_CAMPAIGN_NOT_OPEN);
    test:assertEquals(code(newShareRequest(OPEN_CAMPAIGN, (), repost(), "s1", T0)), types:ERR_CONNECTION_NEEDS_RECONNECT);
    ConnectionSnapshot expired = {memberUrn: "urn:li:person:abc", usable: false};
    test:assertEquals(code(newShareRequest(OPEN_CAMPAIGN, expired, repost(), "s1", T0)), types:ERR_CONNECTION_NEEDS_RECONNECT);
}

@test:Config
function commentaryRulesFollowTheKind() {
    test:assertEquals(code(newShareRequest(OPEN_CAMPAIGN, ACTIVE_CONNECTION, withThoughts("  "), "s1", T0)),
            types:ERR_COMMENTARY_REQUIRED);
    string long = "";
    foreach int i in 0 ... COMMENTARY_MAX_LENGTH {
        long += "x";
    }
    test:assertEquals(code(newShareRequest(OPEN_CAMPAIGN, ACTIVE_CONNECTION, withThoughts(long), "s1", T0)),
            types:ERR_COMMENTARY_TOO_LONG);
    ShareCommand plainWithText = {employeeId: "emp-1", kind: types:REPOST, commentary: "hi"};
    test:assertEquals(code(newShareRequest(OPEN_CAMPAIGN, ACTIVE_CONNECTION, plainWithText, "s1", T0)),
            types:ERR_COMMENTARY_NOT_ALLOWED);
}

final CampaignSnapshot INTEGRATOR = {
    id: "c1",
    provider: types:LINKEDIN,
    resourceUrn: "urn:li:share:6999",
    open: true,
    title: "WSO2 Integrator 5.1 is here",
    summary: "Faster builds, new AI connectors and a fresh low-code designer."
};

function thoughtsOn(CampaignSnapshot campaign, string text, int minOwnWords = 5) returns string =>
    code(newShareRequest(campaign, ACTIVE_CONNECTION, withThoughts(text), "s1", T0, minOwnWords));

@test:Config
function thoughtsCopiedFromThePostAreRefused() {
    // The title pasted back (what the console script sent), with case and punctuation changed.
    test:assertEquals(thoughtsOn(INTEGRATOR, "WSO2 Integrator 5.1 is here"), types:ERR_COMMENTARY_NOT_OWN_WORDS);
    test:assertEquals(thoughtsOn(INTEGRATOR, "wso2 INTEGRATOR 5.1 is here!!!"), types:ERR_COMMENTARY_NOT_OWN_WORDS);
    // Title and summary words, hashtags of them and a link add nothing of their own.
    test:assertEquals(thoughtsOn(INTEGRATOR, "#ChoreoLabs #Integrator: new AI connectors, faster builds https://choreolabs.com/x"),
            types:ERR_COMMENTARY_NOT_OWN_WORDS);
    // Repeats and one-character words don't count: "great" is the only word of their own.
    test:assertEquals(thoughtsOn(INTEGRATOR, "great great great a b c d e WSO2 Integrator"),
            types:ERR_COMMENTARY_NOT_OWN_WORDS);
    // A row of hashtags or mentions isn't thoughts, even when their words aren't in the post.
    test:assertEquals(thoughtsOn(INTEGRATOR, "#excellent #proud #teamwork #shipping #congratulations"),
            types:ERR_COMMENTARY_NOT_OWN_WORDS);
    test:assertEquals(thoughtsOn(INTEGRATOR, "@alice @bob @carol @dave @erin WSO2 Integrator"),
            types:ERR_COMMENTARY_NOT_OWN_WORDS);
    // Case outside ASCII doesn't matter either: a French title pasted back in capitals.
    CampaignSnapshot french = {id: "c2", provider: types:LINKEDIN, resourceUrn: "urn:li:share:7001", open: true,
        title: "équipe école été élève énergie"};
    test:assertEquals(thoughtsOn(french, "ÉQUIPE ÉCOLE ÉTÉ ÉLÈVE ÉNERGIE"), types:ERR_COMMENTARY_NOT_OWN_WORDS);
}

@test:Config
function thoughtsNeedTheMinimumOfTheirOwnWords() {
    // Four of their own (proud, of, our, team): one short of five.
    test:assertEquals(thoughtsOn(INTEGRATOR, "Proud of our team. WSO2 Integrator 5.1 is here"),
            types:ERR_COMMENTARY_NOT_OWN_WORDS);
    // Six of their own.
    test:assertEquals(thoughtsOn(INTEGRATOR, "Proud of our team, worth trying the new WSO2 Integrator"), "OK");
    // The threshold is the caller's: four is enough at four, and 0 turns the check off.
    test:assertEquals(thoughtsOn(INTEGRATOR, "Proud of our team. WSO2 Integrator 5.1 is here", 4), "OK");
    test:assertEquals(thoughtsOn(INTEGRATOR, "WSO2 Integrator 5.1 is here", 0), "OK");
    test:assertEquals(code(newShareRequest(INTEGRATOR, ACTIVE_CONNECTION, withThoughts("WSO2 Integrator"), "s1", T0)),
            "OK", "off unless the caller asks for it");
    // Letters outside ASCII are words too.
    test:assertEquals(thoughtsOn(INTEGRATOR, "Très fier de notre équipe à Colombo"), "OK");
}

@test:Config
function ownWordsCountDistinctWordsOutsideThePost() {
    test:assertEquals(ownWordCount("WSO2 Integrator 5.1 is here", INTEGRATOR), 0);
    test:assertEquals(ownWordCount("Proud of our team, proud of our team!", INTEGRATOR), 4);
    CampaignSnapshot noSummary = {id: "c1", provider: types:LINKEDIN, resourceUrn: "urn:li:share:6999", open: true};
    test:assertEquals(ownWordCount("Great news everyone", noSummary), 3);
    // Hashtags and mentions add nothing, but the words around them still count.
    test:assertEquals(ownWordCount("Proud of our team #proud @alice", INTEGRATOR), 4);
    test:assertEquals(ownWordCount("Ελληνικά ΚΑΛΆ ΝΈΑ καλά νέα", noSummary), 3);
}

@test:Config
function retryChecksTheNewThoughts() returns error? {
    ShareRequest first = check newShareRequest(INTEGRATOR, ACTIVE_CONNECTION, repost(), "s1", T0, 5);
    ShareRequest failed = check markFailed(first, types:PROVIDER_REJECTED, "422", T0);
    test:assertEquals(code(retryShare(failed, INTEGRATOR, ACTIVE_CONNECTION, withThoughts("WSO2 Integrator 5.1"), 5)),
            types:ERR_COMMENTARY_NOT_OWN_WORDS);
    InMemoryShares repo = new;
    test:assertEquals(code(requestShare(repo, INTEGRATOR, ACTIVE_CONNECTION, withThoughts("WSO2 Integrator"), T0, 5)),
            types:ERR_COMMENTARY_NOT_OWN_WORDS);
    test:assertEquals(repo.count(), 0, "a refused share stores nothing");
}

@test:Config
function publishClearsCommentaryAndRecordsEngagement() returns error? {
    ShareRequest r = check newShareRequest(OPEN_CAMPAIGN, ACTIVE_CONNECTION, withThoughts(), "s1", T0);
    PublishResult result = check markPublished(r, "urn:li:share:7001", "urn:li:person:abc", "g1", T0);
    test:assertEquals(shareStatus(result.request), PUBLISHED);
    test:assertEquals(result.request.commentary, (), "commentary kept only until published");
    test:assertEquals(result.request.engagementId, "g1");
    test:assertEquals(result.engagement.action, types:REPOST_COMMENTARY);
    test:assertEquals(result.engagement.origin, types:IN_APP);
    test:assertEquals(result.engagement.activityUrn, "urn:li:share:7001");
    test:assertEquals(result.outbox[0].eventType, events:ENGAGEMENT_RECORDED);
    test:assertEquals(result.outbox[0].idempotencyKey, "EngagementRecorded:g1");
}

@test:Config
function neverPostTwice() returns error? {
    ShareRequest r = check newShareRequest(OPEN_CAMPAIGN, ACTIVE_CONNECTION, repost(), "s1", T0);
    ShareRequest published = (check markPublished(r, "urn:li:share:7001", "urn:li:person:abc", "g1", T0)).request;
    test:assertEquals(code(ensurePublishable(published)), types:ERR_SHARE_ALREADY_PUBLISHED);
    test:assertEquals(code(markPublished(published, "urn:li:share:7002", "urn:li:person:abc", "g2", T0)),
            types:ERR_SHARE_ALREADY_PUBLISHED);
    test:assertEquals(code(markFailed(published, types:PROVIDER_REJECTED, (), T0)), types:ERR_SHARE_ALREADY_PUBLISHED,
            "published and failed are exclusive");
}

@test:Config
function failedRequestCantPublishUntilRetried() returns error? {
    ShareRequest r = check newShareRequest(OPEN_CAMPAIGN, ACTIVE_CONNECTION, repost(), "s1", T0);
    ShareRequest failed = check markFailed(r, types:PROVIDER_REJECTED, "422", T0);
    test:assertEquals(shareStatus(failed), FAILED);
    test:assertEquals(failed.failureReason, types:PROVIDER_REJECTED);
    test:assertEquals(code(markPublished(failed, "urn:li:share:1", "urn:li:person:abc", "g1", T0)), types:ERR_SHARE_NOT_QUEUED);
}

@test:Config
function retryReusesTheRow() returns error? {
    InMemoryShares repo = new;
    ShareRequest first = check requestShare(repo, OPEN_CAMPAIGN, ACTIVE_CONNECTION, repost(), T0);
    test:assertEquals(code(requestShare(repo, OPEN_CAMPAIGN, ACTIVE_CONNECTION, repost(), T0)), types:ERR_SHARE_ALREADY_QUEUED);

    ShareRequest failed = check markFailed(first, types:NEEDS_RECONNECT, (), T0);
    check repo.update(failed, first.version, [repostFailedEvent(failed)]);

    ShareRequest retried = check requestShare(repo, OPEN_CAMPAIGN, ACTIVE_CONNECTION, withThoughts(), types:addDays(T0, 1));
    test:assertEquals(retried.id, first.id, "C2: same row");
    test:assertEquals(repo.count(), 1, "one row per campaign per employee");
    test:assertEquals(retried.attempts, 2);
    test:assertEquals(retried.failedAt, ());
    test:assertEquals(retried.failureReason, ());
    test:assertEquals(retried.kind, types:REPOST_COMMENTARY, "new kind taken");
    test:assertEquals(shareStatus(retried), QUEUED);
    test:assertEquals(repo.events().map(e => e.idempotencyKey),
            ["RepostRequested:" + first.id + ":1", "RepostFailed:" + first.id + ":1", "RepostRequested:" + first.id + ":2"]);
}

@test:Config
function retryStillNeedsActiveConnection() returns error? {
    ShareRequest r = check newShareRequest(OPEN_CAMPAIGN, ACTIVE_CONNECTION, repost(), "s1", T0);
    ShareRequest failed = check markFailed(r, types:NEEDS_RECONNECT, (), T0);
    test:assertEquals(code(retryShare(failed, OPEN_CAMPAIGN, {memberUrn: "urn:li:person:abc", usable: false}, repost())),
            types:ERR_CONNECTION_NEEDS_RECONNECT);
}

@test:Config
function publishedShareCantBeRequestedAgain() returns error? {
    InMemoryShares repo = new;
    ShareRequest first = check requestShare(repo, OPEN_CAMPAIGN, ACTIVE_CONNECTION, repost(), T0);
    PublishResult published = check markPublished(first, "urn:li:share:7001", "urn:li:person:abc", "g1", T0);
    check repo.update(published.request, first.version, published.outbox);
    test:assertEquals(code(requestShare(repo, OPEN_CAMPAIGN, ACTIVE_CONNECTION, repost(), T0)), types:ERR_SHARE_ALREADY_PUBLISHED);
}

@test:Config
function aNativeReshareAlreadySyncedCoversTheInAppShare() returns error? {
    InMemoryShares repo = new;
    repo.addShareOf("emp-1", OPEN_CAMPAIGN.resourceUrn);
    test:assertEquals(code(requestShare(repo, OPEN_CAMPAIGN, ACTIVE_CONNECTION, repost(), T0)),
            types:ERR_SHARE_ALREADY_PUBLISHED, "one share award per post: no second copy posted for no points");
    test:assertEquals(check repo.findByCampaignAndEmployee(OPEN_CAMPAIGN.id, "emp-1"), (), "nothing queued");
}

@test:Config
function lostConnectionFailsOnlyQueuedRequests() returns error? {
    ShareRequest queued = check newShareRequest(OPEN_CAMPAIGN, ACTIVE_CONNECTION, repost(), "s1", T0);
    ShareRequest? failed = failForLostConnection(queued, T0);
    test:assertTrue(failed is ShareRequest);
    if failed is ShareRequest {
        test:assertEquals(failed.failureReason, types:NEEDS_RECONNECT);
        test:assertEquals(failForLostConnection(failed, T0), (), "already failed: unchanged");
    }
    ShareRequest published = (check markPublished(queued, "urn:li:share:1", "urn:li:person:abc", "g1", T0)).request;
    test:assertEquals(failForLostConnection(published, T0), (), "published: unchanged");
}

// Domain review H-5: a publish that hit the engagement unique keys settles as PUBLISHED on the existing
// engagement, with no second engagement event (no double points).
@test:Config
function duplicatePublishSettlesOnTheExistingEngagement() returns error? {
    ShareRequest r = check newShareRequest(OPEN_CAMPAIGN, ACTIVE_CONNECTION, withThoughts(), "s1", T0);
    PublishResult result = check markPublished(r, "urn:li:share:7001", "urn:li:person:abc", "g-new", T0);
    ShareRequest settled = check asDuplicatePublish(result.cloneReadOnly(), "g-existing");
    test:assertEquals(shareStatus(settled), PUBLISHED);
    test:assertEquals(settled.engagementId, "g-existing");
    test:assertEquals(settled.version, r.version + 1);
    test:assertEquals(settled.commentary, ());
}

// ---- Own posts (ADR-051) ------------------------------------------------------------------------------

final OwnPostRules OWN_RULES = {weeklyLimit: 2, minLength: 20, requiredText: "#ChoreoLabs"};

function ownPost(string text) returns OwnPostCommand => {employeeId: "emp-1", text};

@test:Config
function ownPostIsQueuedWithoutCampaign() returns error? {
    ShareRequest r = check newOwnPost(ACTIVE_CONNECTION, ownPost("  We shipped the new designer #choreolabs  "),
            OWN_RULES, "o1", T0);
    test:assertEquals(r.kind, types:OWN_POST);
    test:assertEquals(r.campaignId, ());
    test:assertEquals(r.targetResourceUrn, ());
    test:assertEquals(r.commentary, "We shipped the new designer #choreolabs");
    test:assertEquals(shareStatus(r), QUEUED);
}

@test:Config
function ownPostCarriesWhatItIsAbout() returns error? {
    ShareRequest r = check newOwnPost(ACTIVE_CONNECTION, {employeeId: "emp-1",
        text: "We were at the summit #ChoreoLabs", categoryCode: "EVENT"}, OWN_RULES, "o1", T0);
    test:assertEquals(r.categoryCode, "EVENT");
    ShareRequest none = check newOwnPost(ACTIVE_CONNECTION, ownPost("We shipped the new designer #choreolabs"),
            OWN_RULES, "o2", T0);
    test:assertEquals(none.categoryCode, (), "a client that doesn't ask sends none");
}

@test:Config
function ownPostCarriesItsPhotosUntilPublishedThenDropsTheAltText() returns error? {
    ShareRequest r = check newOwnPost(ACTIVE_CONNECTION, {employeeId: "emp-1",
        text: "We shipped the new designer #ChoreoLabs", photos: [{imageUrn: " urn:li:image:C4E10AQF_1 ",
            altText: " Team "}, {imageUrn: "urn:li:image:C4E10AQF_2", altText: "  "}]}, OWN_RULES, "o1", T0);
    test:assertEquals(r.photos, [{imageUrn: "urn:li:image:C4E10AQF_1", altText: "Team"},
        {imageUrn: "urn:li:image:C4E10AQF_2", altText: ()}], "trimmed, in order");
    PublishResult p = check markPublished(r, "urn:li:share:9", "urn:li:person:abc", "eng-1", T0);
    test:assertEquals(p.request.photos, [{imageUrn: "urn:li:image:C4E10AQF_1", altText: ()},
        {imageUrn: "urn:li:image:C4E10AQF_2", altText: ()}], "the image ids stay; the alt text is cleared like the text");
}

@test:Config
function aFailedOwnPostDropsItsTextAndAltText() returns error? {
    ShareRequest r = check newOwnPost(ACTIVE_CONNECTION, {employeeId: "emp-1",
        text: "We shipped the new designer #ChoreoLabs", photos: [{imageUrn: "urn:li:image:F1", altText: "Team"}]},
        OWN_RULES, "o1", T0);
    ShareRequest failed = check markFailed(r, types:PROVIDER_REJECTED, "PHOTO_REFUSED", T0);
    test:assertEquals(shareStatus(failed), FAILED);
    test:assertEquals(failed.commentary, (), "the employee writes a failed own post again from scratch");
    test:assertEquals(failed.photos, [{imageUrn: "urn:li:image:F1", altText: ()}], "ids stay, alt text goes");
    test:assertEquals(failed.lastErrorCode, "PHOTO_REFUSED", "\"post it again\" still shows");

    ShareRequest share = check newShareRequest(OPEN_CAMPAIGN, ACTIVE_CONNECTION, repost(), "s1", T0);
    ShareRequest failedShare = check markFailed(share, types:PROVIDER_REJECTED, "422", T0);
    test:assertEquals(failedShare.commentary, share.commentary, "a campaign share keeps its words for the retry");
}

@test:Config
function ownPostPhotoRules() {
    string text = "We shipped the new designer #ChoreoLabs";
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, {employeeId: "emp-1", text,
        photos: [{imageUrn: "urn:li:share:1"}]}, OWN_RULES, "o1", T0)), types:ERR_INVALID_PHOTO, "only an image id");
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, {employeeId: "emp-1", text,
        photos: [{imageUrn: "urn:li:image:A"}, {imageUrn: "urn:li:image:A"}]}, OWN_RULES, "o1", T0)),
            types:ERR_INVALID_PHOTO, "the same photo twice");
    string longAlt = "";
    foreach int i in 0 ... 300 {
        longAlt += "x";
    }
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, {employeeId: "emp-1", text,
        photos: [{imageUrn: "urn:li:image:A", altText: longAlt}]}, OWN_RULES, "o1", T0)), types:ERR_INVALID_PHOTO);
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, {employeeId: "emp-1", text,
        photos: [{imageUrn: "urn:li:image:A"}]}, OWN_RULES, "o1", T0)), "OK", "a photo without alt text is fine");
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, {employeeId: "emp-1", text, photos: [{imageUrn: "  "}]},
            OWN_RULES, "o1", T0)), types:ERR_INVALID_PHOTO, "a blank photo id is refused, not dropped");
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, {employeeId: "emp-1", text}, OWN_RULES, "o1", T0)), "OK",
            "no photo at all is fine");
}

@test:Config
function ownPostPhotoCountFollowsTheSetting() {
    string text = "We shipped the new designer #ChoreoLabs";
    OwnPostRules five = {weeklyLimit: 2, minLength: 20, requiredText: "#ChoreoLabs", maxPhotos: 5};
    OwnPostRules off = {weeklyLimit: 2, minLength: 20, requiredText: "#ChoreoLabs", maxPhotos: 0};
    OwnPostCommand six = {employeeId: "emp-1", text, photos: from int i in 1 ... 6 select {imageUrn: string `urn:li:image:P${i}`}};
    OwnPostCommand fiveOf = {employeeId: "emp-1", text, photos: six.photos.slice(0, 5)};
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, fiveOf, five, "o1", T0)), "OK", "five photos");
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, six, five, "o1", T0)), types:ERR_INVALID_PHOTO, "six is too many");
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, {employeeId: "emp-1", text, photos: [{imageUrn: "urn:li:image:P1"}]},
            off, "o1", T0)), types:ERR_INVALID_PHOTO, "0 turns photos off");
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, {employeeId: "emp-1", text}, off,
            "o1", T0)), "OK", "text only still works with photos off");
}

@test:Config
function ownPostTextRules() {
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, ownPost("   "), OWN_RULES, "o1", T0)),
            types:ERR_POST_TEXT_REQUIRED);
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, ownPost("Short #ChoreoLabs"), OWN_RULES, "o1", T0)),
            types:ERR_POST_TEXT_TOO_SHORT);
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, ownPost("A long enough post without the tag"), OWN_RULES, "o1",
            T0)), types:ERR_POST_TEXT_MISSING_REQUIRED);
    string long = "#ChoreoLabs ";
    foreach int i in 0 ... COMMENTARY_MAX_LENGTH {
        long += "x";
    }
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, ownPost(long), OWN_RULES, "o1", T0)),
            types:ERR_POST_TEXT_TOO_LONG);
    // Rules off: any non-blank text up to the LinkedIn limit.
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, ownPost("hi"), {weeklyLimit: 0}, "o1", T0)), "OK");
    test:assertEquals(code(newOwnPost(ACTIVE_CONNECTION, ownPost("hi"), {requiredText: "  "}, "o1", T0)), "OK");
}

@test:Config
function ownPostNeedsAUsableConnection() {
    string text = "We shipped the new designer #ChoreoLabs";
    test:assertEquals(code(newOwnPost((), ownPost(text), OWN_RULES, "o1", T0)), types:ERR_CONNECTION_NEEDS_RECONNECT);
    test:assertEquals(code(newOwnPost({memberUrn: "urn:li:person:abc", usable: false}, ownPost(text), OWN_RULES, "o1",
            T0)), types:ERR_CONNECTION_NEEDS_RECONNECT);
}

@test:Config
function ownPostsStopAtTheWeeklyLimit() returns error? {
    InMemoryShares repo = new;
    string text = "We shipped the new designer #ChoreoLabs";
    ShareRequest first = check requestOwnPost(repo, ACTIVE_CONNECTION, ownPost(text), OWN_RULES, T0);
    // The same text again while the first still waits to be posted: a double click, refused.
    test:assertEquals(code(requestOwnPost(repo, ACTIVE_CONNECTION, ownPost(text), OWN_RULES,
            time:utcAddSeconds(T0, 1))), types:ERR_SHARE_ALREADY_QUEUED);
    _ = check requestOwnPost(repo, ACTIVE_CONNECTION, ownPost(text + " again"), OWN_RULES, time:utcAddSeconds(T0, 60));
    test:assertEquals(code(requestOwnPost(repo, ACTIVE_CONNECTION, ownPost(text + " third"), OWN_RULES,
            time:utcAddSeconds(T0, 120))), types:ERR_WEEKLY_LIMIT_REACHED);
    // Each own post is its own row and asks jobs to publish it, with no campaign.
    test:assertEquals(repo.count(), 2);
    events:OutboxEvent queued = repo.events()[0];
    test:assertEquals(queued.eventType, events:REPOST_REQUESTED);
    events:RepostRequested payload = check queued.payload.cloneWithType();
    test:assertEquals(payload.kind, types:OWN_POST);
    test:assertEquals(payload.campaignId, ());
    test:assertEquals(payload.shareRequestId, first.id);
    // Seven days after the first, one slot is free again.
    _ = check requestOwnPost(repo, ACTIVE_CONNECTION, ownPost(text + " later"), OWN_RULES, time:utcAddSeconds(T0, 604800));
}

@test:Config
function ownPostEngagementIsOnThePostItself() returns error? {
    ShareRequest r = check newOwnPost(ACTIVE_CONNECTION, ownPost("We shipped the new designer #ChoreoLabs"), OWN_RULES,
            "o1", T0);
    PublishResult result = check markPublished(r, "urn:li:share:7001", "urn:li:person:abc", "e1", T0);
    test:assertEquals(result.engagement.action, types:OWN_POST);
    test:assertEquals(result.engagement.targetResourceUrn, "urn:li:share:7001");
    test:assertEquals(result.engagement.activityUrn, "urn:li:share:7001");
    test:assertEquals(result.engagement.campaignId, ());
    test:assertEquals(result.request.commentary, ());
}

@test:Config
function tagsCountAsTheNamesReadersSee() {
    // The token is long; the name is what counts toward the length and the minimum.
    string tagged = "Great launch with @[Jane Perera](amplify:person:0192f0e0-0000-7000-8000-00000000abcd) #ChoreoLabs";
    string|types:DomainError ok = validOwnPostText(tagged, OWN_RULES);
    test:assertEquals(ok, tagged, "the token is kept for amplify-jobs");
    OwnPostRules strict = {weeklyLimit: 2, minLength: 60, requiredText: ""};
    test:assertTrue(validOwnPostText(tagged, strict) is types:DomainError,
            "the visible text is under 60 characters even though the raw text is not");
    OwnPostRules needsName = {weeklyLimit: 2, minLength: 0, requiredText: "jane perera"};
    test:assertEquals(validOwnPostText(tagged, needsName), tagged, "required text matches the visible name");
}

@test:Config
function aTagIsNotTheEmployeesOwnWords() {
    test:assertEquals(ownWordCount("Proud of our team @[Jane Perera](amplify:person:x1)", INTEGRATOR), 4,
            "the tagged name and the token add no words");
}
