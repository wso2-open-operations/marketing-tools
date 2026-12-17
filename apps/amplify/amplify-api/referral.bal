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

// How the caller heard about Amplify (#2576): the one-time question for newcomers, the "Who was it?" picker, and
// the Influence board for dashboard users. Only dashboard users see who named whom. Only newcomers are asked and
// counted (2026-12-17): people Amplify first saw on or after `referralNewFrom`; anyone who used it before is not.

import amplify_api.auth;
import amplify_common.types;
import amplify_domain.identity;

import ballerina/http;
import ballerina/time;

# Longest picker query.
const int COLLEAGUE_QUERY_MAX_LENGTH = 50;
# Longest Influence period.
const int INFLUENCE_MAX_DAYS = 366;

# Newcomers (#2576, 2026-12-17): only people Amplify first saw on or after this instant
# (`identity_employee.first_seen_at`) are asked how they heard about Amplify and counted on the Influence board.
# Anyone who used Amplify before (phase 1) never is. RFC 3339; `BAL_CONFIG_VAR_REFERRALNEWFROM`. Checked at startup.
configurable string referralNewFrom = "2026-12-17T00:00:00Z";

# The newcomer cutoff, from `referralNewFrom`.
#
# + return - The instant, or an error naming the bad value
isolated function referralNewFromUtc() returns time:Utc|error {
    time:Utc|error cutoff = time:utcFromString(referralNewFrom.trim());
    if cutoff is error {
        return error(string `referralNewFrom must be an RFC 3339 time such as 2026-12-17T00:00:00Z, got "${referralNewFrom}"`);
    }
    return cutoff;
}

# Whether someone first seen at `firstSeen` is a newcomer. Never seen yet (no employee row) counts as new.
#
# + firstSeen - When Amplify first saw them, `()` when never
# + cutoff - The newcomer cutoff
# + return - True for a newcomer
isolated function isNewcomer(time:Utc? firstSeen, time:Utc cutoff) returns boolean =>
    firstSeen is () || time:utcDiffSeconds(firstSeen, cutoff) >= 0d;

# Whether the caller is a newcomer.
#
# + employeeId - Caller
# + return - True for a newcomer, or an error
isolated function callerIsNewcomer(types:EmployeeId employeeId) returns boolean|error =>
    isNewcomer(check employeeFirstSeen(employeeId), check referralNewFromUtc());

# `PUT /me/referral` body.
type ReferralBody record {|
    # One of `identity:REFERRAL_CHANNELS`
    string channel;
    # The colleague named, for COLLEAGUE
    string? referrerId = ();
    # What "Other" was, for OTHER
    string? otherText = ();
|};

# The caller's answer (`GET /me/referral`). `answered` false: ask them, which happens only for a newcomer who
# hasn't answered.
#
# + p - Caller
# + correlationId - Correlation id
# + return - The answer, or problem details
isolated function referralAnswer(auth:Principal p, string? correlationId) returns json|ProblemResponse {
    do {
        identity:ReferralAnswer? a = check identity:referralAnswerOf(check db(), p.employeeId);
        return check referralBody(a, check callerIsNewcomer(p.employeeId));
    } on fail error e {
        return failure(e, correlationId, "Read referral answer");
    }
}

# Records the caller's answer (`PUT /me/referral`), audited. The first answer stands. An answer from someone who
# isn't a newcomer is stored but never counted on the Influence board.
#
# + p - Caller
# + correlationId - Correlation id
# + body - The answer
# + return - The stored answer, or problem details (422 `INVALID_REFERRAL`, `REFERRER_UNKNOWN`)
isolated function setReferralAnswer(auth:Principal p, string? correlationId, ReferralBody body)
        returns json|ProblemResponse {
    do {
        identity:ReferralAnswer a = check identity:saveReferralAnswer(check db(), p.employeeId, body.channel,
                body.referrerId, body.otherText, time:utcNow(), actorOf(p, correlationId));
        return check referralBody(a, check callerIsNewcomer(p.employeeId));
    } on fail error e {
        return failure(e, correlationId, "Save referral answer");
    }
}

# The `GET`/`PUT /me/referral` body. `answered` is false only for a newcomer with no answer: the portal asks
# exactly then. Someone who used Amplify before is never asked, so it is true for them without an answer.
#
# + a - The stored answer, `()` when none
# + newcomer - The caller is a newcomer
# + return - The body, or an error reading the colleague's name
isolated function referralBody(identity:ReferralAnswer? a, boolean newcomer) returns json|error {
    if a is () {
        return {answered: !newcomer, newcomer, channel: (), referrerId: (), referrerName: (), otherText: (),
            answeredAt: ()};
    }
    string? referrerName = ();
    string? referrer = a.referrerId;
    if referrer is string {
        referrerName = check employeeName(referrer);
    }
    return {answered: true, newcomer, channel: a.channel, referrerId: a.referrerId, referrerName: referrerName,
        otherText: a.otherText, answeredAt: ts(a.answeredAt)};
}

# Colleagues for the "Who was it?" picker (`GET /referral/colleagues?q=`): names and teams, never an email.
#
# + p - Caller
# + correlationId - Correlation id
# + q - Part of a name
# + return - `{items}`, or problem details
isolated function referralColleagues(auth:Principal p, string? correlationId, string? q) returns json|ProblemResponse {
    string query = (q ?: "").trim();
    if query.length() < identity:SEARCH_MIN_LENGTH || query.length() > COLLEAGUE_QUERY_MAX_LENGTH {
        return badRequest(string `q must be ${identity:SEARCH_MIN_LENGTH} to ${COLLEAGUE_QUERY_MAX_LENGTH} characters`,
                correlationId);
    }
    do {
        identity:Colleague[] found = check identity:searchColleagues(check db(), query, p.employeeId);
        // The team is a nicety: a directory that can't be read leaves it out, never the colleagues.
        DirectoryIndex|error directory = directoryIndex(correlationId);
        json[] items = from identity:Colleague c in found
            select {employeeId: c.employeeId, displayName: c.displayName, team: teamFor(directory, c.email)};
        return {items};
    } on fail error e {
        return failure(e, correlationId, "Search colleagues");
    }
}

# The Influence board (`GET /dashboards/influence?days=`).
#
# + correlationId - Correlation id
# + days - Period, 1 to `INFLUENCE_MAX_DAYS`
# + return - The board, or problem details
isolated function dashboardInfluence(string? correlationId, int days) returns http:Response|ProblemResponse|error {
    if days < 1 || days > INFLUENCE_MAX_DAYS {
        return badRequest(string `days must be 1-${INFLUENCE_MAX_DAYS}`, correlationId);
    }
    do {
        time:Utc now = time:utcNow();
        identity:InfluenceReport r = check influenceOf(time:utcAddSeconds(now, -86400d * <decimal>days));
        DirectoryIndex|error directory = directoryIndex(correlationId);
        return boardResponse(influenceBoard(r, days, now, directory));
    } on fail error e {
        return failure(e, correlationId, "Influence board");
    }
}

# The board's body. Pure, for tests.
#
# + r - Report
# + days - Period
# + asOf - When it was read
# + directory - Directory index for teams, or the error that it couldn't load
# + return - The board
isolated function influenceBoard(identity:InfluenceReport r, int days, time:Utc asOf,
        DirectoryIndex|error directory = error("no directory")) returns json {
    int named = 0;
    json[] channels = [];
    foreach identity:ChannelCount c in r.channels {
        if c.channel == identity:CHANNEL_SKIPPED {
            continue;
        }
        if c.channel == identity:CHANNEL_COLLEAGUE {
            named = c.count;
        }
        channels.push({channel: c.channel, count: c.count, pct: pct(c.count, r.answered)});
    }
    json[] influencers = from identity:Influencer i in r.influencers
        select {employeeId: i.employeeId, displayName: i.displayName, team: teamFor(directory, i.email),
            namedBy: i.namedBy, shares: i.shares};
    return {days, asOf: ts(asOf), newUsers: r.newUsers, answered: r.answered, skipped: r.skipped,
        namedColleague: named, channels, influencers};
}

# The Influence CSV's columns, in order.
const string[] INFLUENCE_CSV_COLUMNS = ["rank", "name", "email", "named_by", "their_shares", "first_named_on",
        "last_named_on"];

# The whole influencer list as CSV (`GET /dashboards/influence/export?days=`, `CAN_EXPORT`): every influencer in the
# board's order, not only the board's top 10. Same period rules as the board.
#
# + correlationId - Correlation id
# + days - Period, 1 to `INFLUENCE_MAX_DAYS`
# + return - The CSV, or problem details
isolated function dashboardInfluenceExport(string? correlationId, int days) returns http:Response|ProblemResponse|error {
    if days < 1 || days > INFLUENCE_MAX_DAYS {
        return badRequest(string `days must be 1-${INFLUENCE_MAX_DAYS}`, correlationId);
    }
    do {
        time:Utc now = time:utcNow();
        identity:InfluenceReport r = check allInfluenceOf(time:utcAddSeconds(now, -86400d * <decimal>days));
        http:Response res = new;
        res.setTextPayload(influenceCsv(r.influencers), "text/csv; charset=utf-8");
        res.setHeader("Content-Disposition", string `attachment; filename="${influenceCsvName(days, now)}"`);
        return res;
    } on fail error e {
        return failure(e, correlationId, "Influence export");
    }
}

# The Influence CSV, header first, CRLF line ends: rank (1-based row), name, email, named by, their shares, and the
# UTC dates (`YYYY-MM-DD`) of the first and latest answers in the period that named them. Names and emails go through
# `csvCell` (quoting, formula guard). Pure, for tests.
#
# + influencers - Influencers, in the board's order
# + return - CSV
isolated function influenceCsv(identity:Influencer[] influencers) returns string {
    string[] lines = [string:'join(",", ...INFLUENCE_CSV_COLUMNS)];
    int rank = 0;
    foreach identity:Influencer i in influencers {
        rank += 1;
        lines.push(string:'join(",", rank.toString(), csvCell(i.displayName), csvCell(i.email), i.namedBy.toString(),
                i.shares.toString(), csvCell(i.firstNamedOn), csvCell(i.lastNamedOn)));
    }
    return string:'join("\r\n", ...lines) + "\r\n";
}

# The download's file name, e.g. `amplify-influence-30d-2026-12-17.csv` (UTC date).
#
# + days - Period
# + asOf - When it was read
# + return - The file name
isolated function influenceCsvName(int days, time:Utc asOf) returns string =>
    string `amplify-influence-${days}d-${time:utcToString(asOf).substring(0, 10)}.csv`;

isolated function employeeName(types:EmployeeId employeeId) returns string?|error =>
    identity:displayNameOf(check db(), employeeId);

isolated function employeeFirstSeen(types:EmployeeId employeeId) returns time:Utc?|error =>
    identity:firstSeenOf(check db(), employeeId);

isolated function influenceOf(time:Utc since) returns identity:InfluenceReport|error =>
    identity:influenceReport(check db(), since, check referralNewFromUtc());

isolated function allInfluenceOf(time:Utc since) returns identity:InfluenceReport|error =>
    identity:influenceReport(check db(), since, check referralNewFromUtc(), ());
