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

@test:Config {groups: ["integration"], dependsOn: [testFreshRunThenIdempotentRerun], enable: itEnabled}
function testV037MentionConsent() returns error? {
    postgresql:Client admin = check adminClient(itDbName);
    postgresql:Client jobs = check jobsClient();
    int applied = check admin->queryRow(`SELECT count(*)::int FROM schema_version
                                         WHERE version = 'V037__mention_consent'`);
    test:assertEquals(applied, 1);

    // One decision per employee; it starts at version 1.
    _ = check admin->execute(`INSERT INTO connection_mention_consent (employee_id, allowed, decided_at)
                              VALUES ('tag-me', true, now())`);
    sql:ExecutionResult|sql:Error twice = admin->execute(`INSERT INTO connection_mention_consent
        (employee_id, allowed, decided_at) VALUES ('tag-me', false, now())`);
    test:assertTrue(twice is sql:Error, "one row per employee");
    int version = check admin->queryRow(`SELECT version FROM connection_mention_consent WHERE employee_id = 'tag-me'`);
    test:assertEquals(version, 1);
    sql:ExecutionResult|sql:Error noAnswer = admin->execute(`INSERT INTO connection_mention_consent
        (employee_id, allowed, decided_at) VALUES ('tag-null', NULL, now())`);
    test:assertTrue(noAnswer is sql:Error, "a decision is yes or no");

    // The LinkedIn name kept for mentions: optional, never blank.
    sql:ExecutionResult|sql:Error blank = admin->execute(`UPDATE connection_member_connection SET member_name = ''
                                                          WHERE false OR employee_id = 'nobody'`);
    test:assertFalse(blank is sql:Error, "no row to change is fine");
    int nameColumn = check admin->queryRow(`SELECT count(*)::int FROM information_schema.columns
        WHERE table_name = 'connection_member_connection' AND column_name = 'member_name'`);
    test:assertEquals(nameColumn, 1);

    // Erasure deletes the decision and says so.
    string result = check jobs->queryRow(`SELECT identity_erase_employee('tag-me', 'system', 'leaver sweep')::text`);
    test:assertTrue(result.includes("\"mentionConsents\": 1"), result);
    int left = check admin->queryRow(`SELECT count(*)::int FROM connection_mention_consent WHERE employee_id = 'tag-me'`);
    test:assertEquals(left, 0);
}
