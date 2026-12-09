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

isolated function insertShareRequest(postgresql:Client db, string id, string employeeId, string kind, string? campaignId,
        string? target, string? commentary) returns sql:ExecutionResult|sql:Error {
    return db->execute(`
        INSERT INTO sharing_share_request (id, campaign_id, employee_id, provider, provider_api, target_resource_urn,
            kind, commentary)
        VALUES (CAST(${id} AS uuid), CAST(${campaignId} AS uuid), ${employeeId}, 'linkedin', 'SHARE_ON_LINKEDIN',
            ${target}, ${kind}, ${commentary})`);
}

@test:Config {groups: ["integration"], dependsOn: [testFreshRunThenIdempotentRerun], enable: itEnabled}
function testV033OwnPostsInAmplify() returns error? {
    postgresql:Client admin = check adminClient(itDbName);
    postgresql:Client jobs = check jobsClient();
    int applied = check admin->queryRow(`SELECT count(*)::int FROM schema_version
                                         WHERE version = 'V033__own_posts_in_amplify'`);
    test:assertEquals(applied, 1);

    // An own post has no campaign and no target, and one employee can write several.
    _ = check insertShareRequest(admin, "0192f0e0-0000-7000-8000-000000000331", "own-writer", "OWN_POST", (), (),
            "We shipped it #ChoreoLabs");
    _ = check insertShareRequest(admin, "0192f0e0-0000-7000-8000-000000000332", "own-writer", "OWN_POST", (), (),
            "And another one");
    string status = check admin->queryRow(`
        SELECT status FROM sharing_share_request_v WHERE id = '0192f0e0-0000-7000-8000-000000000331'`);
    test:assertEquals(status, "QUEUED");

    // A campaign share still needs both; an own post may have neither.
    test:assertTrue(insertShareRequest(admin, "0192f0e0-0000-7000-8000-000000000333", "own-writer", "REPOST", (), (),
            ()) is error, "a repost without a campaign is refused");
    test:assertTrue(insertShareRequest(admin, "0192f0e0-0000-7000-8000-000000000334", "own-writer", "OWN_POST",
            "0192f0e0-0000-7000-8000-0000000003c1", (), "x") is error, "an own post with a campaign is refused");
    test:assertTrue(insertShareRequest(admin, "0192f0e0-0000-7000-8000-000000000335", "own-writer", "OWN_POST", (),
            "urn:li:share:1", "x") is error, "an own post with a target is refused");

    // Its engagement is OWN_POST on the post itself.
    _ = check admin->execute(`
        INSERT INTO sharing_engagement (provider, provider_api, origin, target_resource_urn, actor_member_urn,
            employee_id, action, activity_urn, occurred_at)
        VALUES ('linkedin', 'SHARE_ON_LINKEDIN', 'IN_APP', 'urn:li:share:7330000000000000001', 'urn:li:person:own',
            'own-writer', 'OWN_POST', 'urn:li:share:7330000000000000001', now())`);

    // Erasure still clears the unpublished text.
    string result = check jobs->queryRow(`SELECT identity_erase_employee('own-writer', 'system', 'leaver sweep')::text`);
    test:assertTrue(result.includes("\"commentary\": 2"), result);

    check jobs.close();
    check admin.close();
}
