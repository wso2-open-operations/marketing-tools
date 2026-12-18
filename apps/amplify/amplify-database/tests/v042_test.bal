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
function testV042OwnPostCategory() returns error? {
    postgresql:Client admin = check adminClient(itDbName);
    int applied = check admin->queryRow(`SELECT count(*)::int FROM schema_version
                                         WHERE version = 'V042__own_post_category'`);
    test:assertEquals(applied, 1);

    // An own post carries the category its writer picked; one written before V042 (or by an older portal) has none.
    _ = check admin->execute(`
        INSERT INTO sharing_share_request (id, employee_id, provider, provider_api, kind, commentary, category_code)
        VALUES (CAST('0192f0e0-0000-7000-8000-000000000421' AS uuid), 'cat-writer', 'linkedin', 'SHARE_ON_LINKEDIN',
                'OWN_POST', 'We were at the summit', 'EVENT')`);
    _ = check admin->execute(`
        INSERT INTO sharing_share_request (id, employee_id, provider, provider_api, kind, commentary)
        VALUES (CAST('0192f0e0-0000-7000-8000-000000000422' AS uuid), 'cat-writer', 'linkedin', 'SHARE_ON_LINKEDIN',
                'OWN_POST', 'An older post without a category')`);
    string? stored = check admin->queryRow(`SELECT category_code FROM sharing_share_request
                                             WHERE id = CAST('0192f0e0-0000-7000-8000-000000000421' AS uuid)`);
    test:assertEquals(stored, "EVENT");

    // A category code has campaign_category's shape.
    sql:ExecutionResult|sql:Error badCode = admin->execute(`
        INSERT INTO sharing_share_request (id, employee_id, provider, provider_api, kind, commentary, category_code)
        VALUES (CAST('0192f0e0-0000-7000-8000-000000000423' AS uuid), 'cat-writer', 'linkedin', 'SHARE_ON_LINKEDIN',
                'OWN_POST', 'Lowercase code', 'event')`);
    test:assertTrue(badCode is sql:Error, "category codes are upper case, like campaign_category.code");

    // Only an own post carries one: a campaign share takes its campaign's category.
    string def = check admin->queryRow(`SELECT pg_get_constraintdef(oid) FROM pg_constraint
                                        WHERE conname = 'share_request_category_own_post_ck'`);
    test:assertTrue(def.includes("OWN_POST"), def);
}
