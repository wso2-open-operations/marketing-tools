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

isolated function insertPhotoPost(postgresql:Client db, string id, string employeeId, string kind, string? campaignId,
        string? target, string? imageUrn, string? altText) returns sql:ExecutionResult|sql:Error {
    return db->execute(`
        INSERT INTO sharing_share_request (id, campaign_id, employee_id, provider, provider_api, target_resource_urn,
            kind, commentary, image_urn, image_alt_text)
        VALUES (CAST(${id} AS uuid), CAST(${campaignId} AS uuid), ${employeeId}, 'linkedin', 'SHARE_ON_LINKEDIN',
            ${target}, ${kind}, 'With a photo #ChoreoLabs', ${imageUrn}, ${altText})`);
}

@test:Config {groups: ["integration"], dependsOn: [testFreshRunThenIdempotentRerun], enable: itEnabled}
function testV035OwnPostPhoto() returns error? {
    postgresql:Client admin = check adminClient(itDbName);
    postgresql:Client jobs = check jobsClient();
    int applied = check admin->queryRow(`SELECT count(*)::int FROM schema_version
                                         WHERE version = 'V035__own_post_photo'`);
    test:assertEquals(applied, 1);

    // An own post keeps only LinkedIn's image id and the alt text.
    _ = check insertPhotoPost(admin, "0192f0e0-0000-7000-8000-000000000351", "photo-writer", "OWN_POST", (), (),
            "urn:li:image:C4E10AQF_1", "Team photo");
    _ = check insertPhotoPost(admin, "0192f0e0-0000-7000-8000-000000000352", "photo-writer", "OWN_POST", (), (),
            "urn:li:image:C4E10AQF_2", ());

    test:assertTrue(insertPhotoPost(admin, "0192f0e0-0000-7000-8000-000000000353", "photo-writer", "OWN_POST", (), (),
            "https://example.com/a.png", ()) is error, "only an image URN");
    test:assertTrue(insertPhotoPost(admin, "0192f0e0-0000-7000-8000-000000000354", "photo-writer", "OWN_POST", (), (),
            (), "Alt without a photo") is error, "alt text needs a photo");
    test:assertTrue(insertPhotoPost(admin, "0192f0e0-0000-7000-8000-000000000355", "photo-writer", "REPOST",
            "0192f0e0-0000-7000-8000-0000000003c1", "urn:li:share:1", "urn:li:image:X", ()) is error,
            "only an own post has a photo");

    // Erasure clears the alt text with the commentary.
    string result = check jobs->queryRow(`SELECT identity_erase_employee('photo-writer', 'system', 'leaver sweep')::text`);
    test:assertTrue(result.includes("\"commentary\": 2"), result);
    int altLeft = check admin->queryRow(`SELECT count(*)::int FROM sharing_share_request
                                         WHERE employee_id = 'photo-writer' AND image_alt_text IS NOT NULL`);
    test:assertEquals(altLeft, 0);

    check jobs.close();
    check admin.close();
}
