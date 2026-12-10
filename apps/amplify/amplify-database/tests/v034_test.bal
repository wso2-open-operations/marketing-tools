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

import ballerina/sql;
import ballerina/test;
import ballerinax/postgresql;

isolated function insertRatedIssue(postgresql:Client db, string runId, string employeeId, string reference,
        int pointsIn, decimal coins, int carryOut, int blockPoints, decimal blockCoins) returns sql:ExecutionResult|sql:Error {
    return db->execute(`INSERT INTO scoring_coin_issue (run_id, employee_id, points_in, carry_in, coins, carry_out,
            block_points, block_coins, wallet_address, reference, status, created_at, updated_at)
        VALUES (CAST(${runId} AS uuid), ${employeeId}, ${pointsIn}, 0, ${coins}, ${carryOut}, ${blockPoints},
            ${blockCoins}, '0xwallet', ${reference}, 'PENDING', now(), now())`);
}

@test:Config {groups: ["integration"], dependsOn: [testFreshRunThenIdempotentRerun], enable: itEnabled}
function testV034FractionalCoins() returns error? {
    postgresql:Client admin = check adminClient(itDbName);
    int applied = check admin->queryRow(`SELECT count(*)::int FROM schema_version
                                         WHERE version = 'V034__fractional_coins'`);
    test:assertEquals(applied, 1);
    string runId = "0192f0e0-0000-7000-8000-000000000341";
    _ = check insertRun(admin, runId, "2031-01");

    // 1 point = 0.01 Coins: 37 points become 0.37 Coins with nothing carried.
    _ = check insertRatedIssue(admin, runId, "frac-a", "CNV-frac-a", 37, 0.37, 0, 1, 0.01);
    decimal stored = check admin->queryRow(`SELECT coins FROM scoring_coin_issue WHERE reference = 'CNV-frac-a'`);
    test:assertEquals(stored, 0.37d);

    // 10 points = 2.5 Coins: 25 points are 2 blocks (5 Coins) and 5 carry.
    _ = check insertRatedIssue(admin, runId, "frac-b", "CNV-frac-b", 25, 5, 5, 10, 2.5);

    // Coins that aren't whole blocks are refused, and so are points that don't add up.
    sql:ExecutionResult|sql:Error wrongCoins = insertRatedIssue(admin, runId, "frac-c", "CNV-frac-c", 37, 0.36, 0, 1,
            0.01);
    test:assertTrue(wrongCoins is sql:Error, "coins must be blocks x block_coins");
    sql:ExecutionResult|sql:Error wrongCarry = insertRatedIssue(admin, runId, "frac-d", "CNV-frac-d", 25, 5, 4, 10,
            2.5);
    test:assertTrue(wrongCarry is sql:Error, "the points must add up in whole blocks");
    sql:ExecutionResult|sql:Error thirdOfACent = insertRatedIssue(admin, runId, "frac-e", "CNV-frac-e", 1, 0.003, 0,
            1, 0.003);
    test:assertTrue(thirdOfACent is sql:Error, "Coins keep 2 decimal places (0.003 rounds to 0, which is refused)");

    // The run totals take fractions too.
    _ = check admin->execute(`UPDATE scoring_coin_run SET coins_sent = 5.37 WHERE id = CAST(${runId} AS uuid)`);
    decimal sent = check admin->queryRow(`SELECT coins_sent FROM scoring_coin_run WHERE id = CAST(${runId} AS uuid)`);
    test:assertEquals(sent, 5.37d);
}
