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

// The photo checks and the two-step upload (initializeUpload, then the PUT) against a stub.

import ballerina/http;
import ballerina/test;

const int PHOTO_STUB_PORT = 18216;

isolated int uploadedBytes = 0;
isolated string uploadAuth = "";
isolated string initOwner = "";
isolated string nextUploadUrl = "";

listener http:Listener photoStubListener = new (PHOTO_STUB_PORT);

service / on photoStubListener {
    resource function post rest/images(@http:Query string action, @http:Header string Authorization,
            @http:Payload json body) returns json|http:Unauthorized|http:BadRequest {
        if Authorization != "Bearer " + GOOD_TOKEN {
            return http:UNAUTHORIZED;
        }
        if action != "initializeUpload" {
            return http:BAD_REQUEST;
        }
        json|error owner = body.initializeUploadRequest.owner;
        lock {
            initOwner = owner is string ? owner : "";
        }
        string url;
        lock {
            url = nextUploadUrl;
        }
        return {value: {uploadUrl: url, image: "urn:li:image:C4E10AQF_abc-1"}};
    }

    resource function put upload/[string id](http:Request req) returns http:Created|error {
        byte[] bytes = check req.getBinaryPayload();
        string|http:HeaderNotFoundError auth = req.getHeader("Authorization");
        int n = bytes.length();
        lock {
            uploadedBytes = n;
        }
        string a = auth is string ? auth : "";
        lock {
            uploadAuth = a;
        }
        return http:CREATED;
    }
}

function photoAdapter() returns LinkedInAdapter|error => new ({
    apiBaseUrl: string `http://localhost:${PHOTO_STUB_PORT}`,
    authBaseUrl: string `http://localhost:${PHOTO_STUB_PORT}`,
    clientId: "cid",
    clientSecret: "secret",
    redirectUri: "https://one.wso2.com/cb"
});

# A tiny valid PNG header: signature, IHDR length and type, then width and height.
function png(int width, int height) returns byte[] {
    byte[] b = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52];
    foreach int v in [width, height] {
        b.push(<byte>((v >> 24) & 0xFF), <byte>((v >> 16) & 0xFF), <byte>((v >> 8) & 0xFF), <byte>(v & 0xFF));
    }
    b.push(8, 6, 0, 0, 0);
    return b;
}

# A minimal JPEG: SOI, an APP0 segment, then SOF0 with the size.
function jpeg(int width, int height) returns byte[] =>
    [0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 0, 0, 0xFF, 0xC0, 0, 11, 8, <byte>(height >> 8), <byte>(height & 0xFF),
        <byte>(width >> 8), <byte>(width & 0xFF), 1, 1, 0x11, 0, 0xFF, 0xD9];

@test:Config
function photosAreCheckedByTheirBytes() {
    test:assertEquals(checkPhoto(png(1200, 627)), {contentType: PHOTO_PNG, width: 1200, height: 627});
    test:assertEquals(checkPhoto(jpeg(800, 600)), {contentType: PHOTO_JPEG, width: 800, height: 600});
    test:assertEquals(checkPhoto([]), "The photo is empty");
    test:assertEquals(checkPhoto("GIF89a-not-allowed-here".toBytes()), "The photo must be a JPEG or PNG");
    test:assertEquals(checkPhoto(png(0, 10)), "The photo's size isn't supported");
    test:assertEquals(checkPhoto(png(10000, 10000)), "The photo's size isn't supported", "over LinkedIn's pixel limit");
    test:assertEquals(checkPhoto(png(0xFFFFFFFF, 0xFFFFFFFF)), "The photo's size isn't supported",
            "a huge header value is refused, not an overflow");
    test:assertEquals(checkPhoto(png(PHOTO_MAX_PIXELS, 1)), {contentType: PHOTO_PNG, width: PHOTO_MAX_PIXELS, height: 1},
            "exactly the pixel limit is allowed");
    byte[] big = png(10, 10);
    big.setLength(PHOTO_MAX_BYTES + 1);
    test:assertEquals(checkPhoto(big), "The photo is larger than 5 MB");
    byte[] broken = [0xFF, 0xD8, 0xFF, 0xD9, 0, 0, 0, 0, 0, 0, 0, 0];
    test:assertEquals(checkPhoto(broken), "The photo can't be read");
}

@test:Config
function imageUrnsAndUploadTargetsAreStrict() {
    test:assertTrue(isImageUrn("urn:li:image:C4E10AQF_abc-1"));
    test:assertFalse(isImageUrn("urn:li:image:"));
    test:assertFalse(isImageUrn("urn:li:share:1"));
    test:assertFalse(isImageUrn("urn:li:image:a b"));
    test:assertEquals(uploadTarget("https://www.linkedin.com/dms-uploads/abc?x=1", "https://api.linkedin.com"),
            ["https://www.linkedin.com", "/dms-uploads/abc?x=1"]);
    test:assertEquals(uploadTarget("http://localhost:19090/upload/1", "http://localhost:19090/"),
            ["http://localhost:19090", "/upload/1"], "the configured API base (the mock)");
    test:assertEquals(uploadTarget("http://mock-linkedin:19091/dms-uploads/1", "http://mock-linkedin:19090",
            "http://mock-linkedin:19091"), ["http://mock-linkedin:19091", "/dms-uploads/1"], "the mock's www host");
    test:assertEquals(uploadTarget("http://www.linkedin.com/x", "https://api.linkedin.com"), (), "https only");
    test:assertEquals(uploadTarget("https://linkedin.com.evil.example/x", "https://api.linkedin.com"), ());
    test:assertEquals(uploadTarget("https://evil.example/x", "https://api.linkedin.com"), ());
    test:assertEquals(uploadTarget("not a url", "https://api.linkedin.com"), ());
}

@test:Config
function aPhotoIsInitializedThenUploaded() returns error? {
    lock {
        nextUploadUrl = string `http://localhost:${PHOTO_STUB_PORT}/upload/abc`;
    }
    byte[] bytes = png(1200, 627);
    string urn = check (check photoAdapter()).uploadPhoto(GOOD_TOKEN, "urn:li:person:abc", bytes, "corr-photo");
    test:assertEquals(urn, "urn:li:image:C4E10AQF_abc-1");
    string owner;
    lock {
        owner = initOwner;
    }
    int n;
    lock {
        n = uploadedBytes;
    }
    string auth;
    lock {
        auth = uploadAuth;
    }
    test:assertEquals(owner, "urn:li:person:abc", "the member owns the image");
    test:assertEquals(n, bytes.length());
    test:assertEquals(auth, "Bearer " + GOOD_TOKEN);
}

@test:Config
function aPhotoUploadStopsOnARefusalOrAForeignUploadUrl() returns error? {
    LinkedInAdapter a = check photoAdapter();
    test:assertEquals(providerCode(a.uploadPhoto("bad-token", "urn:li:person:abc", png(10, 10))), UNAUTHORIZED);
    lock {
        nextUploadUrl = "https://evil.example/upload/abc";
    }
    test:assertEquals(providerCode(a.uploadPhoto(GOOD_TOKEN, "urn:li:person:abc", png(10, 10))), BAD_RESPONSE,
            "never sends the photo outside LinkedIn");
}

@test:Config
function anOwnPostWithAPhotoCarriesItAsMedia() {
    json withAlt = buildPostPayload({authorUrn: "urn:li:person:abc", kind: "OWN_POST", targetUrn: (),
        commentary: "Shipped #ChoreoLabs", photos: [{imageUrn: "urn:li:image:X1", altText: " Team photo "}]});
    test:assertEquals(withAlt.content, {media: {id: "urn:li:image:X1", altText: "Team photo"}});
    json noAlt = buildPostPayload({authorUrn: "urn:li:person:abc", kind: "OWN_POST", targetUrn: (),
        commentary: "Shipped", photos: [{imageUrn: "urn:li:image:X1"}]});
    test:assertEquals(noAlt.content, {media: {id: "urn:li:image:X1"}});
    json textOnly = buildPostPayload({authorUrn: "urn:li:person:abc", kind: "OWN_POST", targetUrn: (),
        commentary: "Shipped"});
    test:assertTrue(textOnly.content is error, "no photo, no content");
}

@test:Config
function anOwnPostWithSeveralPhotosIsAMultiImagePost() {
    json body = buildPostPayload({authorUrn: "urn:li:person:abc", kind: "OWN_POST", targetUrn: (),
        commentary: "Shipped", photos: [{imageUrn: "urn:li:image:X1", altText: "Stage"}, {imageUrn: "urn:li:image:X2"},
            {imageUrn: "urn:li:image:X3", altText: "  "}]});
    test:assertEquals(body.content, {multiImage: {images: [{id: "urn:li:image:X1", altText: "Stage"},
        {id: "urn:li:image:X2"}, {id: "urn:li:image:X3"}]}}, "in the order added; blank alt text is left out");
}
