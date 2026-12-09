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

isolated function insertPhotosPost(postgresql:Client db, string id, string employeeId, string kind, string? campaignId,
        string? target, string? images) returns sql:ExecutionResult|sql:Error {
    return db->execute(`
        INSERT INTO sharing_share_request (id, campaign_id, employee_id, provider, provider_api, target_resource_urn,
            kind, commentary, images)
        VALUES (CAST(${id} AS uuid), CAST(${campaignId} AS uuid), ${employeeId}, 'linkedin', 'SHARE_ON_LINKEDIN',
            ${target}, ${kind}, 'With photos #ChoreoLabs', CAST(${images} AS jsonb))`);
}

@test:Config {groups: ["integration"], dependsOn: [testFreshRunThenIdempotentRerun], enable: itEnabled}
function testV036OwnPostPhotos() returns error? {
    postgresql:Client admin = check adminClient(itDbName);
    postgresql:Client jobs = check jobsClient();
    int applied = check admin->queryRow(`SELECT count(*)::int FROM schema_version
                                         WHERE version = 'V036__own_post_photos'`);
    test:assertEquals(applied, 1);

    // An own post keeps only LinkedIn's image ids, in order, with optional alt text.
    _ = check insertPhotosPost(admin, "0192f0e0-0000-7000-8000-000000000361", "photos-writer", "OWN_POST", (), (),
            "[{\"imageUrn\": \"urn:li:image:A1\", \"altText\": \"Stage\"}, {\"imageUrn\": \"urn:li:image:A2\"}]");
    _ = check insertPhotosPost(admin, "0192f0e0-0000-7000-8000-000000000362", "photos-writer", "OWN_POST", (), (),
            "[{\"imageUrn\": \"urn:li:image:B1\"}]");

    test:assertTrue(insertPhotosPost(admin, "0192f0e0-0000-7000-8000-000000000363", "photos-writer", "OWN_POST", (), (),
            "[{\"imageUrn\": \"https://example.com/a.png\"}]") is error, "only image URNs");
    test:assertTrue(insertPhotosPost(admin, "0192f0e0-0000-7000-8000-000000000364", "photos-writer", "OWN_POST", (), (),
            "[]") is error, "no empty list: NULL means no photos");
    test:assertTrue(insertPhotosPost(admin, "0192f0e0-0000-7000-8000-000000000365", "photos-writer", "OWN_POST", (), (),
            "[{\"imageUrn\": \"urn:li:image:C1\"}, {\"imageUrn\": \"urn:li:image:C1\"}]") is error,
            "each photo once");
    test:assertTrue(insertPhotosPost(admin, "0192f0e0-0000-7000-8000-000000000366", "photos-writer", "OWN_POST", (), (),
            "[{\"imageUrn\": \"urn:li:image:D1\", \"bytes\": \"...\"}]") is error, "nothing but the id and alt text");
    test:assertTrue(insertPhotosPost(admin, "0192f0e0-0000-7000-8000-000000000367", "photos-writer", "REPOST",
            "0192f0e0-0000-7000-8000-0000000003c1", "urn:li:share:1", "[{\"imageUrn\": \"urn:li:image:E1\"}]") is error,
            "only an own post has photos");

    // Erasure clears every alt text with the commentary and keeps the ids.
    string result = check jobs->queryRow(`SELECT identity_erase_employee('photos-writer', 'system', 'leaver sweep')::text`);
    test:assertTrue(result.includes("\"commentary\": 2"), result);
    int altLeft = check admin->queryRow(`SELECT count(*)::int FROM sharing_share_request
                                         WHERE employee_id = 'photos-writer'
                                           AND jsonb_path_exists(images, '$[*] ? (exists(@.altText))')`);
    test:assertEquals(altLeft, 0);
    int ids = check admin->queryRow(`SELECT coalesce(sum(jsonb_array_length(images)), 0)::int FROM sharing_share_request
                                      WHERE employee_id = 'photos-writer'`);
    test:assertEquals(ids, 3);

    check jobs.close();
    check admin.close();
}
