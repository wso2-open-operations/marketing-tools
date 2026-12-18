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


// Settings the resources depend on (`config_app_setting`), typed with defaults, and the rules for the
// admin `PUT /admin/settings`: only known keys, values in range. The PO team changes the business numbers
// (`PO_SETTINGS`, the external-share daily limit) through `PUT /po/settings`; admins change everything, including the
// Coins rate and schedule.

import amplify_api.scheduler;
import amplify_common.linkedin;
import amplify_common.types;
import amplify_domain.scoring;
import amplify_domain.store;

import ballerina/time;

# Typed view of the settings the API uses.
type Settings record {|
    # `leaderboard.top_n` (B16)
    int topN = 3;
    # `leaderboard.top_scope`: what the Celebrate top three and My position cover, `MONTH` (this calendar month,
    # UTC) or `ALL` (all time)
    string topScope = "MONTH";
    # `leaderboard.top_min_points`: points that earn Coins; it no longer gates the Celebrate top three
    int topMinPoints = 100;
    # `team.visibility`: `TEAM` or `COMPANY` (ADR-019)
    string teamVisibility = "TEAM";
    # `campaign.default_window_days` (C7)
    int defaultWindowDays = 30;
    # `po.review_sla_hours`
    int reviewSlaHours = 48;
    # `posts.window_days`
    int postsWindowDays = 14;
    # `connection.reminder_days`
    int reminderDays = 7;
    # `sharing.enabled` kill switch
    boolean sharingEnabled = true;
    # `announcements.enabled` kill switch
    boolean announcementsEnabled = true;
    # `run.schedule`: when the scheduler calls amplify-jobs `POST /runs` (ADR-026)
    string runSchedule = "@every 5m";
    # `run.enabled`: false disables the scheduler's run job
    boolean runEnabled = true;
    # `maintenance.schedule`: when the scheduler calls `POST /maintenance/partitions`
    string maintenanceSchedule = "0 2 * * *";
    # `own_post.weekly_limit`: own posts one employee may publish through Amplify in any 7 days; 0 = no limit
    int ownPostWeeklyLimit = 3;
    # `own_post.min_length`: fewest characters an own post needs; 0 = no minimum
    int ownPostMinLength = 50;
    # `own_post.required_text`: text every own post must contain (for example `#ChoreoLabs`); empty = none
    string ownPostRequiredText = "";
    # `own_post.max_photos`: most photos one own post may carry (LinkedIn takes up to 20); 0 = photos are off
    int ownPostMaxPhotos = 5;
    # `mention.max_per_post`: most people or pages one post or one repost's thoughts may tag (1 to 20)
    int mentionMaxPerPost = types:MENTION_MAX_COUNT;
    # `coin.block_points`: the rate, `coin.block_points` points = `coin.block_coins` Coins
    int coinBlockPoints = 100;
    # `coin.block_coins`: Coins `coin.block_points` points become
    decimal coinBlockCoins = 10;
    # `coin.month_threshold_points`: points a person must earn in a month for that month to convert (all of them do)
    int coinMonthThreshold = scoring:DEFAULT_MONTH_THRESHOLD_POINTS;
    # `coin.conversion_day`: the day of the next month (1-28, 00:00 UTC) a month is decided and converted
    int coinConversionDay = scoring:DEFAULT_CONVERSION_DAY;
    # `coin.wallets_enabled`: the automatic conversion sends Coins to captured wallets; off = points keep counting
    boolean coinWalletsEnabled = false;
    # `coin.verification_enabled`: the pre-coin verification job runs, and the conversion needs it, only when true
    boolean coinVerificationEnabled = false;
    # `coin.max_coins_per_person`: Coins one person gets in one conversion run
    int coinMaxPerPerson = 500;
    # `coin.max_coins_per_run`: Coins one period's conversion sends in all
    int coinMaxPerRun = 50000;
    # `coin.verify_max_age_hours`: an engagement row converts only when its LinkedIn activity was seen this recently
    int coinVerifyMaxAgeHours = 48;
    # `coin.verify_member_daily_call_budget`: reads with employees' own tokens the verification may make per UTC day
    int coinVerifyMemberBudget = 1000;
    # `engagement.sync_enabled`: the scheduler's engagement sync job fires (and amplify-jobs syncs) only when true
    boolean engagementSyncEnabled = false;
    # `engagement.schedule`: when the scheduler calls amplify-jobs `POST /engagement/sync`
    string engagementSchedule = "0 */2 * * *";
    # `engagement.daily_call_budget`: Community Management calls per UTC day
    int engagementDailyBudget = 450;
    # `engagement.recheck_enabled`: the scheduler's deletion check job fires (and amplify-jobs checks) only when true
    boolean recheckEnabled = true;
    # `engagement.recheck_schedule`: when the scheduler calls amplify-jobs `POST /engagement/recheck`
    string recheckSchedule = "@every 15m";
    # `sharing.native_repost_default`: the share dialog starts on the native LinkedIn repost (`GET /me` config)
    boolean nativeRepostDefault = false;
    # `sharing.max_posts_per_day`: LinkedIn posts per UTC day (amplify-jobs; its configurable is the hard ceiling)
    int maxPostsPerDay = 450;
    # `sharing.max_posts_per_hour`: LinkedIn posts in any rolling hour, 0 = off (amplify-jobs)
    int maxPostsPerHour = 60;
    # `sharing.spread_minutes`: window after a campaign opens that its shares are spread over, 0 = off (amplify-jobs)
    int spreadMinutes = 120;
    # `sharing.publish_gap_minutes`: least time between two posts of one employee, 0 = off (amplify-jobs)
    int publishGapMinutes = 10;
    # `reach.enabled`: the scheduler's reach refresh job fires (and amplify-jobs reads post analytics) only when true
    boolean reachEnabled = false;
    # `reach.schedule`: when the scheduler calls amplify-jobs `POST /reach/refresh`
    string reachSchedule = "30 3 * * *";
    # `reach.window_days`: in-app shares of the last N days are measured
    int reachWindowDays = 30;
    # `dashboards.min_group_size`: a report group (location) with fewer people is merged into "Other"
    int minGroupSize = 5;
|};

# One editable key: its kind and allowed range.
type SettingRule record {|
    # `int`, `coins` (a Coin amount: more than 0, at most `scoring:COIN_PLACES` decimal places, at most `max`),
    # `boolean`, `enum`, `schedule` (scheduler format, ADR-026) or `text`
    "int"|"coins"|"boolean"|"enum"|"schedule"|"text" kind;
    # Smallest int; for `schedule`, the shortest `@every` interval in seconds
    int min = 0;
    # Largest int; for `text`, the most characters
    int max = 0;
    # Allowed strings for `enum`
    string[] values = [];
|};

final readonly & map<SettingRule> EDITABLE_SETTINGS = {
    [SETTING_TOP_N]: {kind: "int", min: 1, max: 50},
    [SETTING_TOP_SCOPE]: {kind: "enum", values: ["MONTH", "ALL"]},
    [SETTING_TOP_MIN_POINTS]: {kind: "int", min: 0, max: 100000},
    [SETTING_TEAM_VISIBILITY]: {kind: "enum", values: ["TEAM", "COMPANY"]},
    [SETTING_WINDOW_DAYS]: {kind: "int", min: 1, max: 365},
    [SETTING_SLA_HOURS]: {kind: "int", min: 1, max: 720},
    [SETTING_POSTS_WINDOW]: {kind: "int", min: 1, max: 365},
    [SETTING_REMINDER_DAYS]: {kind: "int", min: 1, max: 30},
    [SETTING_TOKEN_GRACE_DAYS]: {kind: "int", min: 1, max: 30},
    [SETTING_AUDIT_RETENTION]: {kind: "int", min: 60, max: 120},
    [SETTING_SHARING_ENABLED]: {kind: "boolean"},
    [SETTING_ANNOUNCEMENTS_ENABLED]: {kind: "boolean"},
    [SETTING_RUN_SCHEDULE]: {kind: "schedule", min: minRunIntervalSeconds},
    [SETTING_RUN_ENABLED]: {kind: "boolean"},
    [SETTING_MAINTENANCE_SCHEDULE]: {kind: "schedule", min: 3600},
    [SETTING_OWN_POST_WEEKLY_LIMIT]: {kind: "int", min: 0, max: 50},
    [SETTING_OWN_POST_MIN_LENGTH]: {kind: "int", min: 0, max: 1000},
    [SETTING_OWN_POST_REQUIRED_TEXT]: {kind: "text", max: 100},
    [SETTING_OWN_POST_MAX_PHOTOS]: {kind: "int", min: 0, max: 20},
    [SETTING_MENTION_MAX_PER_POST]: {kind: "int", min: 1, max: MENTION_MAX_PER_POST_LIMIT},
    // Tight on purpose: the PO team changes these without an admin, and one typo would mis-convert everyone's
    // held points at the next run. The ratio is checked too (`withCoinRateChecked`): at most 1 Coin per point.
    // 1 point = 0.01 Coins is block_points 1, block_coins 0.01.
    [SETTING_COIN_BLOCK_POINTS]: {kind: "int", min: 1, max: 10000},
    [SETTING_COIN_BLOCK_COINS]: {kind: "coins", max: 1000},
    [SETTING_COIN_MONTH_THRESHOLD]: {kind: "int", min: 1, max: 100000},
    [SETTING_COIN_CONVERSION_DAY]: {kind: "int", min: 1, max: scoring:LAST_CONVERSION_DAY},
    [SETTING_COIN_WALLETS_ENABLED]: {kind: "boolean"},
    [SETTING_COIN_VERIFICATION_ENABLED]: {kind: "boolean"},
    [SETTING_COIN_MAX_PER_PERSON]: {kind: "int", min: 1, max: 1000000},
    [SETTING_COIN_MAX_PER_RUN]: {kind: "int", min: 1, max: 100000000},
    [SETTING_COIN_VERIFY_MAX_AGE]: {kind: "int", min: 2, max: 720},
    [SETTING_COIN_VERIFY_MEMBER_BUDGET]: {kind: "int", min: 0, max: 100000},
    [SETTING_ENGAGEMENT_SYNC_ENABLED]: {kind: "boolean"},
    [SETTING_ENGAGEMENT_SCHEDULE]: {kind: "schedule", min: 900},
    [SETTING_ENGAGEMENT_DAILY_BUDGET]: {kind: "int", min: 0, max: 100000},
    // The deletion check (ADR-053, read by amplify-jobs). Its budget is capped again by each API's own.
    [SETTING_RECHECK_ENABLED]: {kind: "boolean"},
    [SETTING_RECHECK_SCHEDULE]: {kind: "schedule", min: 60},
    [SETTING_RECHECK_INTERVAL]: {kind: "int", min: 1, max: 10080},
    [SETTING_RECHECK_WINDOW_DAYS]: {kind: "int", min: 1, max: 90},
    [SETTING_RECHECK_MAX_PER_RUN]: {kind: "int", min: 1, max: 1000},
    [SETTING_RECHECK_DAILY_BUDGET]: {kind: "int", min: 0, max: 100000},
    // Housekeeping (V029, read by amplify-jobs): the same ranges the SQL functions accept.
    [SETTING_HOUSEKEEPING_NATIVE_INTENT_DAYS]: {kind: "int", min: 2, max: 365},
    [SETTING_HOUSEKEEPING_API_USAGE_DAYS]: {kind: "int", min: 30, max: 730},
    [SETTING_HOUSEKEEPING_SYNC_CURSOR_DAYS]: {kind: "int", min: 30, max: 730},
    [SETTING_HOUSEKEEPING_BATCH_ROWS]: {kind: "int", min: 100, max: 50000},
    [SETTING_NATIVE_REPOST_DEFAULT]: {kind: "boolean"},
    // LinkedIn's development tier allows 500 app posts a day; amplify-jobs' configurables cap these again.
    [SETTING_MAX_POSTS_PER_DAY]: {kind: "int", min: 0, max: 10000},
    [SETTING_MAX_POSTS_PER_HOUR]: {kind: "int", min: 0, max: 10000},
    [SETTING_SPREAD_MINUTES]: {kind: "int", min: 0, max: 1440},
    [SETTING_PUBLISH_GAP_MINUTES]: {kind: "int", min: 0, max: 1440},
    [SETTING_REACH_ENABLED]: {kind: "boolean"},
    [SETTING_REACH_SCHEDULE]: {kind: "schedule", min: 3600},
    [SETTING_REACH_WINDOW_DAYS]: {kind: "int", min: 1, max: 90},
    [SETTING_MIN_GROUP_SIZE]: {kind: "int", min: 1, max: 100}
};

# The business numbers the PO team changes on Amplify Admin (`GET/PUT /po/settings`): the own-post rules and the tag
# limit. Switches, schedules and the Coins rule (`coin.block_points`, `coin.block_coins`, `coin.month_threshold_points`,
# `coin.conversion_day`)
# stay with admins (`PUT /admin/settings`, which can change these too): one PO must not be able to change what every
# employee is paid, or how often, on their own (threat model 18.6).
final readonly & string[] PO_SETTINGS = [SETTING_OWN_POST_WEEKLY_LIMIT, SETTING_OWN_POST_MIN_LENGTH,
    SETTING_OWN_POST_REQUIRED_TEXT, SETTING_OWN_POST_MAX_PHOTOS, SETTING_MENTION_MAX_PER_POST];

# Keys whose change is pushed to the scheduler.
final readonly & string[] SCHEDULE_SETTINGS = [SETTING_RUN_SCHEDULE, SETTING_RUN_ENABLED, SETTING_MAINTENANCE_SCHEDULE,
    SETTING_ENGAGEMENT_SYNC_ENABLED, SETTING_ENGAGEMENT_SCHEDULE, SETTING_COIN_CONVERSION_DAY,
    SETTING_COIN_WALLETS_ENABLED, SETTING_COIN_VERIFICATION_ENABLED,
    SETTING_REACH_ENABLED, SETTING_REACH_SCHEDULE, SETTING_RECHECK_ENABLED, SETTING_RECHECK_SCHEDULE];

# Whether a key is listed: every editable key, plus the read-only ones the admin screen shows. Seeded keys nobody
# reads yet (an old `coin.*` placeholder, for example) stay out.
#
# + key - Setting key
# + return - True when listed
isolated function isVisibleSetting(string key) returns boolean =>
    key != SETTING_EXTERNAL_SHARE_DAILY_LIMIT && (!key.startsWith("coin.") || EDITABLE_SETTINGS.hasKey(key));

# Loads the typed settings; unknown or malformed values fall back to the defaults.
#
# + return - Settings, or an error when the database can't be read
isolated function loadSettings() returns Settings|error {
    decimal now = time:monotonicNow();
    int generation;
    lock {
        [Settings, decimal]? hit = settingsCache.entry;
        if hit is [Settings, decimal] && now - hit[1] < settingsCacheSeconds {
            return hit[0].clone();
        }
        generation = settingsCache.generation;
    }
    Settings fresh = check freshSettings();
    cacheSettings(fresh, now, generation);
    return fresh;
}

# Reads the settings from the database, skipping the cache. SchedulerSync uses it: it must push what was
# committed, not what a reader cached a moment before the commit.
#
# + return - Settings, or an error when the database can't be read
isolated function freshSettings() returns Settings|error => settingsOf(check settingRows());

# Caches settings read under `generation`, unless a save on this replica bumped it meanwhile: rows read
# before that commit must not land in the cache after `forgetSettings` cleared it.
#
# + settings - Settings read
# + readAt - Monotonic time of the read
# + generation - Cache generation when the read started
isolated function cacheSettings(Settings settings, decimal readAt, int generation) {
    lock {
        if generation == settingsCache.generation {
            settingsCache.entry = [settings.clone(), readAt];
        }
    }
}

# Drops the cached settings (after this replica saves a change).
isolated function forgetSettings() {
    lock {
        settingsCache.entry = ();
        settingsCache.generation += 1;
    }
}

# Settings cache lifetime, seconds (M11 load test: one settings query per request was a quarter of the
# read path). Other replicas see a change, kill switches included, within this time. 0 = no cache.
configurable decimal settingsCacheSeconds = 5;

# The settings cache: the entry and a generation every `forgetSettings` bumps.
type SettingsCache record {|
    # Settings and the monotonic time they were read
    [Settings, decimal]? entry;
    # Bumped by every local save
    int generation;
|};

isolated SettingsCache settingsCache = {entry: (), generation: 0};

# Typed settings from rows.
#
# + rows - Rows
# + return - Settings
isolated function settingsOf(store:Setting[] rows) returns Settings {
    Settings s = {};
    foreach store:Setting row in rows {
        json v = row.value;
        match row.key {
            SETTING_TOP_N => {
                s.topN = v is int && v > 0 ? v : s.topN;
            }
            SETTING_TOP_SCOPE => {
                s.topScope = v == "ALL" ? "ALL" : "MONTH";
            }
            SETTING_TOP_MIN_POINTS => {
                s.topMinPoints = v is int && v >= 0 ? v : s.topMinPoints;
            }
            SETTING_TEAM_VISIBILITY => {
                s.teamVisibility = v == "COMPANY" ? "COMPANY" : "TEAM";
            }
            SETTING_WINDOW_DAYS => {
                s.defaultWindowDays = v is int && v > 0 ? v : s.defaultWindowDays;
            }
            SETTING_SLA_HOURS => {
                s.reviewSlaHours = v is int && v > 0 ? v : s.reviewSlaHours;
            }
            SETTING_POSTS_WINDOW => {
                s.postsWindowDays = v is int && v > 0 ? v : s.postsWindowDays;
            }
            SETTING_REMINDER_DAYS => {
                s.reminderDays = v is int && v > 0 ? v : s.reminderDays;
            }
            SETTING_SHARING_ENABLED => {
                s.sharingEnabled = v != false;
            }
            SETTING_ANNOUNCEMENTS_ENABLED => {
                s.announcementsEnabled = v != false;
            }
            SETTING_OWN_POST_WEEKLY_LIMIT => {
                s.ownPostWeeklyLimit = v is int && v >= 0 ? v : s.ownPostWeeklyLimit;
            }
            SETTING_OWN_POST_MIN_LENGTH => {
                s.ownPostMinLength = v is int && v >= 0 ? v : s.ownPostMinLength;
            }
            SETTING_OWN_POST_REQUIRED_TEXT => {
                s.ownPostRequiredText = v is string ? v.trim() : s.ownPostRequiredText;
            }
            SETTING_OWN_POST_MAX_PHOTOS => {
                // One rule for a stored value outside 0 to 20 (set in the database; PUT refuses it): clamp it.
                s.ownPostMaxPhotos = v is int ? int:max(0, int:min(v, linkedin:PHOTOS_MAX)) : s.ownPostMaxPhotos;
            }
            SETTING_MENTION_MAX_PER_POST => {
                // A stored value outside 1 to 20 (set in the database; PUT refuses it) is clamped, as photos are.
                s.mentionMaxPerPost = v is int ? int:max(1, int:min(v, MENTION_MAX_PER_POST_LIMIT))
                    : s.mentionMaxPerPost;
            }
            SETTING_COIN_BLOCK_POINTS => {
                s.coinBlockPoints = v is int && v > 0 ? v : s.coinBlockPoints;
            }
            SETTING_COIN_BLOCK_COINS => {
                decimal? blockCoins = coinAmountOf(v);
                s.coinBlockCoins = blockCoins is decimal ? blockCoins : s.coinBlockCoins;
            }
            SETTING_COIN_MONTH_THRESHOLD => {
                s.coinMonthThreshold = v is int && v > 0 ? v : s.coinMonthThreshold;
            }
            SETTING_COIN_CONVERSION_DAY => {
                s.coinConversionDay = v is int && v >= 1 && v <= scoring:LAST_CONVERSION_DAY ? v : s.coinConversionDay;
            }
            SETTING_COIN_WALLETS_ENABLED => {
                s.coinWalletsEnabled = v == true;
            }
            SETTING_COIN_VERIFICATION_ENABLED => {
                s.coinVerificationEnabled = v == true;
            }
            SETTING_COIN_MAX_PER_PERSON => {
                s.coinMaxPerPerson = v is int && v > 0 ? v : s.coinMaxPerPerson;
            }
            SETTING_COIN_MAX_PER_RUN => {
                s.coinMaxPerRun = v is int && v > 0 ? v : s.coinMaxPerRun;
            }
            SETTING_COIN_VERIFY_MAX_AGE => {
                s.coinVerifyMaxAgeHours = v is int && v > 0 ? v : s.coinVerifyMaxAgeHours;
            }
            SETTING_COIN_VERIFY_MEMBER_BUDGET => {
                s.coinVerifyMemberBudget = v is int && v >= 0 ? v : s.coinVerifyMemberBudget;
            }
            SETTING_RUN_SCHEDULE => {
                s.runSchedule = v is string && scheduler:checkSchedule(v) is () ? v : s.runSchedule;
            }
            SETTING_RUN_ENABLED => {
                s.runEnabled = v != false;
            }
            SETTING_MAINTENANCE_SCHEDULE => {
                s.maintenanceSchedule = v is string && scheduler:checkSchedule(v) is () ? v : s.maintenanceSchedule;
            }
            SETTING_ENGAGEMENT_SYNC_ENABLED => {
                s.engagementSyncEnabled = v == true;
            }
            SETTING_ENGAGEMENT_SCHEDULE => {
                s.engagementSchedule = v is string && scheduler:checkSchedule(v) is () ? v : s.engagementSchedule;
            }
            SETTING_ENGAGEMENT_DAILY_BUDGET => {
                s.engagementDailyBudget = v is int && v >= 0 ? v : s.engagementDailyBudget;
            }
            SETTING_RECHECK_ENABLED => {
                s.recheckEnabled = v != false;
            }
            SETTING_RECHECK_SCHEDULE => {
                s.recheckSchedule = v is string && scheduler:checkSchedule(v) is () ? v : s.recheckSchedule;
            }
            SETTING_NATIVE_REPOST_DEFAULT => {
                s.nativeRepostDefault = v == true;
            }
            SETTING_MAX_POSTS_PER_DAY => {
                s.maxPostsPerDay = v is int && v >= 0 ? v : s.maxPostsPerDay;
            }
            SETTING_MAX_POSTS_PER_HOUR => {
                s.maxPostsPerHour = v is int && v >= 0 ? v : s.maxPostsPerHour;
            }
            SETTING_SPREAD_MINUTES => {
                s.spreadMinutes = v is int && v >= 0 ? v : s.spreadMinutes;
            }
            SETTING_PUBLISH_GAP_MINUTES => {
                s.publishGapMinutes = v is int && v >= 0 ? v : s.publishGapMinutes;
            }
            SETTING_REACH_ENABLED => {
                s.reachEnabled = v == true;
            }
            SETTING_REACH_SCHEDULE => {
                s.reachSchedule = v is string && scheduler:checkSchedule(v) is () ? v : s.reachSchedule;
            }
            SETTING_REACH_WINDOW_DAYS => {
                s.reachWindowDays = v is int && v > 0 && v <= 90 ? v : s.reachWindowDays;
            }
            SETTING_MIN_GROUP_SIZE => {
                s.minGroupSize = v is int && v > 0 ? v : s.minGroupSize;
            }
        }
    }
    return s;
}

# Checks one admin change.
#
# + key - Key
# + value - New value
# + return - `()` when valid, else `[code, detail]`
isolated function checkSettingChange(string key, json value) returns [string, string]? {
    if isSwitchedOffSetting(key) {
        return [UNKNOWN_SETTING, string `${key} can't be changed here`];
    }
    SettingRule? rule = EDITABLE_SETTINGS[key];
    if rule is () {
        return [UNKNOWN_SETTING, string `${key} can't be changed here`];
    }
    match rule.kind {
        "int" => {
            if value !is int || value < rule.min || value > rule.max {
                return [INVALID_SETTING, string `${key} must be a whole number from ${rule.min} to ${rule.max}`];
            }
        }
        "coins" => {
            decimal? c = coinAmountOf(value);
            if c is () || c > <decimal>rule.max {
                return [INVALID_SETTING,
                    string `${key} must be a number of Coins from 0.01 to ${rule.max}, with at most 2 decimal places`];
            }
        }
        "boolean" => {
            if value !is boolean {
                return [INVALID_SETTING, string `${key} must be true or false`];
            }
        }
        "text" => {
            if value !is string || value.trim().length() > rule.max {
                return [INVALID_SETTING, string `${key} must be text of at most ${rule.max} characters`];
            }
        }
        "schedule" => {
            if value !is string {
                return [INVALID_SETTING, string `${key} must be a schedule string`];
            }
            string? problemOf = scheduler:checkSchedule(value, rule.min);
            if problemOf is string {
                return [INVALID_SETTING, string `${key} ${problemOf}`];
            }
        }
        _ => {
            if value !is string || rule.values.indexOf(value) is () {
                return [INVALID_SETTING, string `${key} must be one of ${string:'join(", ", ...rule.values)}`];
            }
        }
    }
    return ();
}

# A Coin amount from a stored or sent JSON value: more than 0 with at most `scoring:COIN_PLACES` decimal places.
#
# + value - JSON number (an int or a decimal; a float is taken only when it is exactly such an amount)
# + return - The amount, or `()` when the value is not one
isolated function coinAmountOf(json value) returns decimal? {
    decimal d;
    if value is int {
        d = <decimal>value;
    } else if value is decimal {
        d = value;
    } else if value is float {
        decimal|error parsed = decimal:fromString(value.toString());
        if parsed is error {
            return ();
        }
        d = parsed;
    } else {
        return ();
    }
    return scoring:isCoinAmount(d) ? d : ();
}
