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
function testV041PostEngagementCounts() returns error? {
    postgresql:Client admin = check adminClient(itDbName);
    int applied = check admin->queryRow(`SELECT count(*)::int FROM schema_version
                                         WHERE version = 'V041__post_engagement_counts'`);
    test:assertEquals(applied, 1);

    string engagementId = "0192f0e0-0000-7000-8000-000000004101";
    _ = check admin->execute(`INSERT INTO sharing_engagement (id, provider, provider_api, origin, target_resource_urn,
            actor_member_urn, employee_id, action, activity_urn, occurred_at)
        VALUES (CAST(${engagementId} AS uuid), 'linkedin', 'SHARE_ON_LINKEDIN', 'IN_APP', 'urn:li:share:41',
            'urn:li:person:v041', 'v041-emp', 'OWN_POST', 'urn:li:share:41', now())`);
    // A reading without the new columns (as the old Jobs writes it) keeps 0.
    _ = check admin->execute(`INSERT INTO sharing_engagement_metric (engagement_id, captured_on, provider_api, post_urn,
            impressions, members_reached, fetched_at)
        VALUES (CAST(${engagementId} AS uuid), DATE '2026-12-17', 'COMMUNITY_MANAGEMENT', 'urn:li:share:41', 10, 8, now())`);
    record {|int reactions; int comments; int reshares;|} old = check admin->queryRow(`
        SELECT reactions, comments, reshares FROM sharing_engagement_metric
        WHERE engagement_id = CAST(${engagementId} AS uuid) AND captured_on = DATE '2026-12-17'`);
    test:assertEquals(old, {reactions: 0, comments: 0, reshares: 0});

    _ = check admin->execute(`INSERT INTO sharing_engagement_metric (engagement_id, captured_on, provider_api, post_urn,
            impressions, members_reached, reactions, comments, reshares, fetched_at)
        VALUES (CAST(${engagementId} AS uuid), DATE '2026-12-18', 'COMMUNITY_MANAGEMENT', 'urn:li:share:41', 20, 15,
                12, 3, 2, now())`);
    sql:ExecutionResult|sql:Error negative = admin->execute(`INSERT INTO sharing_engagement_metric (engagement_id,
            captured_on, provider_api, post_urn, impressions, members_reached, reactions, fetched_at)
        VALUES (CAST(${engagementId} AS uuid), DATE '2026-12-19', 'COMMUNITY_MANAGEMENT', 'urn:li:share:41', 1, 1, -1,
                now())`);
    test:assertTrue(negative is sql:Error, "counts are never negative");
}
