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

-- V038: how an employee heard about Amplify (#2576). Asked once, in the dialog after an Amplify; Skip is an answer
-- too, so the question never comes back.
--   identity_referral_answer  one row per employee. referrer_id is set only for COLLEAGUE: the colleague they named,
--                             an Amplify user, never themselves. other_text only for OTHER.
-- Only dashboard users see who named whom (GET /dashboards/influence). Erasure deletes the person's own answer.

CREATE TABLE identity_referral_answer (
    -- identity_employee.employee_id (virtual FKs, ADR-005)
    employee_id text        PRIMARY KEY CHECK (length(employee_id) BETWEEN 1 AND 255),
    channel     text        NOT NULL CHECK (channel IN ('COLLEAGUE', 'NOVERA', 'GOOGLE_CHAT', 'MANAGER', 'OTHER', 'SKIPPED')),
    referrer_id text        CHECK (referrer_id IS NULL OR length(referrer_id) BETWEEN 1 AND 255),
    other_text  text        CHECK (other_text IS NULL OR length(other_text) BETWEEN 1 AND 200),
    answered_at timestamptz NOT NULL,
    CONSTRAINT referral_answer_referrer_ck CHECK ((channel = 'COLLEAGUE') = (referrer_id IS NOT NULL)),
    CONSTRAINT referral_answer_not_self_ck CHECK (referrer_id IS NULL OR referrer_id <> employee_id),
    CONSTRAINT referral_answer_other_ck CHECK (other_text IS NULL OR channel = 'OTHER')
);

CREATE INDEX referral_answer_answered_idx ON identity_referral_answer (answered_at);
CREATE INDEX referral_answer_referrer_idx ON identity_referral_answer (referrer_id) WHERE referrer_id IS NOT NULL;

-- V037's erasure, unchanged except that it also deletes the person's own answer and reports how many it deleted.
-- Answers that name the person stay: the board shows them as "Former participant" like every other erased name.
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
    v_referrals    int;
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
    DELETE FROM identity_referral_answer WHERE employee_id = p_employee_id;
    GET DIAGNOSTICS v_referrals = ROW_COUNT;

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
        'engagements', v_engagements, 'claimNotes', v_notes, 'coinWallets', v_wallets, 'reachConnections', v_reach, 'mentionConsents', v_mentions, 'referralAnswers', v_referrals, 'employee', v_employee,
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
