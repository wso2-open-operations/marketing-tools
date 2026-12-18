# amplify-database

Amplify DB Migrate: the migration runner that builds the Amplify PostgreSQL database. It is a Ballerina job (Choreo Manual Task, Compose one-shot), not a service. It has no endpoint.

## What it is and how it is triggered

The runner starts, applies what is pending, and exits. Nothing calls it while it runs.

- Compose: the `amplify-db-migrate` one-shot runs it before amplify-api and amplify-jobs start. `make seed` reruns it.
- Choreo: run the Manual Task from the console on each deploy (`docs/runbooks/choreo-deploy.md`).

It connects as the owner login (`dbUser`; staging `amplify_stg_user`) and puts one schema first on the `search_path` (`dbSchema`, default the user name). That login owns every object; the migrate task and amplify-jobs connect as it (ADR-043). amplify-api connects as a second, least-privilege login the DBA creates (AMP-R16), which this runner grants after every run (`apiLogin`, V040). The DBA creates the login, the schema and the extensions before the first run (`local/db-init/10-amplify-dba-setup.sh` does it locally). The server must be PostgreSQL 15 or later; the runner checks this before any script runs (ADR-044).

## What a run does

1. Lists `migrations/` (`V###__snake_name.sql`), then `seed/` (`S###__snake_name.sql`). A `.sql` file whose name does not match, or two scripts with the same number, stop the run.
2. Creates `schema_version` in the Amplify schema once (version, kind, SHA-256 checksum, `applied_at`, `applied_by`, `execution_ms`).
3. Stops when a pending script sorts below an applied one. A late `V0NN` must be renumbered above the highest applied version.
4. Applies each pending script in its own transaction, under a transaction-level advisory lock, and records it with its checksum.
5. Stops when an applied script has changed on disk (forward-only). A rerun with nothing pending is a no-op.

Never edit an applied script. Add a new version. A seed that must change after it was applied needs a new seed, and often a migration for databases that already hold the old value (see `seed/README.md`).

Dry run (`dryRun = true`): connects, creates nothing (not even `schema_version`), runs no script. It logs each script as `PENDING`, `APPLIED` or `CHANGED` and fails on a changed or out-of-order script. Use it as a checksum check before a deploy.

## Settings

All are `configurable` in `main.bal`. In Choreo they arrive as `BAL_CONFIG_VAR_*` (`workload.yaml`, `.choreo/component.yaml`).

| Setting | Default | What |
| --- | --- | --- |
| `dbHost`, `dbPort`, `dbName` | `localhost`, 5432, `amplify` | The server and database |
| `dbUser` | `amplify` | The login user |
| `dbPassword` | empty | The login password (secret) |
| `apiLogin` | empty | amplify-api's least-privilege login (V040). When set, every run ends with `db_grant_api_login`, so new tables are granted too. Empty = no grant |
| `dbSchema` | empty (the user name) | The schema every table lives in. It must exist |
| `dbSslMode` | `VERIFY_FULL` | TLS mode. `DISABLE` only for local Compose and the integration tests. The runner warns at start-up when a remote host is not verified |
| `dbSslRootCert` | empty | Path of the CA PEM (Choreo file mount, `BAL_CONFIG_VAR_DBSSLROOTCERT`) |
| `migrationsDir`, `seedDir` | `migrations`, `seed` | Script folders |
| `dryRun` | `false` | Report only |

## Files

| Path | What |
| --- | --- |
| `main.bal` | The runner: script listing, version table, checksums, out-of-order check, dry run, TLS check, server version check |
| `migrations/` | Forward-only schema scripts, `V001` to `V028` (`V017`, `V023` and `V027` are unused here; other branches hold them). See `migrations/README.md` |
| `seed/` | Idempotent seed data, `S001` to `S016` (`S015` is another branch's). See `seed/README.md` |
| `checks/` | One-off read-only checks, not run by the runner. See below |
| `tests/` | Unit tests and the `integration` group. See below |
| `Dockerfile` | Builds the jar on `ballerina/ballerina`, runs it on a JRE as UID 10014. Copies `migrations/` and `seed/` into the image |
| `workload.yaml`, `.choreo/component.yaml` | Deploy descriptors (kept in step by `scripts/check-descriptors.sh`) |
| `Ballerina.toml`, `Dependencies.toml`, `.dockerignore` | Package and build files |
| `CLAUDE.md` | Rules for agents and maintainers |

### checks/

Run by hand, once per server or environment. The runner never runs them.

- `d2_extensions.sql`: lists `citext`, `pg_trgm`, `pg_partman`, `pg_cron`, `pgaudit` and `SELECT version()`. `citext` and `pg_trgm` are required. Run on each new server (plan D2, `docs/runbooks/choreo-deploy.md`).
- `d3_single_user.sql`: run as the login user. Checks that the schema named after the user exists and that the single login can run Amplify. Every row should say `OK`.
- `d4_api_login.sql`: run as the owner login with `-v api_login=<name>` after the migrate task has granted it. Checks the API login's attributes and the grants that matter (AMP-R16). Every row should say `OK`.

### tests/

- Unit tests: `main_test.bal` (listing, naming, duplicates, TLS warning, checksum, out-of-order).
- `integration` group: `integration_test.bal` (fresh migrate, rerun, checksum guard, partitions), `invariants_test.bal`, `uuidv7_test.bal`, and one file per migration with behavior worth pinning: `v006_reversal_test.bal`, `v013_test.bal`, `v014_test.bal`, `v018_test.bal`, `v019_test.bal`, `v020_test.bal`, `v021_test.bal`. Off unless `itEnabled = true`. It drops and recreates the database `itDbName` (default `amplify_it`) through `itAdminUser`, so never point it at a database you need.
- `tests/resources/`: fixture folders (`migrations/`, `duplicate/`, `misnamed/`) for the listing tests.

## Build, run and test

From this folder:

```sh
bal build
bal test                                                  # unit tests; the integration group returns early
BAL_CONFIG_VAR_ITENABLED=true BAL_CONFIG_VAR_DBPORT=55432 BAL_CONFIG_VAR_DBPASSWORD=postgres \
  BAL_CONFIG_VAR_DBSSLMODE=DISABLE bal test --groups integration
bal run                                                   # against the database the settings name
```

Integration setup (a throwaway PostgreSQL container, the other components' tests): `docs/migrations/README.md`.

## Rules for scripts

- Every `.sql` carries the Apache-2.0 header.
- No script names a schema. The runner sets the `search_path`. Tables are named `<context>_<name>`.
- No `?` in a script: the JDBC driver reads it as a bind marker.
- Enums are `text` plus `CHECK`. Views are `security_invoker`.
- Maintenance functions are `SECURITY DEFINER` with a pinned `search_path` and `format(%I)`.
- No script creates a role, grants to one or switches to one (ADR-043).

## What it does not do

- It does not create roles, the login user, the schema or the extensions. The DBA does (V001 only checks that they exist, and installs `uuidv7()` on servers older than 18).
- It does not run `checks/`.
- It does not roll back an applied script. Fix forward with a new version.
- It does not run again on its own. Something has to start it.

> **The data model below is a copy** of [`architecture/solution/Phase 1/phase1-data-model.md`](../architecture/solution/Phase%201/phase1-data-model.md) (pasted 2026-10-21, relative links adjusted). That file is the source of truth. Change it first, then refresh this copy.
>
> **The grants and roles parts of the copy are out of date.** It still describes the `amplify_api`, `amplify_jobs`, `amplify_readonly` and `amplify_migrate` roles and a `V017` token-grant script. ADR-043 removed the roles (one login, one schema), and `V017` is unused. Trust `migrations/README.md` and the source file for those parts.

---

## WSO2 Amplify — Phase 1 Data Model (DDD)

Status: **Draft v2 for review** (2026-10-16)
Builds on: [phase1-domains.md](../architecture/solution/Phase%201/phase1-domains.md) · Plan: [phase1-planned-todos.md](../docs/requirements/phase1-planned-todos.md) (M3)
Database: **PostgreSQL 15 or later** (Choreo-managed, Aiven; staging runs 17, ADR-044), one database `amplify`.
Audit mitigations applied 2026-10-16 ([requirements-map.md](../architecture/solution/Phase%201/requirements-map.md), Audit B–D). Phase labels follow the requirements-map [Other phases](../architecture/solution/Phase%201/requirements-map.md#other-phases-refine-later) table: "phase 2" means the Coin issuer and SLT reports; Community Management work is "future phase" (D5).

## Contents

- [Design rules](#design-rules)
- [Context overview](#context-overview)
- [How status works](#how-status-works)
- [identity — shared kernel](#identity--shared-kernel)
- [campaign — S1 Campaign](#campaign--s1-campaign)
- [connection — S2 Connection](#connection--s2-connection)
- [sharing — C1 Sharing (core)](#sharing--c1-sharing-core)
- [external_sharing — S3 External Sharing ("My Campaign")](#external_sharing--s3-external-sharing-my-campaign)
- [scoring — C2 Scoring & Points Ledger (core)](#scoring--c2-scoring--points-ledger-core)
- [recognition — S4 Recognition (read models)](#recognition--s4-recognition-read-models)
- [announcement — S5 Announcements](#announcement--s5-announcements)
- [messaging, audit, config — infrastructure](#messaging-audit-config--infrastructure)
- [Domain events → which table changes](#domain-events--which-table-changes)
- [Database users and grants](#database-users-and-grants)
- [Decisions from review (2026-10-16)](#decisions-from-review-2026-10-16)

## Design rules

1. **One schema per bounded context.** A context's module reads and writes only its own schema. The schema is the boundary you could later lift into its own component (or database) without touching other contexts.
2. **No physical foreign keys across contexts.** They are **virtual FKs**: implied by name and type, enforced by the owning module and by domain events in `messaging_outbox`. Every diagram has a *Virtual FKs* table under it. Physical FKs exist only inside a context.
3. **Aggregate roots** are marked `AR`. Child tables belong to their root and are only changed through it.
4. **Invariants live in constraints** wherever Postgres can enforce them (unique keys, checks, column grants). The domain code enforces the rest.
5. **Identity is the Asgardeo `sub`** (`employee_id`, text). Email is an attribute and can change.
6. **No HR or photo data.** One WSO2 adds photo, team and department in the UI (ADR-009).
7. **Secrets never sit beside business data.** Tokens live in their own partitioned table, encrypted by the app.
8. **Facts, not flags.** Store *what happened and when* (timestamps, decisions). Status is **derived** in `*_v` views, so it can't drift. See [How status works](#how-status-works).
9. **Provider-agnostic.** Every external thing is `provider` + `provider_api` + a resource URN. The same tables serve **Share on LinkedIn** (phase 1), **Community Management** (future phase), webhooks, and other platforms later.
10. **Read models are pre-built tables**, kept current in the same transaction as each ledger insert (jobs score pass, or `amplify-api` for PO decisions and corrections, B12), so One WSO2 reads are single indexed lookups. See [recognition](#recognition--s4-recognition-read-models).
11. **Required extensions: `citext`** (`identity_employee.email`, `recognition_standing.email`) **and `pg_trgm`** (Team search). The M0 D2 check confirms both on a real Choreo database before M3 (B18). Portability rule: no other extension without an ADR. If either is missing, fall back to `text` + a `lower(email)` unique index, and `ILIKE` prefix search on a `lower(display_name)` btree index.

**IDs:** every `uuid` key defaults to **`uuidv7()`**, the native function in **PostgreSQL 18**; V001 installs a compatible `uuidv7()` on older servers (ADR-044). UUIDv7 is time-ordered, so new rows append to the end of the B-tree (no random-insert page splits), and `ORDER BY id` is roughly creation order.

**`text_array` in the diagrams = Postgres `text[]`** (a native array, not JSON). Mermaid doesn't allow `[]` in type names. Insert with `ARRAY['openid','profile','w_member_social']`; query with `'w_member_social' = ANY(scopes)`.

Legend: `||--o{` physical FK (same context) · `}o..||` virtual FK (no constraint) · `PK` / `FK` / `UK` keys.

## Context overview

```mermaid
erDiagram
    EMPLOYEE["identity_employee (AR)"] {
        text employee_id PK
    }
    CAMPAIGN["campaign (AR)"] {
        uuid id PK
    }
    MEMBER_CONNECTION["connection_member_connection (AR)"] {
        text employee_id PK
        text provider PK
    }
    SHARE_REQUEST["sharing_share_request (AR)"] {
        uuid id PK
    }
    ENGAGEMENT["sharing_engagement (AR)"] {
        uuid id PK
    }
    EXTERNAL_SHARE["external_sharing_external_share (AR)"] {
        uuid id PK
    }
    LEDGER["scoring_points_ledger (AR)"] {
        varchar reference PK
    }
    STANDING["recognition_standing"] {
        text period_key PK
        text employee_id PK
    }
    ANNOUNCEMENT["announcement (AR)"] {
        uuid campaign_id PK
    }

    EMPLOYEE ||..o{ MEMBER_CONNECTION : "connects"
    EMPLOYEE ||..o{ SHARE_REQUEST : "requests"
    CAMPAIGN ||..o{ SHARE_REQUEST : "reposted via"
    SHARE_REQUEST ||--o| ENGAGEMENT : "results in"
    CAMPAIGN ||..o{ ENGAGEMENT : "engaged on"
    EMPLOYEE ||..o{ EXTERNAL_SHARE : "submits"
    CAMPAIGN |o..o{ EXTERNAL_SHARE : "optionally about"
    ENGAGEMENT ||..o| LEDGER : "scored"
    EXTERNAL_SHARE ||..o| LEDGER : "scored on approval"
    EMPLOYEE ||..o{ LEDGER : "earns"
    LEDGER }o..|| STANDING : "projected into"
    CAMPAIGN ||..o| ANNOUNCEMENT : "announced once"
```

| Schema | Context ([phase1-domains](../architecture/solution/Phase%201/phase1-domains.md)) | Tables | Written by |
| --- | --- | --- | --- |
| `identity` | shared kernel | `employee` | api |
| `campaign` | S1 Campaign | `campaign` (AR), `campaign_tag`, `category` | api |
| `connection` | S2 Connection | `member_connection` (AR), `org_connection` (AR, future phase), `provider_token` (partitioned), `oauth_state` | api, jobs |
| `sharing` | C1 Sharing | `share_request` (AR), `engagement` (AR), `engagement_verification`; *future:* `engagement_metric`, `sync_cursor` | api, jobs |
| `external_sharing` | S3 External Sharing (UI: "My Campaign") | `external_share` (AR) | api |
| `scoring` | C2 Scoring & Points Ledger | `point_rule` (AR), `points_ledger` (AR) | api, jobs |
| `recognition` | S4 Recognition | `standing`, `standing_version`, `employee_points_monthly`, `campaign_participation` | api (PO approve, amplify, adjust, reverse), jobs (score pass) (B12) |
| `announcement` | S5 Announcements | `announcement` (AR) | jobs |
| `messaging` | infrastructure | `outbox`, `idempotency_key` | api, jobs |
| `audit` | infrastructure | `audit_log` (partitioned monthly, 5-year retention) | api, jobs |
| `config` | infrastructure | `app_setting` | api |

**All virtual FKs in one place** (each section repeats its own):

| Domain | table.key | Domain | table.fk |
| --- | --- | --- | --- |
| identity | `employee.employee_id` | connection | `member_connection.employee_id`, `oauth_state.employee_id`, `org_connection.connected_by` |
| identity | `employee.employee_id` | campaign | `campaign.created_by` |
| identity | `employee.employee_id` | sharing | `share_request.employee_id`, `engagement.employee_id` |
| identity | `employee.employee_id` | external_sharing | `external_share.employee_id`, `external_share.decided_by` |
| identity | `employee.employee_id` | scoring | `points_ledger.employee_id`, `points_ledger.actor_id`, `point_rule.created_by` |
| identity | `employee.employee_id` | recognition | `standing.employee_id`, `employee_points_monthly.employee_id` |
| identity | `employee.employee_id` | audit / config | `audit_log.actor_id`, `app_setting.updated_by` |
| campaign | `campaign.id` | connection | `oauth_state.pending_campaign_id` |
| campaign | `campaign.id` | sharing | `share_request.campaign_id`, `engagement.campaign_id` |
| campaign | `campaign.(provider, resource_urn)` | sharing | `share_request.(provider, target_resource_urn)`, `engagement.(provider, target_resource_urn)` |
| campaign | `campaign.id` | external_sharing | `external_share.campaign_id` |
| campaign | `campaign.id` | scoring | `points_ledger.campaign_id` |
| campaign | `campaign.id` | recognition | `campaign_participation.campaign_id` |
| campaign | `campaign.id` | announcement | `announcement.campaign_id` |
| connection | `provider_token.(token_id, issued_on)` | connection | `member_connection.(current_token_id, current_token_issued_on)`, `org_connection.(…_token_id, …_issued_on)` |
| connection | `member_connection.(provider, member_urn)` | sharing | `engagement.(provider, actor_member_urn)` |
| sharing | `engagement.id` | scoring | `points_ledger.source_id` when `source_type = 'ENGAGEMENT'` |
| external_sharing | `external_share.id` | scoring | `points_ledger.source_id` when `source_type = 'EXTERNAL_SHARE'` |
| messaging | `outbox.id` | announcement | `announcement.outbox_id` |

---

## How status works

You asked whether status is set in code or by a trigger, and how it stays in sync. **Neither is stored where a timestamp already says it.**

| Kind of state | Example | Where it lives | Why it can't drift |
| --- | --- | --- | --- |
| **Time-driven** | campaign SCHEDULED / OPEN / CLOSED, connection EXPIRED | **Not stored.** Computed in a `*_v` view from `opens_at`, `closes_at`, `expires_at` vs `now()` | There's nothing to update when the clock moves |
| **Event-driven** | share PUBLISHED / FAILED, external share APPROVED / REJECTED, connection REVOKED / REMOVED | A **fact column** written by the owning module's code, in the same transaction as the event: `published_at`, `failed_at`, `decision` + `decided_at`, `revoked_at`, `removed_at`. The view derives status from those | One writer per aggregate, one transaction. `CHECK` constraints tie facts together (e.g. `decision` and `decided_at` both set or both null) |
| **Workflow / queue** | outbox PENDING / IN_PROGRESS / DONE | Explicit `status` column, set by code | It *is* the work-queue state that `SKIP LOCKED` claims on |
| **Settlement** | ledger HELD / PAID / null | Explicit `status` column (your rule), set by code. **Only** the settlement columns are updatable (column-level `GRANT UPDATE`) | `CHECK (status <> 'PAID' OR paid_at IS NOT NULL)` |

**No triggers** for business state. Triggers hide logic from the domain code and make Docker, Choreo and OpenChoreo behave the same only if every migration ran perfectly. The only database-side automation is constraints plus the partition upkeep job.

Example view:

```sql
CREATE VIEW campaign_v AS
SELECT c.*,
       CASE WHEN c.archived_at IS NOT NULL THEN 'ARCHIVED'
            WHEN now() <  c.opens_at        THEN 'SCHEDULED'
            WHEN now() <  c.closes_at       THEN 'OPEN'
            ELSE 'CLOSED' END AS status
FROM campaign c;
```

---

## identity — shared kernel

```mermaid
erDiagram
    EMPLOYEE["identity_employee (AR)"] {
        text employee_id PK "Asgardeo sub"
        citext email UK
        text display_name
        timestamptz first_seen_at
        timestamptz last_seen_at
        timestamptz erased_at "future phase (ADR-016), not created in phase 1"
    }
```

- Upserted by `amplify-api` on authenticated calls, so the leaderboard has a name and One WSO2 has an email to look up photo and team (ADR-009).
- Data deletion is **deferred to a future phase** (C3, ADR-016). Phase 1 builds no `EmployeeErased` handling and no `erased_at` column. The pilot runs under a security checklist exception (exception) with a manual interim process ([runbook](../docs/runbooks/data-deletion-interim.md)). The future design anonymizes rather than deletes, and still has to solve the immutable `points_ledger.employee_id`.

**Virtual FKs:** none outgoing. `employee.employee_id` is the parent of every `employee_id`, `created_by`, `decided_by` and `actor_id` column (see the overview table).

## campaign — S1 Campaign

```mermaid
erDiagram
    CATEGORY["campaign_category"] {
        text code PK
        text label
        boolean active
        int sort_order
    }
    CAMPAIGN["campaign (AR)"] {
        uuid id PK "uuidv7()"
        text provider UK "linkedin"
        text resource_urn UK "any URN: share, ugcPost, article, video, event"
        enum resource_type "SHARE UGC_POST ARTICLE VIDEO DOCUMENT EVENT OTHER"
        text owner_urn "urn:li:organization:WSO2"
        text resource_url
        text title
        text summary
        text image_url
        text category_code FK
        boolean is_priority
        timestamptz opens_at
        timestamptz closes_at
        timestamptz archived_at
        text created_by
        timestamptz created_at
        timestamptz updated_at
        int version "optimistic lock"
    }
    CAMPAIGN_TAG["campaign_tag"] {
        uuid campaign_id PK, FK
        text tag PK "lowercase"
    }

    CATEGORY ||--o{ CAMPAIGN : "classifies"
    CAMPAIGN ||--o{ CAMPAIGN_TAG : "tagged"
```

**Virtual FKs**

| Domain | table.key | Domain | table.fk |
| --- | --- | --- | --- |
| identity | `employee.employee_id` | campaign | `campaign.created_by` |

| Invariant | Enforced by |
| --- | --- |
| One campaign per provider resource | `UNIQUE (provider, resource_urn)` |
| Resource belongs to the WSO2 page | domain check: `owner_urn` = configured WSO2 org URN |
| `closes_at > opens_at` | `CHECK` |
| Default window: `closes_at` = `opens_at` + `campaign.default_window_days` (30) when not given (C7) | domain, on create; `closes_at NOT NULL` |
| Delete = archive; earned points stay | no `DELETE` grant; `archived_at` set |
| Status SCHEDULED / OPEN / CLOSED / ARCHIVED | derived in `campaign_v` |
| Announced exactly once | `announcement` PK = `campaign_id` |

Indexes: `(opens_at DESC) WHERE archived_at IS NULL` for the Posts page two-week window; `campaign_tag (tag)`; `(is_priority, opens_at DESC) WHERE archived_at IS NULL`.

## connection — S2 Connection

```mermaid
erDiagram
    MEMBER_CONNECTION["connection_member_connection (AR)"] {
        text employee_id PK
        text provider PK "linkedin"
        text member_urn UK "urn:li:person:{sub}"
        enum provider_api "SHARE_ON_LINKEDIN COMMUNITY_MANAGEMENT"
        text_array scopes
        uuid current_token_id
        date current_token_issued_on
        timestamptz access_expires_at
        timestamptz connected_at
        timestamptz revoked_at "401 or consent withdrawn"
        timestamptz removed_at
        timestamptz last_reminded_at
        int version
    }
    ORG_CONNECTION["connection.org_connection (AR, future phase)"] {
        text provider PK
        text org_urn PK "urn:li:organization:WSO2"
        enum provider_api "COMMUNITY_MANAGEMENT"
        text_array scopes
        text connected_by
        uuid access_token_id
        date access_token_issued_on
        uuid refresh_token_id
        date refresh_token_issued_on
        timestamptz access_expires_at
        timestamptz refresh_expires_at
        timestamptz connected_at
        timestamptz revoked_at
    }
    PROVIDER_TOKEN["connection_provider_token (partitioned by issued_on, daily)"] {
        uuid token_id PK "uuidv7()"
        date issued_on PK "RANGE partition key"
        enum owner_type "MEMBER ORG"
        text owner_id "employee_id or org_urn"
        text provider
        enum token_kind "ACCESS REFRESH"
        bytea ciphertext "AES-256-GCM, our key"
        bytea nonce "96-bit, unique per encrypt"
        text key_id
        timestamptz expires_at
    }
    OAUTH_STATE["connection_oauth_state"] {
        text state PK
        text employee_id
        text provider
        enum provider_api
        text nonce
        text return_to
        uuid pending_campaign_id "resume repost after linking"
        timestamptz created_at
        timestamptz expires_at "10 min"
    }
```

**Virtual FKs**

| Domain | table.key | Domain | table.fk |
| --- | --- | --- | --- |
| identity | `employee.employee_id` | connection | `member_connection.employee_id` |
| identity | `employee.employee_id` | connection | `oauth_state.employee_id` |
| identity | `employee.employee_id` | connection | `org_connection.connected_by` |
| connection | `provider_token.(token_id, issued_on)` | connection | `member_connection.(current_token_id, current_token_issued_on)` |
| connection | `provider_token.(token_id, issued_on)` | connection | `org_connection.(access_token_id, access_token_issued_on)`, `(refresh_token_id, refresh_token_issued_on)` |
| campaign | `campaign.id` | connection | `oauth_state.pending_campaign_id` |

The token references are virtual **inside** the context on purpose: Postgres won't drop a partition that a foreign key points into. A missing token row means "reconnect needed".

**Derived status** (`connection_member_connection_v`): `REMOVED` if `removed_at`; `NEEDS_RECONNECT` if `revoked_at > connected_at` or `access_expires_at < now()`; `EXPIRING` inside `reminder_days`; else `ACTIVE`. A reconnect sets `connected_at`, `access_expires_at` and a new token pointer, and clears `revoked_at`.

**Token encryption (your question).** LinkedIn hands us a **plain opaque bearer token** over TLS; nothing about it is encrypted for us. **We** encrypt it before it touches the database:
- **AES-256-GCM** with **our** 256-bit key (Choreo secret, `key_id` per row), a random 96-bit nonce per encryption, and **AAD = `token_id | owner_id | provider`**, so a ciphertext copied onto another row fails to decrypt.
- **Yes, we decrypt before calling LinkedIn.** `amplify-jobs` decrypts in memory right before the call, sends it as `Authorization: Bearer …` over TLS, and drops the plaintext right after. The plaintext is never logged and never returned by any API. It never leaves the cell except to LinkedIn.
- Key rotation: new key gets a new `key_id`. Old-key rows re-encrypt under the active key in two places (deep review 2026-10-17): right after jobs opens one to post (`resealOnUse` → `connection:resealToken` + `PgTokenRepository.updateSeal`, guarded by the old `key_id`), and in a rotation pass inside the daily `POST /maintenance/partitions` (`connection:resealStaleTokens`, keyset pages over `sealedWithOtherKey`; the report's `token_rotation` says how many rows moved, were skipped or didn't open). An old key can leave the ring once the pass reports `DONE` with no failures and no row carries it; it no longer has to wait for partition drops.
- **The token row commits with the connection change.** `connection:completeConnection` puts the sealed token on `ConnectionChange.tokenToInsert`, and `PgConnectionRepository.save` inserts it first inside the connection's transaction, so a failed connection write leaves no orphan token row (api review H3).

**Token partitions (ADR-002; retention research is plan D7, open):**
- `PARTITION BY RANGE (issued_on)`, **one partition per day** (`provider_token_p20261016`, …), created 7 days ahead.
- PK `(token_id, issued_on)` because Postgres requires the partition key in every PK/UNIQUE.
- **Drop rule works for any token life:** a day's partition is dropped when `max(expires_at)` in it `+ token_grace_days (1) < now()`, or when it's empty. Member access tokens (~60 days) clear their day at ~61 days. A day holding a future Community Management **refresh token** (~1 year) survives until that token is past expiry + grace.
- Upkeep: `DETACH PARTITION` then `DROP` (plain, not `CONCURRENTLY`: that can't run inside the `SECURITY DEFINER` function; the day dropped is old, so the lock is brief), via the scheduler (ADR-026) → `amplify-jobs POST /maintenance/partitions` once a day (`maintenance.schedule`); each drop is audited. **This is the only token-drop rule** (B11): no age-based drop anywhere, so a long-lived refresh token is never deleted early. The same daily call also handles audit partitions, the outbox purge and the `oauth_state` sweep (B10, see [infrastructure](#messaging-audit-config--infrastructure)).
- Reconnect and Remove Connection **delete the old token row right away**. The partition drop is the backstop.
- Backups keep dropped days until backup retention ends. That window is the true maximum time at rest, and it goes in the security checklist.

| Invariant | Enforced by |
| --- | --- |
| One connection per employee per provider | PK `(employee_id, provider)` |
| One employee per provider member | `UNIQUE (provider, member_urn)` |
| Token never stored in plaintext | app encryption (no role separation since ADR-043) |
| State single-use, short-lived | `DELETE … RETURNING` on use; jobs sweep expired rows |

## sharing — C1 Sharing (core)

The split: **`share_request` is the command** ("Amplify, repost this for me"). **`engagement` is the fact** ("this employee did this action on this resource"), wherever it came from: an in-app repost today, Community Management sync or a webhook tomorrow. **Scoring only reads facts.** That's how the same tables serve any API.

```mermaid
erDiagram
    SHARE_REQUEST["sharing_share_request (AR)"] {
        uuid id PK "uuidv7()"
        uuid campaign_id UK "one repost per campaign per employee"
        text employee_id UK
        text provider "linkedin"
        enum provider_api "SHARE_ON_LINKEDIN"
        text target_resource_urn
        enum kind "REPOST REPOST_COMMENTARY SHARE SHARE_COMMENTARY"
        text commentary "nulled after publish"
        timestamptz requested_at
        timestamptz published_at
        timestamptz failed_at
        enum failure_reason "NEEDS_RECONNECT PROVIDER_REJECTED RETRIES_EXHAUSTED"
        int attempts
        text last_error_code
        uuid engagement_id FK "set on publish"
        int version
    }
    ENGAGEMENT["sharing_engagement (AR)"] {
        uuid id PK "uuidv7()"
        text provider UK
        enum provider_api "SHARE_ON_LINKEDIN COMMUNITY_MANAGEMENT WEBHOOK"
        enum origin "IN_APP API_SYNC WEBHOOK"
        text target_resource_urn UK
        uuid campaign_id "nullable"
        text actor_member_urn
        text employee_id UK
        enum action UK "REPOST REPOST_COMMENTARY SHARE SHARE_COMMENTARY (future: COMMENT REACTION MENTION)"
        text activity_urn "provider id of the repost or comment"
        timestamptz occurred_at
        timestamptz observed_at
        timestamptz last_verified_at
        timestamptz deleted_at "verified gone"
    }
    ENGAGEMENT_VERIFICATION["sharing_engagement_verification"] {
        uuid id PK "uuidv7()"
        uuid engagement_id FK
        enum provider_api
        timestamptz checked_at
        boolean still_exists
        int http_status
    }
    ENGAGEMENT_METRIC["sharing.engagement_metric (FUTURE PHASE)"] {
        uuid engagement_id PK, FK
        date captured_on PK
        enum provider_api
        int impressions
        int reactions
        int comments
        int reposts
    }
    SYNC_CURSOR["sharing.sync_cursor (FUTURE PHASE)"] {
        text provider PK
        enum provider_api PK "COMMUNITY_MANAGEMENT"
        text resource_urn PK
        text endpoint PK "reactions, comments, socialActions"
        text cursor
        timestamptz last_run_at
    }

    SHARE_REQUEST |o--o| ENGAGEMENT : "results in"
    ENGAGEMENT ||--o{ ENGAGEMENT_VERIFICATION : "checked by"
    ENGAGEMENT ||--o{ ENGAGEMENT_METRIC : "measured by"
```

**Virtual FKs**

| Domain | table.key | Domain | table.fk |
| --- | --- | --- | --- |
| campaign | `campaign.id` | sharing | `share_request.campaign_id` |
| campaign | `campaign.id` | sharing | `engagement.campaign_id` |
| campaign | `campaign.(provider, resource_urn)` | sharing | `share_request.(provider, target_resource_urn)` |
| campaign | `campaign.(provider, resource_urn)` | sharing | `engagement.(provider, target_resource_urn)` |
| identity | `employee.employee_id` | sharing | `share_request.employee_id` |
| identity | `employee.employee_id` | sharing | `engagement.employee_id` |
| connection | `member_connection.(provider, member_urn)` | sharing | `engagement.(provider, actor_member_urn)` |
| campaign | `campaign.(provider, resource_urn)` | sharing | `sync_cursor.(provider, resource_urn)` *(future)* |

**Derived status** (`sharing_share_request_v`): `PUBLISHED` if `published_at`; `FAILED` if `failed_at`; else `QUEUED`. `engagement_v` adds `ACTIVE` / `DELETED` from `deleted_at`, and since V030 `INVALID` first from `invalidated_at` (a PO removed it as invalid activity, ADR-010 amendment 2026-11-26). These are the share states every doc uses (B14); there is no `PENDING` share state.

**Kinds (B4):** `REPOST` / `REPOST_COMMENTARY` reshare the campaign post (`reshareContext.parent`). `SHARE` / `SHARE_COMMENTARY` create a new post that links to it, and are the fallback. The M0 D5 spike passed on 2026-10-20 (a member token can reshare an organization post), so the Amplify action is `REPOST` ([ADR-034](../architecture/decisions/ADR-034-share-is-a-repost.md)). All four are in the enums from the first migration, so the fallback needs no schema change.

**Retry after a failure reuses the row** (C2, ADR-015). When the employee shares again after a `FAILED` request (typically after reconnecting), `amplify-api` updates the same row in one transaction: clear `failed_at` and `failure_reason`, set the new `kind` / `commentary`, bump `attempts` and `version`, and write a fresh `RepostRequested` outbox row (idempotency key `share_request.id` + `attempts`). It's allowed only while the row is unpublished and the connection is `ACTIVE`. The unique key stays `(campaign_id, employee_id)`, so one row per campaign per employee still holds.

| Invariant | Enforced by |
| --- | --- |
| **Phase 1: one repost per campaign per employee**, plain or with thoughts (the kind sets the tier) | `UNIQUE (campaign_id, employee_id)` on `share_request` |
| Once per action per resource per person, from any API (the "three-way filter") | `UNIQUE (provider, target_resource_urn, employee_id, action)` on `engagement` |
| Never post twice | `UNIQUE (provider, activity_urn)`; job re-checks `published_at IS NULL` before calling LinkedIn |
| Commentary kept only until published | `CHECK (published_at IS NULL OR commentary IS NULL)` |
| Published and failed are exclusive | `CHECK (published_at IS NULL OR failed_at IS NULL)` |
| A failed share can be retried, a published one can't | domain + optimistic lock (`version`); retry clears `failed_at` on the same row (ADR-015) |
| Deleted repost loses points | verification pass sets `deleted_at` → `EngagementDeleted` → reversal in scoring |

Phase 1 writes only `origin = IN_APP`, `provider_api = SHARE_ON_LINKEDIN`, actions `REPOST` / `REPOST_COMMENTARY` (`SHARE` / `SHARE_COMMENTARY` only as the fallback, D5 passed). **Future phase** (todo in the plan): `engagement_metric`, `sync_cursor`, `org_connection`, and `COMMENT` / `REACTION` / `MENTION` engagement from Community Management. These are designed now and created by a later migration.

## external_sharing — S3 External Sharing ("My Campaign")

An employee's claim for promotion done **outside** Amplify (own LinkedIn post, Medium article, blog), reviewed by PO.

```mermaid
erDiagram
    EXTERNAL_SHARE["external_sharing_external_share (AR)"] {
        uuid id PK "uuidv7()"
        text employee_id
        uuid campaign_id "nullable"
        enum action UK "OWN_POST (later: ARTICLE, COMMENT)"
        text evidence_url UK "normalized https URL"
        text evidence_url_submitted "as typed, for PO review"
        text evidence_host "derived, for PO filter"
        text provider "linkedin, medium, other (detected)"
        text resource_urn "if a LinkedIn URL is parsed"
        timestamptz certified_at "I certify this is WSO2"
        enum decision "APPROVED REJECTED (null = pending)"
        text decided_by
        timestamptz decided_at
        text decision_reason
        timestamptz amplified_at "WSO2 or a senior leader amplified it"
        text note "optional note for the reviewer (V024), cleared on erasure"
        timestamptz created_at
        int version
    }
```

**Virtual FKs**

| Domain | table.key | Domain | table.fk |
| --- | --- | --- | --- |
| identity | `employee.employee_id` | external_sharing | `external_share.employee_id` |
| identity | `employee.employee_id` | external_sharing | `external_share.decided_by` |
| campaign | `campaign.id` | external_sharing | `external_share.campaign_id` |

**Derived status** (`external_sharing_external_share_v`): `PENDING` if `decision IS NULL`; `AMPLIFIED` if `amplified_at`; else `decision`.

**One claim per URL (C5, ADR-017).** `evidence_url` is normalized before the insert: scheme forced to `https`, host lowercased, default port, fragment and trailing slash removed, tracking parameters (`utm_*`, `trk`, `trackingId`, `fbclid`, `gclid`) stripped, remaining query parameters sorted. A second claim on the same URL and action, by anyone, fails on the unique key; the API returns `EVIDENCE_ALREADY_CLAIMED` and My Campaign shows *"Someone else already submitted this url, contact PO Team for review"*.

**Amplified (C4).** PO can mark only an approved claim as amplified. The T4 award is a **top-up row**: an `AMP-` row with action `OWN_POST_AMPLIFIED` and points = `OWN_POST_AMPLIFIED` rule points − `OWN_POST` rule points (at the rules in force on approval). The original `OWN_POST` row stays, so the ledger remains append-only.

| Invariant | Enforced by |
| --- | --- |
| One claim per URL, across all employees (C5) | `UNIQUE (evidence_url, action)` on the normalized URL |
| Amplified only after approval (C4) | `CHECK (amplified_at IS NULL OR decision IS NOT DISTINCT FROM 'APPROVED')` (plain `= 'APPROVED'` is NULL on a pending claim, so the CHECK would pass; caught by the M3 integration test) |
| Certification required | `certified_at NOT NULL` |
| Decision and its time and reviewer go together | `CHECK ((decision IS NULL) = (decided_at IS NULL) AND (decision IS NULL) = (decided_by IS NULL))` |
| Reject needs a reason | `CHECK (decision IS DISTINCT FROM 'REJECTED' OR decision_reason IS NOT NULL)` |
| Can't review your own claim | `CHECK (decided_by IS NULL OR decided_by <> employee_id)` |
| Only pending can be decided | domain + optimistic lock (`version`) |
| URL is HTTPS and never fetched | domain validation; no server-side fetch |

Index: `(created_at) WHERE decision IS NULL` for the PO queue.

## scoring — C2 Scoring & Points Ledger (core)

```mermaid
erDiagram
    POINT_RULE["scoring_point_rule (AR)"] {
        uuid id PK "uuidv7()"
        enum action UK "REPOST REPOST_COMMENTARY SHARE SHARE_COMMENTARY OWN_POST OWN_POST_AMPLIFIED REACTION COMMENT CHALLENGE_ENTRY CHALLENGE_WINNER"
        int points
        timestamptz effective_from UK
        text created_by
        timestamptz created_at
    }
    POINTS_LEDGER["scoring_points_ledger (AR, append-only facts)"] {
        varchar reference PK "AMP- ADJ- REV- max 66, phase 1 max 47"
        text employee_id
        uuid campaign_id "nullable"
        enum source_type "ENGAGEMENT EXTERNAL_SHARE ADJUSTMENT REVERSAL"
        uuid source_id
        enum action
        int points "signed"
        uuid rule_id FK "null for ADJ and REV"
        varchar reverses_reference FK, UK "self ref"
        text reason "required for ADJ and REV"
        text actor_id "system or amplify_po"
        text correlation_id
        timestamptz created_at
        enum status "HELD PAID or null = action required"
        timestamptz status_changed_at
        timestamptz paid_at
        text coin_reference "phase 2"
    }

    POINT_RULE ||--o{ POINTS_LEDGER : "priced by"
    POINTS_LEDGER |o--o| POINTS_LEDGER : "reversed by"
```

**Virtual FKs**

| Domain | table.key | Domain | table.fk |
| --- | --- | --- | --- |
| identity | `employee.employee_id` | scoring | `points_ledger.employee_id` |
| identity | `employee.employee_id` | scoring | `points_ledger.actor_id` |
| identity | `employee.employee_id` | scoring | `point_rule.created_by` |
| campaign | `campaign.id` | scoring | `points_ledger.campaign_id` |
| sharing | `engagement.id` | scoring | `points_ledger.source_id` (`source_type = 'ENGAGEMENT'`) |
| external_sharing | `external_share.id` | scoring | `points_ledger.source_id` (`source_type = 'EXTERNAL_SHARE'`) |

**Settlement status (`status`)**

| Value | Meaning | Set by |
| --- | --- | --- |
| `HELD` | Valid points, waiting for Coin issue. **Phase 1 default** for awards | jobs on award; PO when clearing an action |
| `PAID` | Converted to Coins; `paid_at` and `coin_reference` set | Coin issuer (**phase 2**) |
| `null` | **Action required** before it can be paid: verification couldn't run (token expired, LinkedIn down), or PO flagged it | verification pass; PO |

- **Facts never change.** The only updatable columns are `status`, `status_changed_at`, `paid_at`, `coin_reference`, through **column-level grants** (`GRANT UPDATE (status, status_changed_at, paid_at, coin_reference)`). `points`, `employee_id`, `reference` and the rest are physically immutable to app roles. A correction is still a new `ADJ-`/`REV-` row.
- **Phase 1 scoring:** only `REPOST` / `REPOST_COMMENTARY` (in-app) and PO-approved external shares earn. Comments and reactions are out of scope until a later phase.
- **References:** awards are `AMP-` + **base64url** (unpadded) of sha256(provider, target resource or evidence URL, employee_id, action) = 47 chars, so it fits `varchar(66)` (hex would be 68; C1). A unit test asserts the length. The encoding is revisited after phase 1 against the wso2-coin reference rules. Adjustments are `ADJ-` + uuidv7. Reversals are `REV-` + uuidv7 and point at the row they cancel.

| Invariant | Enforced by |
| --- | --- |
| Once per action per resource per person | PK `reference` + `INSERT … ON CONFLICT DO NOTHING` |
| A row is reversed at most once | `UNIQUE (reverses_reference)` |
| ADJ/REV carry a reason and a PO actor | `CHECK (source_type IN ('ENGAGEMENT','EXTERNAL_SHARE') OR reason IS NOT NULL)`; API role `amplify_po` (ADR-010) |
| PAID has a paid time | `CHECK (status IS DISTINCT FROM 'PAID' OR paid_at IS NOT NULL)` |
| No PAID in phase 1 | `CHECK (status IS DISTINCT FROM 'PAID')`, dropped by the phase 2 migration |
| One rule per action per effective time | `UNIQUE (action, effective_from)` |

Indexes: `(employee_id, created_at)`; `(campaign_id)`; `(created_at) WHERE status IS NULL` for the PO "action required" list.

## recognition — S4 Recognition (read models)

**Built for speed.** One WSO2 must be fast, so nothing here is computed at request time. These are **plain tables** (not materialized views), updated **in the same transaction as the ledger insert**, so they're never stale relative to the ledger. The jobs score pass writes them for automatic awards; `amplify-api` writes them for PO approvals, amplified top-ups, adjustments and reversals (B12, grants below).

```mermaid
erDiagram
    STANDING["recognition_standing"] {
        text period_key PK "ALL, 2026-10, 2026-Q4"
        text employee_id PK
        text display_name "denormalized for Team search"
        citext email "for One WSO2 photo lookup"
        int total_points
        int actions_count
        int rank "dense_rank, precomputed"
        int previous_rank "movement arrow"
        int points_to_next_rank
        int points_to_top_n "gap to rank leaderboard.top_n (default 3)"
        timestamptz last_activity_at
        timestamptz updated_at
    }
    STANDING_VERSION["recognition_standing_version"] {
        text period_key PK
        bigint version "ETag source"
        timestamptz refreshed_at
    }
    EMPLOYEE_POINTS_MONTHLY["recognition_employee_points_monthly"] {
        text employee_id PK
        date month PK
        int points
        int actions_count
    }
    CAMPAIGN_PARTICIPATION["recognition_campaign_participation"] {
        uuid campaign_id PK
        int reposters
        int external_shares_approved
        int points
        timestamptz updated_at
    }

    STANDING_VERSION ||--o{ STANDING : "versions"
```

**Virtual FKs**

| Domain | table.key | Domain | table.fk |
| --- | --- | --- | --- |
| identity | `employee.employee_id` | recognition | `standing.employee_id` |
| identity | `employee.employee_id` | recognition | `employee_points_monthly.employee_id` |
| campaign | `campaign.id` | recognition | `campaign_participation.campaign_id` |
| scoring | `points_ledger.*` (source of truth) | recognition | all tables (rebuildable projection) |

**How it stays fast:**

| One WSO2 call | Query | Cost |
| --- | --- | --- |
| Leaderboard (top N + me) | `WHERE period_key = $1 AND rank <= $top_n` on index `(period_key, rank)` + PK lookup `(period_key, employee_id)` | two index lookups |
| My Team (B15) | `WHERE period_key = $1 AND email = ANY($team_emails)` + `dense_rank()` over that set, on index `(period_key, email)` | one index scan per team (tens of rows) |
| My position | PK lookup | one index lookup |
| Team page (paged, search, sort) | index `(period_key, rank)`; `pg_trgm` GIN on `display_name` for search | index scan + `LIMIT` |
| My monthly history | PK range on `(employee_id, month)` | one range scan |

- Full queries and response shapes: [leaderboards.md](../architecture/solution/Phase%201/leaderboards.md).
- **Re-ranking:** after inserting ledger rows, the score pass upserts the affected employees' totals, then re-ranks the period with one `UPDATE … FROM (SELECT dense_rank() …)`. At ~830 employees that's milliseconds. It then bumps `standing_version`. Built in M3 as SQL functions (V010): `recognition.apply_ledger_entry(reference, top_n)` (called by the ledger repository in the insert's transaction), `recognition.rerank(period, top_n)` and `recognition.rebuild(top_n)`.
- **Recognition locks (V012, deep review 2026-10-17).** Two transaction-scoped advisory locks guard every recognition write, always in this order: (1) the app-level key **4242101**, taken by `store:lockRecognition` (`store:RECOGNITION_LOCK_KEY`), then (2) the SQL-level key **1634561133**, taken first thing inside `apply_ledger_entry`, `rerank` and `rebuild` (`store:RECOGNITION_SQL_LOCK_KEY`). The SQL lock stops two concurrent appends from re-ranking off their own snapshots (two people at rank 1) or deadlocking on row-lock order. The reverse order can deadlock, so `lockRecognition` must come before any of those functions in the same transaction. Both sites document it (the functions through V013's `COMMENT ON FUNCTION`); domain unit `testRecognitionLocksAreTakenInOrder` scans every call site and the DB IT checks that no SQL function takes 4242101. `lockRecognition` waits at most 2 s, because it runs inside the process-wide transaction gate ([ADR-032](../architecture/decisions/ADR-032-transaction-gate-ballerina-2201-13.md)). Every holder also sets a transaction-local 5 s `idle_in_transaction_session_timeout`.
- **Caching:** `amplify-api` returns `ETag: <period>:<version>` and `Cache-Control: private, max-age=30`, and keeps an in-process cache keyed by version. One WSO2 sends `If-None-Match` and gets **304** when nothing changed. TanStack Query uses `staleTime: 60s`, prefetching when the Amplify menu opens.
- **Target:** p95 under 50 ms at the API for leaderboard, position and Team pages (load test in M11).
- **Rebuildable:** `POST /maintenance/rebuild-recognition` recomputes everything from the ledger. Recognition is never a source of truth.
- Periods: `ALL` now. Monthly and quarterly rows are ready if the PO picks a leaderboard period (plan D6, open); they cost one extra upsert per award.

## announcement — S5 Announcements

```mermaid
erDiagram
    ANNOUNCEMENT["announcement (AR)"] {
        uuid campaign_id PK
        bigint outbox_id
        text space "novera (older rows: club or dev-test)"
        text thread_key "idempotency key amplify:{campaignId} (older rows: campaign-{id})"
        text chat_message_name "novera:{campaignId} marker"
        text chat_thread_name "unused since ADR-047 (V011)"
        timestamptz queued_at
        timestamptz attempted_at "set before the Novera call (V022)"
        timestamptz sent_at
        timestamptz failed_at
        text last_error
    }
```

**Virtual FKs**

| Domain | table.key | Domain | table.fk |
| --- | --- | --- | --- |
| campaign | `campaign.id` | announcement | `announcement.campaign_id` |
| messaging | `outbox.id` | announcement | `announcement.outbox_id` |

Derived status (`announcement_v`): `SENT` / `FAILED` / `QUEUED` from the timestamps. Failed rows feed the admin retry view.

`attempted_at` (V022, nullable) is saved before jobs calls Novera. It does not change the derived status. A `QUEUED` row with `attempted_at` set is not sent again: jobs marks it `FAILED` with `last_error` starting "Delivery unknown:". The admin retry clears `failed_at` and `attempted_at` (ADR-047).

## messaging, audit, config — infrastructure

```mermaid
erDiagram
    OUTBOX["messaging_outbox"] {
        bigint id PK "identity, queue order"
        text aggregate_type
        text aggregate_id
        text event_type
        jsonb payload "no tokens, no commentary"
        text idempotency_key UK
        enum status "PENDING IN_PROGRESS DONE FAILED"
        int attempts
        timestamptz next_attempt_at
        text locked_by
        timestamptz locked_until
        text last_error
        text correlation_id
        timestamptz created_at
        timestamptz processed_at
    }
    IDEMPOTENCY_KEY["messaging_idempotency_key"] {
        text employee_id PK
        text key PK "Idempotency-Key header"
        text request_hash
        int response_status
        jsonb response_body
        timestamptz expires_at "24 h"
    }
    AUDIT_LOG["audit_log (partitioned by month on at)"] {
        uuid id PK "uuidv7()"
        timestamptz at PK "partition key"
        text actor_id
        text_array actor_roles
        text action
        text entity_type
        text entity_id
        enum outcome "SUCCESS DENIED FAILED"
        jsonb before "changed fields only"
        jsonb after "changed fields only"
        text reason
        text correlation_id
    }
    APP_SETTING["config_app_setting"] {
        text key PK
        jsonb value
        text updated_by
        timestamptz updated_at
        int version
    }
```

**Virtual FKs**

| Domain | table.key | Domain | table.fk |
| --- | --- | --- | --- |
| identity | `employee.employee_id` | audit | `audit_log.actor_id` |
| identity | `employee.employee_id` | messaging | `idempotency_key.employee_id` |
| identity | `employee.employee_id` | config | `app_setting.updated_by` |

- **Outbox:** written in the same transaction as the aggregate change. Jobs claim with `FOR UPDATE SKIP LOCKED`. Partial index on `next_attempt_at WHERE status = 'PENDING'`. `DONE` rows older than 30 days are purged by the daily `POST /maintenance/partitions` call (B10). (Outbox keeps a `bigint` identity id because strict queue order matters more than global uniqueness.)
- **Audit:** **retained 5 years** (decided; B17 closed the audit part of plan D7). Monthly partitions on `at`, created 3 months ahead. Partitions older than 60 months are detached and dropped by the same daily `/maintenance/partitions` call (which also creates partitions ahead and sweeps expired `oauth_state` rows), and each drop is itself audited. Append-only: insert/select grants only.
- **Settings seed:** `leaderboard.top_n = 3`, `team.visibility = TEAM` ([leaderboards.md](../architecture/solution/Phase%201/leaderboards.md)), `campaign.default_window_days = 30` (C7), `po.review_sla_hours = 48` ([po-dashboard.md](../architecture/solution/Phase%201/po-dashboard.md)), `posts.window_days = 14`, `connection.reminder_days = 7`, `connection.token_grace_days = 1`, `audit.retention_months = 60`, `sharing.enabled = true`, `announcements.enabled = true`.

---

## Domain events → which table changes

**This is the one event catalogue** for phase 1 (B9). [phase1-domains](../architecture/solution/Phase%201/phase1-domains.md#domain-events-outbox--jobs-table) and the plan link here instead of keeping their own lists. Every event is a `messaging_outbox` row (`event_type` = the name below), written in the same transaction as the producer's change, and claimed by `amplify-jobs` with `FOR UPDATE SKIP LOCKED`.

| Event (outbox `event_type`) | Publisher | Producer writes | Consumer | Consumer writes | Idempotency key |
| --- | --- | --- | --- | --- | --- |
| `CampaignRegistered` | S1 (`amplify-api`, Save or Save & Share Now) | `campaign` | S5 announcement handler (jobs) | `announcement` (queued), then Novera notification (ADR-047) | `campaign.id` |
| `CampaignAnnounced` | S5 (jobs) | `announcement` (`sent_at`) | — (admin view only) | — | `outbox.id` |
| `ConnectionReady` | S2 (api, OAuth complete or reconnect) | `connection_member_connection`, `provider_token` | C1, channel banners | — | `member_urn` + `connected_at` |
| `ConnectionRevoked` | S2 (jobs on a LinkedIn 401, or consent withdrawn) | `member_connection.revoked_at` | C1 | unpublished `share_request` rows: `failed_at`, `failure_reason = NEEDS_RECONNECT` | `member_urn` + `revoked_at` |
| `ConnectionRemoved` | S2 (api, Remove Connection) | `member_connection.removed_at`; token row deleted | C1 | as above | `member_urn` + `removed_at` |
| `RepostRequested` | C1 (api, new share or retry, ADR-015) | `sharing_share_request` | C1 LinkedIn adapter (jobs) | `share_request.published_at` + `sharing_engagement`, or `failed_at` | `share_request.id` + `attempts` |
| `EngagementRecorded` | C1 (jobs) | `sharing_engagement` | C2 score pass (jobs) | `scoring_points_ledger` (`AMP-…`, `HELD`) | `engagement.id` |
| `RepostFailed` | C1 (jobs) | `share_request.failed_at` | channel (My shares shows FAILED) | — | `share_request.id` + `attempts` |
| `ExternalShareSubmitted` | S3 (api) | `external_sharing_external_share` | PO queue (read model only) | — | `external_share.id` |
| `ExternalShareApproved` | S3 (api, `amplify_po`) | `external_share.decision` | C2 (same transaction in api) | `points_ledger` (`AMP-…`, `OWN_POST`) | `external_share.id` |
| `ExternalShareRejected` | S3 (api, `amplify_po`) | `external_share.decision`, `decision_reason` | — | — | `external_share.id` |
| `ExternalShareAmplified` | S3 (api, `amplify_po`, approved claims only, C4) | `external_share.amplified_at` | C2 (same transaction in api) | `points_ledger` top-up (`AMP-…`, `OWN_POST_AMPLIFIED`, difference) | `external_share.id` + `AMPLIFIED` |
| `PointsAwarded` / `PointsAdjusted` / `PointsReversed` | C2 (jobs or api) | `scoring_points_ledger` | S4 | `recognition.*` (same transaction, B12) | ledger `reference` |
| `EngagementDeleted` *(future phase, ADR-018)* | C1 verification pass | `engagement.deleted_at`, `engagement_verification` | C2 | `points_ledger` (`REV-…`, reason `ENGAGEMENT_DELETED`) | `engagement.id` |

The stored `messaging_outbox.idempotency_key` is `<event_type>:` + the key parts above, joined by `:` (for example `RepostRequested:{id}:2`). The prefix keeps two events of one aggregate that share key parts (`RepostRequested` / `RepostFailed`, or the three `ExternalShare*` events) from colliding on the unique key.

**Not events, on purpose:** campaign opening and closing, and connection expiry, are **time-derived** from `opens_at` / `closes_at` / `access_expires_at` in the `*_v` views, so there's no `CampaignOpened` or `ConnectionExpired` event. `EmployeeErased` is **not in phase 1** (C3, ADR-016).

## Database login and grants

Since ADR-043 there is **one owner login** that owns the database objects and **one schema** (the login's name,
`dbSchema` overrides); every table is named `<context>_<name>`. The migrate task and amplify-jobs connect as the
owner. **amplify-api connects as a second login** (AMP-R16, ADR-054) that owns nothing and holds
only the grants `db_grant_api_login` (V040) gives it. A context reads and writes only its own tables (ADR-005); that
is a convention the database doesn't enforce.

What the database enforces:
- **The API login** can't TRUNCATE, create or alter objects, touch triggers, update a token, mark points PAID, change
  or delete audit rows, write the Coins run and issue tables, delete outbox rows, or run the maintenance, erase or
  partition functions (V040).
- V021 triggers keep the points ledger from being deleted or changed beyond its settlement and verification columns,
  and keep the audit log from being updated or deleted (for every login).
- Partition maintenance runs through `SECURITY DEFINER` functions that pin the `search_path` with
  `SET search_path FROM CURRENT`, revoked from PUBLIC. Enums are `text` + `CHECK`, and `*_v` views are
  `security_invoker`. `sharing_share_request_v` leaves out `commentary`.

**Setting up the API login (once per environment):**
1. The DBA creates it, with no attribute beyond LOGIN and no membership of the owner:
   `CREATE ROLE amplify_api_<env>_user LOGIN PASSWORD '<secret>'; GRANT CONNECT ON DATABASE <db> TO amplify_api_<env>_user;`
2. The migrate task runs with `BAL_CONFIG_VAR_APILOGIN=amplify_api_<env>_user` (and keeps it set, so later
   migrations grant new tables). `checks/d4_api_login.sql` confirms the result.
3. amplify-api: `BAL_CONFIG_VAR_DBUSER=amplify_api_<env>_user`, `BAL_CONFIG_VAR_DBPASSWORD` (secret) and
   `BAL_CONFIG_VAR_DBSCHEMA=<owner login>` (the schema is the owner's, not named after the API login).
   amplify-jobs keeps the owner login.
4. Roll back by pointing amplify-api's `DBUSER`/`DBPASSWORD` at the owner again; nothing else changes.

A migration that adds a table the API must not write in full adds it to the narrowed list in `db_grant_api_login`
(a later migration replaces the function); otherwise the table gets the default grants.

The tables below describe V011-V020 as they were first written; where they name a role or a grant, read it as
history.

**As built after M3 (V011–V014):**

| Script | What it changes |
| --- | --- |
| `V011__announcement_thread_name.sql` | `announcement.chat_thread_name` (the thread Chat returned with each Club card, M6a; unused since Google Chat was removed, ADR-047). Recreates `announcement_v` to pick up the column and re-grants `SELECT` to the same roles as V008 |
| `V012__recognition_lock_maintenance_timeout.sql` | `pg_advisory_xact_lock(1634561133)` first in `apply_ledger_entry`, `rerank`, `rebuild` (lock order above). `lock_timeout = 5s` on the six upkeep functions, so daily upkeep gives up instead of queueing every token and audit write behind an `ACCESS EXCLUSIVE` request; `run_partition_maintenance` takes advisory lock 1634561134 so two upkeep calls don't race. Owners and grants unchanged |
| `V013__idle_timeout_dashboard_indexes.sql` | `idle_in_transaction_session_timeout = '30s'` (set per connection in the JDBC options since ADR-043, not on a role), so a session the runtime leaves idle in a transaction releases its locks (R-13). Indexes `points_ledger (created_at)` and partial `share_request (failed_at) WHERE failed_at IS NOT NULL`, the two the planner used for the PO dashboard tiles (EXPLAIN in `docs/migrations/2026-10-17-v013-idle-timeout-dashboard-indexes.md`). `COMMENT ON FUNCTION` for the lock order |
| `V014__point_actions_all_phases.sql` | `point_rule_action_check` and `points_ledger_action_check` also accept `REACTION`, `COMMENT`, `CHALLENGE_ENTRY` and `CHALLENGE_WINNER`, so the whole points table fits without a later schema change. Nothing awards them yet (likes and comments need Community Management; Challenge entry and winner are PO adjustments for now). `sharing_engagement.action` is unchanged. Seeds S005 to S007 price them (REACTION 1, COMMENT 1, CHALLENGE_ENTRY 10, CHALLENGE_WINNER 25 from 2026-10-19) and add `leaderboard.top_scope` |

**As built after V014 (V015–V020):**

| Script | What it changes |
| --- | --- |
| `V015__linkedin_consent.sql` | `connection_linkedin_consent`, the Link Me decision (`CONSENTED` or `DECLINED`) with the optional LinkedIn profile URL a person who declined typed. Private like the member URN |
| `V016__token_grace_one_day.sql` | `connection.token_grace_days` from 5 to 1 (ADR-002) on a database that still holds the old default; S008 does the same on a fresh one |
| `V017__narrow_token_grants.sql` | (removed by ADR-043: it narrowed the token grants per role; there are no grants now, and the token is protected by app encryption and the erasure function) |
| `V018__erase_employee_function.sql` | `identity.erase_employee(p_employee_id, p_actor, p_reason)`, the audited erase (ADR-040): connection, tokens, consent, idempotency keys, commentary and names go; the ledger, engagements, shares and audit rows stay under the pseudonymous id |
| `V019__dev_post_link_http.sql` | `campaign.resource_url` also accepts the local stack's one http dev origin; the app's `campaignLinkOrigins` stays the production policy |
| `V020__employee_alias.sql` | `identity_employee_alias`: a re-created Asgardeo account maps to the first employee id (ADR-041); `amplify_api` SELECT, INSERT, `amplify_jobs` and `amplify_readonly` SELECT |
| `V021__immutable_ledger_and_audit.sql` | |
| `V022__announcement_attempted_at.sql` | nullable `announcement.attempted_at timestamptz`, the Novera attempt marker (ADR-047). Jobs saves it before the call; a row already attempted is never sent again automatically |
| `V024__external_share_note.sql` | nullable `external_sharing_external_share.note` (1 to 500 characters), the employee's note for the reviewer; recreates `external_sharing_external_share_v` so it carries the column; `identity_erase_employee` also clears it (`claimNotes` in its result) |
| `V025__engagement_sync.sql` | `connection_org_connection` (the company page's token pointers, tokens in `connection_provider_token` as ORG), `sharing_sync_cursor`, `sharing_api_usage`, `sharing_native_intent`; `sharing_engagement.action` also allows `REACTION` and `COMMENT`. Erasure unchanged (no personal data in the new tables) |
| `V028__member_post_reach.sql` | `connection_member_analytics` (an employee's Reach connection: token pointers into `connection_provider_token` with the new owner type `MEMBER_ANALYTICS`), `sharing_engagement_metric` (impressions and members reached of an in-app share's post, the latest value per post per UTC day), `connection_oauth_state.purpose` (`CONNECT`, `PAGE`, `REACH`). `identity_erase_employee` also deletes the Reach connection and its tokens (`reachConnections`); readings stay |
| `V033__own_posts_in_amplify.sql` | Own posts written in Amplify (ADR-051): `sharing_share_request.kind` accepts `OWN_POST`; `campaign_id` and `target_resource_urn` become nullable, with `share_request_own_post_ck` (an own post has neither, a campaign share has both); `share_request_own_post_idx` for the weekly limit; `sharing_engagement.action` accepts `OWN_POST`. The text is the commentary (cleared on publish and by erasure, unchanged). S020 seeds `own_post.weekly_limit = 3`, `own_post.min_length = 50`, `own_post.required_text = ""` |
| `V034__fractional_coins.sql` | Fractional Coins: `scoring_coin_issue.coins` and `block_coins` become `numeric(14,2)`, `scoring_coin_run.coins_sent` `numeric(16,2)`, so a rate such as 1 point = 0.01 Coins (`coin.block_points = 1`, `coin.block_coins = 0.01`) works. `coin_issue_blocks_ck` is rewritten without integer division: (carry in + points in − carry out) is a whole number of blocks and the Coins are exactly blocks × block_coins. Existing rows keep their values |
| `V035__own_post_photo.sql` | An own post's photo (ADR-051 amendment 2026-12-09): `sharing_share_request.image_urn` (LinkedIn's `urn:li:image:` id; the bytes are never stored) and `image_alt_text` (at most 300 characters, cleared on publish like the commentary), with `share_request_image_ck` (only an own post has a photo, alt text only with a photo). `identity_erase_employee` also clears the alt text. V034 is fractional Coins on another branch |
| `V036__own_post_photos.sql` | Up to 20 photos per own post (ADR-051 amendment 2026-12-10): `sharing_share_request.images jsonb` (`[{imageUrn, altText?}]`, 1 to 20, each a `urn:li:image:` id once, alt text 1 to 300 characters; `sharing_valid_images`) takes over from V035's `image_urn` and `image_alt_text` (a queued photo is copied across; expand/contract: the old columns stay, unused, until a later migration drops them once this code is live; erasure clears both), with `share_request_images_ck` (only an own post has photos). `identity_erase_employee` clears every alt text and keeps the ids (`sharing_images_without_alt`). S021 seeds `own_post.max_photos = 5` |
| `V037__mention_consent.sql` | Tagging colleagues with their consent (ADR-052): `connection_mention_consent` (one row per employee, `allowed`, `decided_at`, `version`; no row = not allowed, tagging is opt-in) and `connection_member_connection.member_name` (the LinkedIn name from connect, the text a mention carries). `identity_erase_employee` also deletes the consent row (`mentionConsents` in its result); `member_name` goes with the connection row |
| `V038__referral_answer.sql` | How an employee heard about Amplify (#2576): `identity_referral_answer` (one row per employee; `channel` COLLEAGUE, NOVERA, GOOGLE_CHAT, MANAGER, OTHER or SKIPPED; `referrer_id` only for COLLEAGUE and never the person; `other_text` only for OTHER). `identity_erase_employee` also deletes the person's own answer (`referralAnswers` in its result) |
| `V039__referral_no_google_chat.sql` | Drops the GOOGLE_CHAT answer (#2596): Amplify posts to no Chat space and Novera's cards already arrive in Google Chat. Existing GOOGLE_CHAT answers become OTHER with the text "Google Chat"; the channel check then allows COLLEAGUE, NOVERA, MANAGER, OTHER and SKIPPED |
| `V040__api_login_grants.sql` | amplify-api's least-privilege login (AMP-R16, ADR-054): `db_grant_api_login(login)` (owner only) starts from nothing and grants SELECT/INSERT/UPDATE/DELETE on every table and SELECT on every view, narrower where only the worker writes: `connection_provider_token` no UPDATE; `scoring_points_ledger` UPDATE only `status`, `status_changed_at`, `verification`, `verified_at`, `verification_reason` (never `paid_at`/`coin_reference`); `audit_log` SELECT, INSERT; `scoring_coin_run`/`_issue` SELECT; `messaging_outbox` no DELETE; `schema_version` nothing; EXECUTE only on `recognition_apply_ledger_entry`, `recognition_rerank`, `config_int_setting`. Never ownership, CREATE, TRUNCATE or TRIGGER. Refuses the owner, a missing login, one with any attribute beyond LOGIN, or a member of the owner. The runner calls it after every run when `apiLogin` is set |


Grants are only the API login's (V040). The review proposals about `REVOKE` on the old app roles (jobs-db review D4/D5, H3) no longer apply; V021 covers the ledger and the audit log, V040 the API login, and `REVOKE TEMPORARY ON DATABASE <db> FROM PUBLIC` is a DBA decision.

## Decisions from review (2026-10-16)

| # | Question | Decision |
| --- | --- | --- |
| 1 | Cross-context FKs | **None.** Virtual FKs, documented per section |
| 2 | Repost kinds per campaign | **Phase 1: reposts only, one per campaign per employee** (plain or with thoughts, tier by kind) |
| 3 | Comments / reactions | **Out of scope for phase 1**; decided later |
| 4 | `engagement_metric` | **Future phase** (todo in the plan) |
| 5 | Audit retention | **5 years**, monthly partitions (closed, B17) |
| 6 | Erasure | **Deferred to a future phase** (C3, ADR-016). Future design: anonymize `identity_employee`. Pilot runs under a checklist exception |
