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

// Unit tests for the Run (in-memory ports): backoff, dispatch, each handler, rerun safety, one run at a time.

import amplify_common.crypto;
import amplify_common.events;
import amplify_common.linkedin;
import amplify_common.types;
import amplify_domain.sharing;

import ballerina/lang.runtime;
import ballerina/test;
import ballerina/time;

type World record {|
    MemRunStore queue;
    MemStore mem;
    FakeNovera novera;
    FakeLinkedIn linkedIn;
    crypto:TokenCipher cipher;
    Deps deps;
|};

function harness(boolean lockFree = true) returns World {
    MemRunStore queue = new;
    FakeNovera novera = new;
    FakeLinkedIn linkedIn = new;
    crypto:TokenCipher cipher = checkpanic testCipher();
    MemStore mem = new (queue);
    queue.attach(mem);
    mem.putRules(repostRule(time:utcNow()));
    return {queue, mem, novera, linkedIn, cipher, deps: {runStore: queue, runLock: new MemLock(lockFree), novera,
        linkedIn, cipher, config: TEST_CONFIG, breakers: noBreakers}};
}

function run(World w) returns RunReport|error {
    RunReport|RunSkipped result = check runOnce(w.deps, "corr-test");
    if result is RunSkipped {
        return error("run was skipped");
    }
    return result;
}

function registered(string campaignId) returns json => {campaignId, provider: "linkedin",
    resourceUrn: "urn:li:share:1000000000000000001", title: "T", isPriority: false, shareNow: true,
    opensAt: "2026-10-01T00:00:00Z"};

function repostRequested(string shareId, string campaignId, string employeeId, int attempts = 1) returns json => {
    shareRequestId: shareId, campaignId, employeeId, kind: types:REPOST_COMMENTARY,
    targetResourceUrn: "urn:li:share:1000000000000000001", attempts};

// ---- backoff ---------------------------------------------------------------------------------------

@test:Config
function backoffDoublesWithEqualJitterAndCaps() {
    test:assertEquals(backoffSeconds(1, 30, 3600, 0.0), 15d);
    test:assertEquals(backoffSeconds(1, 30, 3600, 0.5), 22.5d);
    test:assertEquals(backoffSeconds(3, 30, 3600, 0.0), 60d, "30 * 2^2 / 2");
    test:assertEquals(backoffSeconds(30, 30, 3600, 0.0), 1800d, "capped at max, half fixed");
    decimal random = backoffSeconds(2, 30, 3600);
    test:assertTrue(random >= 30d && random <= 60d);
}

// ---- dispatch ------------------------------------------------------------------------------------

@test:Config
function eventsWithoutSubscriberAndApiScoredEventsAreDone() returns error? {
    World w = harness();
    int approved = w.queue.enqueue(events:EXTERNAL_SHARE_APPROVED, {externalShareId: "x"});
    int other = w.queue.enqueue(events:CONNECTION_READY, {});
    RunReport r = check run(w);
    test:assertEquals(r.succeeded, 2);
    test:assertEquals(w.queue.statusOf(approved)[0], "DONE");
    test:assertEquals(w.queue.statusOf(other)[0], "DONE");
    test:assertEquals(w.mem.ledgerSize(), 0, "jobs never re-awards an approval (ADR-024)");
}

@test:Config
function badPayloadRetriesThenFails() returns error? {
    World w = harness();
    int id = w.queue.enqueue(events:REPOST_REQUESTED, {nonsense: true});
    foreach int i in 1 ... TEST_CONFIG.maxAttempts {
        _ = check run(w);
        w.queue.makeAllDue();
    }
    [string, int, string?] [status, attempts, _] = w.queue.statusOf(id);
    test:assertEquals(status, "FAILED");
    test:assertEquals(attempts, TEST_CONFIG.maxAttempts);
}

// ---- CampaignRegistered ------------------------------------------------------------------------------

@test:Config
function campaignRegisteredSendsOneCardEvenWhenRedelivered() returns error? {
    World w = harness();
    string cid = types:newUuidV7();
    w.mem.putCampaign(openCampaign(cid, time:utcNow()));
    int id = w.queue.enqueue(events:CAMPAIGN_REGISTERED, registered(cid), "corr-campaign");
    RunReport r = check run(w);
    test:assertEquals(w.novera.sent(), 1);
    test:assertEquals(w.novera.correlation(), "corr-campaign", "correlation id reaches the Novera call");
    test:assertEquals(w.novera.idempotencyKey(), "amplify:" + cid, "the same key goes out on every attempt");
    test:assertEquals(w.queue.statusOf(id)[0], "DONE");
    test:assertEquals(w.queue.countByType(events:CAMPAIGN_ANNOUNCED), 1);
    test:assertTrue(r.succeeded >= 1);
    var a = check w.mem.announcement(cid);
    test:assertTrue(a !is () && a.sentAt !is () && a.idempotencyKey == "amplify:" + cid
        && a.messageName == "novera:" + cid && a.space == "novera");

    w.queue.redeliver(id);
    _ = check run(w);
    test:assertEquals(w.novera.sent(), 1, "rerun never announces twice");
}

@test:Config
function campaignRegisteredRetriesOn429AndFailsAfterMaxAttempts() returns error? {
    World w = harness();
    string cid = types:newUuidV7();
    w.mem.putCampaign(openCampaign(cid, time:utcNow()));
    w.novera.setMode("429");
    int id = w.queue.enqueue(events:CAMPAIGN_REGISTERED, registered(cid));
    RunReport first = check run(w);
    test:assertEquals(first.retried, 1);
    test:assertEquals(w.queue.statusOf(id)[0], "PENDING");
    foreach int i in 2 ... TEST_CONFIG.maxAttempts {
        w.queue.makeAllDue();
        _ = check run(w);
    }
    test:assertEquals(w.queue.statusOf(id)[0], "FAILED");
    var a = check w.mem.announcement(cid);
    test:assertTrue(a !is () && a.failedAt !is (), "announcement FAILED for the admin retry");

    // Admin retry re-queues the row (attempts reset); the next good send clears failed_at.
    w.novera.setMode("ok");
    w.queue.adminRetry(id);
    _ = check run(w);
    var sent = check w.mem.announcement(cid);
    test:assertTrue(sent !is () && sent.sentAt !is () && sent.failedAt is ());
}

@test:Config
function campaignRegisteredDefersWhenOffOrNotOpen() returns error? {
    World w = harness();
    string later = types:newUuidV7();
    w.mem.putCampaign(openCampaign(later, time:utcNow(), 7200));
    int scheduled = w.queue.enqueue(events:CAMPAIGN_REGISTERED, registered(later));
    RunReport r = check run(w);
    test:assertEquals(r.deferred, 1);
    test:assertEquals(w.queue.statusOf(scheduled), ["PENDING", 0, "campaign not open yet"]);

    w.mem.setSettings({announcementsEnabled: false});
    string now = types:newUuidV7();
    w.mem.putCampaign(openCampaign(now, time:utcNow()));
    int off = w.queue.enqueue(events:CAMPAIGN_REGISTERED, registered(now));
    _ = check run(w);
    test:assertEquals(w.queue.statusOf(off)[0], "PENDING");
    test:assertEquals(w.novera.sent(), 0);
}

// ---- RepostRequested → EngagementRecorded → points ---------------------------------------------------

@test:Config
function repostPublishesOnceRecordsEngagementAndScoresOnce() returns error? {
    World w = harness();
    time:Utc now = time:utcNow();
    string cid = types:newUuidV7();
    w.mem.putCampaign(openCampaign(cid, now));
    var share = queuedShare(cid, "emp-1", now);
    w.mem.putShare(share);
    check connectedEmployee(w.mem, w.cipher, "emp-1", now);
    int first = w.queue.enqueue(events:REPOST_REQUESTED, repostRequested(share.id, cid, "emp-1"), "corr-share");
    int duplicate = w.queue.enqueue(events:REPOST_REQUESTED, repostRequested(share.id, cid, "emp-1"), "corr-share");

    RunReport r = check run(w);
    test:assertEquals(w.linkedIn.postCount(), 1, "two deliveries, one post");
    [string?, string?, string?] [bearer, commentary, corr] = w.linkedIn.last();
    test:assertEquals(bearer, "bearer-emp-1", "token decrypted in memory for the call");
    test:assertEquals(commentary, "Proud of the team");
    test:assertEquals(corr, "corr-share");
    test:assertEquals(r.linkedinPosts, 1);
    var published = check w.mem.share(cid, "emp-1");
    test:assertTrue(published !is () && published.publishedAt !is () && published.commentary is (),
            "published, commentary cleared");
    test:assertEquals(w.mem.engagementCount(), 1);
    test:assertEquals(w.mem.ledgerSize(), 1, "EngagementRecorded scored in the same run");
    test:assertEquals(w.mem.ledgerPoints(), 20);
    test:assertEquals(w.queue.statusOf(first)[0], "DONE");
    test:assertEquals(w.queue.statusOf(duplicate)[0], "DONE");

    // Second run over a redelivered outbox: no second post, no second ledger row.
    w.queue.redeliver(first);
    _ = check run(w);
    test:assertEquals(w.linkedIn.postCount(), 1);
    test:assertEquals(w.mem.ledgerSize(), 1);
}

// Own posts (ADR-051): no campaign, found by id, published as the employee's own text, scored as OWN_POST.
@test:Config
function ownPostPublishesOnceAndScoresAsOwnPost() returns error? {
    World w = harness();
    time:Utc now = time:utcNow();
    w.mem.putRules([
        {id: "r-own", action: types:OWN_POST, points: 10, effectiveFrom: time:utcAddSeconds(now, -86400 * 365),
            createdBy: "po-1", createdAt: now}
    ]);
    check connectedEmployee(w.mem, w.cipher, "emp-own", now);
    sharing:ShareRequest post = {
        id: types:newUuidV7(),
        campaignId: (),
        employeeId: "emp-own",
        provider: types:LINKEDIN,
        providerApi: types:SHARE_ON_LINKEDIN,
        targetResourceUrn: (),
        kind: types:OWN_POST,
        commentary: "We shipped the designer #ChoreoLabs",
        requestedAt: now,
        publishedAt: (),
        failedAt: (),
        failureReason: (),
        attempts: 1,
        lastErrorCode: (),
        engagementId: (),
        version: 1
    };
    w.mem.putShare(post);
    json event = {shareRequestId: post.id, campaignId: (), employeeId: "emp-own", kind: types:OWN_POST,
        targetResourceUrn: (), attempts: 1};
    int first = w.queue.enqueue(events:REPOST_REQUESTED, event, "corr-own");
    int duplicate = w.queue.enqueue(events:REPOST_REQUESTED, event, "corr-own");

    _ = check run(w);
    test:assertEquals(w.linkedIn.postCount(), 1, "two deliveries, one post");
    [string?, string?, string?] [bearer, commentary, _] = w.linkedIn.last();
    test:assertEquals(bearer, "bearer-emp-own");
    test:assertEquals(commentary, "We shipped the designer #ChoreoLabs");
    sharing:ShareRequest? published = check w.mem.shareById(post.id);
    test:assertTrue(published !is () && published.publishedAt !is () && published.commentary is (),
            "published, text cleared");
    test:assertEquals(w.mem.engagementCount(), 1);
    test:assertEquals(w.mem.ledgerSize(), 1, "scored with no review");
    test:assertEquals(w.mem.ledgerPoints(), 10, "priced by the OWN_POST rule");
    test:assertEquals(w.queue.statusOf(first)[0], "DONE");
    test:assertEquals(w.queue.statusOf(duplicate)[0], "DONE");
}

function photoPost(time:Utc now) returns sharing:ShareRequest => {
    id: types:newUuidV7(),
    campaignId: (),
    employeeId: "emp-own",
    provider: types:LINKEDIN,
    providerApi: types:SHARE_ON_LINKEDIN,
    targetResourceUrn: (),
    kind: types:OWN_POST,
    commentary: "Our team at the launch #ChoreoLabs",
    photos: [{imageUrn: "urn:li:image:C4E10AQF_1", altText: "The team on stage"},
        {imageUrn: "urn:li:image:C4E10AQF_2"}],
    requestedAt: now,
    publishedAt: (),
    failedAt: (),
    failureReason: (),
    attempts: 1,
    lastErrorCode: (),
    engagementId: (),
    version: 1
};

@test:Config
function anOwnPostGoesOutWithItsPhotosAndTheAltTextIsCleared() returns error? {
    World w = harness();
    time:Utc now = time:utcNow();
    check connectedEmployee(w.mem, w.cipher, "emp-own", now);
    sharing:ShareRequest post = photoPost(now);
    w.mem.putShare(post);
    _ = w.queue.enqueue(events:REPOST_REQUESTED, {shareRequestId: post.id, campaignId: (), employeeId: "emp-own",
        kind: types:OWN_POST, targetResourceUrn: (), attempts: 1}, "corr-photo");
    _ = check run(w);
    test:assertEquals(w.linkedIn.postCount(), 1);
    test:assertEquals(w.linkedIn.lastPhotos(), [{imageUrn: "urn:li:image:C4E10AQF_1", altText: "The team on stage"},
        {imageUrn: "urn:li:image:C4E10AQF_2", altText: ()}], "every photo, in order");
    sharing:ShareRequest? published = check w.mem.shareById(post.id);
    test:assertTrue(published !is () && published.photos.length() == 2
            && (from linkedin:PostPhoto p in published.photos where p.altText !is () select p).length() == 0,
            "the image id stays, the alt text is cleared with the text");
}

@test:Config
function aRefusedPhotoPostFailsAsPhotoRefused() returns error? {
    World w = harness();
    time:Utc now = time:utcNow();
    check connectedEmployee(w.mem, w.cipher, "emp-own", now);
    w.linkedIn.setMode("422");
    sharing:ShareRequest post = photoPost(now);
    w.mem.putShare(post);
    _ = w.queue.enqueue(events:REPOST_REQUESTED, {shareRequestId: post.id, campaignId: (), employeeId: "emp-own",
        kind: types:OWN_POST, targetResourceUrn: (), attempts: 1}, "corr-photo");
    _ = check run(w);
    sharing:ShareRequest? failed = check w.mem.shareById(post.id);
    test:assertTrue(failed !is () && failed.failedAt !is ());
    test:assertEquals(failed is sharing:ShareRequest ? failed.lastErrorCode : (), sharing:PHOTO_REFUSED);
}

@test:Config
function oneEmployeesSharesGoOutOneAtATime() returns error? {
    World w = harness();
    RunConfig paced = check TEST_CONFIG.cloneWithType();
    paced.publishGapSeconds = 600;
    paced.publishJitterSeconds = 300;
    w.deps.config = paced;
    time:Utc now = time:utcNow();
    check connectedEmployee(w.mem, w.cipher, "emp-pace", now);
    check connectedEmployee(w.mem, w.cipher, "emp-other", now);
    // Three shares queued at once by one employee (a burst, or a script), one by another employee.
    int[] burst = [];
    foreach int i in 0 ..< 3 {
        string cid = types:newUuidV7();
        w.mem.putCampaign(openCampaign(cid, now));
        var share = queuedShare(cid, "emp-pace", now);
        w.mem.putShare(share);
        burst.push(w.queue.enqueue(events:REPOST_REQUESTED, repostRequested(share.id, cid, "emp-pace")));
    }
    string otherCid = types:newUuidV7();
    w.mem.putCampaign(openCampaign(otherCid, now));
    var other = queuedShare(otherCid, "emp-other", now);
    w.mem.putShare(other);
    int otherRow = w.queue.enqueue(events:REPOST_REQUESTED, repostRequested(other.id, otherCid, "emp-other"));

    RunReport r = check run(w);
    test:assertEquals(w.linkedIn.postCount(), 2, "one post per employee in this run");
    test:assertEquals(w.queue.statusOf(burst[0])[0], "DONE");
    test:assertEquals(w.queue.statusOf(otherRow)[0], "DONE", "another employee is not held back");
    test:assertEquals(r.deferred, 2);
    foreach int id in burst.slice(1) {
        [string, int, string?] [status, attempts, _] = w.queue.statusOf(id);
        test:assertEquals(status, "PENDING");
        test:assertEquals(attempts, 0, "waiting does not use up an attempt");
        decimal delay = time:utcDiffSeconds(w.queue.dueAtOf(id), now);
        test:assertTrue(delay >= 590d && delay <= 905d, string `waits the gap plus up to the jitter, got ${delay}`);
    }
    test:assertEquals(w.mem.ledgerSize(), 2, "points only for what was posted");
}

@test:Config
function paceDelayKeepsTheGapAndAddsJitter() {
    time:Utc now = [1790000000, 0];
    test:assertEquals(paceDelaySeconds((), now, 600, 300, "s1"), 0d, "first post goes now");
    test:assertEquals(paceDelaySeconds(time:utcAddSeconds(now, -700), now, 600, 300, "s1"), 0d, "gap already passed");
    test:assertEquals(paceDelaySeconds(time:utcAddSeconds(now, -100), now, 0, 300, "s1"), 0d, "0 turns pacing off");
    test:assertEquals(paceDelaySeconds(time:utcAddSeconds(now, -100), now, 600, 0, "s1"), 500d, "rest of the gap");
    decimal withJitter = paceDelaySeconds(time:utcAddSeconds(now, -100), now, 600, 300, "s1");
    test:assertTrue(withJitter >= 500d && withJitter <= 800d, withJitter.toString());
    test:assertEquals(paceDelaySeconds(time:utcAddSeconds(now, -100), now, 600, 300, "s1"), withJitter,
            "same share and same last post, same wait");
    map<boolean> seen = {};
    foreach int i in 0 ..< 20 {
        int j = jitterOf(string `share-${i}`, 300);
        test:assertTrue(j >= 0 && j <= 300);
        seen[j.toString()] = true;
    }
    test:assertTrue(seen.length() > 5, "jitter varies between shares");
    test:assertEquals(jitterOf("s1", 0), 0);
}

@test:Config
function spreadDelayPicksOnePointInTheWindowPerShare() {
    time:Utc opened = [1790000000, 0];
    test:assertEquals(spreadDelaySeconds((), opened, 7200, "s1"), 0d, "no open time");
    test:assertEquals(spreadDelaySeconds(opened, opened, 0, "s1"), 0d, "0 turns the spread off");
    test:assertEquals(spreadDelaySeconds(opened, time:utcAddSeconds(opened, 7201), 7200, "s1"), 0d,
            "after the window every point has passed");
    map<boolean> seen = {};
    foreach int i in 0 ..< 20 {
        string seed = string `share-${i}`;
        decimal delay = spreadDelaySeconds(opened, opened, 7200, seed);
        test:assertTrue(delay >= 0d && delay <= 7200d, delay.toString());
        test:assertEquals(spreadDelaySeconds(opened, opened, 7200, seed), delay, "the same share keeps its point");
        decimal later = spreadDelaySeconds(opened, time:utcAddSeconds(opened, 600), 7200, seed);
        test:assertEquals(later, delay > 600d ? delay - 600d : 0d, "the wait counts down to the same point");
        seen[delay.toString()] = true;
    }
    test:assertTrue(seen.length() > 5, "shares get different points");
}

@test:Config
function postBudgetTakesTheTightestCeiling() {
    RunConfig cfg = {...TEST_CONFIG};
    cfg.linkedinMaxPostsPerRun = 50;
    cfg.linkedinMaxPostsPerDay = 450;
    cfg.linkedinMaxPostsPerHour = 60;
    test:assertEquals(postBudget(cfg, 0, 0), 50, "the run ceiling");
    test:assertEquals(postBudget(cfg, 430, 0), 20, "what is left of the day");
    test:assertEquals(postBudget(cfg, 100, 55), 5, "what is left of the hour");
    test:assertEquals(postBudget(cfg, 460, 0), 0, "over the day: never negative");
    test:assertEquals(postBudget(cfg, 100, 70), 0, "over the hour: never negative");
    cfg.linkedinMaxPostsPerHour = 0;
    test:assertEquals(postBudget(cfg, 100, 500), 50, "an hourly cap of 0 is off");
}

@test:Config
function linkedIn401RevokesConnectionAndFailsShare() returns error? {
    World w = harness();
    time:Utc now = time:utcNow();
    string cid = types:newUuidV7();
    w.mem.putCampaign(openCampaign(cid, now));
    var share = queuedShare(cid, "emp-401", now);
    w.mem.putShare(share);
    check connectedEmployee(w.mem, w.cipher, "emp-401", now);
    w.linkedIn.setMode("401");
    int id = w.queue.enqueue(events:REPOST_REQUESTED, repostRequested(share.id, cid, "emp-401"));
    _ = check run(w);
    test:assertEquals(w.queue.statusOf(id)[0], "DONE");
    var conn = check w.mem.connection("emp-401");
    test:assertTrue(conn !is () && conn.revokedAt !is ());
    var failedShare = check w.mem.share(cid, "emp-401");
    test:assertTrue(failedShare !is () && failedShare.failureReason == types:NEEDS_RECONNECT);
    test:assertEquals(w.queue.countByType(events:CONNECTION_REVOKED), 1);
    test:assertEquals(w.queue.countByType(events:REPOST_FAILED), 1);
}

@test:Config
function linkedIn429KeepsShareQueuedAndRetries() returns error? {
    World w = harness();
    time:Utc now = time:utcNow();
    string cid = types:newUuidV7();
    var share = queuedShare(cid, "emp-429", now);
    w.mem.putCampaign(openCampaign(cid, now));
    w.mem.putShare(share);
    check connectedEmployee(w.mem, w.cipher, "emp-429", now);
    w.linkedIn.setMode("429");
    int id = w.queue.enqueue(events:REPOST_REQUESTED, repostRequested(share.id, cid, "emp-429"));
    RunReport r = check run(w);
    test:assertEquals(r.retried, 1);
    test:assertEquals(w.queue.statusOf(id)[0], "PENDING");
    var still = check w.mem.share(cid, "emp-429");
    test:assertTrue(still !is () && still.publishedAt is () && still.failedAt is (), "B14: stays QUEUED");

    w.linkedIn.setMode("ok");
    w.queue.makeAllDue();
    _ = check run(w);
    test:assertEquals(w.linkedIn.postCount(), 1);
}

@test:Config
function linkedInRejectionFailsShareWithoutRetry() returns error? {
    World w = harness();
    time:Utc now = time:utcNow();
    string cid = types:newUuidV7();
    var share = queuedShare(cid, "emp-422", now);
    w.mem.putCampaign(openCampaign(cid, now));
    w.mem.putShare(share);
    check connectedEmployee(w.mem, w.cipher, "emp-422", now);
    w.linkedIn.setMode("422");
    _ = w.queue.enqueue(events:REPOST_REQUESTED, repostRequested(share.id, cid, "emp-422"));
    _ = check run(w);
    var failedShare = check w.mem.share(cid, "emp-422");
    test:assertTrue(failedShare !is () && failedShare.failureReason == types:PROVIDER_REJECTED);
}

@test:Config
function missingConnectionFailsShareWithNeedsReconnect() returns error? {
    World w = harness();
    time:Utc now = time:utcNow();
    string cid = types:newUuidV7();
    w.mem.putCampaign(openCampaign(cid, now));
    var share = queuedShare(cid, "emp-none", now);
    w.mem.putShare(share);
    _ = w.queue.enqueue(events:REPOST_REQUESTED, repostRequested(share.id, cid, "emp-none"));
    _ = check run(w);
    test:assertEquals(w.linkedIn.postCount(), 0);
    var failedShare = check w.mem.share(cid, "emp-none");
    test:assertTrue(failedShare !is () && failedShare.failureReason == types:NEEDS_RECONNECT);
}

@test:Config
function linkedInCeilingDefersTheRest() returns error? {
    World w = harness();
    RunConfig cfg = {...TEST_CONFIG};
    cfg.linkedinMaxPostsPerRun = 1;
    w.deps.config = cfg;
    time:Utc now = time:utcNow();
    int[] ids = [];
    foreach string emp in ["c-1", "c-2"] {
        string cid = types:newUuidV7();
        var share = queuedShare(cid, emp, now);
        w.mem.putCampaign(openCampaign(cid, now));
        w.mem.putShare(share);
        check connectedEmployee(w.mem, w.cipher, emp, now);
        ids.push(w.queue.enqueue(events:REPOST_REQUESTED, repostRequested(share.id, cid, emp)));
    }
    RunReport r = check run(w);
    test:assertEquals(w.linkedIn.postCount(), 1);
    test:assertEquals(r.deferred, 1);
    test:assertEquals(w.queue.statusOf(ids[1]), ["PENDING", 0, "LinkedIn post ceiling reached"]);
}

@test:Config
function staleRequestRoundIsIgnored() returns error? {
    World w = harness();
    time:Utc now = time:utcNow();
    string cid = types:newUuidV7();
    var share = queuedShare(cid, "emp-old", now);
    share.attempts = 2;
    w.mem.putShare(share);
    check connectedEmployee(w.mem, w.cipher, "emp-old", now);
    _ = w.queue.enqueue(events:REPOST_REQUESTED, repostRequested(share.id, cid, "emp-old", 1));
    _ = check run(w);
    test:assertEquals(w.linkedIn.postCount(), 0, "round 1 event after a retry to round 2 does nothing");
}

// ---- One run at a time ------------------------------------------------------------------------------

@test:Config
function twoConcurrentRunsRunOnce() returns error? {
    World w = harness();
    string cid = types:newUuidV7();
    w.mem.putCampaign(openCampaign(cid, time:utcNow()));
    w.novera.setMode("ok", 1);
    _ = w.queue.enqueue(events:CAMPAIGN_REGISTERED, registered(cid));
    Deps deps = w.deps;
    future<RunReport|RunSkipped|error> first = start runOnce(deps);
    runtime:sleep(0.3);
    RunReport|RunSkipped|error second = runOnce(deps);
    test:assertTrue(second is RunSkipped, "the second caller is told a run is in progress");
    RunReport|RunSkipped|error firstResult = wait first;
    test:assertTrue(firstResult is RunReport);
    test:assertEquals(w.novera.sent(), 1);
    // The flag is released: a later run works.
    test:assertTrue(runOnce(deps) is RunReport);
}

@test:Config
function runSkipsWhenAnotherReplicaHoldsTheLock() returns error? {
    World w = harness(false);
    RunReport|RunSkipped result = check runOnce(w.deps);
    test:assertTrue(result is RunSkipped);
}

// ---- posting-rate alert (security review) ------------------------------------------------------------

@test:Config
function aRunFlagsAPostingRateOverTheThreshold() returns error? {
    World w = harness();
    RunConfig cfg = {...TEST_CONFIG};
    cfg.linkedinPostsAlertPerHour = 100;
    w.deps.config = cfg;
    w.queue.setPostsLastHour(150);
    RunReport over = check run(w);
    test:assertEquals(over.linkedinPostsLastHour, 150);
    test:assertTrue(over.linkedinRateAlert);

    w.queue.setPostsLastHour(100);
    RunReport at = check run(w);
    test:assertFalse(at.linkedinRateAlert, "at the threshold is not over it");

    cfg.linkedinPostsAlertPerHour = 0;
    w.deps.config = cfg;
    w.queue.setPostsLastHour(5000);
    RunReport off = check run(w);
    test:assertEquals(off.linkedinPostsLastHour, 5000, "the count is still read and exported when the alert is off");
    test:assertFalse(off.linkedinRateAlert);
}

@test:Config
function postingAlertThresholdRules() {
    test:assertTrue(isPostingAlerting(11, 10));
    test:assertFalse(isPostingAlerting(10, 10));
    test:assertFalse(isPostingAlerting(1000, 0), "0 turns the alert off");
    test:assertFalse(isPostingAlerting(1000, -1));
}

@test:Config
function ownPostRowsAreRecheckedBeforePosting() {
    time:Utc now = time:utcNow();
    sharing:ShareRequest post = {
        id: "o1", campaignId: (), employeeId: "emp-own", provider: types:LINKEDIN,
        providerApi: types:SHARE_ON_LINKEDIN, targetResourceUrn: (), kind: types:OWN_POST,
        commentary: "We shipped the designer", requestedAt: now, publishedAt: (), failedAt: (), failureReason: (),
        attempts: 1, lastErrorCode: (), engagementId: (), version: 1
    };
    test:assertEquals(ownPostMismatch(post, "emp-own"), ());
    // Found by id alone: an event naming someone else must not post this text through their connection.
    test:assertEquals(ownPostMismatch(post, "emp-other"), "own post belongs to another employee");
    sharing:ShareRequest blank = {...post};
    blank.commentary = "  ";
    test:assertEquals(ownPostMismatch(blank, "emp-own"), "own post text missing");
    sharing:ShareRequest targeted = {...post};
    targeted.targetResourceUrn = "urn:li:share:1";
    test:assertEquals(ownPostMismatch(targeted, "emp-own"), "own post with a campaign or target");
    sharing:ShareRequest repost = {...post};
    repost.kind = types:REPOST;
    test:assertEquals(ownPostMismatch(repost, "emp-own"), "not an own post");
    string long = "";
    foreach int i in 0 ... sharing:COMMENTARY_MAX_LENGTH {
        long += "x";
    }
    sharing:ShareRequest tooLong = {...post};
    tooLong.commentary = long;
    test:assertEquals(ownPostMismatch(tooLong, "emp-own"), "own post text too long");
}
