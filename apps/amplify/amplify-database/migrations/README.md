# Migrations

Forward-only, versioned: `V001__schema_and_extensions.sql` … `V033__own_posts_in_amplify.sql` (V032 is on another open branch). Lowercase snake_case
after `__`. The runner is `../main.bal`; see `../README.md` for settings and how a run works. Never edit an applied script (the runner compares checksums and stops); add a new version. One exception, once: V001-V020 and S001-S010 were rewritten for ADR-043 on 2026-11-02 and the dev database reinstalled.

## Scripts

| Script | What |
| --- | --- |
| V001 | Checks the schema exists and installs `citext` + `pg_trgm`. Creates no roles and no schema (ADR-043) |
| V002 | `identity_employee`; `campaign_category`, `campaign`, `campaign_tag`, `campaign_v` |
| V003 | `member_connection`, `provider_token` (daily partitions), `oauth_state`, `member_connection_v`, `config_int_setting` |
| V004 | `share_request`, `engagement`, `engagement_verification`, `share_request_v`, `engagement_v` |
| V005 | `external_share` (C4, C5) + `external_share_v` |
| V006 | `point_rule`, `points_ledger` (column-level settlement grant, no PAID in phase 1) |
| V007 | `standing`, `standing_version`, `employee_points_monthly`, `campaign_participation` |
| V008 | `announcement` + view, `outbox`, `idempotency_key`, `audit_log` (monthly partitions), `app_setting` |
| V009 | Partition upkeep (`SECURITY DEFINER`): create ahead, token drop rule, audit retention, outbox purge, `run_partition_maintenance()` |
| V010 | Recognition upkeep: `apply_ledger_entry`, one-UPDATE `rerank`, `rebuild` |
| V011 | `announcement.chat_thread_name` (thread Chat returned, M6a; unused since ADR-047); `announcement_v` recreated |
| V012 | Recognition writers serialized (advisory lock in `apply_ledger_entry`/`rerank`/`rebuild`); upkeep functions `lock_timeout = 5s` + one upkeep at a time ([doc](../../docs/migrations/2026-10-17-v012-recognition-lock-maintenance-timeout.md)) |
| V013 | dashboard indexes (the 30 s `idle_in_transaction_session_timeout` is sent as a startup option, ADR-043); dashboard indexes `points_ledger (created_at)`, `share_request (failed_at)`; lock-order comments on the V012 recognition functions ([doc](../../docs/migrations/2026-10-17-v013-idle-timeout-dashboard-indexes.md)) |
| V014 | the `scoring_point_rule` and `scoring_points_ledger` action checks accept every action the platform prices: adds `REACTION`, `COMMENT`, `CHALLENGE_ENTRY`, `CHALLENGE_WINNER` (nothing awards them yet; later phases need no schema change) |
| V015 | `connection_linkedin_consent`: the Link Me decision, `CONSENTED` or `DECLINED`, with the optional LinkedIn profile URL a person who declined typed. Private like the member URN: nothing for `amplify_readonly` |
| V016 | drops a token day's partition 1 day after its last token expires, not 5: moves `connection.token_grace_days` from 5 to 1 (ADR-002), for a database that still holds the old default |
| V017 | *(removed: it only held role grants, ADR-043; the number is left unused)* |
| V018 | `identity_erase_employee(p_employee_id, p_actor, p_reason)`: the one audited way to erase an employee's personal data; the leaver sweep and the manual runbook both call it (ADR-040) |
| V019 | `campaign.resource_url` check also accepts the local stack's one http dev origin, `http://localhost:19091/...` (the app's `campaignLinkOrigins` stays the production policy; `image_url` stays https only) |
| V020 | `identity_employee_alias`: a re-created Asgardeo account (new `sub`, same email) maps to the person's first employee id, so history keeps one key (ADR-041) |
| V021 | `scoring_points_ledger_guard` and `audit_log_guard` triggers: the ledger changes only its settlement columns and is never deleted; the audit log is never changed or deleted (ADR-043 compensating control) |
| V022 | `announcement.attempted_at` (nullable `timestamptz`): saved before jobs calls Novera, so an attempt that may have reached Novera is never sent again automatically; the admin retry clears it (ADR-047) |
| V024 | `external_sharing_external_share.note` (nullable, 1 to 500 characters): the employee's note for the reviewer. Recreates the view (it expanded `es.*` at creation) and redefines `identity_erase_employee` so erasure clears the note. V023 is left for open PR #271 |
| V025 | The page connection and the engagement sync: `connection_org_connection` (token pointers into `connection_provider_token` with `owner_type` ORG, `revoked_at` keeps no token), `sharing_sync_cursor` (per post and endpoint, or per page for share notifications), `sharing_api_usage` (Community Management calls per UTC day), `sharing_native_intent` (a "Repost on LinkedIn" click and when the sync saw the reshare). Widens `sharing_engagement.action` to `REACTION` and `COMMENT`. `identity_erase_employee` unchanged: the new tables hold pseudonymous ids, URNs of posts and pages and counters only |
| V026 | Automatic Coins conversion (ADR-048): drops V006's `points_ledger_no_paid_phase1_ck`, adds `points_ledger_paid_coin_ck` (a PAID row names its `coin_reference`) and makes a PAID row final in the V021 guard; `scoring_coin_wallet` (one captured wallet per employee), `scoring_coin_run` (one per period, unique), `scoring_coin_issue` (per employee per run: points and carry in, Coins, carry out, our `CNV-` reference, the service's transfer reference, `PENDING`/`SENT`/`FAILED`/`UNKNOWN`/`SKIPPED_NO_WALLET`; whole blocks enforced by a check). `identity_erase_employee` also deletes the captured wallet (`coinWallets`) |
| V027 | Pre-coin verification (ADR-048 amendment): `scoring_points_ledger.verification` (`VERIFIED`, `REMOVED`, `UNVERIFIABLE`, `PO_CLEARED`), `verified_at`, `verification_reason` (UNVERIFIABLE only), with checks; `points_ledger_verify_idx` over the engagement rows the conversion could take; the V026 guard also lets the three columns change (a PAID row stays final); `sharing_api_usage.provider_api` also accepts `SHARE_ON_LINKEDIN` (member-token reads). `identity_erase_employee` unchanged |
| V028 | Post reach and the SLT reports (#1781, #1780): `connection_member_analytics` (one Reach connection per employee, consent through the Community Management app to `r_member_postAnalytics`; token pointers, no revoked state: disconnect deletes the row), `connection_provider_token.owner_type` also `MEMBER_ANALYTICS`, `connection_oauth_state.purpose` (`CONNECT`/`PAGE`/`REACH`; page states issued before it become `PAGE`), `sharing_engagement_metric` (per engagement and UTC day: post URN, impressions, members reached, `fetched_at`). `identity_erase_employee` also deletes the Reach connection and its tokens (`reachConnections`); the readings stay (pseudonymous). V027 belongs to another branch |
| V029 | Housekeeping of the phase 2-4 working tables (`SECURITY DEFINER`, `lock_timeout` 5 s, private): `sharing_prune_native_intent(days, limit)` (detected, or never found, older than `days`), `sharing_prune_api_usage(days, limit)` (UTC days older than `days`), `sharing_prune_sync_cursor(days, limit)` (post cursors not moved for `days`; the page's SHARE_NOTIFICATIONS cursor stays). Each deletes at most `limit` rows (`FOR UPDATE SKIP LOCKED`) and returns the count; amplify-jobs calls them from the daily maintenance pass. V028 is left for another open branch |
| V030 | Remove invalid activity (ADR-010 amendment 2026-11-26): `scoring_points_ledger.removal_reason` (reversal rows only, `DUPLICATE`/`NOT_A_REAL_REPOST`/`SPAM`/`OTHER`; fixed on insert by the V021/V026 guard), `sharing_engagement.invalidated_at` + `invalid_reason` (both or neither); `sharing_engagement_v` recreated with status `INVALID` first, so dashboards (`ACTIVE`) leave a removed engagement out. Erasure unchanged |
| V031 | A removed LinkedIn connection releases its member URN: `member_connection_member_uk` becomes a partial unique index over `removed_at IS NULL` (same name, so the API still answers `MEMBER_ALREADY_LINKED`). Before, after Remove Connection nobody else could link that LinkedIn account. The removed row and its audit stay. V027-V030 are taken by other open branches |
| V043 | Monthly Coins rule (ADR-048 amendment 2026-12-18): `scoring_coin_issue.rule` (`BLOCKS` for every earlier issue, `MONTHLY_THRESHOLD` from now on); `coin_issue_blocks_ck` keeps V034's whole-block check for `BLOCKS` and, for `MONTHLY_THRESHOLD`, requires no carry in or out and Coins at most the month's points at the rate (truncated to whole cents; a cap may send less). A closed month's unconverted rows are marked `coin_reference = 'EXP-YYYY-MM'` (no new column) and indexed (`points_ledger_expired_idx`). The one-time catch-up: `rule = 'CATCH_UP'` (an old carry as `carry_in`, Coins at most points + carry at the rate), `scoring_coin_run.covers_before` and period `CATCHUP` (one run, the cutover), earlier points left unconverted marked `EXP-EARLIER`. V040 is left unused; V041/V042 came with #347 |

## Rules

Every script runs as the login user; no script creates, grants to or switches to a role. No script names a schema: the runner puts it first on the `search_path`, and `SECURITY DEFINER` functions use `SET search_path FROM CURRENT`. Table names are `<context>_<name>`, and a name that repeats its context isn't doubled (`audit_log`).
Enums are `text` + `CHECK`. No `?` anywhere in a script (the JDBC driver treats it as a bind marker).
The runner stops on a `.sql` file whose name doesn't match `V###__snake_name.sql` and on two scripts with
the same number, so a misnamed script can't be skipped without a word.

## Dry run

Dry run (`dryRun=true`): connects, reads `schema_version` (in the Amplify schema) when it exists (it creates nothing; without it every script is pending),
logs each script as `PENDING`, `APPLIED` or `CHANGED`, applies nothing, and fails when an applied script was changed.
