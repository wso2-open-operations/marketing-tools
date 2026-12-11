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

import ballerina/http;
import ballerina/test;

// The gate with the switch on, in front of a catch-all: an enabled deployment reaches the job itself.
listener http:Listener jobGateOnListener = new (19598);

service http:InterceptableService /gateon on jobGateOnListener {
    public function createInterceptors() returns Phase3JobGate => new (true);

    resource function 'default [string... path]() returns string => "ran";
}

final http:Client jobGateOnClient = check new ("http://localhost:19598/gateon");

final readonly & string[] PHASE3_JOBS = ["/engagement/sync", "/engagement/recheck", "/reach/refresh", "/coins/verify", "/coins/convert"];

@test:Config
function testPhase3JobsAreSkippedWhileTheSwitchIsOff() returns error? {
    foreach string path in PHASE3_JOBS {
        http:Response res = check testClient->post(path, (), KEYED);
        test:assertEquals(res.statusCode, 200, path);
        test:assertEquals(check res.getJsonPayload(), {status: "SKIPPED", reason: "PHASE3_DISABLED"}, path);
    }
}

@test:Config
function testPhase3JobsStillNeedTheKey() returns error? {
    http:Response res = check testClient->post("/coins/convert", ());
    test:assertEquals(res.statusCode, 401);
}

@test:Config
function testPhase1JobsAreNotGated() returns error? {
    // No database in unit tests: a phase 1 job reaches its handler and answers 503, not SKIPPED.
    http:Response res = check testClient->post("/runs", (), KEYED);
    test:assertEquals(res.statusCode, http:STATUS_SERVICE_UNAVAILABLE);
}

@test:Config
function testPhase3JobsRunWhenTheSwitchIsOn() returns error? {
    foreach string path in PHASE3_JOBS {
        string body = check jobGateOnClient->post(path, ());
        test:assertEquals(body, "ran", path);
    }
}

@test:Config
function testPhase3JobMatching() {
    test:assertTrue(isPhase3Job("POST", ["coins", "convert"]));
    test:assertFalse(isPhase3Job("GET", ["coins", "convert"]));
    test:assertFalse(isPhase3Job("POST", ["maintenance", "partitions"]));
    test:assertFalse(isPhase3Job("POST", ["runs"]));
}
