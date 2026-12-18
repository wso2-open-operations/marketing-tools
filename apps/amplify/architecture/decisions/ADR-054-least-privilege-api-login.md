# ADR-054: A least-privilege database login for amplify-api

Status: Accepted (2026-12-16)

## Context

ADR-043 (one owner login, one schema, no roles; the DBA would grant no roles) made every component connect as the
login that owns every table. That removed the per-role grants of the 30 Oct security review (V017: the API lost
UPDATE on tokens), and the threat model v0.6 review (8 Dec) raised **AMP-R16**: a compromised amplify-api, or anyone
holding its password, can disable or drop the V021 ledger and audit triggers, `TRUNCATE` the ledger, mark points PAID
or rewrite any row, and phase 2 keeps the Coins issue state in the same database. amplify-api is the only component
reachable from outside the cell (through the API proxy), so it is the one to narrow first. The DBA already created a
separate user for the scheduler (`amplify_scheduler_stg_user`), so one more login per environment is possible.

## Decision

1. **amplify-api connects as its own login** (`amplify_api_<env>_user`), created by the DBA with nothing beyond LOGIN
   and not a member of the owner. The migrate task and amplify-jobs keep the owner login.
2. **V040 `db_grant_api_login(login)`** (owner only, revoked from PUBLIC) grants it. The migrate task calls it after
   every run when `apiLogin` (`BAL_CONFIG_VAR_APILOGIN`) is set, in one statement under the migrate lock. It starts
   from nothing (REVOKE, then GRANT), so tables a later migration adds are granted and a grant removed from the
   function is removed from the database. It refuses the owner, a missing login, a login with any attribute beyond
   LOGIN, or a member of the owner.
3. **What it grants.** Default per table: SELECT, INSERT, UPDATE, DELETE; views SELECT; partitions only through their
   parent. Narrower where only the worker or the migrate task writes:

   | Table | API login gets | Why |
   | --- | --- | --- |
   | `connection_provider_token` | SELECT, INSERT, DELETE | Re-sealing (UPDATE) is the worker's |
   | `scoring_points_ledger` | SELECT, INSERT, UPDATE of `status`, `status_changed_at`, `verification`, `verified_at`, `verification_reason` | Only the Coins conversion (jobs) sets `paid_at`/`coin_reference`: the API can't mark points PAID |
   | `audit_log` | SELECT, INSERT | Append-only |
   | `scoring_coin_run`, `scoring_coin_issue` | SELECT | Written by the Coins conversion |
   | `messaging_outbox` | SELECT, INSERT, UPDATE | The worker purges |
   | `schema_version` | nothing | The migrate task's own |

   EXECUTE only on `recognition_apply_ledger_entry` and `recognition_rerank` (every ledger insert) and
   `config_int_setting` (connection views). Never ownership, CREATE on the schema, TRUNCATE, TRIGGER or REFERENCES;
   the erase, maintenance and partition functions stay revoked from PUBLIC.
4. **A new table** gets the default grants. One the API must not fully write goes on the narrowed list in
   `db_grant_api_login` (a later migration replaces the function).

## Consequences

- A compromised amplify-api can no longer run DDL, `TRUNCATE`, touch the triggers, update tokens, mark points PAID,
  change or delete audit rows, write Coins issues, delete outbox rows or call the erase and maintenance functions.
  It keeps the reads and writes the API needs, and every write stays audited.
- amplify-jobs still holds the owner login (AMP-R16 for the worker stays open): it isn't reachable from outside, but a
  compromised worker keeps owner rights. A third login is the next step if the threat model asks for it.
- **Per environment:** the DBA creates the login and grants CONNECT; the migrate task runs with `apiLogin`;
  amplify-api gets `DBUSER`, `DBPASSWORD` (secret) and `DBSCHEMA` = the owner's schema. `checks/d4_api_login.sql`
  confirms it. **Rollback:** point amplify-api back at the owner login; nothing else depends on the API login.
- Until the login exists in an environment, `apiLogin` stays empty and amplify-api uses the owner login as before.

## Verification

- `amplify-database/tests/v040_test.bal`: refusals of bad logins; as the API login, the grants above, a PO correction
  (ledger insert with the recognition functions), and refused `TRUNCATE`, trigger changes, `CREATE TABLE` and PAID.
- The domain integration tests with `AMPLIFY_IT_API_USER` set run every `api()` path as the API login: 263 passing,
  no permission errors.
- `checks/d4_api_login.sql`: 12 checks, all OK on the local database.

## Links

- [V040__api_login_grants.sql](../../amplify-database/migrations/V040__api_login_grants.sql)
- [d4_api_login.sql](../../amplify-database/checks/d4_api_login.sql)
- ADR-040 (erasure, token grants), ADR-043 (single login), threat model v0.6 AMP-R16
