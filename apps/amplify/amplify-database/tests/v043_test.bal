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

isolated function insertMonthlyIssue(postgresql:Client db, string runId, string employeeId, string reference,
        int pointsIn, decimal coins, int carryIn = 0, int carryOut = 0) returns sql:ExecutionResult|sql:Error {
    return db->execute(`INSERT INTO scoring_coin_issue (run_id, employee_id, points_in, carry_in, coins, carry_out,
            block_points, block_coins, rule, wallet_address, reference, status, created_at, updated_at)
        VALUES (CAST(${runId} AS uuid), ${employeeId}, ${pointsIn}, ${carryIn}, ${coins}, ${carryOut}, 100, 10,
            'MONTHLY_THRESHOLD', '0xwallet', ${reference}, 'PENDING', now(), now())`);
}

@test:Config {groups: ["integration"], dependsOn: [testV034FractionalCoins], enable: itEnabled}
function testV043MonthlyCoinsThreshold() returns error? {
    postgresql:Client admin = check adminClient(itDbName);
    int applied = check admin->queryRow(`SELECT count(*)::int FROM schema_version
                                         WHERE version = 'V043__monthly_coins_threshold'`);
    test:assertEquals(applied, 1);
    string runId = "0192f0e0-0000-7000-8000-000000000431";
    _ = check insertRun(admin, runId, "2031-03");

    // A month that reached the threshold converts in full: 150 points at 100 = 10 are 15 Coins, nothing carried.
    _ = check insertMonthlyIssue(admin, runId, "m-a", "CNV-m-a", 150, 15);
    decimal coins = check admin->queryRow(`SELECT coins FROM scoring_coin_issue WHERE reference = 'CNV-m-a'`);
    test:assertEquals(coins, 15d);
    // A cap may send less, never more.
    _ = check insertMonthlyIssue(admin, runId, "m-b", "CNV-m-b", 1000, 50);
    test:assertTrue(insertMonthlyIssue(admin, runId, "m-c", "CNV-m-c", 150, 15.01) is sql:Error,
            "more than the month's points at the rate");
    test:assertTrue(insertMonthlyIssue(admin, runId, "m-d", "CNV-m-d", 150, 10, carryOut = 50) is sql:Error,
            "nothing carries out");
    test:assertTrue(insertMonthlyIssue(admin, runId, "m-e", "CNV-m-e", 150, 15, carryIn = 30) is sql:Error,
            "nothing carries in");

    // Issues before V043 are BLOCKS and keep V034's check.
    string rule = check admin->queryRow(`SELECT rule FROM scoring_coin_issue WHERE reference = 'CNV-frac-a'`);
    test:assertEquals(rule, "BLOCKS");
    sql:ExecutionResult|sql:Error notBlocks = insertRatedIssue(admin, runId, "m-f", "CNV-m-f", 150, 15, 0, 100, 10);
    test:assertTrue(notBlocks is sql:Error, "a BLOCKS issue still converts whole blocks only");

    // The one catch-up run: period CATCHUP with its cutover (and nothing else may say CATCHUP); removed again so the
    // domain tests on this database record their own.
    _ = check admin->execute(`INSERT INTO scoring_coin_run (period, status, started_at, covers_before)
                              VALUES ('CATCHUP', 'RUNNING', now(), '2031-01-01T00:00:00Z')`);
    sql:ExecutionResult|sql:Error second = admin->execute(`INSERT INTO scoring_coin_run (period, status, started_at)
                                    VALUES ('CATCHUP', 'RUNNING', now())`);
    test:assertTrue(second is sql:Error, "one catch-up only");
    sql:ExecutionResult|sql:Error monthWithCutover = admin->execute(`INSERT INTO scoring_coin_run (period, status,
            started_at, covers_before) VALUES ('2031-04', 'RUNNING', now(), now())`);
    test:assertTrue(monthWithCutover is sql:Error, "only the catch-up has a cutover");
    string catchUpRun = check admin->queryRow(`SELECT id::text FROM scoring_coin_run WHERE period = 'CATCHUP'`);
    // A catch-up issue counts an old carry in: 80 points + 30 carried at 100 = 10 are 11 Coins.
    _ = check admin->execute(`INSERT INTO scoring_coin_issue (run_id, employee_id, points_in, carry_in, coins, carry_out,
            block_points, block_coins, rule, wallet_address, reference, status, created_at, updated_at)
        VALUES (CAST(${catchUpRun} AS uuid), 'c-a', 80, 30, 11, 0, 100, 10, 'CATCH_UP', '0xwallet',
            'CNV-EARLIER-c-a', 'PENDING', now(), now())`);
    sql:ExecutionResult|sql:Error tooMuch = admin->execute(`INSERT INTO scoring_coin_issue (run_id, employee_id,
            points_in, carry_in, coins, carry_out, block_points, block_coins, rule, wallet_address, reference, status,
            created_at, updated_at)
        VALUES (CAST(${catchUpRun} AS uuid), 'c-b', 80, 30, 12, 0, 100, 10, 'CATCH_UP', '0xwallet',
            'CNV-EARLIER-c-b', 'PENDING', now(), now())`);
    test:assertTrue(tooMuch is sql:Error, "more than the bucket at the rate");
    _ = check admin->execute(`DELETE FROM scoring_coin_issue WHERE run_id = CAST(${catchUpRun} AS uuid)`);
    _ = check admin->execute(`DELETE FROM scoring_coin_run WHERE period = 'CATCHUP'`);

    // A closed month's leftover rows (coin_reference 'EXP-YYYY-MM') have their own index.
    int idx = check admin->queryRow(`SELECT count(*)::int FROM pg_indexes
                                     WHERE indexname = 'points_ledger_expired_idx'`);
    test:assertEquals(idx, 1);
}
