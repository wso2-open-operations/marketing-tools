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

// Past months' company leaderboard for admins (`GET /admin/leaderboard/months/{month}`). A closed calendar month
// (UTC) is summed from the points ledger with the Celebrate board's month rules (`recognition:monthlyTotals`) and
// ranked by the same `recognition:rankStandings`, so it shows the board as it stood when the month ended: the
// ledger is append-only and a later correction is a new row dated when it was written. Not cached (an admin
// opens it rarely). Every read is audited (`LeaderboardMonthViewed`). No employee ids in the response.

import amplify_api.auth;
import amplify_domain.recognition;
import amplify_domain.store;

import ballerina/http;
import ballerina/time;

# First month the history serves, `YYYY-MM` (the phase 1 pilot started in October 2026).
configurable string leaderboardHistoryFrom = "2026-10";

# Audit action for a read of a past month's board.
const string LEADERBOARD_MONTH_VIEWED = "LeaderboardMonthViewed";

# The 1st 00:00 UTC of `month`, when it is a well-formed `YYYY-MM`.
#
# + month - Candidate
# + return - Start of the month, or `()` when malformed
isolated function monthStartFromKey(string month) returns time:Utc? {
    if !re `[0-9]{4}-(0[1-9]|1[0-2])`.isFullMatch(month) {
        return ();
    }
    int|error year = int:fromString(month.substring(0, 4));
    int|error mon = int:fromString(month.substring(5, 7));
    if year is error || mon is error {
        return ();
    }
    time:Utc|error t = time:utcFromCivil({year, month: mon, day: 1, hour: 0, minute: 0, second: 0,
        utcOffset: {hours: 0, minutes: 0}});
    return t is error ? () : t;
}

# Checks that `month` names a closed month inside the history window.
#
# + month - `YYYY-MM` from the path
# + now - Current time
# + return - The month's start, or the problem detail to answer 400 `INVALID_MONTH` with
isolated function closedMonthStart(string month, time:Utc now) returns time:Utc|string {
    time:Utc? 'start = monthStartFromKey(month);
    if 'start is () {
        return "month must be YYYY-MM";
    }
    if time:utcDiffSeconds(recognition:monthStartOf(now), 'start) <= 0d {
        return "only a closed month can be shown; this month is still running";
    }
    time:Utc? first = monthStartFromKey(leaderboardHistoryFrom);
    if first is time:Utc && time:utcDiffSeconds('start, first) < 0d {
        return string `history starts at ${leaderboardHistoryFrom}`;
    }
    return 'start;
}

# A closed month's final board, every person with points that month, best first.
#
# + p - Caller (`CAN_ADMIN`, checked by the route matrix)
# + correlationId - Request correlation id
# + month - `YYYY-MM`
# + now - Current time
# + return - The board, or problem details
isolated function monthBoard(auth:Principal p, string? correlationId, string month, time:Utc now)
        returns http:Response|ProblemResponse {
    time:Utc|string 'start = closedMonthStart(month, now);
    if 'start is string {
        return badRequest('start, correlationId, INVALID_MONTH);
    }
    do {
        recognition:EmployeeTotal[] totals = check monthlyTotalsRead('start);
        recognition:Standing[] ranked = recognition:rankStandings("MONTH", totals);
        check recordAudit(store:auditOf(actorOf(p, correlationId), LEADERBOARD_MONTH_VIEWED, "leaderboard.month",
                month, {people: ranked.length()}));
        json body = {
            month,
            monthStart: ts('start),
            monthEnd: ts(recognition:nextMonthStartOf('start)),
            generatedAt: ts(now),
            people: ranked.length(),
            entries: from recognition:Standing s in ranked
                select {rank: s.rank, displayName: s.displayName, email: s.email == "" ? () : s.email,
                    points: s.totalPoints, reachedAt: tsOpt(s.lastActivityAt)}
        };
        return check jsonBody(body);
    } on fail error e {
        return failure(e, correlationId, "Past month leaderboard");
    }
}
