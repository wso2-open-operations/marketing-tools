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

// Write endpoints the endpoint tests don't reach: PATCH optimistic locking (incl. the read-then-update
// race), archive, share kill switch and archived campaigns, point-rule / adjustment / reversal validation,
// announcement retry, settings version conflict, and SchedulerSync reading committed settings.

import amplify_api.scheduler;
import amplify_domain.announcements;
import amplify_domain.store;

import ballerina/http;
import ballerina/lang.runtime;
import ballerina/test;
import ballerina/time;

function registered(string urn, string token) returns string|error {
    http:Response res = check send("POST", "/campaigns", registerBody(urn), token);
    test:assertEquals(res.statusCode, 201, urn);
    return (check (check res.getJsonPayload()).campaign.id).toString();
}

// ---- PATCH / DELETE /campaigns/{id} ---------------------------------------------------------------------

@test:Config {groups: ["writes"]}
function testPatchLosesNoConcurrentEdit() returns error? {
    string token = check po();
    string id = check registered("urn:li:share:9101", token);
    // Another editor commits between the version check and the update.
    fakeCampaigns.bumpAfterNextRead(id);
    http:Response raced = check send("PATCH", "/campaigns/" + id, {version: 1, title: "Mine"}, token);
    test:assertEquals(raced.statusCode, 409, "the edit committed in between must not be overwritten");
    test:assertEquals(check codeIn(raced), "VERSION_CONFLICT");
    http:Response current = check send("GET", "/campaigns/" + id, (), token);
    test:assertEquals(check (check current.getJsonPayload()).title, "Changed by someone else");

    http:Response stale = check send("PATCH", "/campaigns/" + id, {version: 1, title: "Mine"}, token);
    test:assertEquals(stale.statusCode, 409);
    http:Response ok = check send("PATCH", "/campaigns/" + id, {version: 2, title: "Mine", tags: ["A"]}, token);
    test:assertEquals(ok.statusCode, 200);
    check assertShape(ok, "Campaign");
    check assertStandardJson(ok);
    test:assertEquals(check (check ok.getJsonPayload()).version, 3);
}

@test:Config {groups: ["writes"]}
function testPatchValidationAndArchive() returns error? {
    string token = check mint({sub: "mkt-0001", email: "mkt@wso2.com", groups: [MARKETING_GROUP]});
    string id = check registered("urn:li:share:9102", token);
    string[] many = from int i in 0 ..< 21 select string `t${i}`;
    [json, int, string][] cases = [
        [{version: 1, tags: many}, 400, "VALIDATION_FAILED"],
        [{version: 1, summary: "s".padEnd(2001, "s")}, 400, "VALIDATION_FAILED"],
        [{version: 1, opensAt: "yesterday"}, 400, "VALIDATION_FAILED"],
        [{version: 1, categoryCode: "NOPE"}, 422, "INVALID_CAMPAIGN"],
        [{version: 1, title: ""}, 422, "INVALID_CAMPAIGN"],
        [{version: 1, opensAt: "2026-10-20T00:00:00Z", closesAt: "2026-10-19T00:00:00Z"}, 422, "INVALID_WINDOW"],
        [{version: 1, categoryCode: "EVENT"}, 422, "CLOSES_AT_REQUIRED"],
        [{version: 1, hack: 1}, 400, "VALIDATION_FAILED"]
    ];
    foreach [json, int, string] [body, status, code] in cases {
        http:Response res = check send("PATCH", "/campaigns/" + id, body, token);
        test:assertEquals(res.statusCode, status, body.toJsonString());
        test:assertEquals(check codeIn(res), code, body.toJsonString());
    }
    test:assertEquals((check send("PATCH", "/campaigns/" + SAMPLE_UUID, {version: 1}, token)).statusCode, 404);
    test:assertEquals((check send("PATCH", "/campaigns/nope", {version: 1}, token)).statusCode, 400);

    http:Response archived = check send("DELETE", "/campaigns/" + id, (), token);
    test:assertEquals(archived.statusCode, 200);
    test:assertEquals(check (check archived.getJsonPayload()).status, "ARCHIVED");
    http:Response again = check send("DELETE", "/campaigns/" + id, (), token);
    test:assertEquals(check codeIn(again), "CAMPAIGN_ARCHIVED");
    http:Response edit = check send("PATCH", "/campaigns/" + id, {version: 2, title: "x"}, token);
    test:assertEquals(check codeIn(edit), "CAMPAIGN_ARCHIVED");
    test:assertEquals((check send("DELETE", "/campaigns/" + SAMPLE_UUID, (), token)).statusCode, 404);

    // Employees never see an archived campaign; editors do.
    string emp = check employee("emp-arch-1");
    connect("emp-arch-1");
    test:assertEquals((check send("GET", "/campaigns/" + id, (), emp)).statusCode, 404);
    test:assertEquals((check send("POST", string `/campaigns/${id}/shares`, {kind: "REPOST"}, emp)).statusCode, 404);
    test:assertEquals((check send("GET", "/campaigns/" + id, (), token)).statusCode, 200);
    http:Response editorShare = check send("POST", string `/campaigns/${id}/shares`, {kind: "REPOST"},
            check mint({sub: "emp-arch-1", email: "emp-arch-1@wso2.com", groups: [MARKETING_GROUP]}));
    test:assertEquals(check codeIn(editorShare), "CAMPAIGN_CLOSED");
}

@test:Config {groups: ["writes"]}
function testRegisterValidation() returns error? {
    string token = check po();
    string[] many = from int i in 0 ..< 21 select string `t${i}`;
    [json, int, string][] cases = [
        [{resourceUrn: "urn:li:share:9110", ownerUrn: WSO2_PAGE, title: "t", categoryCode: "PRODUCT", tags: many}, 400,
            "VALIDATION_FAILED"],
        [{resourceUrn: "urn:li:share:9111", ownerUrn: WSO2_PAGE, title: "t", categoryCode: "PRODUCT",
            summary: "s".padEnd(2001, "s")}, 400, "VALIDATION_FAILED"],
        [{resourceUrn: "urn:li:share:9112", ownerUrn: WSO2_PAGE, title: "t", categoryCode: "NOPE"}, 422,
            "INVALID_CAMPAIGN"],
        [{resourceUrn: "not-an-urn", ownerUrn: WSO2_PAGE, title: "t", categoryCode: "PRODUCT"}, 422, "INVALID_POST_URN"],
        [{resourceUrn: "urn:li:share:9113", ownerUrn: WSO2_PAGE, title: "t", categoryCode: "PRODUCT",
            imageUrl: "http://insecure.example/x.png"}, 422, "INVALID_CAMPAIGN"],
        // An event ends when the event does: no 30-day default, the end is required.
        [{resourceUrn: "urn:li:share:9114", ownerUrn: WSO2_PAGE, title: "t", categoryCode: "EVENT"}, 422,
            "CLOSES_AT_REQUIRED"]
    ];
    foreach [json, int, string] [body, status, code] in cases {
        http:Response res = check send("POST", "/campaigns", body, token);
        test:assertEquals(res.statusCode, status, body.toJsonString());
        test:assertEquals(check codeIn(res), code, body.toJsonString());
    }
}

@test:Config {groups: ["writes"]}
function testEventPostWithItsEnd() returns error? {
    string token = check po();
    http:Response res = check send("POST", "/campaigns", {resourceUrn: "urn:li:share:9115", ownerUrn: WSO2_PAGE,
        title: "Meet us at the summit", categoryCode: "EVENT", opensAt: "2030-01-10T09:00:00Z",
        closesAt: "2030-01-12T18:00:00Z"}, token);
    test:assertEquals(res.statusCode, 201);
    test:assertEquals(check (check res.getJsonPayload()).campaign.closesAt, "2030-01-12T18:00:00Z",
            "the given end, not the default window");
}

// ---- Shares ------------------------------------------------------------------------------------------

@test:Config {groups: ["writes"]}
function testShareKillSwitch() returns error? {
    string id = check registered("urn:li:share:9120", check po());
    string emp = check employee("emp-kill-1");
    connect("emp-kill-1");
    setSetting("sharing.enabled", false);
    http:Response paused = check send("POST", string `/campaigns/${id}/shares`, {kind: "REPOST"}, emp);
    clearSettings();
    test:assertEquals(paused.statusCode, 409);
    test:assertEquals(check codeIn(paused), "FEATURE_DISABLED");
    http:Response commentary = check send("POST", string `/campaigns/${id}/shares`, {kind: "REPOST_COMMENTARY"}, emp);
    test:assertEquals(check codeIn(commentary), "COMMENTARY_REQUIRED");
    http:Response queued = check send("POST", string `/campaigns/${id}/shares`, {kind: "REPOST"}, emp);
    test:assertEquals(queued.statusCode, 202);
}

@test:Config {groups: ["writes"]}
function testShareThoughtsNeedOwnWords() returns error? {
    // registerBody's title is "Choreo Labs at KubeCon".
    string id = check registered("urn:li:share:9121", check po());
    string emp = check employee("emp-words-1");
    connect("emp-words-1");
    http:Response copied = check send("POST", string `/campaigns/${id}/shares`,
            {kind: "REPOST_COMMENTARY", commentary: "Choreo Labs at KubeCon!"}, emp);
    test:assertEquals(copied.statusCode, 422);
    test:assertEquals(check codeIn(copied), "COMMENTARY_NOT_OWN_WORDS");
    http:Response own = check send("POST", string `/campaigns/${id}/shares`,
            {kind: "REPOST_COMMENTARY", commentary: "Great to see our platform team on stage at KubeCon"}, emp);
    test:assertEquals(own.statusCode, 202);
}

// ---- C2 scoring ---------------------------------------------------------------------------------------

@test:Config {groups: ["writes"]}
function testScoringValidation() returns error? {
    string token = check po();
    [string, string, json, int, string][] cases = [
        ["POST", "/po/point-rules", {action: "LIKE", points: 5}, 400, "VALIDATION_FAILED"],
        ["POST", "/po/point-rules", {action: "REPOST", points: 10001}, 400, "VALIDATION_FAILED"],
        ["POST", "/po/point-rules", {action: "REPOST", points: -1}, 422, "INVALID_POINTS"],
        ["POST", "/po/point-rules", {action: "REPOST", points: 5, effectiveFrom: "soon"}, 400, "VALIDATION_FAILED"],
        ["POST", "/po/points/adjustments", {employeeId: "x", points: 0, reason: "r"}, 404, "NOT_FOUND"],
        ["POST", "/po/points/adjustments", {employeeId: "x", points: 20000, reason: "r"}, 400, "VALIDATION_FAILED"],
        ["POST", "/po/points/adjustments", {employeeId: "x", points: 5, reason: "r".padEnd(1001, "r")}, 400,
            "VALIDATION_FAILED"],
        ["POST", "/po/points/adjustments", {employeeId: "bad id", points: 5, reason: "r"}, 422, "INVALID_EMPLOYEE_ID"],
        ["POST", "/po/points/not-a-reference/reverse", {reason: "r"}, 422, "INVALID_LEDGER_REFERENCE"],
        ["POST", "/po/points/ADJ:x:1/reverse", {reason: "r".padEnd(1001, "r")}, 400, "VALIDATION_FAILED"],
        ["POST", "/po/points/not-a-reference/remove", {reasonCode: "SPAM"}, 422, "INVALID_LEDGER_REFERENCE"],
        ["POST", "/po/points/AMP-x/remove", {reasonCode: "BORING"}, 400, "VALIDATION_FAILED"],
        ["POST", "/po/points/AMP-x/remove", {reasonCode: "OTHER", note: "n".padEnd(1001, "n")}, 400,
            "VALIDATION_FAILED"],
        ["POST", "/po/points/AMP-x/remove", {note: "no code"}, 400, "VALIDATION_FAILED"],
        ["POST", "/po/external-shares/nope/approve", (), 400, "VALIDATION_FAILED"],
        ["POST", "/po/external-shares/" + SAMPLE_UUID + "/approve", (), 404, "NOT_FOUND"]
    ];
    foreach [string, string, json, int, string] [method, path, body, status, code] in cases {
        http:Response res = check send(method, path, body, token);
        test:assertEquals(res.statusCode, status, string `${path} ${body.toJsonString()}`);
        test:assertEquals(check codeIn(res), code, string `${path} ${body.toJsonString()}`);
    }
    _ = check send("GET", "/me", (), check employee("emp-zero-1"));
    http:Response zero = check send("POST", "/po/points/adjustments", {employeeId: "emp-zero-1", points: 0, reason: "r"},
            token);
    test:assertEquals(check codeIn(zero), "INVALID_POINTS");
    http:Response added = check send("POST", "/po/point-rules", {action: "REPOST", points: 7}, token);
    test:assertEquals(added.statusCode, 201);
    check assertShape(added, "PointRule");
    check assertStandardJson(added);
}

@test:Config {groups: ["writes"]}
function testSelfReviewIsForbidden() returns error? {
    string token = check po();
    string id = check seedClaim("po-0001", "https://dev.to/po/own-claim");
    http:Response self = check send("POST", string `/po/external-shares/${id}/approve`, (), token);
    test:assertEquals(self.statusCode, 403);
    test:assertEquals(check codeIn(self), "SELF_REVIEW");
}

// ---- Own posts written in Amplify (ADR-051) -----------------------------------------------------------

@test:Config {groups: ["writes"]}
function testWriteOwnPost() returns error? {
    string token = check employee("own-poster");
    string text = "Our team just shipped the new low-code designer for integrations #ChoreoLabs";
    http:Response notConnected = check send("POST", "/own-posts", {text}, token);
    test:assertEquals(notConnected.statusCode, 409);
    test:assertEquals(check codeIn(notConnected), "LINKEDIN_NOT_CONNECTED");

    connect("own-poster");
    // The default minimum is 50 characters.
    http:Response short = check send("POST", "/own-posts", {text: "Too short #ChoreoLabs"}, token);
    test:assertEquals(short.statusCode, 422);
    test:assertEquals(check codeIn(short), "POST_TEXT_TOO_SHORT");
    http:Response blank = check send("POST", "/own-posts", {text: "   "}, token);
    test:assertEquals(check codeIn(blank), "POST_TEXT_REQUIRED");

    // Queued for amplify-jobs to publish; no review, so the text never comes back.
    http:Response queued = check send("POST", "/own-posts", {text}, token);
    test:assertEquals(queued.statusCode, 202);
    check assertShape(queued, "OwnPost");
    json post = check queued.getJsonPayload();
    test:assertEquals(check post.status, "QUEUED");
    test:assertTrue(post is map<json> && !post.hasKey("text"));

    // The same text while it still waits to be posted: a double click, refused.
    http:Response again = check send("POST", "/own-posts", {text}, token);
    test:assertEquals(again.statusCode, 409);
    test:assertEquals(check codeIn(again), "DUPLICATE_ACTION");

    // The default weekly limit is 3: two more go in, the fourth is refused with 429.
    foreach int i in 0 ..< 2 {
        http:Response ok = check send("POST", "/own-posts", {text: text + " Part " + i.toString()}, token);
        test:assertEquals(ok.statusCode, 202);
    }
    http:Response fourth = check send("POST", "/own-posts", {text: text + " Part 3"}, token);
    test:assertEquals(fourth.statusCode, 429);
    test:assertEquals(check codeIn(fourth), "WEEKLY_LIMIT_REACHED");
    test:assertEquals(fourth.getContentType(), "application/problem+json");

    http:Response mine = check send("GET", "/me/own-posts", (), token);
    test:assertEquals(mine.statusCode, 200);
    check assertShape(mine, "OwnPostList");
    json list = check mine.getJsonPayload();
    json[] items = check list.items.ensureType();
    test:assertEquals(items.length(), 3);
    test:assertEquals(check list.rules, {weeklyLimit: 3, usedThisWeek: 3, minLength: 50, maxLength: 3000,
        requiredText: (), maxPhotos: 5, maxMentions: 5, photoMaxBytes: 5242880, photoTypes: ["image/jpeg", "image/png"],
        altTextMaxLength: 300});
}

@test:Config {groups: ["writes"]}
function testWriteOwnPostWithCategory() returns error? {
    string token = check employee("cat-poster");
    connect("cat-poster");
    string text = "We were at the Choreo Labs summit in Colombo this week, and it was great #ChoreoLabs";

    // What the post is about is one of the PO team's active categories (GET /categories); anything else is refused.
    http:Response unknown = check send("POST", "/own-posts", {text, categoryCode: "NOT_A_CATEGORY"}, token);
    test:assertEquals(unknown.statusCode, 422);
    test:assertEquals(check codeIn(unknown), "INVALID_CATEGORY");

    http:Response queued = check send("POST", "/own-posts", {text, categoryCode: " PRODUCT "}, token);
    test:assertEquals(queued.statusCode, 202);
    check assertShape(queued, "OwnPost");
    test:assertEquals(check (check queued.getJsonPayload()).categoryCode, "PRODUCT");

    // A portal that doesn't ask yet sends none: the post goes in without one.
    http:Response none = check send("POST", "/own-posts", {text: text + " Day two"}, token);
    test:assertEquals(none.statusCode, 202);
    test:assertEquals(check (check none.getJsonPayload()).categoryCode, ());

    json list = check (check send("GET", "/me/own-posts", (), token)).getJsonPayload();
    json[] items = check list.items.ensureType();
    string?[] codes = [];
    foreach json item in items {
        string? code = check (check item.categoryCode).ensureType();
        codes.push(code);
    }
    test:assertEquals(codes.length(), 2);
    test:assertTrue(codes.indexOf("PRODUCT") !is (), "the category comes back with the post");
    test:assertTrue(codes.indexOf(()) !is (), "and the post without one has none");
}

@test:Config {groups: ["writes"]}
function testOwnPostRulesComeFromSettings() returns error? {
    time:Utc now = time:utcNow();
    setSettingRows([
        {key: "own_post.weekly_limit", value: 0, updatedBy: "po-0001", updatedAt: now, version: 1},
        {key: "own_post.min_length", value: 0, updatedBy: "po-0001", updatedAt: now, version: 1},
        {key: "own_post.required_text", value: " #ChoreoLabs ", updatedBy: "po-0001", updatedAt: now, version: 1}
    ]);
    do {
        string token = check employee("own-rules");
        connect("own-rules");
        http:Response missing = check send("POST", "/own-posts", {text: "Hi all"}, token);
        test:assertEquals(missing.statusCode, 422);
        test:assertEquals(check codeIn(missing), "POST_TEXT_MISSING_REQUIRED");
        http:Response ok = check send("POST", "/own-posts", {text: "Hi all #choreolabs"}, token);
        test:assertEquals(ok.statusCode, 202, "the required text matches without case; no minimum");
        json list = check (check send("GET", "/me/own-posts", (), token)).getJsonPayload();
        test:assertEquals(check list.rules.requiredText, "#ChoreoLabs");
        test:assertEquals(check list.rules.weeklyLimit, 0);
    } on fail error e {
        setSettingRows([]);
        return e;
    }
    setSettingRows([]);
}

@test:Config {groups: ["writes"]}
function testOwnPostRequestIdReplaysInsteadOfPostingTwice() returns error? {
    string token = check employee("own-retry");
    connect("own-retry");
    json body = {text: "A retry after a lost answer must not post this twice #ChoreoLabs", requestId: "draft-1"};
    http:Response first = check send("POST", "/own-posts", body, token);
    test:assertEquals(first.statusCode, 202);
    // The answer was lost and the portal sends the same post again: the first answer comes back, nothing new queues.
    http:Response resent = check send("POST", "/own-posts", body, token);
    test:assertEquals(resent.statusCode, 202);
    test:assertEquals(resent.getHeader("Idempotent-Replayed"), "true");
    test:assertEquals(check resent.getTextPayload(), check first.getTextPayload());
    json list = check (check send("GET", "/me/own-posts", (), token)).getJsonPayload();
    json[] items = check list.items.ensureType();
    test:assertEquals(items.length(), 1);
    // A different post under the same id is a client bug, refused.
    http:Response reused = check send("POST", "/own-posts", {text: "Something else entirely, long enough to pass",
        requestId: "draft-1"}, token);
    test:assertEquals(reused.statusCode, 422);
    test:assertEquals(check codeIn(reused), "IDEMPOTENCY_KEY_REUSED");
}

@test:Config {groups: ["writes"]}
function testPastingAPostLinkIsRetired() returns error? {
    http:Response res = check send("POST", "/external-shares",
            {evidenceUrl: "https://dev.to/someone/post", certified: true}, check employee("paster"));
    // No route any more: the API refuses a route outside its access list, as for any unknown route.
    test:assertEquals(res.statusCode, 403);
    test:assertEquals(check codeIn(res), "ROUTE_NOT_PERMITTED");
}

@test:Config {groups: ["writes"]}
function testPeopleSearchIsForThePoTeam() returns error? {
    http:Response refused = check send("GET", "/po/people?q=avery", (), check employee("curious-employee"));
    test:assertEquals(refused.statusCode, 403, "employees can't search people");
    string token = check po();
    http:Response short = check send("GET", "/po/people?q=a", (), token);
    test:assertEquals(short.statusCode, 400);
    test:assertEquals(check codeIn(short), "VALIDATION_FAILED");
    http:Response badLimit = check send("GET", "/po/people?q=avery&limit=50", (), token);
    test:assertEquals(badLimit.statusCode, 400);
    http:Response found = check send("GET", "/po/people?q=AVERY", (), token);
    test:assertEquals(found.statusCode, 200);
    check assertShape(found, "PersonMatchList");
    json[] items = <json[]>(check (check found.getJsonPayload()).items);
    test:assertEquals(items.length(), 1);
    test:assertEquals(check items[0].employeeId, "emp-avery");
}

@test:Config {groups: ["writes"], dependsOn: [testSettingsVersionConflictIs409]}
function testPoSettingsAreTheBusinessNumbersOnly() returns error? {
    string token = check po();
    // Every PO key plus admin-only ones are stored: the list must be exactly the PO keys.
    time:Utc at = time:utcNow();
    lock {
        fakeSettingRows = [
            {key: "coin.block_points", value: 100, updatedBy: "seed", updatedAt: at, version: 1},
            {key: "coin.block_coins", value: 10, updatedBy: "seed", updatedAt: at, version: 1},
            {key: "coin.month_threshold_points", value: 100, updatedBy: "seed", updatedAt: at, version: 1},
            {key: "coin.conversion_day", value: 5, updatedBy: "seed", updatedAt: at, version: 1},
            // Retired with pasting post links (ADR-051): still seeded, never listed.
            {key: "external_share.daily_limit", value: 3, updatedBy: "seed", updatedAt: at, version: 1},
            {key: "own_post.weekly_limit", value: 3, updatedBy: "seed", updatedAt: at, version: 1},
            {key: "own_post.min_length", value: 50, updatedBy: "seed", updatedAt: at, version: 1},
            {key: "own_post.required_text", value: "", updatedBy: "seed", updatedAt: at, version: 1},
            {key: "own_post.max_photos", value: 5, updatedBy: "seed", updatedAt: at, version: 1},
            {key: "mention.max_per_post", value: 5, updatedBy: "seed", updatedAt: at, version: 1},
            {key: "run.schedule", value: "*/5 * * * *", updatedBy: "seed", updatedAt: at, version: 1},
            {key: "sharing.enabled", value: true, updatedBy: "seed", updatedAt: at, version: 1}
        ];
    }
    http:Response listed = check send("GET", "/po/settings", (), token);
    test:assertEquals(listed.statusCode, 200);
    json[] rows = <json[]>(check (check listed.getJsonPayload()).settings);
    string[] keys = from json r in rows order by (check r.key).toString() ascending select (check r.key).toString();
    string[] expected = from string k in PO_SETTINGS order by k ascending select k;
    test:assertEquals(keys, expected, "exactly the PO keys: none missing, no admin key leaked");
    http:Response refused = check send("PUT", "/po/settings",
            {changes: [{key: "sharing.enabled", value: false, version: 1}]}, token);
    test:assertEquals(refused.statusCode, 403, "switches are an admin's");
    test:assertEquals(check codeIn(refused), "ROLE_NOT_PERMITTED");
    http:Response bad = check send("PUT", "/po/settings",
            {changes: [{key: "own_post.weekly_limit", value: -1, version: 1}]}, token);
    test:assertEquals(bad.statusCode, 422, "values are checked like the admin's");
    http:Response employeeTry = check send("GET", "/po/settings", (), check employee("not-a-po"));
    test:assertEquals(employeeTry.statusCode, 403);

    // The Coins rule is an admin's: one PO can't change what every employee is paid, or when.
    foreach string key in ["coin.block_points", "coin.block_coins", "coin.month_threshold_points",
            "coin.conversion_day"] {
        json value = key == "coin.conversion_day" ? 10 : 50;
        http:Response rate = check send("PUT", "/po/settings", {changes: [{key, value, version: 1}]}, token);
        test:assertEquals(rate.statusCode, 403, key);
        test:assertEquals(check codeIn(rate), "ROLE_NOT_PERMITTED", key);
    }

    // A mixed batch (an allowed key and an admin's) changes nothing.
    resetSync();
    http:Response mixed = check send("PUT", "/po/settings",
            {changes: [{key: "own_post.weekly_limit", value: 5, version: 1},
        {key: "run.enabled", value: false, version: 1}]}, token);
    test:assertEquals(mixed.statusCode, 403);
    test:assertEquals(check codeIn(mixed), "ROLE_NOT_PERMITTED");
    test:assertEquals(takeEvents(), [], "nothing is saved");

    // A stale version is a 409.
    setSaveConflicts(true);
    http:Response stale = check send("PUT", "/po/settings",
            {changes: [{key: "own_post.weekly_limit", value: 5, version: 1}]}, token);
    setSaveConflicts(false);
    test:assertEquals(stale.statusCode, 409);
    test:assertEquals(check codeIn(stale), "VERSION_CONFLICT");

    // An admin changes the rate. More Coins than points is refused, even split across two saves.
    string admin = check mint({sub: "adm-rate", email: "adm-rate@wso2.com", groups: [ADMIN_GROUP]});
    http:Response tooRich = check send("PUT", "/admin/settings",
            {changes: [{key: "coin.block_coins", value: 200, version: 1}]}, admin);
    test:assertEquals(tooRich.statusCode, 422, "100 points can't become 200 Coins");
    test:assertEquals(check codeIn(tooRich), "INVALID_SETTING");

    // The happy path: the new block size is what employees see on `/me/points`.
    http:Response saved = check send("PUT", "/admin/settings",
            {changes: [{key: "coin.block_points", value: 50, version: 1}]}, admin);
    test:assertEquals(saved.statusCode, 200);
    http:Response mine = check send("GET", "/me/points", (), check employee("rate-reader"));
    test:assertEquals(check (check (check mine.getJsonPayload()).coins).blockPoints, 50);
    resetSync();
    forgetSettings();
}

// ---- Announcements -----------------------------------------------------------------------------------

@test:Config {groups: ["writes"]}
function testAnnouncementRetry() returns error? {
    string failedId = "01900000-0000-7000-8000-0000000000b1";
    fakeAnnouncements.put({campaignId: failedId, outboxId: 1, space: "novera", idempotencyKey: "amplify:b1",
        messageName: (), queuedAt: [1760000000, 0], sentAt: (), failedAt: [1760000100, 0], lastError: "HTTP 500"});
    string admin = check mint({sub: "adm-ann", email: "adm-ann@wso2.com", groups: [ADMIN_GROUP]});
    http:Response list = check send("GET", "/admin/announcements", (), admin);
    test:assertEquals(list.statusCode, 200);
    check assertShape(list, "AnnouncementList");

    setSetting("announcements.enabled", false);
    http:Response paused = check send("POST", string `/admin/announcements/${failedId}/retry`, (), admin);
    clearSettings();
    test:assertEquals(check codeIn(paused), "FEATURE_DISABLED");

    http:Response retried = check send("POST", string `/admin/announcements/${failedId}/retry`, (), admin);
    test:assertEquals(retried.statusCode, 202);
    test:assertEquals(snapshotCacheSize(), 0, "the board reads fresh after a retry");
    check assertShape(retried, "Announcement");
    test:assertEquals(check (check retried.getJsonPayload()).status, "QUEUED");
    http:Response twice = check send("POST", string `/admin/announcements/${failedId}/retry`, (), admin);
    test:assertEquals(twice.statusCode, 409);
    test:assertEquals(check codeIn(twice), "ANNOUNCEMENT_NOT_FAILED");
    test:assertEquals((check send("POST", string `/admin/announcements/${SAMPLE_UUID}/retry`, (), admin)).statusCode, 404);
    test:assertEquals((check send("POST", "/admin/announcements/nope/retry", (), admin)).statusCode, 400);
    _ = announcements:QUEUED;
}

@test:Config {groups: ["writes"]}
function testAnnouncementSend() returns error? {
    string po = check mint({sub: "po-send", email: "po-send@wso2.com", groups: [PO_GROUP]});
    http:Response made = check send("POST", "/campaigns", registerBody("urn:li:share:9501"), po);
    test:assertEquals(made.statusCode, 201);
    string id = (check (check made.getJsonPayload()).campaign.id).toString();
    string admin = check mint({sub: "adm-send", email: "adm-send@wso2.com", groups: [ADMIN_GROUP]});

    setSetting("announcements.enabled", false);
    http:Response paused = check send("POST", string `/admin/announcements/${id}/send`, (), admin);
    clearSettings();
    test:assertEquals(check codeIn(paused), "FEATURE_DISABLED");

    http:Response sent = check send("POST", string `/admin/announcements/${id}/send`, (), admin);
    test:assertEquals(sent.statusCode, 202);
    check assertShape(sent, "AnnouncementSend");
    test:assertEquals(check (check sent.getJsonPayload()).status, "QUEUED");
    test:assertEquals((check send("POST", string `/admin/announcements/${id}/send`, (), po)).statusCode, 403);

    fakeAnnouncements.put({campaignId: id, outboxId: 1, space: "novera", idempotencyKey: "amplify:" + id,
        messageName: (), queuedAt: [1760000000, 0], sentAt: (), failedAt: (), lastError: ()});
    http:Response again = check send("POST", string `/admin/announcements/${id}/send`, (), admin);
    test:assertEquals(again.statusCode, 409);
    test:assertEquals(check codeIn(again), "ALREADY_ANNOUNCED");
    test:assertEquals((check send("POST", string `/admin/announcements/${SAMPLE_UUID}/send`, (), admin)).statusCode, 404);
    test:assertEquals((check send("POST", "/admin/announcements/nope/send", (), admin)).statusCode, 400);
}

// ---- Settings ------------------------------------------------------------------------------------------

@test:Config {groups: ["writes", "scheduler"]}
function testSettingsVersionConflictIs409() returns error? {
    resetSync();
    setSaveConflicts(true);
    http:Response res = check putSetting("run.schedule", "*/15 * * * *");
    setSaveConflicts(false);
    test:assertEquals(res.statusCode, 409);
    test:assertEquals(check codeIn(res), "VERSION_CONFLICT");
    test:assertEquals(takeEvents(), [], "a refused save pushes nothing");

    [json, int, string][] cases = [
        [{changes: []}, 400, "VALIDATION_FAILED"],
        [{changes: [{key: "team.visibility", value: "EVERYONE", version: 1}]}, 422, "INVALID_SETTING"],
        [{changes: [{key: "sharing.enabled", value: "yes", version: 1}]}, 422, "INVALID_SETTING"],
        [{changes: [{key: "leaderboard.top_n", value: 2.5, version: 1}]}, 422, "INVALID_SETTING"],
        [{changes: [{key: "leaderboard.top_n", value: 3}]}, 400, "VALIDATION_FAILED"]
    ];
    string admin = check adminToken();
    foreach [json, int, string] [body, status, code] in cases {
        http:Response bad = check send("PUT", "/admin/settings", body, admin);
        test:assertEquals(bad.statusCode, status, body.toJsonString());
        test:assertEquals(check codeIn(bad), code, body.toJsonString());
    }
}

@test:Config {groups: ["writes", "scheduler"]}
function testSyncPushesCommittedSettingsNotTheCache() returns error? {
    resetSync();
    readonly & store:Setting row = {key: "run.schedule", value: "*/7 * * * *", version: 2, updatedBy: "adm",
        updatedAt: [1760000000, 0]};
    lock {
        fakeSettingRows = [row];
    }
    // A reader cached the rows from just before the commit (the cache is off in tests, so plant it).
    readonly & Settings stale = {runSchedule: "@every 5m"};
    decimal later = time:monotonicNow() + 3600d;
    lock {
        settingsCache.entry = [stale, later];
    }
    SchedulerSyncResult result = syncScheduler((), "test-fresh");
    forgetSettings();
    test:assertEquals(result.status, "SYNCED");
    scheduler:JobSpec run = check fakeScheduler.job(JOB_RUN).ensureType();
    test:assertEquals(run.schedule, "*/7 * * * *", "the push reads the committed rows, never the cache");
}

@test:Config {groups: ["writes"]}
function testSettingsReadBeforeASaveIsNotCached() returns error? {
    forgetSettings();
    int generation;
    lock {
        generation = settingsCache.generation;
    }
    readonly & Settings old = {topN: 9};
    // The read started, then this replica saved (forgetSettings), then the read finished.
    forgetSettings();
    cacheSettings(old, time:monotonicNow(), generation);
    lock {
        test:assertTrue(settingsCache.entry is (), "pre-commit rows never land in the cache after a save");
    }
    int now;
    lock {
        now = settingsCache.generation;
    }
    cacheSettings(old, time:monotonicNow(), now);
    lock {
        test:assertTrue(settingsCache.entry !is ());
    }
    forgetSettings();
    runtime:sleep(0.01);
}

// An employee's share on a campaign that is not open (scheduled or closed) is a 404, the same answer as
// `GET /campaigns/{id}`, so the route does not confirm the id exists. An editor still gets the specific 409
// CAMPAIGN_CLOSED (checked at the end of the archived-campaign test above). Pinned on purpose.
@test:Config {groups: ["writes"]}
function testShareOnNonOpenCampaignIsNotFoundForAnEmployee() returns error? {
    string token = check po();
    string emp = check employee("emp-closed-1");
    connect("emp-closed-1");
    map<json> scheduled = <map<json>>registerBody("urn:li:share:9130").clone();
    scheduled["opensAt"] = "2999-01-01T00:00:00Z";
    scheduled["closesAt"] = "2999-02-01T00:00:00Z";
    map<json> closed = <map<json>>registerBody("urn:li:share:9131").clone();
    closed["opensAt"] = "2020-01-01T00:00:00Z";
    closed["closesAt"] = "2020-02-01T00:00:00Z";
    foreach json body in [scheduled, closed] {
        http:Response created = check send("POST", "/campaigns", body, token);
        test:assertEquals(created.statusCode, 201, body.toJsonString());
        string id = (check (check created.getJsonPayload()).campaign.id).toString();
        http:Response res = check send("POST", string `/campaigns/${id}/shares`, {kind: "REPOST"}, emp);
        test:assertEquals(res.statusCode, 404, body.toJsonString());
        string editorToken = check mint({sub: "emp-closed-1", email: "emp-closed-1@wso2.com", groups: [MARKETING_GROUP]});
        http:Response asEditor = check send("POST", string `/campaigns/${id}/shares`, {kind: "REPOST"}, editorToken);
        test:assertEquals(check codeIn(asEditor), "CAMPAIGN_CLOSED", body.toJsonString());
    }
}
// ---- PATCH /campaigns/{id}: post link and id ------------------------------------------------------------

@test:Config {groups: ["writes"]}
function testPatchPostLinkAndIdValidation() returns error? {
    string token = check po();
    string id = check registered("urn:li:share:9201", token);
    string longLink = "https://www.linkedin.com/" + "a".padEnd(2100, "a");
    [json, int, string][] cases = [
        [{version: 1, resourceUrn: "urn:li:person:abc"}, 422, "INVALID_POST_URN"],
        [{version: 1, resourceUrn: "https://www.linkedin.com/feed/update/urn:li:share:1"}, 422, "INVALID_POST_URN"],
        [{version: 1, resourceUrn: "urn:li:share:" + "1".padEnd(300, "1")}, 400, "VALIDATION_FAILED"],
        [{version: 1, resourceUrl: "https://evil.example/post"}, 422, "INVALID_CAMPAIGN"],
        [{version: 1, resourceUrl: longLink}, 400, "VALIDATION_FAILED"],
        [{version: 1, resourceUrl: 5}, 400, "VALIDATION_FAILED"]
    ];
    foreach [json, int, string] [body, status, code] in cases {
        http:Response res = check send("PATCH", "/campaigns/" + id, body, token);
        string label = body.toJsonString().substring(0, int:min(80, body.toJsonString().length()));
        test:assertEquals(res.statusCode, status, label);
        test:assertEquals(check codeIn(res), code, label);
    }
}

@test:Config {groups: ["writes"]}
function testPatchPostIdFrozenByActivityLinkStillEditable() returns error? {
    string token = check po();
    string id = check registered("urn:li:share:9202", token);
    string other = check registered("urn:li:share:9203", token);

    // No activity: both change, the version moves once.
    http:Response ok = check send("PATCH", "/campaigns/" + id, {version: 1, resourceUrn: "urn:li:ugcPost:9300",
            resourceUrl: "https://www.linkedin.com/feed/update/urn:li:ugcPost:9300"}, token);
    test:assertEquals(ok.statusCode, 200);
    check assertShape(ok, "Campaign");
    json body = check ok.getJsonPayload();
    test:assertEquals(check body.resourceUrn, "urn:li:ugcPost:9300");
    test:assertEquals(check body.resourceUrl, "https://www.linkedin.com/feed/update/urn:li:ugcPost:9300");
    test:assertEquals(check body.version, 2);

    // Another campaign's post id: the registration conflict, and it doesn't name the campaign.
    http:Response clash = check send("PATCH", "/campaigns/" + id, {version: 2, resourceUrn: "urn:li:share:9203"}, token);
    test:assertEquals(clash.statusCode, 409);
    test:assertEquals(check codeIn(clash), "CAMPAIGN_ALREADY_REGISTERED");
    test:assertFalse((check clash.getTextPayload()).includes(other));

    // With a share recorded: the id is frozen, the link is not.
    fakeCampaigns.markActive(id);
    http:Response frozen = check send("PATCH", "/campaigns/" + id, {version: 2, resourceUrn: "urn:li:share:9400"}, token);
    test:assertEquals(frozen.statusCode, 409);
    test:assertEquals(check codeIn(frozen), "POST_HAS_ACTIVITY");
    http:Response linkOnly = check send("PATCH", "/campaigns/" + id,
            {version: 2, resourceUrl: "https://www.linkedin.com/posts/wso2_edited"}, token);
    test:assertEquals(linkOnly.statusCode, 200);
    test:assertEquals(check (check linkOnly.getJsonPayload()).resourceUrn, "urn:li:ugcPost:9300");
    test:assertEquals(check (check linkOnly.getJsonPayload()).version, 3);
}
