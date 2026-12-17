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

// How an employee heard about Amplify (#2576). The portal asks once, in the dialog after an Amplify; Skip is an
// answer too, so the question never comes back. The first answer stands: a second one changes nothing. Only
// dashboard users see who named whom (`influenceReport`).

import amplify_common.types;
import amplify_domain.store;

import ballerina/time;
import ballerinax/postgresql;

# A colleague told them; `referrerId` names the colleague.
public const string CHANNEL_COLLEAGUE = "COLLEAGUE";
# A Novera notification (Novera's cards arrive in Google Chat; Amplify posts to no Chat space of its own).
public const string CHANNEL_NOVERA = "NOVERA";
# Their manager or team lead.
public const string CHANNEL_MANAGER = "MANAGER";
# Something else; `otherText` may say what.
public const string CHANNEL_OTHER = "OTHER";
# They skipped the question.
public const string CHANNEL_SKIPPED = "SKIPPED";

# Every channel, in the order the board lists them.
public final readonly & string[] REFERRAL_CHANNELS = [CHANNEL_COLLEAGUE, CHANNEL_NOVERA, CHANNEL_MANAGER,
    CHANNEL_OTHER, CHANNEL_SKIPPED];

# Longest "Other" text.
public const int REFERRAL_OTHER_MAX_LENGTH = 200;
# Most colleagues one name search returns.
public const int COLLEAGUE_SEARCH_LIMIT = 8;
# Most people the Influence board lists.
public const int INFLUENCER_LIMIT = 10;

# Domain code: the channel is not one of `REFERRAL_CHANNELS`, or the colleague / text doesn't fit it.
public const string ERR_INVALID_REFERRAL = "INVALID_REFERRAL";
# Domain code: the named colleague is not an Amplify user, or is the caller.
public const string ERR_REFERRER_UNKNOWN = "REFERRER_UNKNOWN";

# Audit action for an answer.
public const string REFERRAL_ANSWERED = "ReferralAnswered";

const string REFERRAL_TABLE = "identity.referral_answer";

# An employee's answer.
public type ReferralAnswer record {|
    # One of `REFERRAL_CHANNELS`
    string channel;
    # The colleague named, for `CHANNEL_COLLEAGUE`
    types:EmployeeId? referrerId;
    # What "Other" was, when they said
    string? otherText;
    # When they answered
    time:Utc answeredAt;
|};

# A colleague the picker offers. Never an email.
public type Colleague record {|
    # Employee
    types:EmployeeId employeeId;
    # Directory name from their last sign-in
    string displayName;
    # Work email, server side only (the directory's team lookup); never sent to the portal
    string email;
|};

# One channel's count on the Influence board.
public type ChannelCount record {|
    # One of `REFERRAL_CHANNELS`
    string channel;
    # Answers in the period
    int count;
|};

# A colleague other people named.
public type Influencer record {|
    # Employee
    types:EmployeeId employeeId;
    # Directory name ("Former participant" once erased)
    string displayName;
    # Work email, server side only (team lookup)
    string? email;
    # People who named them in the period
    int namedBy;
    # Shares those people have had published, all time
    int shares;
    # UTC date (`YYYY-MM-DD`) of the first answer in the period that named them
    string firstNamedOn;
    # UTC date (`YYYY-MM-DD`) of the latest answer in the period that named them
    string lastNamedOn;
|};

# The Influence board's numbers for one period.
public type InfluenceReport record {|
    # Newcomers first seen in the period: Amplify first saw them in it, on or after the newcomer cutoff
    int newUsers;
    # Newcomers' answers in the period, skips left out
    int answered;
    # Skips in the period
    int skipped;
    # Answers per channel, every channel listed (zeros too), skips last
    ChannelCount[] channels;
    # The colleagues named most, most named first
    Influencer[] influencers;
|};

type AnswerRow record {|
    string channel;
    string? referrer_id;
    string? other_text;
    time:Utc answered_at;
|};

# The employee's answer, `()` when they haven't been asked yet.
#
# + db - Client
# + employeeId - Employee
# + return - The answer, `()`, or an error
public isolated function referralAnswerOf(postgresql:Client db, types:EmployeeId employeeId)
        returns ReferralAnswer?|error {
    AnswerRow|error row = db->queryRow(`
        SELECT channel, referrer_id, other_text, answered_at FROM identity_referral_answer
        WHERE employee_id = ${employeeId}`);
    if row is AnswerRow {
        return toAnswer(row);
    }
    return store:isNoRows(row) ? () : row;
}

# Checks an answer before it is saved: a known channel; a colleague (not the caller) only with `CHANNEL_COLLEAGUE`;
# text only with `CHANNEL_OTHER`, trimmed and at most `REFERRAL_OTHER_MAX_LENGTH`. Doesn't look the colleague up.
#
# + employeeId - Who answers
# + channel - Channel
# + referrerId - Colleague named
# + otherText - "Other" text
# + return - The answer to store (text trimmed, blank text dropped), or an `ERR_INVALID_REFERRAL` /
# `ERR_REFERRER_UNKNOWN` domain error
public isolated function validateReferral(types:EmployeeId employeeId, string channel, string? referrerId,
        string? otherText) returns [string, string?, string?]|types:DomainError {
    if REFERRAL_CHANNELS.indexOf(channel) is () {
        return types:domainError(ERR_INVALID_REFERRAL, "Pick one of the answers");
    }
    string? referrer = types:trimToNil(referrerId);
    if channel == CHANNEL_COLLEAGUE && referrer is () {
        return types:domainError(ERR_INVALID_REFERRAL, "Pick the colleague who told you");
    }
    if channel != CHANNEL_COLLEAGUE && referrer is string {
        return types:domainError(ERR_INVALID_REFERRAL, "Only a colleague answer names someone");
    }
    if referrer is string && (referrer == employeeId || referrer.length() > 255) {
        return types:domainError(ERR_REFERRER_UNKNOWN, "Pick a colleague other than yourself");
    }
    string? text = types:trimToNil(otherText);
    if text is string && channel != CHANNEL_OTHER {
        return types:domainError(ERR_INVALID_REFERRAL, "Only Other takes a description");
    }
    if text is string && text.length() > REFERRAL_OTHER_MAX_LENGTH {
        return types:domainError(ERR_INVALID_REFERRAL,
                string `Keep it to ${REFERRAL_OTHER_MAX_LENGTH} characters`);
    }
    return [channel, referrer, text];
}

# Saves the employee's answer and its audit row in one transaction. The first answer stands: when there is one
# already, it is returned unchanged and nothing is written. A named colleague must be an Amplify user who isn't
# erased. The audit row keeps the channel and the colleague, never the "Other" text.
#
# + db - Client
# + employeeId - Who answers
# + channel - One of `REFERRAL_CHANNELS`
# + referrerId - Colleague named, for `CHANNEL_COLLEAGUE`
# + otherText - "Other" text
# + now - Answer time
# + actor - Who answered, for the audit row
# + return - The stored answer, an `ERR_INVALID_REFERRAL` / `ERR_REFERRER_UNKNOWN` domain error, or an error
public isolated function saveReferralAnswer(postgresql:Client db, types:EmployeeId employeeId, string channel,
        string? referrerId, string? otherText, time:Utc now, store:Actor actor = store:SYSTEM)
        returns ReferralAnswer|error {
    var [ch, referrer, text] = check validateReferral(employeeId, channel, referrerId, otherText);
    if referrer is string && !check isActiveEmployee(db, referrer) {
        return types:domainError(ERR_REFERRER_UNKNOWN, "That colleague hasn't used Amplify yet");
    }
    final readonly & store:Actor who = actor.cloneReadOnly();
    final time:Utc at = now;
    final string answerChannel = ch;
    final string? named = referrer;
    final string? other = text;
    return (check store:inTransactionValue(isolated function () returns ReferralAnswer|error =>
            saveReferralAnswerTx(db, employeeId, answerChannel, named, other, at, who))).ensureType();
}

isolated function saveReferralAnswerTx(postgresql:Client db, types:EmployeeId employeeId, string channel,
        string? referrerId, string? otherText, time:Utc now, store:Actor actor) returns ReferralAnswer|error {
    ReferralAnswer stored;
    transaction {
        AnswerRow|error inserted = db->queryRow(`
            INSERT INTO identity_referral_answer (employee_id, channel, referrer_id, other_text, answered_at)
            VALUES (${employeeId}, ${channel}, ${referrerId}, ${otherText}, CAST(${store:ts(now)} AS timestamptz))
            ON CONFLICT (employee_id) DO NOTHING
            RETURNING channel, referrer_id, other_text, answered_at`);
        if inserted is AnswerRow {
            stored = toAnswer(inserted);
            check store:writeAudit(db, store:auditOf(actor, REFERRAL_ANSWERED, REFERRAL_TABLE, employeeId,
                    {channel: stored.channel, referrerId: stored.referrerId}));
        } else if store:isNoRows(inserted) {
            // Answered before (another tab, a retry): the first answer stands.
            AnswerRow existing = check db->queryRow(`
                SELECT channel, referrer_id, other_text, answered_at FROM identity_referral_answer
                WHERE employee_id = ${employeeId}`);
            stored = toAnswer(existing);
        } else {
            fail inserted;
        }
        check commit;
    }
    return stored;
}

# An employee's directory name, `()` when they aren't an Amplify user.
#
# + db - Client
# + employeeId - Employee
# + return - The name, `()`, or an error
public isolated function displayNameOf(postgresql:Client db, types:EmployeeId employeeId) returns string?|error {
    string|error name = db->queryRow(`SELECT display_name FROM identity_employee WHERE employee_id = ${employeeId}`);
    if name is string {
        return name;
    }
    return store:isNoRows(name) ? () : name;
}

isolated function isActiveEmployee(postgresql:Client db, types:EmployeeId employeeId) returns boolean|error {
    int found = check db->queryRow(`
        SELECT count(*)::int FROM identity_employee
        WHERE employee_id = ${employeeId} AND email::text NOT LIKE 'erased-%@amplify.invalid'`);
    return found > 0;
}

# Colleagues whose name contains `text` (any case), for the "Who was it?" picker: Amplify users, never the caller,
# never an erased person or a row whose only name is its id. Names starting with the text come first. Only the
# name is matched, so the search can't probe emails.
#
# + db - Client
# + text - What they typed; trimmed, at least `SEARCH_MIN_LENGTH` characters
# + callerId - Signed-in employee
# + 'limit - Most results
# + return - Colleagues, or an error
public isolated function searchColleagues(postgresql:Client db, string text, types:EmployeeId callerId,
        int 'limit = COLLEAGUE_SEARCH_LIMIT) returns Colleague[]|error {
    string trimmed = text.trim();
    if trimmed.length() < SEARCH_MIN_LENGTH {
        return [];
    }
    int capped = 'limit < 1 ? 1 : 'limit > SEARCH_MAX_RESULTS ? SEARCH_MAX_RESULTS : 'limit;
    string escaped = likeEscape(trimmed);
    string pattern = "%" + escaped + "%";
    string prefix = escaped + "%";
    stream<Colleague, error?> rows = db->query(`
        SELECT employee_id AS "employeeId", display_name AS "displayName", email::text AS email
        FROM identity_employee
        WHERE employee_id <> ${callerId}
          AND email::text NOT LIKE 'erased-%@amplify.invalid'
          AND display_name <> employee_id
          AND display_name ILIKE ${pattern} ESCAPE '\'
        ORDER BY (display_name ILIKE ${prefix} ESCAPE '\') DESC, display_name, employee_id
        LIMIT ${capped}`);
    return from Colleague c in rows select c;
}

type ChannelRow record {|
    string channel;
    int count;
|};

type InfluencerRow record {|
    string employee_id;
    string display_name;
    string? email;
    int named_by;
    int shares;
    string first_named_on;
    string last_named_on;
|};

# When Amplify first saw the employee (`identity_employee.first_seen_at`, set once when the row is created and never
# changed), or `()` when it never has. Newcomers (#2576, 2026-12-17) are the people first seen on or after the
# cutoff the API is configured with: only they are asked how they heard about Amplify.
#
# + db - Client
# + employeeId - Employee
# + return - When they were first seen, `()`, or an error
public isolated function firstSeenOf(postgresql:Client db, types:EmployeeId employeeId) returns time:Utc?|error {
    record {|time:Utc first_seen_at;|}|error seen = db->queryRow(`
        SELECT first_seen_at FROM identity_employee WHERE employee_id = ${employeeId}`);
    if seen is error {
        return store:isNoRows(seen) ? () : seen;
    }
    return seen.first_seen_at;
}

# The Influence board for newcomers' answers given since `since`: new users, answers by channel, and the colleagues
# named most. Only newcomers count (#2576, 2026-12-17): people Amplify first saw on or after `newFrom`
# (`identity_employee.first_seen_at`). Someone who used Amplify before is never asked, and an answer they gave
# anyway isn't counted. New users are the newcomers first seen in the period. Reads `sharing_share_request`
# read-only for the shares published by the people each colleague brought in (all time).
#
# + db - Client
# + since - Start of the period
# + newFrom - The newcomer cutoff
# + 'limit - Most influencers; `()` lists every one (the CSV export)
# + return - The report, or an error
public isolated function influenceReport(postgresql:Client db, time:Utc since, time:Utc newFrom,
        int? 'limit = INFLUENCER_LIMIT) returns InfluenceReport|error {
    string? fromTs = store:ts(since);
    string? newTs = store:ts(newFrom);
    // NULL is no limit in PostgreSQL.
    int? capped = 'limit is int ? ('limit < 1 ? 1 : 'limit) : ();
    int newUsers = check db->queryRow(`
        SELECT count(*)::int FROM identity_employee
        WHERE first_seen_at >= GREATEST(CAST(${fromTs} AS timestamptz), CAST(${newTs} AS timestamptz))`);
    stream<ChannelRow, error?> channelRows = db->query(`
        SELECT a.channel, count(*)::int AS count
        FROM identity_referral_answer a
        JOIN identity_employee e ON e.employee_id = a.employee_id
        WHERE a.answered_at >= CAST(${fromTs} AS timestamptz) AND e.first_seen_at >= CAST(${newTs} AS timestamptz)
        GROUP BY a.channel`);
    map<int> byChannel = {};
    check from ChannelRow r in channelRows do {
        byChannel[r.channel] = r.count;
    };
    ChannelCount[] channels = from string c in REFERRAL_CHANNELS select {channel: c, count: byChannel[c] ?: 0};
    int skipped = byChannel[CHANNEL_SKIPPED] ?: 0;
    int answered = 0;
    foreach ChannelCount c in channels {
        answered += c.channel == CHANNEL_SKIPPED ? 0 : c.count;
    }
    stream<InfluencerRow, error?> rows = db->query(`
        WITH named AS (
            SELECT a.referrer_id, a.employee_id, a.answered_at
            FROM identity_referral_answer a
            JOIN identity_employee ne ON ne.employee_id = a.employee_id
            WHERE a.referrer_id IS NOT NULL AND a.answered_at >= CAST(${fromTs} AS timestamptz)
              AND ne.first_seen_at >= CAST(${newTs} AS timestamptz))
        SELECT n.referrer_id AS employee_id, coalesce(e.display_name, n.referrer_id) AS display_name,
               e.email::text AS email, count(DISTINCT n.employee_id)::int AS named_by,
               count(s.id)::int AS shares,
               to_char(min(n.answered_at) AT TIME ZONE 'UTC', 'YYYY-MM-DD') AS first_named_on,
               to_char(max(n.answered_at) AT TIME ZONE 'UTC', 'YYYY-MM-DD') AS last_named_on
        FROM named n
        LEFT JOIN identity_employee e ON e.employee_id = n.referrer_id
        LEFT JOIN sharing_share_request s ON s.employee_id = n.employee_id AND s.published_at IS NOT NULL
        GROUP BY n.referrer_id, e.display_name, e.email
        ORDER BY count(DISTINCT n.employee_id) DESC, count(s.id) DESC, display_name, n.referrer_id
        LIMIT CAST(${capped} AS bigint)`);
    Influencer[] influencers = check from InfluencerRow r in rows
        select {employeeId: r.employee_id, displayName: r.display_name, email: r.email, namedBy: r.named_by,
            shares: r.shares, firstNamedOn: r.first_named_on, lastNamedOn: r.last_named_on};
    return {newUsers, answered, skipped, channels, influencers};
}

isolated function toAnswer(AnswerRow r) returns ReferralAnswer => {
    channel: r.channel,
    referrerId: r.referrer_id,
    otherText: r.other_text,
    answeredAt: r.answered_at
};
