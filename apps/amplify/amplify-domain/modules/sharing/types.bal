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

import amplify_common.events;
import amplify_common.linkedin;
import amplify_common.types;

import ballerina/time;

# Derived share status (`sharing_share_request_v`, B14). There is no `PENDING` share state.
public enum ShareStatus {
    QUEUED,
    PUBLISHED,
    FAILED
}

# Longest commentary accepted (LinkedIn's post text limit).
public const int COMMENTARY_MAX_LENGTH = 3000;

# Longest text stored: `COMMENTARY_MAX_LENGTH` visible characters plus the tag tokens behind up to
# `types:MENTION_MAX_COUNT` names (ADR-052). V037's check on `sharing_share_request.commentary`.
public const int STORED_TEXT_MAX_LENGTH = 5000;

# Words of the employee's own a `*_COMMENTARY` share needs when the caller doesn't say: 0, no check. A word of
# their own is a distinct word of two or more letters or digits that isn't in the campaign title or summary.
public const int COMMENTARY_MIN_OWN_WORDS_OFF = 0;

# Share request aggregate (`sharing_share_request`): the command "Amplify, post this for me". A campaign share
# (`REPOST*`, `SHARE*`) is unique per `(campaignId, employeeId)` (B3) and a retry after `FAILED` reuses the row (C2,
# ADR-015). An own post (`OWN_POST`, ADR-051) has no campaign and no target: one row per post the employee writes.
public type ShareRequest record {|
    # UUIDv7
    string id;
    # Campaign; `()` for an own post
    string? campaignId;
    # Employee
    types:EmployeeId employeeId;
    # Provider
    types:Provider provider;
    # API product used to post
    types:ProviderApi providerApi;
    # Campaign resource being shared; `()` for an own post
    types:PostUrn? targetResourceUrn;
    # Post kind; sets the tier
    types:PostKind kind;
    # Employee's words (an own post's whole text); cleared once published
    string? commentary;
    # Own post only: its photos in order, uploaded to LinkedIn at submit (`urn:li:image:...`); the bytes are never
    # kept. Their alt text is cleared once published, like the commentary
    linkedin:PostPhoto[] photos = [];
    # Own post only: what it is about, a `campaign_category` code the employee picked (V042); `()` for a campaign share
    # (its campaign has the category) and for own posts written before categories
    string? categoryCode = ();
    # First request time
    time:Utc requestedAt;
    # Published fact
    time:Utc? publishedAt;
    # Failed fact
    time:Utc? failedAt;
    # Why it failed
    types:FailureReason? failureReason;
    # Request round, starting at 1; bumped by each retry
    int attempts;
    # Last provider error code
    string? lastErrorCode;
    # Engagement recorded on publish
    string? engagementId;
    # Optimistic lock
    int version;
|};

# Engagement fact (`sharing_engagement`): what an employee did on a provider resource. Scoring reads these,
# never share requests. Unique per `(provider, targetResourceUrn, employeeId, action)`.
public type Engagement record {|
    # UUIDv7
    string id;
    # Provider
    types:Provider provider;
    # API product the fact came from
    types:ProviderApi providerApi;
    # Where it came from (phase 1: `IN_APP`)
    types:EngagementOrigin origin;
    # Resource acted on
    types:PostUrn targetResourceUrn;
    # Campaign, when known
    string? campaignId;
    # Member who acted
    types:MemberUrn actorMemberUrn;
    # Employee who acted
    types:EmployeeId employeeId;
    # Action
    types:EngagementAction action;
    # Provider id of the repost (`x-restli-id`)
    types:PostUrn? activityUrn;
    # When it happened
    time:Utc occurredAt;
    # When Amplify saw it
    time:Utc observedAt;
    # Last verification (future phase, ADR-018)
    time:Utc? lastVerifiedAt;
    # Verified gone (future phase)
    time:Utc? deletedAt;
|};

# What sharing needs to know about the campaign (from S1, read through its own port).
public type CampaignSnapshot record {|
    # Campaign id
    string id;
    # Provider
    types:Provider provider;
    # Campaign resource
    types:PostUrn resourceUrn;
    # True while the campaign is `OPEN`
    boolean open;
    # Campaign title, for the own-words check on thoughts
    string title = "";
    # Campaign summary, for the own-words check on thoughts
    string? summary = ();
|};

# What sharing needs to know about the employee's connection (from S2).
public type ConnectionSnapshot record {|
    # Member URN
    types:MemberUrn memberUrn;
    # True when `ACTIVE` or `EXPIRING`
    boolean usable;
|};

# An employee's share request.
public type ShareCommand record {|
    # Signed-in employee
    types:EmployeeId employeeId;
    # Share kind
    types:ShareKind kind;
    # Employee's words, required for the `*_COMMENTARY` kinds
    string? commentary = ();
|};

# An employee's own post, written in Amplify (`POST /own-posts`, ADR-051).
public type OwnPostCommand record {|
    # Signed-in employee
    types:EmployeeId employeeId;
    # The post text, plain text
    string text;
    # The photos amplify-api uploaded to LinkedIn for this post, in order; empty for text only
    linkedin:PostPhoto[] photos = [];
    # What it is about: an active `campaign_category` code (amplify-api checks it is active); `()` when the client sent
    # none
    string? categoryCode = ();
|};

# The rules an own post must meet (`own_post.*` settings, changed by the PO team).
public type OwnPostRules record {|
    # Own posts one employee may publish through Amplify in any 7 days; 0 = no limit
    int weeklyLimit = 3;
    # Fewest characters the text needs (after trimming); 0 = no minimum
    int minLength = 0;
    # Text the post must contain, compared without case (for example `#ChoreoLabs`); `()` or blank = none
    string? requiredText = ();
    # Most photos one post may carry (`own_post.max_photos`, at most `linkedin:PHOTOS_MAX`); 0 = photos are off
    int maxPhotos = 5;
|};

# Outcome of a publish: the published request and its engagement fact.
public type PublishResult record {|
    # Published request (commentary cleared)
    ShareRequest request;
    # New engagement fact
    Engagement engagement;
    # `EngagementRecorded`
    events:OutboxEvent[] outbox;
|};

# Persistence port for the `sharing` schema.
public type ShareRepository isolated object {
    # Finds the employee's request for a campaign.
    #
    # + campaignId - Campaign
    # + employeeId - Employee
    # + return - The request, `()` if none, or an error
    public isolated function findByCampaignAndEmployee(string campaignId, types:EmployeeId employeeId) returns ShareRequest|error?;

    # Whether the employee already has a share or repost of the post recorded, from any source (an in-app share or a
    # native reshare found by the engagement sync).
    #
    # + employeeId - Employee
    # + provider - Provider of the post
    # + resourceUrn - The post
    # + return - True when one is recorded, or an error
    public isolated function hasShareOf(types:EmployeeId employeeId, string provider, string resourceUrn)
        returns boolean|error;

    # Inserts a new request with its events.
    #
    # + request - New request
    # + outbox - Events
    # + return - An error on failure (including the `(campaign_id, employee_id)` unique key)
    public isolated function insert(ShareRequest request, events:OutboxEvent[] outbox) returns error?;

    # Inserts a new own post with its events, unless the employee already has `weeklyLimit` own posts that did not
    # fail in the 7 days before it. The count and the insert are one transaction under a per-employee lock.
    #
    # + request - New own post (`OWN_POST`)
    # + outbox - Events
    # + weeklyLimit - Own posts allowed in any 7 days; 0 or less = no limit
    # + return - `WEEKLY_LIMIT_REACHED`, or another error
    public isolated function insertOwnPost(ShareRequest request, events:OutboxEvent[] outbox, int weeklyLimit)
            returns error?;

    # Updates a request if its stored version still equals `expectedVersion`.
    #
    # + request - Changed request
    # + expectedVersion - Version read before the change
    # + outbox - Events
    # + return - `VERSION_CONFLICT`, or another error
    public isolated function update(ShareRequest request, int expectedVersion, events:OutboxEvent[] outbox) returns error?;
};
