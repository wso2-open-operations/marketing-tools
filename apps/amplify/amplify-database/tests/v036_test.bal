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

import ballerina/file;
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

    // The alt text check: 1 to 300 characters of text, and a null alt text is refused, not let through.
    string alt300 = "a".padStart(300, "a");
    string alt301 = "a".padStart(301, "a");
    _ = check insertPhotosPost(admin, "0192f0e0-0000-7000-8000-000000000368", "photos-edge", "OWN_POST", (), (),
            string `[{"imageUrn": "urn:li:image:G1", "altText": "${alt300}"}]`);
    test:assertTrue(insertPhotosPost(admin, "0192f0e0-0000-7000-8000-000000000369", "photos-edge", "OWN_POST", (), (),
            string `[{"imageUrn": "urn:li:image:G2", "altText": "${alt301}"}]`) is error, "at most 300 characters");
    test:assertTrue(insertPhotosPost(admin, "0192f0e0-0000-7000-8000-00000000036a", "photos-edge", "OWN_POST", (), (),
            "[{\"imageUrn\": \"urn:li:image:G3\", \"altText\": null}]") is error, "a null alt text is refused");
    // 20 photos is LinkedIn's most; 21 is refused.
    _ = check insertPhotosPost(admin, "0192f0e0-0000-7000-8000-00000000036b", "photos-edge", "OWN_POST", (), (),
            imageList(20));
    test:assertTrue(insertPhotosPost(admin, "0192f0e0-0000-7000-8000-00000000036c", "photos-edge", "OWN_POST", (), (),
            imageList(21)) is error, "at most 20 photos");
    // Expand/contract: V035's columns are still there for code that hasn't moved yet.
    int oldColumns = check admin->queryRow(`SELECT count(*)::int FROM information_schema.columns
                                            WHERE table_name = 'sharing_share_request'
                                              AND column_name IN ('image_urn', 'image_alt_text')`);
    test:assertEquals(oldColumns, 2, "V036 only adds; a later migration drops the old columns");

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

function imageList(int n) returns string {
    string[] items = from int i in 1 ... n select string `{"imageUrn": "urn:li:image:H${i}"}`;
    return "[" + string:'join(", ", ...items) + "]";
}

// V036 copies a photo queued under V035 (`image_urn`, `image_alt_text`) into `images`. The main IT database is
// migrated in one go, so this one stops at V035, queues two V035 posts, then applies V036.
@test:Config {groups: ["integration"], dependsOn: [testFreshRunThenIdempotentRerun], enable: itEnabled}
function testV036CopiesAPhotoQueuedUnderV035() returns error? {
    final string db = "amplify_it_v036";
    postgresql:Client server = check adminClient(itAdminDb);
    check ddl(server, string `DROP DATABASE IF EXISTS ${db} WITH (FORCE)`);
    check ddl(server, string `CREATE DATABASE ${db}`);
    check server.close();
    postgresql:Client dba = check adminClient(db);
    check ddl(dba, string `CREATE SCHEMA ${itLoginUser} AUTHORIZATION ${itLoginUser}`);
    check ddl(dba, string `GRANT CONNECT ON DATABASE ${db} TO ${itLoginUser}`);
    check ddl(dba, "CREATE EXTENSION IF NOT EXISTS citext WITH SCHEMA public");
    check ddl(dba, "CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA public");
    check ddl(dba, string `ALTER DATABASE ${db} SET search_path TO ${itLoginUser}, public`);
    check dba.close();

    string upToV035 = check file:createTempDir();
    string noSeeds = check file:createTempDir();
    foreach string name in check listMigrations("migrations") {
        if name < "V036" {
            check file:copy(check file:joinPath("migrations", name), check file:joinPath(upToV035, name));
        }
    }
    postgresql:Client login = check new (host = dbHost, username = itLoginUser, password = itLoginPassword,
        database = db, port = dbPort, options = {ssl: {mode: dbSslMode}},
        connectionPool = {maxOpenConnections: 1, minIdleConnections: 1});
    _ = check migrate(login, upToV035, noSeeds, itLoginUser);

    _ = check insertShareRequest(login, "0192f0e0-0000-7000-8000-000000000371", "v035-writer", "OWN_POST", (), (),
            "Queued before V036 #ChoreoLabs");
    _ = check insertShareRequest(login, "0192f0e0-0000-7000-8000-000000000372", "v035-writer", "OWN_POST", (), (),
            "Queued before V036, no alt #ChoreoLabs");
    _ = check login->execute(`UPDATE sharing_share_request SET image_urn = 'urn:li:image:Q1', image_alt_text = 'Booth'
                              WHERE id = '0192f0e0-0000-7000-8000-000000000371'`);
    _ = check login->execute(`UPDATE sharing_share_request SET image_urn = 'urn:li:image:Q2'
                              WHERE id = '0192f0e0-0000-7000-8000-000000000372'`);

    _ = check migrate(login, "migrations", noSeeds, itLoginUser);
    string withAlt = check login->queryRow(`SELECT images::text FROM sharing_share_request
                                            WHERE id = '0192f0e0-0000-7000-8000-000000000371'`);
    test:assertEquals(check withAlt.fromJsonString(), [{imageUrn: "urn:li:image:Q1", altText: "Booth"}]);
    string withoutAlt = check login->queryRow(`SELECT images::text FROM sharing_share_request
                                               WHERE id = '0192f0e0-0000-7000-8000-000000000372'`);
    test:assertEquals(check withoutAlt.fromJsonString(), [{imageUrn: "urn:li:image:Q2"}], "no alt text key when there was none");
    string? keptUrn = check login->queryRow(`SELECT image_urn FROM sharing_share_request
                                             WHERE id = '0192f0e0-0000-7000-8000-000000000371'`);
    test:assertEquals(keptUrn, "urn:li:image:Q1", "the old column keeps its value for V035 code during the deploy");
    check login.close();

    postgresql:Client cleanup = check adminClient(itAdminDb);
    check ddl(cleanup, string `DROP DATABASE IF EXISTS ${db} WITH (FORCE)`);
    check cleanup.close();
    check file:remove(upToV035, file:RECURSIVE);
    check file:remove(noSeeds, file:RECURSIVE);
}
