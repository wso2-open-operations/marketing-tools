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

// The Own posts board and its CSV: every employee's own posts (written in Amplify and published, or written on
// LinkedIn and approved by the PO team) with the points they earned and LinkedIn's latest counts on them.

import amplify_common.resilience;
import amplify_domain.reporting;

import ballerina/http;
import ballerina/time;
import ballerinax/postgresql;

# Longest window the Own posts board and its CSV take, days.
const int OWN_POSTS_MAX_DAYS = 365;

# Most own posts the board lists (newest first). The CSV takes every one in the window, up to `OWN_POSTS_CSV_LIMIT`.
const int OWN_POSTS_BOARD_LIMIT = 2000;

# Most own posts the CSV takes.
const int OWN_POSTS_CSV_LIMIT = 50000;

# The Own posts CSV's columns, in order.
const string[] OWN_POSTS_CSV_COLUMNS = ["author", "published_at", "category", "link", "status", "points", "reactions",
        "comments", "reshares", "impressions", "members_reached", "measured_on"];

# Own posts in a window, newest first.
#
# + since - Window start
# + 'limit - Most rows
# + return - Rows, or an error
isolated function ownPostStatsSince(time:Utc since, int 'limit) returns reporting:OwnPostRow[]|error {
    retry<resilience:TransientDbRetry> (dbReadRetries) {
        postgresql:Client pg = check db();
        // `check` hands a failed query to the retry manager; a plain return would end the retry on the first error.
        return check reporting:ownPostsSince(pg, since, 'limit);
    }
}

# `GET /dashboards/own-posts?windowDays=`: the Own posts board.
#
# + correlationId - Correlation id
# + windowDays - Window, 1 to `OWN_POSTS_MAX_DAYS`
# + return - The board, or problem details
isolated function dashboardOwnPosts(string? correlationId, int windowDays) returns http:Response|ProblemResponse|error {
    if windowDays < 1 || windowDays > OWN_POSTS_MAX_DAYS {
        return badRequest(string `windowDays must be 1-${OWN_POSTS_MAX_DAYS}`, correlationId);
    }
    do {
        time:Utc now = time:utcNow();
        reporting:OwnPostRow[] rows = check ownPostStatsSince(ownPostsWindowStart(now, windowDays), OWN_POSTS_BOARD_LIMIT);
        return boardResponse(ownPostsBoard(rows, windowDays, now));
    } on fail error e {
        return failure(e, correlationId, "Own posts board");
    }
}

# `GET /dashboards/own-posts/export?windowDays=` (`CAN_EXPORT`): every own post in the window as CSV.
#
# + correlationId - Correlation id
# + windowDays - Window, 1 to `OWN_POSTS_MAX_DAYS`
# + return - The CSV, or problem details
isolated function dashboardOwnPostsExport(string? correlationId, int windowDays)
        returns http:Response|ProblemResponse|error {
    if windowDays < 1 || windowDays > OWN_POSTS_MAX_DAYS {
        return badRequest(string `windowDays must be 1-${OWN_POSTS_MAX_DAYS}`, correlationId);
    }
    do {
        time:Utc now = time:utcNow();
        // One row past the limit tells a full window from a cut one: a cut CSV is refused, never sent incomplete.
        reporting:OwnPostRow[] rows = check ownPostStatsSince(ownPostsWindowStart(now, windowDays),
                OWN_POSTS_CSV_LIMIT + 1);
        if ownPostsExportTooLarge(rows) {
            return unprocessable(EXPORT_TOO_LARGE, string `More than ${OWN_POSTS_CSV_LIMIT} own posts in the last `
                + string `${windowDays} days; choose fewer days`, correlationId);
        }
        http:Response res = new;
        res.setTextPayload(ownPostsCsv(rows), "text/csv; charset=utf-8");
        res.setHeader("Content-Disposition", string `attachment; filename="${ownPostsCsvName(windowDays, now)}"`);
        return res;
    } on fail error e {
        return failure(e, correlationId, "Own posts export");
    }
}

# Whether an export read more rows than the CSV takes (it reads one past `OWN_POSTS_CSV_LIMIT`). Pure, for tests.
#
# + rows - The rows read
# + return - True when the window holds more own posts than the CSV takes
isolated function ownPostsExportTooLarge(reporting:OwnPostRow[] rows) returns boolean => rows.length() > OWN_POSTS_CSV_LIMIT;

# The window's first moment.
#
# + now - Now
# + windowDays - Days back
# + return - Start
isolated function ownPostsWindowStart(time:Utc now, int windowDays) returns time:Utc =>
    time:utcAddSeconds(now, -86400d * <decimal>windowDays);

# The board's body. Totals cover every listed post; reach totals only the measured ones. Pure, for tests.
#
# + rows - Own posts, newest first
# + windowDays - Window
# + asOf - When it was read
# + return - The board
isolated function ownPostsBoard(reporting:OwnPostRow[] rows, int windowDays, time:Utc asOf) returns json {
    map<boolean> authors = {};
    int measured = 0;
    int reactions = 0;
    int comments = 0;
    int reshares = 0;
    int impressions = 0;
    int membersReached = 0;
    int points = 0;
    json[] items = [];
    foreach reporting:OwnPostRow r in rows {
        authors[r.employeeId] = true;
        points += r.points;
        reporting:PostMetrics? m = r.metrics;
        json metrics = ();
        if m is reporting:PostMetrics {
            measured += 1;
            reactions += m.reactions;
            comments += m.comments;
            reshares += m.reshares;
            impressions += m.impressions;
            membersReached += m.membersReached;
            metrics = {reactions: m.reactions, comments: m.comments, reshares: m.reshares, impressions: m.impressions,
                membersReached: m.membersReached, capturedOn: m.measuredOn};
        }
        items.push({reference: r.reference, employeeId: r.employeeId, name: r.name, publishedAt: ts(r.postedAt),
            categoryCode: r.categoryCode, categoryLabel: r.categoryLabel, linkedinUrl: r.postUrl, status: r.status,
            points: r.points, metrics});
    }
    return {asOf: ts(asOf), windowDays,
        totals: {ownPosts: rows.length(), authors: authors.length(), measured, reactions, comments, reshares, impressions,
            membersReached, points},
        items};
}

# The Own posts CSV, header first, CRLF line ends. Text goes through `csvCell` (quoting, formula guard); numbers stay
# numbers, and an unmeasured post leaves the LinkedIn columns empty. Pure, for tests.
#
# + rows - Own posts, newest first
# + return - CSV
isolated function ownPostsCsv(reporting:OwnPostRow[] rows) returns string {
    string[] lines = [string:'join(",", ...OWN_POSTS_CSV_COLUMNS)];
    foreach reporting:OwnPostRow r in rows {
        reporting:PostMetrics? m = r.metrics;
        string[] reach = ["", "", "", "", "", ""];
        if m is reporting:PostMetrics {
            reach = [m.reactions.toString(), m.comments.toString(), m.reshares.toString(), m.impressions.toString(),
                m.membersReached.toString(), csvCell(m.measuredOn)];
        }
        lines.push(string:'join(",", csvCell(r.name), csvCell(ts(r.postedAt)), csvCell(r.categoryLabel),
                csvCell(r.postUrl), csvCell(r.status), r.points.toString(), ...reach));
    }
    return string:'join("\r\n", ...lines) + "\r\n";
}

# The download's file name, e.g. `amplify-own-posts-30d-2026-12-21.csv` (UTC date).
#
# + windowDays - Window
# + asOf - When it was read
# + return - The file name
isolated function ownPostsCsvName(int windowDays, time:Utc asOf) returns string =>
    string `amplify-own-posts-${windowDays}d-${time:utcToString(asOf).substring(0, 10)}.csv`;
