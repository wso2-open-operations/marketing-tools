# Seed

Reference data applied after the migrations, tracked in `schema_version` (in the Amplify schema) like them (`S###__name.sql`).
Every insert is `ON CONFLICT DO NOTHING`, so an admin's later change is never overwritten.

- `S001__point_rules.sql`: the first proposal, effective from the epoch: REPOST 5, REPOST_COMMENTARY 12, SHARE 5,
  SHARE_COMMENTARY 12, OWN_POST 20, OWN_POST_AMPLIFIED 40. Kept for awards made before 2026-10-19.
- `S005__point_rules_pilot.sql`: the pilot values from the business, effective 2026-10-19: SHARE 2 (phase 1, the
  Amplify button), REPOST 2 and REPOST_COMMENTARY 5 (phase 4, native reposts tracked from LinkedIn), OWN_POST 10
  and OWN_POST_AMPLIFIED 25 (phase 3, 10 + the 15 bonus). No SHARE_COMMENTARY: no phase uses it. Likes/comments
  (phase 4) and Amplify Challenge entry/winner (PO adjustments for now) aren't rules yet.
- `S006__point_rules_all_values.sql`: adds the rules the platform prices for later phases, effective 2026-10-19: SHARE_COMMENTARY 5, REACTION 1, COMMENT 1, CHALLENGE_ENTRY 10, CHALLENGE_WINNER 25.
- `S007__top_scope_setting.sql`: `leaderboard.top_scope = WEEK` (ADR-037), what the Celebrate top three covers; S009 moves it to MONTH. An admin can set `ALL`.
- `S002__categories.sql`: placeholder categories until Marketing confirms them.
- `S003__app_settings.sql`: `leaderboard.top_n = 3`, `team.visibility = TEAM`, `campaign.default_window_days = 30`,
  `po.review_sla_hours = 48`, `posts.window_days = 14`, `connection.reminder_days = 7`,
  `connection.token_grace_days = 5`, `audit.retention_months = 60`, kill switches `sharing.enabled`,
  `announcements.enabled`.
- `S004__scheduler_settings.sql`: `run.schedule = @every 5m`, `run.enabled = true`,
  `maintenance.schedule = 0 2 * * *` (UTC), pushed to the scheduler by amplify-api (ADR-026).
- `S008__token_grace_one_day.sql`: moves `connection.token_grace_days` from 5 to 1 (ADR-002). S003 can't be edited once applied; V016 does the same for databases that already have the 5.
- `S009__top_scope_month.sql`: moves `leaderboard.top_scope` from WEEK to MONTH (ADR-037 amended). S007 can't be edited once applied. It changes WEEK to MONTH whoever set it, so an admin's WEEK becomes MONTH on its first run; an admin value of ALL is kept.
- `S010__top_min_points_setting.sql`: `leaderboard.top_min_points = 100`, the points needed in the month to qualify for the Celebrate top three (ADR-037); an admin can change it.
- `S011__external_share_daily_limit.sql`: `external_share.daily_limit = 3`, the own posts one employee may submit per UTC day (phase 3; 0 = no limit); the PO team decides the number, and an admin can change it.
- `S012__coin_settings.sql`: the Coins settings, `coin.block_points = 100`, `coin.block_coins = 10`, `coin.schedule = "MONTHLY"` and `coin.wallets_enabled = false` (phase 2: automatic conversion, wallets off until the WSO2 Coins API exists); an admin changes the rate, the schedule and the switch (`PUT /admin/settings`; the PO team cannot, threat model 18.6).
- `S013__engagement_sync_settings.sql`: the Community Management engagement sync (V025), `engagement.sync_enabled = false`, `engagement.schedule = "0 */2 * * *"` and `engagement.daily_call_budget = 450` (calls per UTC day across runs).
- `S014__coin_caps.sql`: the Coins safety caps for the automatic conversion (V026, ADR-048), `coin.max_coins_per_person = 500` (one person in one period) and `coin.max_coins_per_run = 50000` (one period, everyone together). Since the monthly rule (S025, V043) the one-time catch-up and its cutover month count as one period for both caps (shared budget); within a bucket the person cap truncates, and someone a cap leaves nothing for waits for a later run or a raised cap (their points are kept, never closed). Admins change them.
- `S017__housekeeping_settings.sql`: the housekeeping ages and batch (V029), `housekeeping.native_intent_days = 7`, `housekeeping.api_usage_days = 90`, `housekeeping.sync_cursor_days = 180`, `housekeeping.batch_rows = 5000`; admins change them (amplify-api validates the V029 ranges). S015/S016 are left for other open branches.
- `S020__own_post_settings.sql`: the rules for own posts written in Amplify (V033, ADR-051), `own_post.weekly_limit = 3` (posts that didn't fail in any 7 days; 0 = no limit), `own_post.min_length = 50` (characters; 0 = no minimum) and `own_post.required_text = ""` (text every post must contain, for example `#ChoreoLabs`; empty = none). The PO team changes them. `external_share.daily_limit` (S011) is no longer read. S018/S019 are left for other open branches.
- `S021__own_post_photo_settings.sql`: `own_post.max_photos = 5`, the most photos on one own post (V036; LinkedIn takes up to 20; 0 = photos are off). The PO team changes it.
- `S022__deletion_check_settings.sql`: the deletion check (ADR-053, amplify-jobs `POST /engagement/recheck`), `engagement.recheck_enabled = true`, `engagement.recheck_schedule = "@every 15m"`, `engagement.recheck_interval_minutes = 30`, `engagement.recheck_window_days = 7`, `engagement.recheck_max_per_run = 40` and `engagement.recheck_daily_call_budget = 300` (LinkedIn calls per API per UTC day, below each API's own budget). Admins change them.
- `S023__mention_settings.sql`: `mention.max_per_post = 5`, the most people or pages one post or one repost's thoughts may tag (ADR-052 amendment 2026-12-14; 1 to 20). The PO team changes it.
- `S024__coin_verification_setting.sql`: `coin.verification_enabled = false` (ADR-048 amendment 2026-12-14): no pre-coin verification on LinkedIn; HELD points convert and a PO reverses a post found deleted. Admins change it.
- `S025__monthly_coins_settings.sql`: the monthly Coins rule (ADR-048 amendment 2026-12-18, V043), `coin.month_threshold_points = 100` (a month's points must reach it to convert; then all of them do) and `coin.conversion_day = 5` (the day of the next month, 00:00 UTC, the month is decided; the runs to the 28th finish it). Nothing carries over between months. `coin.schedule` is no longer read. Admins change them.

- `S015__coin_verify_settings.sql`: pre-coin verification (V027, ADR-048 amendment), `coin.verify_max_age_hours = 48` (an engagement row converts only when its LinkedIn activity was seen this recently) and `coin.verify_member_daily_call_budget = 1000` (reads with employees' own tokens per UTC day). Admins change them.

- `S019__phase4_sharing_settings.sql`: phase 4 sharing settings, admin-editable: `sharing.native_repost_default = false` (in `GET /me` config), and the posting limits amplify-jobs reads each run, `sharing.max_posts_per_day = 450`, `sharing.max_posts_per_hour = 60`, `sharing.spread_minutes = 120`, `sharing.publish_gap_minutes = 10` (0 turns the last three off; the jobs configurables stay the hard ceilings). S015-S018 are left for other open branches.

- `S016__reach_settings.sql`: post reach (V028) and the reports, `reach.enabled = false`, `reach.schedule = "30 3 * * *"`, `reach.window_days = 30` (in-app shares of the last N days are measured) and `dashboards.min_group_size = 5` (a location with fewer people is merged into "Other"). Admins change them.

## Rules

- Never edit an applied seed: the runner compares checksums and stops. To change a seeded value, add a new seed (S011 and up) that sets it, and a migration when databases that already hold the old value need it too (S008 with V016 is the example).
- Every insert is `ON CONFLICT DO NOTHING`, so an insert never overwrites a value an admin changed. S008 and S009 are updates: each changes its setting only while it holds the old value (`token_grace_days` 5, `top_scope` WEEK), whether that value was the seed's or an admin's.
- Seeds apply after all migrations, in number order, each in its own transaction. The runner (`../main.bal`) lists them from `seedDir`.
- Files must match `S###__snake_name.sql`.
