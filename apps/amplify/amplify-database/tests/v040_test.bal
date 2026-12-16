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

// amplify-api's least-privilege login (AMP-R16): created by the "DBA" here, granted by the runner's step, then used.
const string IT_API_LOGIN = "amplify_api_it";
const string IT_API_PASSWORD = "it-api-password-0001";
const string IT_API_BAD = "amplify_api_it_bad";

function apiLoginClient() returns postgresql:Client|error =>
    new (host = dbHost, username = IT_API_LOGIN, password = IT_API_PASSWORD, database = itDbName, port = dbPort,
        options = {ssl: {mode: dbSslMode}}, connectionPool = {maxOpenConnections: 1, minIdleConnections: 0});

function ensureLogin(postgresql:Client admin, string name, string attributes) returns error? {
    boolean exists = check admin->queryRow(`SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = ${name})`);
    if !exists {
        check ddl(admin, string `CREATE ROLE ${name} LOGIN ${attributes} PASSWORD '${IT_API_PASSWORD}'`);
    }
    check ddl(admin, string `GRANT CONNECT ON DATABASE ${itDbName} TO ${name}`);
}

function can(postgresql:Client db, sql:ParameterizedQuery query) returns boolean|error {
    boolean allowed = check db->queryRow(query);
    return allowed;
}

// True when the statement is refused.
function fails(postgresql:Client db, sql:ParameterizedQuery query) returns boolean {
    sql:ExecutionResult|sql:Error result = db->execute(query);
    return result is sql:Error;
}

@test:Config {groups: ["integration"], dependsOn: [testFreshRunThenIdempotentRerun], enable: itEnabled}
function testV040ApiLoginGrants() returns error? {
    postgresql:Client admin = check adminClient(itDbName);
    check ensureLogin(admin, IT_API_LOGIN, "");
    check ensureLogin(admin, IT_API_BAD, "CREATEDB");

    postgresql:Client owner = check loginClient();
    // The runner's step refuses a login it must not grant: blank does nothing, the rest fail.
    test:assertEquals(check grantApiLogin(owner, itLoginUser, " "), ());
    test:assertTrue(grantApiLogin(owner, itLoginUser, itLoginUser) is error, "the owner can't be the API login");
    test:assertTrue(grantApiLogin(owner, itLoginUser, "amplify_api_nobody") is error, "the login must exist");
    test:assertTrue(grantApiLogin(owner, itLoginUser, IT_API_BAD) is error, "a login with CREATEDB is refused");
    test:assertTrue(grantApiLogin(owner, itLoginUser, "Bad-Name") is error, "a non-identifier is refused");
    string|error? granted = grantApiLogin(owner, itLoginUser, IT_API_LOGIN);
    test:assertTrue(granted is string && granted.startsWith("granted "), string `granted: ${granted is error ? granted.message() : granted.toString()}`);
    // Again: same result (it starts from nothing each time).
    test:assertTrue(grantApiLogin(owner, itLoginUser, IT_API_LOGIN) is string);
    check owner.close();

    postgresql:Client api = check apiLoginClient();
    // What amplify-api needs: ordinary tables read and write.
    test:assertTrue(check can(api, `SELECT has_table_privilege('identity_referral_answer', 'SELECT, INSERT, UPDATE, DELETE')`));
    test:assertTrue(check can(api, `SELECT has_table_privilege('campaign', 'INSERT')`));
    test:assertTrue(check can(api, `SELECT has_table_privilege('sharing_share_request_v', 'SELECT')`));
    _ = check api->execute(`INSERT INTO identity_referral_answer (employee_id, channel, answered_at)
                            VALUES ('v040-api', 'NOVERA', now())`);
    _ = check api->execute(`DELETE FROM identity_referral_answer WHERE employee_id = 'v040-api'`);

    // Tokens: read, insert, delete; no update (re-sealing is the worker's).
    test:assertTrue(check can(api, `SELECT has_table_privilege('connection_provider_token', 'SELECT, INSERT, DELETE')`));
    test:assertFalse(check can(api, `SELECT has_table_privilege('connection_provider_token', 'UPDATE')`));

    // Ledger: insert, and update only status and verification. Never paid_at or coin_reference, so no PAID.
    test:assertTrue(check can(api, `SELECT has_table_privilege('scoring_points_ledger', 'SELECT, INSERT')`));
    test:assertFalse(check can(api, `SELECT has_table_privilege('scoring_points_ledger', 'DELETE')`));
    test:assertTrue(check can(api, `SELECT has_column_privilege('scoring_points_ledger', 'status', 'UPDATE')`));
    test:assertTrue(check can(api, `SELECT has_column_privilege('scoring_points_ledger', 'verification', 'UPDATE')`));
    test:assertFalse(check can(api, `SELECT has_column_privilege('scoring_points_ledger', 'paid_at', 'UPDATE')`));
    test:assertFalse(check can(api, `SELECT has_column_privilege('scoring_points_ledger', 'coin_reference', 'UPDATE')`));
    test:assertFalse(check can(api, `SELECT has_column_privilege('scoring_points_ledger', 'points', 'UPDATE')`));
    // A real PO correction: the ledger insert runs recognition_apply_ledger_entry and its recognition_rerank.
    _ = check api->execute(`INSERT INTO scoring_points_ledger (reference, employee_id, source_type, points, actor_id, reason)
                            VALUES ('ADJ-v040-1', 'v040-emp', 'ADJUSTMENT', 5, 'it', 'v040 test')`);
    _ = check api->queryRow(`SELECT recognition_apply_ledger_entry('ADJ-v040-1', 3)`, int);
    _ = check api->execute(`UPDATE scoring_points_ledger SET status = 'HELD', status_changed_at = now()
                            WHERE reference = 'ADJ-v040-1'`);
    test:assertTrue(fails(api, `UPDATE scoring_points_ledger SET paid_at = now(), status = 'PAID'
                                  WHERE reference = 'ADJ-v040-1'`), "the API can't mark points PAID");

    // Append-only and worker-only tables.
    test:assertTrue(check can(api, `SELECT has_table_privilege('audit_log', 'SELECT, INSERT')`));
    test:assertFalse(check can(api, `SELECT has_table_privilege('audit_log', 'UPDATE')`));
    test:assertFalse(check can(api, `SELECT has_table_privilege('audit_log', 'DELETE')`));
    test:assertTrue(check can(api, `SELECT has_table_privilege('scoring_coin_issue', 'SELECT')`));
    test:assertFalse(check can(api, `SELECT has_table_privilege('scoring_coin_issue', 'INSERT')`));
    test:assertFalse(check can(api, `SELECT has_table_privilege('scoring_coin_run', 'UPDATE')`));
    test:assertFalse(check can(api, `SELECT has_table_privilege('messaging_outbox', 'DELETE')`));
    test:assertTrue(check can(api, `SELECT has_table_privilege('messaging_outbox', 'INSERT, UPDATE')`));
    test:assertFalse(check can(api, `SELECT has_table_privilege('schema_version', 'SELECT')`));

    // AMP-R16: no TRUNCATE, no triggers, no DDL, no maintenance or erase functions, no granting itself more.
    test:assertFalse(check can(api, `SELECT has_table_privilege('scoring_points_ledger', 'TRUNCATE')`));
    test:assertFalse(check can(api, `SELECT has_table_privilege('scoring_points_ledger', 'TRIGGER')`));
    test:assertFalse(check can(api, `SELECT has_schema_privilege(current_schema(), 'CREATE')`));
    test:assertTrue(fails(api, `TRUNCATE scoring_points_ledger`), "no TRUNCATE");
    test:assertTrue(fails(api, `ALTER TABLE scoring_points_ledger DISABLE TRIGGER scoring_points_ledger_guard`),
            "can't turn the ledger guard off");
    test:assertTrue(fails(api, `DROP TRIGGER audit_log_guard ON audit_log`), "can't drop the audit guard");
    test:assertTrue(fails(api, `CREATE TABLE v040_api_table (i int)`), "no CREATE in the schema");
    test:assertFalse(check can(api, `SELECT has_function_privilege('identity_erase_employee(text, text, text)', 'EXECUTE')`));
    test:assertFalse(check can(api, `SELECT has_function_privilege('messaging_run_partition_maintenance()', 'EXECUTE')`));
    test:assertFalse(check can(api, `SELECT has_function_privilege('db_grant_api_login(text)', 'EXECUTE')`));
    test:assertTrue(check can(api, `SELECT has_function_privilege('recognition_rerank(text, int)', 'EXECUTE')`));
    test:assertTrue(check can(api, `SELECT has_function_privilege('config_int_setting(text, int)', 'EXECUTE')`));
    check api.close();

    // The owner keeps everything (migrate task and amplify-jobs).
    postgresql:Client jobs = check jobsClient();
    test:assertTrue(check can(jobs, `SELECT has_column_privilege('scoring_points_ledger', 'paid_at', 'UPDATE')`));
    test:assertTrue(check can(jobs, `SELECT has_table_privilege('scoring_coin_issue', 'INSERT')`));
    check jobs.close();
    _ = check admin->execute(`DELETE FROM identity_referral_answer WHERE employee_id = 'v040-api'`);
    check admin.close();
}
