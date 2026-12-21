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

# Component name used in logs and probe bodies.
const string COMPONENT = "amplify-api";

# Request-context key for the verified caller.
const string PRINCIPAL_KEY = "amplify.principal";
# Correlation header.
const string CORRELATION_HEADER = "X-Correlation-ID";
// Header amplify-jobs requires on every call except its probes (security review, back-office components).
const string INTERNAL_KEY_HEADER = "X-Amplify-Internal-Key";
# Problem details media type.
const string PROBLEM_JSON = "application/problem+json";
# Problem `type` prefix.
const string PROBLEM_TYPE_PREFIX = "urn:wso2:amplify:problem:";

# Route not in the activity matrix (default deny).
const string ROUTE_NOT_PERMITTED = "ROUTE_NOT_PERMITTED";
# Caller's roles don't allow the route.
const string ROLE_NOT_PERMITTED = "ROLE_NOT_PERMITTED";
# Database or another dependency is down.
const string DEPENDENCY_UNAVAILABLE = "DEPENDENCY_UNAVAILABLE";
# Token email already belongs to another employee row.
const string EMAIL_CONFLICT = "EMAIL_CONFLICT";

# Audit action for a denied call.
const string ACCESS_DENIED = "AccessDenied";
# Audit entity type for a denied call.
const string ROUTE_ENTITY = "http.route";
# Actor id when the caller couldn't be authenticated.
const string ANONYMOUS = "anonymous";
# Most denial keys the audit throttle holds; past it, keys older than the window are dropped.
const int DENIAL_THROTTLE_MAX = 1024;
# `GET /me` LinkedIn status when the employee never connected.
const string NOT_CONNECTED = "NOT_CONNECTED";

// ---- M5: request plumbing ------------------------------------------------------------------------

# Request-context key for the correlation id (caller's, or generated).
const string CORRELATION_KEY = "amplify.correlationId";
# Idempotency header.
const string IDEMPOTENCY_HEADER = "Idempotency-Key";
# Set on a replayed response.
const string REPLAYED_HEADER = "Idempotent-Replayed";
# How long an idempotency key is remembered.
const int IDEMPOTENCY_TTL_SECONDS = 86400;

// ---- M5: stable API codes (the domain codes in amplify_common.types pass through unchanged) -------

# Request body, query or path failed validation.
const string VALIDATION_FAILED = "VALIDATION_FAILED";
# A CSV export would hold more rows than it takes (422): the caller picks a shorter window.
const string EXPORT_TOO_LARGE = "EXPORT_TOO_LARGE";
# Request body is larger than the API accepts (413).
const string PAYLOAD_TOO_LARGE = "PAYLOAD_TOO_LARGE";
# Unknown resource, or one the caller may not see.
const string NOT_FOUND = "NOT_FOUND";
# An own post's `categoryCode` is not an active category (`GET /categories`) (422).
const string INVALID_CATEGORY = "INVALID_CATEGORY";
# Unexpected failure (details only in the log).
const string INTERNAL_ERROR = "INTERNAL_ERROR";
# Same `Idempotency-Key`, different request.
const string IDEMPOTENCY_KEY_REUSED = "IDEMPOTENCY_KEY_REUSED";
# Same `Idempotency-Key` while the first request still runs.
const string IDEMPOTENCY_IN_PROGRESS = "IDEMPOTENCY_IN_PROGRESS";
# The employee never connected LinkedIn.
const string LINKEDIN_NOT_CONNECTED = "LINKEDIN_NOT_CONNECTED";
# The employee uploaded more own-post photos in the last hour than `PHOTO_UPLOADS_PER_POST` posts' worth.
const string PHOTO_UPLOAD_LIMIT_REACHED = "PHOTO_UPLOAD_LIMIT_REACHED";
# The connection expired, was revoked or removed.
const string NEEDS_RECONNECT = "NEEDS_RECONNECT";
# The campaign isn't open (scheduled, closed or archived).
const string CAMPAIGN_CLOSED = "CAMPAIGN_CLOSED";
# The caller already did this (share queued or published).
const string DUPLICATE_ACTION = "DUPLICATE_ACTION";
# A kill switch is off.
const string FEATURE_DISABLED = "FEATURE_DISABLED";
# OAuth `state` unknown, used, expired or someone else's.
const string OAUTH_STATE_INVALID = "OAUTH_STATE_INVALID";
# The callback page the browser landed on isn't the configured LinkedIn redirect URI.
const string OAUTH_REDIRECT_MISMATCH = "OAUTH_REDIRECT_MISMATCH";
# The route exists but not with this method (dispatcher 405).
const string METHOD_NOT_ALLOWED = "METHOD_NOT_ALLOWED";
# Outside the caller's team scope (leaderboards.md).
const string TEAM_SCOPE = "TEAM_SCOPE";
# The admin who connected the company page is not an approved administrator of it on LinkedIn.
const string NOT_PAGE_ADMIN = "NOT_PAGE_ADMIN";
# The Reach grant came back without `r_member_postAnalytics` (the token is revoked).
const string REACH_SCOPE_MISSING = "REACH_SCOPE_MISSING";
# Setting key not editable.
const string UNKNOWN_SETTING = "UNKNOWN_SETTING";
# Setting value out of range.
const string INVALID_SETTING = "INVALID_SETTING";
# Past-month leaderboard: not `YYYY-MM`, not a closed month, or before `leaderboardHistoryFrom`.
const string INVALID_MONTH = "INVALID_MONTH";

// ---- M5: settings keys (config_app_setting) -------------------------------------------------------

const string SETTING_TOP_N = "leaderboard.top_n";
const string SETTING_TOP_SCOPE = "leaderboard.top_scope";
const string SETTING_TOP_MIN_POINTS = "leaderboard.top_min_points";
const string SETTING_TEAM_VISIBILITY = "team.visibility";
const string SETTING_WINDOW_DAYS = "campaign.default_window_days";
const string SETTING_SLA_HOURS = "po.review_sla_hours";
const string SETTING_POSTS_WINDOW = "posts.window_days";
const string SETTING_REMINDER_DAYS = "connection.reminder_days";
const string SETTING_TOKEN_GRACE_DAYS = "connection.token_grace_days";
const string SETTING_AUDIT_RETENTION = "audit.retention_months";
const string SETTING_SHARING_ENABLED = "sharing.enabled";
const string SETTING_ANNOUNCEMENTS_ENABLED = "announcements.enabled";
# Own posts written in Amplify (ADR-051): how many one employee may publish in any 7 days (0 = no limit), the fewest
# characters a post needs (0 = no minimum), and text every post must contain (empty = none)
const string SETTING_OWN_POST_WEEKLY_LIMIT = "own_post.weekly_limit";
const string SETTING_OWN_POST_MIN_LENGTH = "own_post.min_length";
const string SETTING_OWN_POST_REQUIRED_TEXT = "own_post.required_text";
const string SETTING_OWN_POST_MAX_PHOTOS = "own_post.max_photos";
# Most people or pages one post or one repost's thoughts may tag (ADR-052 amendment 2026-12-14).
const string SETTING_MENTION_MAX_PER_POST = "mention.max_per_post";
# Highest `mention.max_per_post`. A tag with an employee id (a uuid) adds about 56 stored characters to its name, so
# 20 stay well inside `sharing:STORED_TEXT_MAX_LENGTH`'s 2000 beyond the visible text.
const int MENTION_MAX_PER_POST_LIMIT = 20;
# Retired with pasting post links (ADR-051): still seeded, no longer read or listed
const string SETTING_EXTERNAL_SHARE_DAILY_LIMIT = "external_share.daily_limit";
# Coins (phase 2, ADR-048): the rate (block_points points = block_coins Coins), and whether Coins are sent to wallets
# (the automatic conversion runs only when true)
const string SETTING_COIN_BLOCK_POINTS = "coin.block_points";
const string SETTING_COIN_BLOCK_COINS = "coin.block_coins";
const string SETTING_COIN_WALLETS_ENABLED = "coin.wallets_enabled";
# The monthly rule (ADR-048 amendment 2026-12-18, V043, S025): points a month must reach to convert (all of them do),
# and the day of the next month (1-28, 00:00 UTC) the month is decided. `coin.schedule` is no longer read.
const string SETTING_COIN_MONTH_THRESHOLD = "coin.month_threshold_points";
const string SETTING_COIN_CONVERSION_DAY = "coin.conversion_day";
# Whether shares are verified on LinkedIn before they convert (off by default; ADR-048 amendment 2026-12-14).
const string SETTING_COIN_VERIFICATION_ENABLED = "coin.verification_enabled";
# Safety caps of the automatic conversion (S014, ADR-048): Coins one person gets in one run, Coins one period's run sends
const string SETTING_COIN_MAX_PER_PERSON = "coin.max_coins_per_person";
const string SETTING_COIN_MAX_PER_RUN = "coin.max_coins_per_run";
# Pre-coin verification (V027, S015): an engagement row converts only when verified this many hours before, and the
# member-token reads the verification may make per UTC day
const string SETTING_COIN_VERIFY_MAX_AGE = "coin.verify_max_age_hours";
const string SETTING_COIN_VERIFY_MEMBER_BUDGET = "coin.verify_member_daily_call_budget";
# The WSO2 Coins service lists no wallet for the caller (`POST /me/coins/wallet`, 404).
const string NO_WALLET = "NO_WALLET";
# The WSO2 Coins service is not configured or did not answer (503).
const string COINS_UNAVAILABLE = "COINS_UNAVAILABLE";

// ---- M6b: schedule settings pushed to the scheduler (ADR-026) -------------------------------------

const string SETTING_RUN_SCHEDULE = "run.schedule";
const string SETTING_RUN_ENABLED = "run.enabled";
const string SETTING_MAINTENANCE_SCHEDULE = "maintenance.schedule";
# Scheduler job ids (stable: the upsert key).
const string JOB_RUN = "amplify-run";
const string JOB_MAINTENANCE = "amplify-maintenance-partitions";
const string JOB_ENGAGEMENT_SYNC = "amplify-engagement-sync";
const string JOB_COINS_CONVERT = "amplify-coins-convert";
const string JOB_COINS_VERIFY = "amplify-coins-verify";
const string JOB_REACH_REFRESH = "amplify-reach-refresh";
const string JOB_DELETION_CHECK = "amplify-deletion-check";
// ---- Community Management engagement sync (V025, S013) ---------------------------------------------
const string SETTING_ENGAGEMENT_SYNC_ENABLED = "engagement.sync_enabled";
const string SETTING_ENGAGEMENT_SCHEDULE = "engagement.schedule";
const string SETTING_ENGAGEMENT_DAILY_BUDGET = "engagement.daily_call_budget";
// ---- Deletion check (S022, ADR-053): amplify-jobs `POST /engagement/recheck` -------------------------------------
const string SETTING_RECHECK_ENABLED = "engagement.recheck_enabled";
const string SETTING_RECHECK_SCHEDULE = "engagement.recheck_schedule";
const string SETTING_RECHECK_INTERVAL = "engagement.recheck_interval_minutes";
const string SETTING_RECHECK_WINDOW_DAYS = "engagement.recheck_window_days";
const string SETTING_RECHECK_MAX_PER_RUN = "engagement.recheck_max_per_run";
const string SETTING_RECHECK_DAILY_BUDGET = "engagement.recheck_daily_call_budget";
# Days a detected (or never-found) native repost intent is kept (V029, amplify-jobs housekeeping).
const string SETTING_HOUSEKEEPING_NATIVE_INTENT_DAYS = "housekeeping.native_intent_days";
# Days of Community Management call counters kept (V029).
const string SETTING_HOUSEKEEPING_API_USAGE_DAYS = "housekeeping.api_usage_days";
# Days a post's sync cursor may stand still before it is pruned (V029).
const string SETTING_HOUSEKEEPING_SYNC_CURSOR_DAYS = "housekeeping.sync_cursor_days";
# Most rows one housekeeping delete removes (V029).
const string SETTING_HOUSEKEEPING_BATCH_ROWS = "housekeeping.batch_rows";

// ---- Phase 4 sharing settings (S019): the native repost default and the posting limits amplify-jobs reads each run --
# Whether the share dialog starts on "Repost on LinkedIn" (native) instead of the in-app repost (`GET /me` config)
const string SETTING_NATIVE_REPOST_DEFAULT = "sharing.native_repost_default";
# LinkedIn posts per UTC day across runs; amplify-jobs' `linkedinMaxPostsPerDay` stays the hard ceiling
const string SETTING_MAX_POSTS_PER_DAY = "sharing.max_posts_per_day";
# LinkedIn posts in any rolling hour (0 = off); `linkedinMaxPostsPerHour` stays the hard ceiling when set
const string SETTING_MAX_POSTS_PER_HOUR = "sharing.max_posts_per_hour";
# Window after a campaign opens that its shares are spread over, minutes (0 = off)
const string SETTING_SPREAD_MINUTES = "sharing.spread_minutes";
# Least time between two posts of the same employee, minutes (0 = off)
const string SETTING_PUBLISH_GAP_MINUTES = "sharing.publish_gap_minutes";

// ---- Post reach and the reports (V028, S016) -------------------------------------------------------
const string SETTING_REACH_ENABLED = "reach.enabled";
const string SETTING_REACH_SCHEDULE = "reach.schedule";
const string SETTING_REACH_WINDOW_DAYS = "reach.window_days";
const string SETTING_MIN_GROUP_SIZE = "dashboards.min_group_size";
# Scheduler unreachable on an explicit sync.
const string SCHEDULER_UNAVAILABLE = "SCHEDULER_UNAVAILABLE";
