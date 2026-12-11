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

// amplify-jobs configuration (Config.toml / `BAL_CONFIG_VAR_*`; secrets from Choreo). Run tuning, the
// LinkedIn and Novera egress, and the token key ring.

import amplify_common.resilience;

// ---- Run ---------------------------------------------------------------------------------------------

# Outbox rows claimed per batch.
configurable int runBatchSize = 25;
# Most outbox rows one run handles (several batches).
configurable int runMaxRows = 200;
# Wall-clock budget of one run, seconds; must stay below `runLockLeaseSeconds`.
configurable int runMaxSeconds = 240;
# Lock lease on a claimed row, seconds. A row still locked after it is released by the next run.
configurable int runLockLeaseSeconds = 300;
# Attempts before an outbox row is `FAILED`.
configurable int maxAttempts = 8;
# Backoff for attempt 1, seconds; doubles each attempt.
configurable decimal backoffBaseSeconds = 30;
# Longest backoff, seconds.
configurable decimal backoffMaxSeconds = 3600;
# Wait before a deferred row (kill switch, rate ceiling, dependency not configured) is due again, seconds.
configurable decimal deferSeconds = 900;

// ---- LinkedIn ----------------------------------------------------------------------------------------

# REST API base (`mock_linkedin` locally). Empty client id = sharing deferred (not configured).
configurable string linkedinApiBaseUrl = "https://api.linkedin.com";
# OAuth base (unused by jobs today; the adapter needs it).
configurable string linkedinAuthBaseUrl = "https://www.linkedin.com";
# OAuth client id (the adapter needs it; jobs never runs OAuth).
configurable string linkedinClientId = "";
# OAuth client secret of the same app (Choreo secret, the same value as amplify-api). Only the leaver sweep uses it,
# to revoke a leaver's token at LinkedIn before erasing them. Empty = the sweep erases without revoking.
configurable string linkedinClientSecret = "";
# `LinkedIn-Version` header.
configurable string linkedinApiVersion = "202610";
# Per-call timeout, seconds.
configurable decimal linkedinTimeoutSeconds = 10;
# Breaker, retry (keep 0, ADR-025) and pool for the LinkedIn REST API.
configurable resilience:HttpResilience linkedinApiResilience = {};
# Community Management app (the page connection's app; a separate LinkedIn app from Share on LinkedIn). jobs uses it
# only for the refresh grant of the page token. Empty client id = `linkedinClientId` (locally the mock client).
configurable string linkedinPageClientId = "";
# Its client secret (Choreo secret; never logged). Empty = the page token can't be refreshed: the sync uses it until it
# expires, then reports NEEDS_RECONNECT.
configurable string linkedinPageClientSecret = "";
# LinkedIn posts per run (app quota protection).
configurable int linkedinMaxPostsPerRun = 50;
# LinkedIn posts per UTC day across runs, counted from published shares. Kept under LinkedIn's app limit (500 a
# day on the development tier), so LinkedIn never has to refuse one with a 429.
configurable int linkedinMaxPostsPerDay = 450;
# LinkedIn posts in any rolling hour across runs, counted from published shares. It stops a burst inside the day;
# at 60 it does not spread the daily cap evenly (that would take about 20 an hour, a PO and Marketing call).
# 0 turns the hourly cap off.
configurable int linkedinMaxPostsPerHour = 60;
# Least time between two LinkedIn posts for the same employee, minutes (pacing.bal). Sharing many posts at once
# still queues them all; they go out one at a time. 0 turns pacing off.
configurable int sharePublishGapMinutes = 10;
# Most extra wait added to a paced post, minutes, so an employee's posts don't land at exact intervals.
configurable int sharePublishJitterMinutes = 5;
# Posting-rate alert (security review): a warning log and `linkedinRateAlert` on the run report when more LinkedIn posts
# than this went out in the past hour. The gauge `amplify_linkedin_posts_last_hour` is exported either way. 0 = off.
configurable int linkedinPostsAlertPerHour = 150;

# Spread of each campaign's reposts, minutes (pacing.bal): a share waits for a point picked for it inside this
# window after the campaign opens, so the burst of shares right after an announcement reaches LinkedIn as a
# trickle. A share requested after its point goes at once. 0 turns the spread off.
configurable int shareSpreadMinutes = 120;
# The company page every campaign must belong to (same value as amplify-api's `wso2OrganizationUrn`). Before posting,
# the worker re-checks the share request against its campaign, including this owner (security review: a database
# writer could otherwise queue a share of any post).
configurable string wso2OrganizationUrn = "urn:li:organization:1477";
# The company page's full name on LinkedIn, the text a tag of the page carries (LinkedIn links an organization
# mention only when the text is the page's exact name). Empty = a tag of the page is written as plain text (ADR-052).
configurable string linkedinOrgName = "";

// ---- Novera (Google Chat assistant): the one announcement channel (M6a) -----------------------------

# Announce new posts through Novera (`AMPLIFY_ON_NOVERA`, default true). The kill switch for this channel: false
# leaves `CampaignRegistered` rows deferred (nothing is sent) until it is true again. `announcements.enabled` in
# `config_app_setting` is the runtime switch for all announcements.
configurable boolean amplifyOnNovera = true;

# Novera's `POST /internal/notifications` URL (the Choreo gateway URL of Novera's API). Empty = Novera not configured.
configurable string noveraNotifyUrl = "";
# OAuth token endpoint for the client-credentials grant (an application subscribed to Novera's API).
configurable string noveraTokenUrl = "";
# Client id of that application.
configurable string noveraClientId = "";
# Client secret of that application (Choreo secret; never logged).
configurable string noveraClientSecret = "";
# Comma-separated scopes for the token; empty = none.
configurable string noveraScopes = "";
# Seconds before a Novera call (token or notification) gives up.
configurable decimal noveraTimeoutSeconds = 10;
# Local stack only: accept a plain-http notify URL (the `local/novera-mock`). Never set in Choreo.
configurable boolean noveraAllowInsecureHttp = false;

# Public HTTPS icon shown beside the title on Novera's card. Empty = no icon.
configurable string noveraIconUrl = "";
# Public HTTPS image (PNG or JPEG; Google Chat doesn't render SVG) for announcements whose post has no image or an
# unusable one. Chat fetches it anonymously, so it must be a stable, WSO2-controlled URL: host
# `img/WSO2-Amplify-Poster-Default.png` in the WSO2 media/CDN bucket and set its URL here. Do not point this at
# raw.githubusercontent.com in a deployed environment (an untracked third-party host, not a CDN, and it breaks if
# the fork or path moves). The file in this folder is the source asset only. Empty = such cards go out without an
# image.
configurable string noveraDefaultImageUrl = "";
# The Novera card button's link (`BAL_CONFIG_VAR_NOVERABUTTONURL`): a URL template in which every `{campaignId}` is
# replaced with the post's id, e.g. `https://one.choreolabs.com/amplify/celebrate?share={campaignId}` (the Celebrate page
# with that post's share dialog). Must be https (http only with `noveraAllowInsecureHttp`) and contain
# `{campaignId}`; checked at start-up. Empty = Novera button not configured: announcements wait, a card never goes
# out without its button.
configurable string noveraButtonUrl = "";
# Seen counts (V023): send each card's campaign id as `reference` and copy Novera's count of who has read past the
# card. Turn on only once Novera knows `reference`: an older Novera refuses the whole card (HTTP 400).
configurable boolean noveraSeenStatsEnabled = false;
# Count only broadcasts sent this many days back or less (Novera stops checking read state after its own window).
configurable int noveraStatsWindowDays = 14;
# Least time between two counts of one broadcast, seconds (minimum 60). The default, 4 minutes, is a little under
# the 5-minute run schedule, so every run refreshes the counts.
configurable int noveraStatsRefreshSeconds = 240;
# Most broadcasts counted per run, within what is left of `runMaxSeconds`.
configurable int noveraStatsBatch = 20;

// ---- Token keys ----------------------------------------------------------------------------------------

# Token keys, `keyId:base64Key` comma separated (Choreo secret, same ring as amplify-api).
configurable string tokenKeys = "";
# Key id for new tokens (jobs only decrypts; the cipher still needs it).
configurable string tokenCurrentKeyId = "";
