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

// An own post's photo (ADR-051 amendment 2026-12-09). amplify-api uploads it to LinkedIn when the employee submits
// (Images API: initialize the upload with the member as owner, then PUT the bytes to the URL LinkedIn returns) and
// keeps only the `urn:li:image:` id; the post that amplify-jobs publishes later carries that id as its media. The
// bytes never reach the database or the logs.

import amplify_common.resilience;
import amplify_common.types;

import ballerina/http;
import ballerina/lang.regexp;

# Largest photo Amplify takes, bytes (5 MB).
public const int PHOTO_MAX_BYTES = 5242880;
# Most pixels LinkedIn takes in one image (Images API: 36,152,320).
public const int PHOTO_MAX_PIXELS = 36152320;
# Most photos one post can carry: LinkedIn's limit for a multi-image post (`own_post.max_photos` is capped here).
public const int PHOTOS_MAX = 20;
# Longest alt text Amplify takes, characters.
public const int PHOTO_ALT_TEXT_MAX_LENGTH = 300;
# JPEG.
public const PHOTO_JPEG = "image/jpeg";
# PNG.
public const PHOTO_PNG = "image/png";

# A photo's type, read from its bytes.
public type PhotoType PHOTO_JPEG|PHOTO_PNG;

# What a photo's bytes say about it.
public type PhotoInfo record {|
    # Type, from the magic bytes
    PhotoType contentType;
    # Width, pixels
    int width;
    # Height, pixels
    int height;
|};

# Uploads a member's photo to LinkedIn (`POST /rest/images?action=initializeUpload`, then the PUT).
public type PhotoUploadPort isolated object {
    # Uploads one photo owned by the member.
    #
    # + accessToken - The member's token (`w_member_social`)
    # + ownerUrn - The member, the image's owner
    # + bytes - The photo, already checked (`checkPhoto`)
    # + correlationId - Sent as `X-Correlation-ID` on the LinkedIn API call
    # + return - The image URN (`urn:li:image:...`), or a provider error
    public isolated function uploadPhoto(string accessToken, types:MemberUrn ownerUrn, byte[] bytes,
            string? correlationId = ()) returns string|ProviderError;
};

final regexp:RegExp IMAGE_URN = re `urn:li:image:[A-Za-z0-9_-]{1,128}`;
final regexp:RegExp URL_PARTS = re `(https?://[^/?#]+)([/?][^#]*)?`;

# Whether a value is a LinkedIn image URN.
#
# + value - Candidate
# + return - True when it is `urn:li:image:<id>`
public isolated function isImageUrn(string value) returns boolean => IMAGE_URN.isFullMatch(value);

# Checks a photo's bytes: JPEG or PNG by its magic bytes (not by what the client said), at most `PHOTO_MAX_BYTES`,
# with readable dimensions within `PHOTO_MAX_PIXELS`.
#
# + bytes - The photo
# + return - What the bytes say, or why the photo can't be used (text safe to show the employee)
public isolated function checkPhoto(byte[] bytes) returns PhotoInfo|string {
    if bytes.length() == 0 {
        return "The photo is empty";
    }
    if bytes.length() > PHOTO_MAX_BYTES {
        return "The photo is larger than 5 MB";
    }
    [int, int]? size;
    PhotoType kind;
    if isPng(bytes) {
        kind = PHOTO_PNG;
        size = pngSize(bytes);
    } else if isJpeg(bytes) {
        kind = PHOTO_JPEG;
        size = jpegSize(bytes);
    } else {
        return "The photo must be a JPEG or PNG";
    }
    if size is () {
        return "The photo can't be read";
    }
    var [width, height] = size;
    // Each side is checked first, so a huge header value can't overflow the product.
    if width < 1 || height < 1 || width > PHOTO_MAX_PIXELS || height > PHOTO_MAX_PIXELS
            || width > PHOTO_MAX_PIXELS / height {
        return "The photo's size isn't supported";
    }
    return {contentType: kind, width, height};
}

isolated function isPng(byte[] b) returns boolean =>
    b.length() >= 24 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 && b[4] == 0x0D && b[5] == 0x0A
        && b[6] == 0x1A && b[7] == 0x0A;

isolated function isJpeg(byte[] b) returns boolean => b.length() >= 4 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF;

isolated function u16(byte[] b, int i) returns int => (<int>b[i] << 8) | <int>b[i + 1];

isolated function u32(byte[] b, int i) returns int => (u16(b, i) << 16) | u16(b, i + 2);

# PNG: width and height from the IHDR chunk, which must come first.
isolated function pngSize(byte[] b) returns [int, int]? {
    if !(b[12] == 0x49 && b[13] == 0x48 && b[14] == 0x44 && b[15] == 0x52) {
        return ();
    }
    return [u32(b, 16), u32(b, 20)];
}

# JPEG: width and height from the first start-of-frame marker (SOF0 to SOF15, not DHT, JPG or DAC).
isolated function jpegSize(byte[] b) returns [int, int]? {
    int i = 2;
    while i + 9 < b.length() {
        if b[i] != 0xFF {
            return ();
        }
        int marker = b[i + 1];
        if marker == 0xFF {
            i += 1;
            continue;
        }
        if marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) {
            i += 2;
            continue;
        }
        if marker == 0xD9 || marker == 0xDA {
            return ();
        }
        int length = u16(b, i + 2);
        if length < 2 {
            return ();
        }
        if marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC {
            return [u16(b, i + 7), u16(b, i + 5)];
        }
        i += 2 + length;
    }
    return ();
}

# Where LinkedIn may send the bytes: an https `linkedin.com` host, or one of the configured LinkedIn bases (the local
# mock hands out its `www` host).
#
# + uploadUrl - The URL LinkedIn returned
# + apiBaseUrl - The configured REST API base
# + authBaseUrl - The configured `www` base
# + return - `[origin, path and query]`, or `()` when the URL isn't one Amplify sends a photo to
isolated function uploadTarget(string uploadUrl, string apiBaseUrl, string authBaseUrl = "") returns [string, string]? {
    regexp:Groups? g = URL_PARTS.fullMatchGroups(uploadUrl);
    if g is () {
        return ();
    }
    regexp:Span? originSpan = g[1];
    if originSpan is () {
        return ();
    }
    string origin = originSpan.substring();
    regexp:Span? rest = g.length() > 2 ? g[2] : ();
    string path = rest is regexp:Span ? rest.substring() : "/";
    string base = trimSlash(apiBaseUrl);
    string www = trimSlash(authBaseUrl);
    string host = origin.toLowerAscii().startsWith("https://") ? origin.substring(8).toLowerAscii() : "";
    boolean linkedInHost = host == "linkedin.com" || host.endsWith(".linkedin.com");
    return linkedInHost || origin == base || (www != "" && origin == www) ? [origin, path] : ();
}

isolated function trimSlash(string url) returns string => url.endsWith("/") ? url.substring(0, url.length() - 1) : url;

# The initializeUpload answer, the part Amplify reads.
type InitializeUploadResponse record {
    record {
        string uploadUrl;
        string image;
    } value;
};

# Uploads a photo with an API client (`LinkedInAdapter.uploadPhoto`).
#
# + api - REST API client
# + apiBaseUrl - REST API base (an upload URL on it is allowed: the local mock)
# + authBaseUrl - `www` base (likewise)
# + apiVersion - `LinkedIn-Version`
# + timeoutSeconds - Timeout of the PUT
# + accessToken - Member token
# + ownerUrn - Member URN
# + bytes - The photo
# + correlationId - Correlation id
# + return - The image URN, or a provider error
isolated function uploadPhotoWith(http:Client api, string apiBaseUrl, string authBaseUrl, string apiVersion,
        decimal timeoutSeconds,
        string accessToken, types:MemberUrn ownerUrn, byte[] bytes, string? correlationId) returns string|ProviderError {
    map<string> headers = {
        [HEADER_AUTHORIZATION]: bearer(accessToken),
        [HEADER_LINKEDIN_VERSION]: apiVersion,
        [HEADER_RESTLI_PROTOCOL]: RESTLI_PROTOCOL_VERSION
    };
    foreach [string, string] [name, value] in resilience:correlationHeaders(correlationId).entries() {
        headers[name] = value;
    }
    http:Response|http:ClientError started = api->post("/rest/images?action=initializeUpload",
            {initializeUploadRequest: {owner: ownerUrn}}, headers);
    http:Response ok = check expectStatus(started, "initialize photo upload", correlationId);
    json|http:ClientError body = ok.getJsonPayload();
    InitializeUploadResponse|error parsed = body is json ? body.cloneWithType() : error("no body");
    if parsed is error || !isImageUrn(parsed.value.image) {
        return providerError(BAD_RESPONSE, "LinkedIn initialize photo upload returned an unexpected body", ok.statusCode,
                (), false);
    }
    [string, string]? target = uploadTarget(parsed.value.uploadUrl, apiBaseUrl, authBaseUrl);
    if target is () {
        return providerError(BAD_RESPONSE, "LinkedIn returned an upload URL Amplify doesn't send photos to",
                ok.statusCode, (), false);
    }
    http:Client|http:ClientError uploader = new (target[0], {timeout: timeoutSeconds * 3d});
    if uploader is http:ClientError {
        return providerError(UNAVAILABLE, "LinkedIn photo upload failed: no client", (), (), true);
    }
    http:Request put = new;
    put.setBinaryPayload(bytes, "application/octet-stream");
    put.setHeader(HEADER_AUTHORIZATION, bearer(accessToken));
    http:Response|http:ClientError uploaded = uploader->put(target[1], put);
    _ = check expectStatus(uploaded, "upload photo", correlationId);
    return parsed.value.image;
}
