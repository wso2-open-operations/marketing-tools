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

import amplify_common.types;

import ballerina/test;

function referralCode(error e) returns string =>
    e is types:DomainError ? e.detail().code : "";

@test:Config {}
function testReferralAnswerRules() {
    [string, string?, string?]|types:DomainError ok = validateReferral("me", CHANNEL_COLLEAGUE, " jordan ", ());
    test:assertEquals(ok, [CHANNEL_COLLEAGUE, "jordan", ()], "colleague, trimmed");
    test:assertEquals(validateReferral("me", CHANNEL_SKIPPED, (), ()), [CHANNEL_SKIPPED, (), ()], "skip is an answer");
    test:assertEquals(validateReferral("me", CHANNEL_OTHER, (), "  town hall "), [CHANNEL_OTHER, (), "town hall"]);
    test:assertEquals(validateReferral("me", CHANNEL_OTHER, (), "   "), [CHANNEL_OTHER, (), ()], "blank text dropped");

    [string, string?, string?]|types:DomainError e1 = validateReferral("me", "PODCAST", (), ());
    test:assertTrue(e1 is error && referralCode(e1) == ERR_INVALID_REFERRAL, "unknown channel");
    [string, string?, string?]|types:DomainError e2 = validateReferral("me", CHANNEL_COLLEAGUE, " ", ());
    test:assertTrue(e2 is error && referralCode(e2) == ERR_INVALID_REFERRAL, "colleague needs a name");
    [string, string?, string?]|types:DomainError e3 = validateReferral("me", CHANNEL_NOVERA, "jordan", ());
    test:assertTrue(e3 is error && referralCode(e3) == ERR_INVALID_REFERRAL, "only a colleague answer names someone");
    [string, string?, string?]|types:DomainError e4 = validateReferral("me", CHANNEL_COLLEAGUE, "me", ());
    test:assertTrue(e4 is error && referralCode(e4) == ERR_REFERRER_UNKNOWN, "never yourself");
    [string, string?, string?]|types:DomainError e5 = validateReferral("me", CHANNEL_NOVERA, (), "chat");
    test:assertTrue(e5 is error && referralCode(e5) == ERR_INVALID_REFERRAL, "text only with Other");
    string long = "";
    foreach int i in 0 ... REFERRAL_OTHER_MAX_LENGTH {
        long += "x";
    }
    [string, string?, string?]|types:DomainError e6 = validateReferral("me", CHANNEL_OTHER, (), long);
    test:assertTrue(e6 is error && referralCode(e6) == ERR_INVALID_REFERRAL, "text too long");
}
