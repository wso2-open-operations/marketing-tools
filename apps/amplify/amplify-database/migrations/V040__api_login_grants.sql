-- Copyright (c) 2026, WSO2 LLC. (https://www.wso2.com).
--
-- WSO2 LLC. licenses this file to you under the Apache License,
-- Version 2.0 (the "License"); you may not use this file except
-- in compliance with the License.
-- You may obtain a copy of the License at
--
-- http://www.apache.org/licenses/LICENSE-2.0
--
-- Unless required by applicable law or agreed to in writing,
-- software distributed under the License is distributed on an
-- "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
-- KIND, either express or implied.  See the License for the
-- specific language governing permissions and limitations
-- under the License.

-- V040: a least-privilege login for amplify-api (AMP-R16, ADR-054). Every component used to
-- connect as the one login that owns every object, so a compromised amplify-api could drop the ledger triggers,
-- TRUNCATE tables or rewrite any row. amplify-api now connects as a second login the DBA creates, which owns nothing;
-- the owner login stays with the migrate task and amplify-jobs.
--
-- `db_grant_api_login(login)` gives that login what amplify-api needs and nothing else. The migrate task calls it
-- after every run when `apiLogin` is set, so a table a later migration adds is granted too. It starts from nothing
-- each time (REVOKE, then GRANT) in one transaction, so a grant removed here is removed there.
--
-- Default for a table: SELECT, INSERT, UPDATE, DELETE. Narrower, where only the worker or the migrate task writes:
--   connection_provider_token  no UPDATE (re-sealing is the worker's)
--   scoring_points_ledger      UPDATE only status and verification columns: never paid_at or coin_reference, so
--                              the API can't mark points PAID (the Coins conversion in amplify-jobs does)
--   audit_log                  SELECT, INSERT only (append-only)
--   scoring_coin_run/_issue    SELECT only (the Coins conversion writes them)
--   messaging_outbox           no DELETE (the worker purges)
--   schema_version             nothing (the migrate task's own)
-- Never: ownership, CREATE on the schema, TRUNCATE, TRIGGER, REFERENCES. Functions: EXECUTE only on the two a ledger
-- insert runs (recognition_apply_ledger_entry and the recognition_rerank it calls) and the read-only
-- config_int_setting the connection queries use; the maintenance, erase and partition functions stay revoked from
-- PUBLIC. A new sensitive table must be added to the narrowed list below.

CREATE FUNCTION db_grant_api_login(p_login text) RETURNS text
    LANGUAGE plpgsql
    SET search_path FROM CURRENT
AS $$
DECLARE
    v_schema   text := current_schema();
    v_narrowed text[] := ARRAY['connection_provider_token', 'scoring_points_ledger', 'audit_log', 'scoring_coin_run',
                               'scoring_coin_issue', 'messaging_outbox', 'schema_version'];
    v_tables   int := 0;
    r          record;
BEGIN
    IF p_login IS NULL OR p_login !~ '^[a-z_][a-z0-9_]{0,62}$' THEN
        RAISE EXCEPTION 'API login must be a plain lower-case identifier' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = p_login) THEN
        RAISE EXCEPTION 'API login % does not exist: ask the DBA to create it (LOGIN, no other attributes)', p_login
            USING ERRCODE = 'undefined_object';
    END IF;
    IF p_login = current_user OR p_login = session_user THEN
        RAISE EXCEPTION 'API login must not be the owner login %', current_user USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = p_login
                 AND (rolsuper OR rolcreaterole OR rolcreatedb OR rolbypassrls OR rolreplication)) THEN
        RAISE EXCEPTION 'API login % has more than LOGIN (superuser, createrole, createdb, bypassrls or replication)',
            p_login USING ERRCODE = 'insufficient_privilege';
    END IF;
    -- A member of the owner inherits ownership, which is what this login must not have.
    IF pg_has_role(p_login, current_user, 'MEMBER') THEN
        RAISE EXCEPTION 'API login % is a member of the owner login %', p_login, current_user
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    -- Start from nothing.
    EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA %I FROM %I', v_schema, p_login);
    EXECUTE format('REVOKE ALL ON ALL SEQUENCES IN SCHEMA %I FROM %I', v_schema, p_login);
    EXECUTE format('REVOKE ALL ON ALL FUNCTIONS IN SCHEMA %I FROM %I', v_schema, p_login);
    EXECUTE format('REVOKE ALL ON SCHEMA %I FROM %I', v_schema, p_login);
    EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', v_schema, p_login);

    -- Every table and view, through its parent (partitions are reached through their parent only).
    FOR r IN
        SELECT c.relname, c.relkind
          FROM pg_class c
         WHERE c.relnamespace = v_schema::regnamespace
           AND c.relkind IN ('r', 'p', 'v', 'm')
           AND NOT c.relispartition
           AND c.relname <> ALL (v_narrowed)
         ORDER BY c.relname
    LOOP
        IF r.relkind IN ('v', 'm') THEN
            EXECUTE format('GRANT SELECT ON %I.%I TO %I', v_schema, r.relname, p_login);
        ELSE
            EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %I.%I TO %I', v_schema, r.relname, p_login);
        END IF;
        v_tables := v_tables + 1;
    END LOOP;

    EXECUTE format('GRANT SELECT, INSERT, DELETE ON %I.connection_provider_token TO %I', v_schema, p_login);
    EXECUTE format('GRANT SELECT, INSERT ON %I.scoring_points_ledger TO %I', v_schema, p_login);
    EXECUTE format('GRANT UPDATE (status, status_changed_at, verification, verified_at, verification_reason) '
                   'ON %I.scoring_points_ledger TO %I', v_schema, p_login);
    EXECUTE format('GRANT SELECT, INSERT ON %I.audit_log TO %I', v_schema, p_login);
    EXECUTE format('GRANT SELECT ON %I.scoring_coin_run, %I.scoring_coin_issue TO %I', v_schema, v_schema, p_login);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE ON %I.messaging_outbox TO %I', v_schema, p_login);
    v_tables := v_tables + 6;

    -- Identity columns (audit_log, messaging_outbox) draw from sequences.
    EXECUTE format('GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA %I TO %I', v_schema, p_login);

    EXECUTE format('GRANT EXECUTE ON FUNCTION %I.recognition_apply_ledger_entry(varchar, int), '
                   '%I.recognition_rerank(text, int), %I.config_int_setting(text, int) TO %I',
                   v_schema, v_schema, v_schema, p_login);

    RETURN format('granted %s tables and views in %s to %s', v_tables, v_schema, p_login);
END;
$$;

-- Only the owner (the migrate task) runs it.
REVOKE ALL ON FUNCTION db_grant_api_login(text) FROM PUBLIC;

COMMENT ON FUNCTION db_grant_api_login(text) IS
    'Grants amplify-api''s least-privilege login what it needs (AMP-R16, V040). Run by the migrate task (apiLogin) after every run.';
