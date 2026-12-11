// Copyright (c) 2026 WSO2 LLC. (https://www.wso2.com).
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

// Tagging colleagues in posts (ADR-052). A person can be tagged only when they have turned "Let colleagues tag me"
// on (`connection_mention_consent`, opt-in) and their LinkedIn link is good. The search and the resolver read the
// same rule, so a tag offered in the composer is the tag amplify-jobs writes, and a consent withdrawn in between
// turns the tag back into plain text. Approach informed by #289 (BechtelCanDoIt).

import amplify_common.types;
import amplify_domain.store;

import ballerina/lang.regexp;
import ballerina/time;
import ballerinax/postgresql;

# Most suggestions one search returns.
public const int MENTION_SUGGESTION_LIMIT = 8;

# Audit action for a tagging decision.
public const string MENTION_CONSENT_CHANGED = "MentionConsentChanged";

const string MENTION_CONSENT_TABLE = "connection.mention_consent";

# An employee's tagging decision. `allowed` is false and `version` 0 when they never decided (opt-in).
public type MentionConsent record {|
    # Lets colleagues tag them
    boolean allowed;
    # When they last decided, `()` when never
    time:Utc? decidedAt;
    # Optimistic lock: 0 = no row yet
    int version;
|};

# A colleague who can be tagged right now.
public type MentionableMember record {|
    # Employee
    types:EmployeeId employeeId;
    # LinkedIn member URN (never sent to the portal)
    types:MemberUrn memberUrn;
    # Directory name (`identity_employee.display_name`), shown in the composer
    string displayName;
    # LinkedIn name from connect, the text a mention carries; `()` for links made before V037
    string? memberName;
    # Work email, server side only (the directory's team lookup); never sent to the portal
    string? email = ();
|};

type MentionableRow record {|
    string employee_id;
    string member_urn;
    string display_name;
    string? member_name;
    string? email;
|};

type MentionConsentRow record {|
    boolean allowed;
    time:Utc decided_at;
    int version;
|};

# An employee's tagging decision.
#
# + db - Client
# + employeeId - Employee
# + return - The decision (not allowed, version 0, when there is none), or an error
public isolated function mentionConsentOf(postgresql:Client db, types:EmployeeId employeeId)
        returns MentionConsent|error {
    MentionConsentRow|error row = db->queryRow(`
        SELECT allowed, decided_at, version FROM connection_mention_consent WHERE employee_id = ${employeeId}`);
    if row is MentionConsentRow {
        return {allowed: row.allowed, decidedAt: row.decided_at, version: row.version};
    }
    if store:isNoRows(row) {
        return {allowed: false, decidedAt: (), version: 0};
    }
    return row;
}

# Records an employee's tagging decision and its audit row in one transaction. `expectedVersion` is the version they
# read (0 = no row yet); a different stored version is `VERSION_CONFLICT`. `()` skips the check (the last decision
# wins).
#
# + db - Client
# + employeeId - Employee
# + allowed - Lets colleagues tag them
# + expectedVersion - Version read, or `()`
# + now - Decision time
# + actor - Who decided, for the audit row
# + return - The stored decision, a `VERSION_CONFLICT` domain error, or an error
public isolated function setMentionConsent(postgresql:Client db, types:EmployeeId employeeId, boolean allowed,
        int? expectedVersion, time:Utc now, store:Actor actor = store:SYSTEM) returns MentionConsent|error {
    final readonly & store:Actor who = actor.cloneReadOnly();
    final time:Utc at = now;
    return (check store:inTransactionValue(isolated function () returns MentionConsent|error =>
            setMentionConsentTx(db, employeeId, allowed, expectedVersion, at, who))).ensureType();
}

isolated function setMentionConsentTx(postgresql:Client db, types:EmployeeId employeeId, boolean allowed,
        int? expectedVersion, time:Utc now, store:Actor actor) returns MentionConsent|error {
    MentionConsent stored;
    transaction {
        stored = check writeMentionConsent(db, employeeId, allowed, expectedVersion, now);
        check store:writeAudit(db, store:auditOf(actor, MENTION_CONSENT_CHANGED, MENTION_CONSENT_TABLE, employeeId,
                {allowed: stored.allowed, version: stored.version}));
        check commit;
    }
    return stored;
}

isolated function writeMentionConsent(postgresql:Client db, types:EmployeeId employeeId, boolean allowed,
        int? expectedVersion, time:Utc now) returns MentionConsent|error {
    MentionConsentRow|error row;
    if expectedVersion is int && expectedVersion > 0 {
        row = db->queryRow(`
            UPDATE connection_mention_consent
               SET allowed = ${allowed}, decided_at = CAST(${store:ts(now)} AS timestamptz), version = version + 1
             WHERE employee_id = ${employeeId} AND version = ${expectedVersion}
            RETURNING allowed, decided_at, version`);
    } else {
        // No version (last decision wins) or 0 (a first decision: a row made in between is a conflict).
        boolean firstOnly = expectedVersion == 0;
        row = db->queryRow(`
            INSERT INTO connection_mention_consent AS c (employee_id, allowed, decided_at)
            VALUES (${employeeId}, ${allowed}, CAST(${store:ts(now)} AS timestamptz))
            ON CONFLICT (employee_id) DO UPDATE
               SET allowed = EXCLUDED.allowed, decided_at = EXCLUDED.decided_at, version = c.version + 1
             WHERE NOT ${firstOnly}
            RETURNING allowed, decided_at, version`);
    }
    if row is MentionConsentRow {
        return {allowed: row.allowed, decidedAt: row.decided_at, version: row.version};
    }
    if store:isNoRows(row) {
        // A first decision sent with a version, or a stale version: someone decided in between.
        return types:domainError(types:ERR_VERSION_CONFLICT, "Your tagging setting changed; reload and try again");
    }
    return row;
}

# Keeps the name LinkedIn gave at connect, the text a mention of the person carries. Best effort at connect.
#
# + db - Client
# + employeeId - Employee
# + name - LinkedIn's name for them, `()` or blank to leave it as it is
# + return - An error on failure
public isolated function saveMemberName(postgresql:Client db, types:EmployeeId employeeId, string? name) returns error? {
    string? clean = types:trimToNil(name);
    if clean is () {
        return;
    }
    string kept = clean.length() > 200 ? clean.substring(0, 200).trim() : clean;
    _ = check db->execute(`UPDATE connection_member_connection SET member_name = ${kept}
                           WHERE employee_id = ${employeeId} AND provider = ${types:LINKEDIN} AND removed_at IS NULL`);
}

# Colleagues the caller can tag whose directory name contains `query` (any case): consent on, LinkedIn link good
# (not removed, not revoked), never the caller, and never a row whose only name is an id. Names starting with the
# query come first. Only the directory name is matched, so the search can't probe LinkedIn names.
#
# + db - Client
# + query - Text after `@`
# + callerId - Signed-in employee
# + 'limit - Most rows
# + return - Members, or an error
public isolated function searchMentionable(postgresql:Client db, string query, types:EmployeeId callerId,
        int 'limit = MENTION_SUGGESTION_LIMIT) returns MentionableMember[]|error {
    string q = likeEscape(types:lowerCase(query.trim()));
    string pattern = "%" + q + "%";
    string prefix = q + "%";
    stream<MentionableRow, error?> rows = db->query(`
        SELECT mc.employee_id, mc.member_urn, e.display_name, mc.member_name, e.email::text AS email
        FROM connection_member_connection mc
        JOIN connection_mention_consent c ON c.employee_id = mc.employee_id AND c.allowed
        JOIN identity_employee e ON e.employee_id = mc.employee_id
        WHERE mc.provider = ${types:LINKEDIN} AND mc.removed_at IS NULL AND mc.revoked_at IS NULL
          AND mc.employee_id <> ${callerId}
          AND e.display_name <> e.employee_id
          AND e.display_name <> 'Former participant'
          AND lower(e.display_name) LIKE ${pattern} ESCAPE '\'
        ORDER BY (lower(e.display_name) LIKE ${prefix} ESCAPE '\') DESC, e.display_name, mc.employee_id
        LIMIT ${'limit < 1 ? 1 : 'limit}`);
    return from MentionableRow r in rows select toMentionable(r);
}

# The colleagues behind mention tokens who can still be tagged (consent on, link good). Anyone missing from the
# result can't be tagged: at submit that is `MENTION_NOT_ALLOWED`, at publish the tag becomes plain text.
#
# + db - Client
# + employeeIds - Employees named in the tokens
# + return - Members found, or an error
public isolated function mentionableByIds(postgresql:Client db, types:EmployeeId[] employeeIds)
        returns MentionableMember[]|error {
    if employeeIds.length() == 0 {
        return [];
    }
    string ids = store:arrayLiteral(employeeIds);
    stream<MentionableRow, error?> rows = db->query(`
        SELECT mc.employee_id, mc.member_urn, coalesce(e.display_name, '') AS display_name, mc.member_name,
               e.email::text AS email
        FROM connection_member_connection mc
        JOIN connection_mention_consent c ON c.employee_id = mc.employee_id AND c.allowed
        LEFT JOIN identity_employee e ON e.employee_id = mc.employee_id
        WHERE mc.provider = ${types:LINKEDIN} AND mc.removed_at IS NULL AND mc.revoked_at IS NULL
          AND mc.employee_id = ANY (CAST(${ids} AS text[]))`);
    return from MentionableRow r in rows select toMentionable(r);
}

# The text a mention of a member carries: the LinkedIn name when Amplify has it (LinkedIn links a member mention
# when the text matches one of their names), else the directory name.
#
# + member - Member
# + return - Mention text, or `()` when there is no usable name
public isolated function mentionName(MentionableMember member) returns string? =>
    types:trimToNil(member.memberName) ?: types:trimToNil(member.displayName);

isolated function toMentionable(MentionableRow r) returns MentionableMember => {
    employeeId: r.employee_id,
    memberUrn: r.member_urn,
    displayName: r.display_name,
    memberName: r.member_name,
    email: r.email
};

isolated function likeEscape(string text) returns string =>
    re `[\\%_]`.replaceAll(text, isolated function(regexp:Groups groups) returns string => "\\" + groups[0].substring());
