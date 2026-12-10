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

// An own post's photo (ADR-051 amendment 2026-12-09): uploaded to LinkedIn at submit, only its image id kept.

import amplify_common.linkedin;
import amplify_common.types;

import ballerina/http;
import ballerina/test;

isolated class FakePhotoUploader {
    *linkedin:PhotoUploadPort;
    private string mode = "OK";
    private string lastBearer = "";
    private string lastOwner = "";
    private int uploads = 0;

    isolated function setMode(string mode) {
        lock {
            self.mode = mode;
        }
    }

    isolated function last() returns [string, string, int] {
        lock {
            return [self.lastBearer, self.lastOwner, self.uploads];
        }
    }

    public isolated function uploadPhoto(string accessToken, types:MemberUrn ownerUrn, byte[] bytes,
            string? correlationId = ()) returns string|linkedin:ProviderError {
        lock {
            self.lastBearer = accessToken;
            self.lastOwner = ownerUrn;
            if self.mode == "401" {
                return error linkedin:ProviderError("no", code = linkedin:UNAUTHORIZED, httpStatus = 401,
                    serviceErrorCode = (), retryable = false);
            }
            if self.mode == "503" {
                return error linkedin:ProviderError("no", code = linkedin:UNAVAILABLE, httpStatus = 503,
                    serviceErrorCode = (), retryable = true);
            }
            self.uploads += 1;
            return string `urn:li:image:C4E10AQF_${self.uploads}`;
        }
    }
}

final FakePhotoUploader fakePhotos = new;

@test:Mock {functionName: "photoUploader"}
isolated function mockPhotoUploader() returns linkedin:PhotoUploadPort? => fakePhotos;

# A minimal PNG: signature and an IHDR with the size.
function pngBytes(int width, int height) returns byte[] {
    byte[] b = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52];
    foreach int v in [width, height] {
        b.push(<byte>((v >> 24) & 0xFF), <byte>((v >> 16) & 0xFF), <byte>((v >> 8) & 0xFF), <byte>(v & 0xFF));
    }
    b.push(8, 6, 0, 0, 0);
    return b;
}

function sendPhoto(byte[] bytes, string contentType, string token) returns http:Response|error {
    http:Request req = new;
    req.setBinaryPayload(bytes, contentType);
    req.setHeader("x-jwt-assertion", token);
    return api->post("/own-posts/photos", req);
}

@test:Config {groups: ["writes"]}
function testUploadOwnPostPhoto() returns error? {
    string token = check employee("photo-poster");
    http:Response notConnected = check sendPhoto(pngBytes(1200, 627), "image/png", token);
    test:assertEquals(notConnected.statusCode, 409);
    test:assertEquals(check codeIn(notConnected), "LINKEDIN_NOT_CONNECTED");

    check connectWithToken("photo-poster", "li-token-photo");
    fakePhotos.setMode("OK");
    http:Response uploaded = check sendPhoto(pngBytes(1200, 627), "image/png", token);
    test:assertEquals(uploaded.statusCode, 201);
    check assertShape(uploaded, "OwnPostPhotoUploaded");
    json body = check uploaded.getJsonPayload();
    string urn = check body.linkedinImageUrn;
    test:assertTrue(linkedin:isImageUrn(urn));
    [string, string, int] [bearer, owner, _] = fakePhotos.last();
    test:assertEquals(bearer, "li-token-photo", "uploaded with the caller's own token");
    test:assertEquals(owner, "urn:li:person:photo-poster", "the caller owns the image");

    // The type comes from the bytes, not the header.
    http:Response gif = check sendPhoto("GIF89a-------------------".toBytes(), "image/png", token);
    test:assertEquals(gif.statusCode, 422);
    test:assertEquals(check codeIn(gif), "INVALID_PHOTO");
    http:Response mislabelled = check sendPhoto(pngBytes(10, 10), "image/jpeg", token);
    test:assertEquals(check codeIn(mislabelled), "INVALID_PHOTO");
    // The whole type/subtype is compared; parameters are allowed.
    http:Response lookalike = check sendPhoto(pngBytes(10, 10), "image/png-evil", token);
    test:assertEquals(check codeIn(lookalike), "INVALID_PHOTO");
    http:Response withParam = check sendPhoto(pngBytes(10, 10), "image/png; charset=binary", token);
    test:assertEquals(withParam.statusCode, 201);

    // LinkedIn says the token is gone: reconnect. LinkedIn down: retry later.
    fakePhotos.setMode("401");
    http:Response expired = check sendPhoto(pngBytes(10, 10), "image/png", token);
    test:assertEquals(check codeIn(expired), "LINKEDIN_NOT_CONNECTED");
    fakePhotos.setMode("503");
    http:Response down = check sendPhoto(pngBytes(10, 10), "image/png", token);
    test:assertEquals(down.statusCode, 503);
    fakePhotos.setMode("OK");
}

@test:Config {groups: ["writes"]}
function testAPhotoLargerThanTheLimitIsRefusedUnread() returns error? {
    string token = check employee("photo-big");
    byte[] big = pngBytes(10, 10);
    big.setLength(linkedin:PHOTO_MAX_BYTES + 1);
    http:Response res = check sendPhoto(big, "image/png", token);
    test:assertEquals(res.statusCode, 413);
}

function chunkedClient() returns http:Client|error => new (string `http://localhost:${port}`,
        {httpVersion: http:HTTP_1_1, http1Settings: {chunking: http:CHUNKING_ALWAYS}, cache: {enabled: false}});

@test:Config {groups: ["writes"]}
function testAChunkedPhotoPastTheLimitIs413() returns error? {
    string token = check employee("photo-chunked");
    byte[] big = pngBytes(10, 10);
    big.setLength(linkedin:PHOTO_MAX_BYTES + 1);
    http:Request req = new;
    req.setByteStream([big].toStream(), "image/png");
    req.setHeader("x-jwt-assertion", token);
    http:Response res = check (check chunkedClient())->post("/own-posts/photos", req);
    test:assertEquals(res.statusCode, 413, "a chunked photo past 5 MB is 413 like a declared one, not 422");
}

@test:Config {groups: ["writes"]}
function testASmallChunkedBodyStillReachesTheResource() returns error? {
    string token = check employee("chunked-writer");
    http:Request req = new;
    req.setByteStream(["{\"text\": ".toBytes(), "\"\"}".toBytes()].toStream(), "application/json");
    req.setHeader("x-jwt-assertion", token);
    http:Response res = check (check chunkedClient())->post("/own-posts", req);
    test:assertNotEquals(res.statusCode, 413, "under the limit: read within the bound and passed on");
    test:assertNotEquals(res.statusCode, 500);
    test:assertTrue(res.statusCode >= 400 && res.statusCode < 500, "the resource read the body and validated it");
}

@test:Config {groups: ["writes"]}
function testWriteOwnPostWithAPhoto() returns error? {
    string token = check employee("photo-writer");
    connect("photo-writer");
    string text = "Our team at the launch of the new low-code designer #ChoreoLabs";
    http:Response queued = check send("POST", "/own-posts",
            {text, photo: {linkedinImageUrn: "urn:li:image:C4E10AQF_9", altText: "The team on stage"}}, token);
    test:assertEquals(queued.statusCode, 202);
    check assertShape(queued, "OwnPost");
    test:assertEquals(check (check queued.getJsonPayload()).hasPhoto, true);

    http:Response notAnImage = check send("POST", "/own-posts",
            {text: text + " again", photo: {linkedinImageUrn: "https://example.com/a.png"}}, token);
    test:assertEquals(notAnImage.statusCode, 422);
    test:assertEquals(check codeIn(notAnImage), "INVALID_PHOTO");
}

@test:Config {groups: ["writes"]}
function testWriteOwnPostWithSeveralPhotos() returns error? {
    string token = check employee("photos-writer");
    connect("photos-writer");
    string text = "Three moments from the launch of the new low-code designer #ChoreoLabs";
    json[] three = [{linkedinImageUrn: "urn:li:image:M1", altText: "The stage"}, {linkedinImageUrn: "urn:li:image:M2"},
        {linkedinImageUrn: "urn:li:image:M3"}];
    http:Response queued = check send("POST", "/own-posts", {text, photos: three}, token);
    test:assertEquals(queued.statusCode, 202);
    check assertShape(queued, "OwnPost");
    test:assertEquals(check (check queued.getJsonPayload()).photoCount, 3);

    json[] six = from int i in 1 ... 6 select {linkedinImageUrn: string `urn:li:image:S${i}`};
    http:Response tooMany = check send("POST", "/own-posts", {text: text + " six", photos: six}, token);
    test:assertEquals(tooMany.statusCode, 422, "own_post.max_photos is 5 by default");
    test:assertEquals(check codeIn(tooMany), "INVALID_PHOTO");

    http:Response both = check send("POST", "/own-posts", {text: text + " both", photos: three,
        photo: {linkedinImageUrn: "urn:li:image:M4"}}, token);
    test:assertEquals(both.statusCode, 422, "photo or photos, not both");
    test:assertEquals(check codeIn(both), "INVALID_PHOTO");
}

@test:Config {groups: ["writes"]}
function testPhotosOffRefusesTheUploadBeforeLinkedIn() returns error? {
    string token = check employee("photo-off");
    check connectWithToken("photo-off", "li-token-off");
    fakePhotos.setMode("OK");
    int before = fakePhotos.last()[2];
    setSettingRows([{key: "own_post.max_photos", value: 0, updatedBy: "po", updatedAt: [1760000000, 0], version: 2}]);
    http:Response off = check sendPhoto(pngBytes(10, 10), "image/png", token);
    setSettingRows([]);
    test:assertEquals(off.statusCode, 422);
    test:assertEquals(check codeIn(off), "INVALID_PHOTO");
    test:assertEquals(check (check off.getJsonPayload()).detail, "Photos can't be added to posts right now");
    test:assertEquals(fakePhotos.last()[2], before, "nothing went to LinkedIn");
}

@test:Config {groups: ["writes"]}
function testPhotoUploadsAreCappedPerHour() returns error? {
    string token = check employee("photo-cap");
    check connectWithToken("photo-cap", "li-token-cap");
    fakePhotos.setMode("OK");
    forgetPhotoUploads();
    // One photo a post: three posts' worth is 3 uploads an hour.
    setSettingRows([{key: "own_post.max_photos", value: 1, updatedBy: "po", updatedAt: [1760000000, 0], version: 2}]);
    foreach int i in 1 ... 3 {
        http:Response ok = check sendPhoto(pngBytes(10, 10), "image/png", token);
        test:assertEquals(ok.statusCode, 201, string `upload ${i}`);
    }
    int before = fakePhotos.last()[2];
    http:Response capped = check sendPhoto(pngBytes(10, 10), "image/png", token);
    setSettingRows([]);
    forgetPhotoUploads();
    test:assertEquals(capped.statusCode, 429);
    test:assertEquals(check codeIn(capped), "PHOTO_UPLOAD_LIMIT_REACHED");
    test:assertEquals(check (check capped.getJsonPayload()).detail, "You can upload up to 3 photos an hour. Try again later.");
    test:assertEquals(fakePhotos.last()[2], before, "the capped upload never reached LinkedIn");
}

@test:Config
function testThePhotoUploadWindowRolls() {
    forgetPhotoUploads();
    test:assertTrue(photoUploadAllowed("roll", 2, 0));
    test:assertTrue(photoUploadAllowed("roll", 2, 10));
    test:assertFalse(photoUploadAllowed("roll", 2, 20), "two in the hour");
    test:assertTrue(photoUploadAllowed("other", 2, 20), "per employee");
    test:assertTrue(photoUploadAllowed("roll", 2, 3600), "the first one left the window");
    test:assertFalse(photoUploadAllowed("roll", 2, 3605));
    forgetPhotoUploads();
}

@test:Config
function testAStoredMaxPhotosOutsideTheRangeIsClamped() {
    test:assertEquals(settingsOf([{key: "own_post.max_photos", value: 25, updatedBy: "db", updatedAt: [0, 0], version: 1}])
        .ownPostMaxPhotos, 20, "above LinkedIn's 20: 20, the same rule everywhere");
    test:assertEquals(settingsOf([{key: "own_post.max_photos", value: -3, updatedBy: "db", updatedAt: [0, 0], version: 1}])
        .ownPostMaxPhotos, 0, "below 0: photos off");
    test:assertEquals(settingsOf([{key: "own_post.max_photos", value: "many", updatedBy: "db", updatedAt: [0, 0], version: 1}])
        .ownPostMaxPhotos, 5, "not a number: the default");
}
