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
function testV038ReferralAnswer() returns error? {
    postgresql:Client admin = check adminClient(itDbName);
    postgresql:Client jobs = check jobsClient();
    int applied = check admin->queryRow(`SELECT count(*)::int FROM schema_version
                                         WHERE version = 'V038__referral_answer'`);
    test:assertEquals(applied, 1);

    // One answer per employee; a colleague answer names someone else.
    _ = check admin->execute(`INSERT INTO identity_referral_answer (employee_id, channel, referrer_id, answered_at)
                              VALUES ('ref-new', 'COLLEAGUE', 'ref-jordan', now())`);
    sql:ExecutionResult|sql:Error twice = admin->execute(`INSERT INTO identity_referral_answer
        (employee_id, channel, answered_at) VALUES ('ref-new', 'SKIPPED', now())`);
    test:assertTrue(twice is sql:Error, "one answer per employee");
    sql:ExecutionResult|sql:Error self = admin->execute(`INSERT INTO identity_referral_answer
        (employee_id, channel, referrer_id, answered_at) VALUES ('ref-self', 'COLLEAGUE', 'ref-self', now())`);
    test:assertTrue(self is sql:Error, "never yourself");
    sql:ExecutionResult|sql:Error nobody = admin->execute(`INSERT INTO identity_referral_answer
        (employee_id, channel, answered_at) VALUES ('ref-nobody', 'COLLEAGUE', now())`);
    test:assertTrue(nobody is sql:Error, "a colleague answer names the colleague");
    sql:ExecutionResult|sql:Error stray = admin->execute(`INSERT INTO identity_referral_answer
        (employee_id, channel, referrer_id, answered_at) VALUES ('ref-stray', 'NOVERA', 'ref-jordan', now())`);
    test:assertTrue(stray is sql:Error, "only a colleague answer names someone");
    sql:ExecutionResult|sql:Error text = admin->execute(`INSERT INTO identity_referral_answer
        (employee_id, channel, other_text, answered_at) VALUES ('ref-text', 'NOVERA', 'town hall', now())`);
    test:assertTrue(text is sql:Error, "free text only with Other");
    _ = check admin->execute(`INSERT INTO identity_referral_answer (employee_id, channel, other_text, answered_at)
                              VALUES ('ref-other', 'OTHER', 'town hall', now())`);

    // Erasure deletes the person's own answer and says so; answers naming them stay.
    string result = check jobs->queryRow(`SELECT identity_erase_employee('ref-new', 'system', 'leaver sweep')::text`);
    test:assertTrue(result.includes("\"referralAnswers\": 1"), result);
    int left = check admin->queryRow(`SELECT count(*)::int FROM identity_referral_answer WHERE employee_id = 'ref-new'`);
    test:assertEquals(left, 0);
}
