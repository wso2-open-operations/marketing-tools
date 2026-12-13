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

-- V037: tagging colleagues in posts, with their consent (ADR-052).
--   connection_mention_consent  whether an employee lets colleagues tag them in Amplify posts. No row = not allowed:
--                               tagging is opt-in, off until the person turns it on in My Connections
--   connection_member_connection.member_name  the person's name as LinkedIn gave it at connect (OIDC `name`), the
--                               text a mention of them carries so LinkedIn links it
--   sharing_share_request.commentary  stored text holds the tag tokens behind the names readers see, so it may be
--                               longer than LinkedIn's 3000 characters; the 3000 limit is on the visible text
-- Erasure deletes the consent row; member_name goes with the connection row it already deletes.

CREATE TABLE connection_mention_consent (
    -- identity_employee.employee_id (virtual FK, ADR-005)
    employee_id text        PRIMARY KEY CHECK (length(employee_id) BETWEEN 1 AND 255),
    allowed     boolean     NOT NULL,
    decided_at  timestamptz NOT NULL,
    version     int         NOT NULL DEFAULT 1 CHECK (version > 0)
);

ALTER TABLE connection_member_connection
    ADD COLUMN member_name text CHECK (member_name IS NULL OR length(member_name) BETWEEN 1 AND 200);

-- 3000 visible characters plus up to five tag tokens (sharing:STORED_TEXT_MAX_LENGTH). Widening: no row fails it.
ALTER TABLE sharing_share_request
    DROP CONSTRAINT sharing_share_request_commentary_check,
    ADD CONSTRAINT sharing_share_request_commentary_check CHECK (length(commentary) <= 5000);

-- V036's erasure, unchanged except that it also deletes the mention consent and reports how many it deleted.
CREATE OR REPLACE FUNCTION identity_erase_employee(p_employee_id text, p_actor text, p_reason text)
    RETURNS jsonb
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path FROM CURRENT
AS $fn$
DECLARE
    v_tokens       int;
    v_connections  int;
    v_states       int;
    v_consents     int;
    v_idempotency  int;
    v_commentary   int;
    v_engagements  int;
    v_notes        int;
    v_wallets      int;
    v_reach        int;
    v_mentions     int;
    v_employee     int;
    v_standings    int;
    v_result       jsonb;
BEGIN
    IF p_employee_id IS NULL OR length(p_employee_id) = 0 THEN
        RAISE EXCEPTION 'employee id is required';
    END IF;
    IF p_actor IS NULL OR length(p_actor) = 0 THEN
        RAISE EXCEPTION 'actor is required';
    END IF;

    DELETE FROM connection_provider_token
     WHERE owner_type IN ('MEMBER', 'MEMBER_ANALYTICS') AND owner_id = p_employee_id;
    GET DIAGNOSTICS v_tokens = ROW_COUNT;
    DELETE FROM connection_member_connection WHERE employee_id = p_employee_id;
    GET DIAGNOSTICS v_connections = ROW_COUNT;
    DELETE FROM connection_member_analytics WHERE employee_id = p_employee_id;
    GET DIAGNOSTICS v_reach = ROW_COUNT;
    DELETE FROM connection_oauth_state WHERE employee_id = p_employee_id;
    GET DIAGNOSTICS v_states = ROW_COUNT;
    DELETE FROM connection_linkedin_consent WHERE employee_id = p_employee_id;
    GET DIAGNOSTICS v_consents = ROW_COUNT;
    DELETE FROM messaging_idempotency_key WHERE employee_id = p_employee_id;
    GET DIAGNOSTICS v_idempotency = ROW_COUNT;
    DELETE FROM scoring_coin_wallet WHERE employee_id = p_employee_id;
    GET DIAGNOSTICS v_wallets = ROW_COUNT;
    DELETE FROM connection_mention_consent WHERE employee_id = p_employee_id;
    GET DIAGNOSTICS v_mentions = ROW_COUNT;

    -- image_alt_text is V035's column, kept until the contract migration drops it.
    UPDATE sharing_share_request
       SET commentary = NULL, images = sharing_images_without_alt(images), image_alt_text = NULL
     WHERE employee_id = p_employee_id
       AND (commentary IS NOT NULL OR image_alt_text IS NOT NULL
            OR jsonb_path_exists(images, '$[*].altText'));
    GET DIAGNOSTICS v_commentary = ROW_COUNT;
    UPDATE sharing_engagement SET actor_member_urn = 'urn:li:person:erased'
        WHERE employee_id = p_employee_id AND actor_member_urn <> 'urn:li:person:erased';
    GET DIAGNOSTICS v_engagements = ROW_COUNT;
    UPDATE external_sharing_external_share SET note = NULL WHERE employee_id = p_employee_id AND note IS NOT NULL;
    GET DIAGNOSTICS v_notes = ROW_COUNT;

    -- identity_employee.email is NOT NULL and UNIQUE: a placeholder that cannot collide and cannot be mistaken for
    -- an address (.invalid is reserved, RFC 6761). The person signing in again would overwrite it.
    UPDATE identity_employee
       SET email = 'erased-' || substr(md5(employee_id), 1, 16) || '@amplify.invalid',
           display_name = 'Former participant'
     WHERE employee_id = p_employee_id
       AND (display_name <> 'Former participant' OR email NOT LIKE 'erased-%@amplify.invalid');
    GET DIAGNOSTICS v_employee = ROW_COUNT;
    UPDATE recognition_standing SET email = NULL, display_name = 'Former participant'
     WHERE employee_id = p_employee_id AND (email IS NOT NULL OR display_name <> 'Former participant');
    GET DIAGNOSTICS v_standings = ROW_COUNT;

    v_result := jsonb_build_object('tokens', v_tokens, 'connections', v_connections, 'oauthStates', v_states,
        'consents', v_consents, 'idempotencyKeys', v_idempotency, 'commentary', v_commentary,
        'engagements', v_engagements, 'claimNotes', v_notes, 'coinWallets', v_wallets, 'reachConnections', v_reach, 'mentionConsents', v_mentions, 'employee', v_employee,
        'standings', v_standings);

    INSERT INTO audit_log (actor_id, actor_roles, action, entity_type, entity_id, outcome, after, reason)
    VALUES (p_actor, ARRAY[session_user::text], 'EMPLOYEE_DATA_ERASED', 'employee', p_employee_id, 'SUCCESS',
            v_result || jsonb_build_object('calledBy', session_user), p_reason);
    RETURN v_result;
END
$fn$;

COMMENT ON FUNCTION identity_erase_employee(text, text, text) IS
    'Erases an employee''s personal data and keeps the pseudonymous ledger. Called by the leaver sweep and the manual runbook.';

REVOKE ALL ON FUNCTION identity_erase_employee(text, text, text) FROM PUBLIC;
