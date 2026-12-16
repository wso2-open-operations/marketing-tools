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

// Tagging colleagues in posts, with their consent (ADR-052): the caller's own "Let colleagues tag me" decision,
// the typeahead of who can be tagged, and the check that every tag in a post names someone who allows it.

import amplify_api.auth;
import amplify_common.linkedin;
import amplify_common.types;
import amplify_domain.connection;
import amplify_domain.sharing;
import amplify_domain.store;

import ballerina/http;
import ballerina/log;
import ballerina/time;

# The company page's full name on LinkedIn, offered as a tag (`@[<name>](amplify:org)`). LinkedIn links an
# organization mention only when the text is the page's exact name. Empty = the page is not offered.
configurable string linkedinOrgName = "";

# Longest typeahead query.
const int MENTION_QUERY_MAX_LENGTH = 50;

# `PUT /me/mention-consent` body.
type MentionConsentBody record {|
    # Lets colleagues tag the caller
    boolean allowed;
    # Version read (0 = never decided); omitted = the last decision wins
    int? version = ();
|};

# One typeahead suggestion. Never a LinkedIn id or an email.
type MentionSuggestion record {|
    # The token ref: `person:<employeeId>` or `org`
    string ref;
    # `PERSON` or `ORGANIZATION`
    string kind;
    # Name shown in the composer and used as the tag's label
    string displayName;
    # The colleague's team, when the directory has it
    string? team = ();
|};

# The caller's tagging decision (`GET /me/mention-consent`).
#
# + p - Caller
# + correlationId - Correlation id
# + return - `{allowed, decidedAt, version}`, or problem details
isolated function mentionConsent(auth:Principal p, string? correlationId) returns json|ProblemResponse {
    do {
        connection:MentionConsent c = check connection:mentionConsentOf(check db(), p.employeeId);
        return mentionConsentBody(c);
    } on fail error e {
        return failure(e, correlationId, "Read tagging consent");
    }
}

# Records the caller's tagging decision (`PUT /me/mention-consent`), audited. Off again at any time; posts already
# published stay as they are. Turning it on also fills in the caller's LinkedIn name when Amplify has none (people who
# linked before names were kept), so their tags link; best effort, the decision is saved either way.
#
# + p - Caller
# + correlationId - Correlation id
# + body - The decision
# + return - The stored decision, or problem details (409 `VERSION_CONFLICT`)
isolated function setMentionConsent(auth:Principal p, string? correlationId, MentionConsentBody body)
        returns json|ProblemResponse {
    do {
        int? version = body.version;
        if version is int && version < 0 {
            return badRequest("version must be 0 or more", correlationId);
        }
        connection:MentionConsent c = check storeMentionConsent(p.employeeId, body.allowed, version, time:utcNow(),
                actorOf(p, correlationId));
        if c.allowed {
            fillMemberName(p, correlationId);
        }
        return mentionConsentBody(c);
    } on fail error e {
        return failure(e, correlationId, "Save tagging consent");
    }
}

# Test seam: saves a tagging decision.
#
# + employeeId - Employee
# + allowed - The decision
# + version - Version read, `()` = the last decision wins
# + now - Decision time
# + actor - Who decided, for the audit
# + return - The stored decision, or an error (version conflict included)
isolated function storeMentionConsent(types:EmployeeId employeeId, boolean allowed, int? version, time:Utc now,
        store:Actor actor) returns connection:MentionConsent|error =>
    connection:setMentionConsent(check db(), employeeId, allowed, version, now, actor);

# Test seam: the caller as a tag would name them (consent on, link good), with the LinkedIn name Amplify holds.
#
# + employeeId - Employee
# + return - The member, `()` when they can't be tagged, or an error
isolated function mentionableSelf(types:EmployeeId employeeId) returns connection:MentionableMember?|error {
    connection:MentionableMember[] found = check connection:mentionableByIds(check db(), [employeeId]);
    return found.length() == 0 ? () : found[0];
}

# Fills in the caller's LinkedIn name for tags when Amplify has none. LinkedIn links a tag only when its text is one
# of the member's names, and names are kept only from the LinkedIn link onward (V037), so people who linked before
# would be tagged as plain text. Best effort: a failure is logged, never returned, and is tried again the next time
# they turn tagging on or reconnect.
#
# + p - Caller
# + correlationId - Correlation id
isolated function fillMemberName(auth:Principal p, string? correlationId) {
    error? filled = fillMemberNameOrError(p, correlationId);
    if filled is error {
        log:printWarn("Could not fill the LinkedIn name for tags", errorKind = errorKind(filled),
                correlationId = correlationId);
    }
}

isolated function fillMemberNameOrError(auth:Principal p, string? correlationId) returns error? {
    connection:MentionableMember? me = check mentionableSelf(p.employeeId);
    // Can't be tagged (no good link), or the name is already there: nothing to ask LinkedIn.
    if me is () || types:trimToNil(me.memberName) is string {
        return;
    }
    linkedin:ProviderAdapter? adapter = linkedInProvider();
    var sealer = cipher();
    if adapter is () || sealer is () {
        return error("LinkedIn or the token cipher is not configured");
    }
    connection:LinkedInConnection? linked = check (check connectionRepository(actorOf(p, correlationId)))
        .findByEmployee(p.employeeId, types:LINKEDIN);
    connection:TokenRef? ref = linked is () ? () : linked.currentToken;
    if linked is () || ref is () {
        return;
    }
    connection:StoredToken? token = check (check tokenRepository()).find(ref);
    if token is () {
        return;
    }
    // Plaintext lives only in this frame, only for the call. Never logged.
    string bearer = check connection:openToken(sealer, token);
    linkedin:MemberProfile profile = check adapter.userInfo(bearer);
    // The token must name the member the link holds; anything else is not their name.
    if profile.memberUrn != linked.memberUrn {
        return error("LinkedIn userinfo names another member than the link");
    }
    check saveMemberName(p.employeeId, profile.name);
}

isolated function mentionConsentBody(connection:MentionConsent c) returns json => {
    allowed: c.allowed,
    decidedAt: tsOpt(c.decidedAt),
    version: c.version
};

# Who the caller can tag (`GET /mentions?q=`): colleagues who allow tagging and whose LinkedIn link is good, never
# the caller, with the company page first when its LinkedIn name is configured and matches.
#
# + p - Caller
# + correlationId - Correlation id
# + q - Text after `@`
# + return - `{items: MentionSuggestion[]}`, or problem details
isolated function mentionSuggestions(auth:Principal p, string? correlationId, string? q)
        returns json|ProblemResponse {
    string query = (q ?: "").trim();
    if query.length() < 1 || query.length() > MENTION_QUERY_MAX_LENGTH {
        return badRequest(string `q must be 1 to ${MENTION_QUERY_MAX_LENGTH} characters`, correlationId);
    }
    do {
        MentionSuggestion[] items = [];
        string? page = types:trimToNil(linkedinOrgName);
        if page is string && types:lowerCase(page).includes(types:lowerCase(query)) {
            items.push({ref: types:MENTION_ORG, kind: "ORGANIZATION", displayName: types:mentionLabel(page) ?: page});
        }
        connection:MentionableMember[] found = check connection:searchMentionable(check db(), query, p.employeeId,
                connection:MENTION_SUGGESTION_LIMIT);
        // The team is a nicety: a directory that can't be read leaves it out, never the suggestions.
        DirectoryIndex|error directory = directoryIndex(correlationId);
        foreach connection:MentionableMember m in found {
            if items.length() >= connection:MENTION_SUGGESTION_LIMIT {
                break;
            }
            items.push({ref: types:MENTION_PERSON + ":" + m.employeeId, kind: "PERSON",
                displayName: types:mentionLabel(m.displayName) ?: m.displayName,
                team: teamFor(directory, m.email)});
        }
        return {items: items.toJson()};
    } on fail error e {
        return failure(e, correlationId, "Search tags");
    }
}

isolated function teamFor(DirectoryIndex|error directory, string? email) returns string? {
    if directory is error || email is () {
        return ();
    }
    string? key = directory.teamOf[types:lowerCase(email.trim())];
    return key is string ? directory.teamNames[key] : ();
}

# The tags in a post's text, checked when it is submitted: at most `maxTags` (`mention.max_per_post`), each a colleague who
# allows tagging and is linked (or the company page when it is offered), never the caller. Each tag's label becomes
# the name it will be published with, so the length, minimum and required-text rules check what readers will see;
# if consent is withdrawn later, that name is posted as plain text.
#
# + p - Caller
# + text - The post's text or the repost's thoughts, `()` for none
# + correlationId - Correlation id
# + maxTags - Most tags allowed (`mention.max_per_post`, default `types:MENTION_MAX_COUNT`)
# + return - The text with those labels, a 422 (`TOO_MANY_MENTIONS` past the limit or the stored-text length,
# `MENTION_NOT_ALLOWED`), or an error
isolated function checkMentions(auth:Principal p, string? text, string? correlationId,
        int maxTags = types:MENTION_MAX_COUNT) returns string?|http:UnprocessableEntity|error {
    if text is () {
        return ();
    }
    types:MentionToken[] tokens = types:mentionTokens(text);
    if tokens.length() == 0 {
        return text;
    }
    if tokens.length() > maxTags {
        return unprocessable(types:ERR_TOO_MANY_MENTIONS,
                string `Tag at most ${maxTags} people or pages in one post`, correlationId);
    }
    // The stored text holds each tag's token (its employee id too), up to `sharing:STORED_TEXT_MAX_LENGTH`. Uuid ids
    // fit 20 tags beside 3000 visible characters; longer ids may not, and then it is the tags that don't fit, not
    // the text (which `sharing` would otherwise report as too long).
    if text.length() > sharing:STORED_TEXT_MAX_LENGTH {
        return unprocessable(types:ERR_TOO_MANY_MENTIONS,
                "These tags don't fit with this much text. Remove a tag or shorten the post.", correlationId);
    }
    string[] ids = [];
    foreach types:MentionToken token in tokens {
        string? employee = types:mentionedEmployee(token.ref);
        if employee is string && ids.indexOf(employee) is () {
            ids.push(employee);
        }
    }
    map<string> names = {};
    foreach connection:MentionableMember m in check connection:mentionableByIds(check db(), ids) {
        string? name = connection:mentionName(m);
        if m.employeeId != p.employeeId && name is string {
            names[types:MENTION_PERSON + ":" + m.employeeId] = name;
        }
    }
    string? page = types:trimToNil(linkedinOrgName);
    if page is string {
        names[types:MENTION_ORG] = page;
    }
    foreach types:MentionToken token in tokens {
        if !names.hasKey(token.ref) {
            log:printInfo("A tag in a post isn't allowed", correlationId = correlationId);
            return unprocessable(types:ERR_MENTION_NOT_ALLOWED,
                    string `${token.label} can't be tagged. Only colleagues who allow tagging can be tagged.`,
                    correlationId);
        }
    }
    return types:withMentionLabels(text, names);
}

isolated function saveMemberName(string employeeId, string? name) returns error? =>
    connection:saveMemberName(check db(), employeeId, name);
