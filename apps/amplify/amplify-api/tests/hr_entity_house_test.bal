// Copyright (c) 2026 WSO2 LLC. (https://www.wso2.com).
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

@test:Config {groups: ["reads"]}
function testTheQueryAlwaysAsksForTheHouseFields() {
    string query = employeesQuery();
    test:assertTrue(query.includes("houseId house"), "house is always pulled in");
    test:assertTrue(query.includes("workEmail firstName lastName businessUnit department subTeam"), "and the rest is unchanged");
}

@test:Config {groups: ["reads"]}
function testTheQueryCanLeaveHouseOut() {
    string query = employeesQuery(false);
    test:assertFalse(query.includes("house"), "an HR Entity older than 1.1.1 is asked without house");
    test:assertTrue(query.includes("workEmail firstName lastName businessUnit department subTeam"));
}

// An HR Entity older than 1.1.1 refuses a query that asks for house (GraphQL errors or a 400). The read asks the
// first page again without house, so teams, BUs and the employee count stay available.
@test:Config {groups: ["reads"]}
function testAnHrEntityWithoutHouseStillGivesTheDirectory() returns error? {
    foreach string mode in ["nohouse", "nohouse400"] {
        setDirectory(mode);
        _ = takeDirectoryFetches();
        DirectoryIndex index = check fetchDirectory(());
        test:assertEquals(takeDirectoryFetches(), 3,
                mode + ": asked with house and location, then without location, then with location but without house");
        test:assertEquals(index.total, 4, mode + ": every employee is read");
        test:assertTrue(index.teamOf["rv-a@wso2.com"] is string, mode + ": teams still come");
        test:assertEquals(index.houseMembers.length(), 0, mode + ": just no house");
        test:assertEquals(index.locationOf["rv-a@wso2.com"], "Colombo",
                mode + ": a refusal over house keeps the location (staging showed everyone under Other)");
    }
    setDirectory("ok");
}

@test:Config {groups: ["reads"]}
function testADirectoryRefusedWithoutHouseIsStillAnError() {
    setDirectory("gqlerror");
    (DirectoryIndex & readonly)|error result = fetchDirectory(());
    test:assertTrue(result is error, "the fallback is tried once; a service that refuses it too is an outage");
    setDirectory("ok");
}

@test:Config {groups: ["reads"]}
function testAnEntityEmployeeWithAHouseFeedsTheIndex() returns error? {
    json rows = [
        {workEmail: "Ada@WSO2.com", firstName: "Ada", lastName: "L", businessUnit: "Eng", department: "Core", subTeam: (), houseId: 3, house: "Titans"},
        {workEmail: "grace@wso2.com", firstName: "Grace", lastName: "H", businessUnit: "Eng", department: "Core", subTeam: (), houseId: 3, house: "Titans"},
        {workEmail: "ken@wso2.com", firstName: "Ken", lastName: "T", businessUnit: "Eng", department: "Core", subTeam: (), houseId: (), house: ()}
    ];
    DirectoryRecord[] records = check rows.cloneWithType();
    test:assertEquals(records[0].houseId, 3);
    DirectoryIndex index = indexDirectory(records);
    test:assertEquals(index.houseOf["ada@wso2.com"], "Titans");
    test:assertEquals(index.houseOf["ken@wso2.com"], (), "no house is left out, not an error");
    test:assertEquals(index.houseMembers["Titans"], ["ada@wso2.com", "grace@wso2.com"]);
}

@test:Config {groups: ["reads"]}
function testTheQueryAsksForTheConfiguredLocationField() {
    test:assertTrue(employeesQuery(true, true).includes("houseId house location company"));
    test:assertFalse(employeesQuery(true, false).includes("location"));
    test:assertEquals(locationField(), "location", "the HR Entity's work location");
    test:assertEquals(locationFields(), ["location", "company"], "company is the fallback");
}

@test:Config {groups: ["reads"]}
function testTheDirectoryCarriesLocationsAndSurvivesAServiceWithoutTheField() returns error? {
    setDirectory("ok");
    DirectoryIndex index = check fetchDirectory(());
    test:assertEquals(index.locationOf["rv-a@wso2.com"], "Colombo");
    test:assertEquals(index.locationOf["rv-noteam@wso2.com"], "WSO2 Inc", "a blank location falls back to company");

    setDirectory("nolocation");
    _ = takeDirectoryFetches();
    DirectoryIndex without = check fetchDirectory(());
    test:assertEquals(takeDirectoryFetches(), 2, "asked with location, then once without");
    test:assertEquals(without.total, 4, "every employee is still read");
    setDirectory("ok");
}

@test:Config {groups: ["reads"]}
function testAServiceWithNeitherFieldGivesTheDirectoryWithoutBoth() returns error? {
    setDirectory("nohouse_nolocation");
    _ = takeDirectoryFetches();
    DirectoryIndex index = check fetchDirectory(());
    test:assertEquals(takeDirectoryFetches(), 4, "both, without location, without house, then without either");
    test:assertEquals(index.total, 4, "every employee is still read");
    test:assertEquals(index.locationOf.length(), 0, "no location");
    test:assertEquals(index.houseMembers.length(), 0, "no house");
    setDirectory("ok");
}

@test:Config {groups: ["reads"]}
function testALocationIsReadUnderAnyFieldNameAndOnlyAsText() returns error? {
    json rows = [
        {workEmail: "a@wso2.com", officeLocation: " Colombo ", location: "ignored"},
        {workEmail: "b@wso2.com", officeLocation: "   ", company: " WSO2 Lanka "},
        {workEmail: "c@wso2.com", officeLocation: {name: "Remote"}},
        {workEmail: "d@wso2.com", location: {city: "Kandy"}, company: "WSO2 Inc"},
        {workEmail: "e@wso2.com", location: "Colombo", company: "WSO2 Lanka"}
    ];
    DirectoryRecord[] records = check rows.cloneWithType();
    test:assertEquals(locationIn(records[0], ["officeLocation"]), "Colombo", "a configured name other than location");
    test:assertEquals(locationIn(records[1], ["officeLocation"]), "", "blank is no location");
    test:assertEquals(locationIn(records[1], ["officeLocation", "company"]), "WSO2 Lanka", "blank falls back");
    test:assertEquals(locationIn(records[2], ["officeLocation"]), "", "not text is no location");
    test:assertEquals(locationIn(records[3]), "WSO2 Inc", "a location that isn't text falls back to company");
    test:assertEquals(locationIn(records[4]), "Colombo", "location wins over company");
    test:assertEquals(locationIn(records[0], []), "", "no field configured");
}
