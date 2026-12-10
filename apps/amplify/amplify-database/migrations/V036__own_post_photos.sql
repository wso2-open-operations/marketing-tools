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

-- V036: an own post can carry up to 20 photos, not one (ADR-051 amendment 2026-12-10). The PO team sets how many with
-- `own_post.max_photos` (S021, default 5); LinkedIn takes 2 to 20 in one multi-image post. V035's `image_urn` and
-- `image_alt_text` become one ordered list, `images` = `[{"imageUrn": "urn:li:image:...", "altText": "..."}]`; a photo
-- already queued is copied across as the first item.
--
-- Expand/contract: this migration only adds. `image_urn` and `image_alt_text` stay (nullable, no longer written or
-- read by the new code), so an amplify-api or amplify-jobs instance still on V035 code keeps working during a rolling
-- deploy, and an app rollback after V036 loses nothing. A later migration drops them once this code is live
-- everywhere. Until then erasure clears the old alt text too. Still only LinkedIn's ids: the bytes are never stored. The alt
-- text is the employee's words, so it is cleared on publish (amplify-jobs) and by erasure, like the commentary.

-- Whether a value is a list of 1 to 20 photos, each a LinkedIn image id (used once) with optional alt text of 1 to 300
-- characters. A CHECK can't hold a subquery, so it calls this.
CREATE FUNCTION sharing_valid_images(p_images jsonb)
    RETURNS boolean
    LANGUAGE sql
    IMMUTABLE
AS $fn$
    SELECT jsonb_typeof(p_images) = 'array'
       AND jsonb_array_length(p_images) BETWEEN 1 AND 20
       AND (SELECT bool_and(jsonb_typeof(i) = 'object'
                    AND coalesce(i ->> 'imageUrn', '') ~ '^urn:li:image:[A-Za-z0-9_-]{1,128}$'
                    AND (NOT i ? 'altText'
                         OR (jsonb_typeof(i -> 'altText') = 'string' AND length(i ->> 'altText') BETWEEN 1 AND 300))
                    AND (SELECT count(*) FROM jsonb_object_keys(i) k WHERE k NOT IN ('imageUrn', 'altText')) = 0)
              FROM jsonb_array_elements(p_images) i)
       AND (SELECT count(DISTINCT i ->> 'imageUrn') FROM jsonb_array_elements(p_images) i) = jsonb_array_length(p_images)
$fn$;

ALTER TABLE sharing_share_request
    ADD COLUMN images jsonb CHECK (images IS NULL OR sharing_valid_images(images));

UPDATE sharing_share_request
   SET images = jsonb_build_array(CASE WHEN image_alt_text IS NULL THEN jsonb_build_object('imageUrn', image_urn)
                                       ELSE jsonb_build_object('imageUrn', image_urn, 'altText', image_alt_text) END)
 WHERE image_urn IS NOT NULL;

-- Only an own post has photos.
ALTER TABLE sharing_share_request ADD CONSTRAINT share_request_images_ck CHECK (images IS NULL OR kind = 'OWN_POST');

-- The list without its alt text (publish and erasure keep the ids, drop the employee's words).
CREATE FUNCTION sharing_images_without_alt(p_images jsonb)
    RETURNS jsonb
    LANGUAGE sql
    IMMUTABLE
AS $fn$
    SELECT CASE WHEN p_images IS NULL THEN NULL
                ELSE (SELECT jsonb_agg(i - 'altText' ORDER BY n) FROM jsonb_array_elements(p_images) WITH ORDINALITY AS e(i, n))
           END
$fn$;

-- V035's erasure, unchanged except that it also clears the alt text of every photo in `images` (counted with the
-- commentary).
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

    -- image_alt_text is V035's column, kept until the contract migration drops it.
    UPDATE sharing_share_request
       SET commentary = NULL, images = sharing_images_without_alt(images), image_alt_text = NULL
     WHERE employee_id = p_employee_id
       AND (commentary IS NOT NULL OR image_alt_text IS NOT NULL
            OR jsonb_path_exists(images, '$[*] ? (exists(@.altText))'));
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
        'engagements', v_engagements, 'claimNotes', v_notes, 'coinWallets', v_wallets, 'reachConnections', v_reach, 'employee', v_employee,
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
