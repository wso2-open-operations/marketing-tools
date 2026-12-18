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

// What an own post is about (V042) against PostgreSQL (group `integration`, `AMPLIFY_IT=true`): the category the
// employee picked is stored with the own post and comes back in their list; a post without one has none.

import amplify_domain.sharing;

import ballerina/test;
import ballerina/time;
import ballerinax/postgresql;

@test:Config {groups: ["integration"], enable: itEnabled}
function testOwnPostKeepsItsCategory() returns error? {
    postgresql:Client db = check api();
    string emp = check newEmployee(db, "owncat");
    sharing:ConnectionSnapshot conn = {memberUrn: "urn:li:person:" + uniq(), usable: true};
    sharing:OwnPostRules rules = {weeklyLimit: 0, minLength: 0};
    sharing:ShareRequest withOne = check sharing:requestOwnPost(new sharing:PgShareRepository(db, {actorId: emp}), conn,
            {employeeId: emp, text: "We were at the summit in Colombo #ChoreoLabs", categoryCode: "EVENT"}, rules,
            time:utcNow());
    test:assertEquals(withOne.categoryCode, "EVENT");
    _ = check sharing:requestOwnPost(new sharing:PgShareRepository(db, {actorId: emp}), conn,
            {employeeId: emp, text: "Written before categories #ChoreoLabs"}, rules, time:utcNow());

    sharing:OwnPostView[] mine = check sharing:ownPostsOf(db, emp);
    test:assertEquals(mine.length(), 2);
    map<string?> byId = map from sharing:OwnPostView v in mine select [v.id, v.categoryCode];
    test:assertEquals(byId[withOne.id], "EVENT", "stored with the post");
    test:assertEquals(mine.filter(v => v.categoryCode is ()).length(), 1, "the other has none");

    // Read back as the aggregate (the worker's `shareById`): the category comes with it.
    sharing:ShareRequest? again = check new sharing:PgShareRepository(db, {actorId: emp}).findById(withOne.id);
    test:assertEquals(again?.categoryCode, "EVENT", "findById keeps the stored category");
}
