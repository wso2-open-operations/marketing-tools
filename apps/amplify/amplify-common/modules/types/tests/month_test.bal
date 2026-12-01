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

import ballerina/test;
import ballerina/time;

@test:Config
function monthBoundariesAreUtcFirsts() returns error? {
    time:Utc nov = check time:utcFromString("2026-11-01T00:00:00Z");
    time:Utc dec = check time:utcFromString("2026-12-01T00:00:00Z");
    test:assertEquals(monthStartOf(check time:utcFromString("2026-11-30T23:59:59Z")), nov,
            "last second is still November");
    test:assertEquals(monthStartOf(dec), dec, "the 1st 00:00 starts its own month");
    test:assertEquals(nextMonthStartOf(check time:utcFromString("2026-11-20T08:00:00Z")), dec);
    test:assertEquals(nextMonthStartOf(check time:utcFromString("2026-12-31T23:30:00Z")),
            check time:utcFromString("2027-01-01T00:00:00Z"), "December rolls over the year");
}
