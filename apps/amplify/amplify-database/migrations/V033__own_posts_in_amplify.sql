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

-- V033: employees write their own post in Amplify and Amplify publishes it (ADR-051). It replaces pasting a link to a
-- post written elsewhere for review (V005, V024): the post goes out through the same queue as a campaign share, and
-- its points come from the engagement Amplify records when LinkedIn accepts it, with no review.
--
-- An own post is a share request of kind OWN_POST with no campaign and no target (the post is new); its text is the
-- commentary, which is cleared once published and by erasure, as before. Its engagement is OWN_POST on the post
-- itself (target = activity URN), so scoring prices it with the OWN_POST rule and pre-coin verification checks it
-- like a repost. Existing claims keep their review flow; nothing here changes them.

ALTER TABLE sharing_share_request DROP CONSTRAINT sharing_share_request_kind_check;
ALTER TABLE sharing_share_request ADD CONSTRAINT sharing_share_request_kind_check
    CHECK (kind IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY', 'OWN_POST'));

ALTER TABLE sharing_share_request ALTER COLUMN campaign_id DROP NOT NULL;
ALTER TABLE sharing_share_request ALTER COLUMN target_resource_urn DROP NOT NULL;
-- A campaign share has its campaign and target; an own post has neither. The (campaign_id, employee_id) unique key
-- doesn't apply to own posts (NULLs are distinct), so an employee can write more than one.
ALTER TABLE sharing_share_request ADD CONSTRAINT share_request_own_post_ck
    CHECK ((kind = 'OWN_POST') = (campaign_id IS NULL) AND (kind = 'OWN_POST') = (target_resource_urn IS NULL));

-- own_post.weekly_limit counts an employee's own posts of the last 7 days.
CREATE INDEX share_request_own_post_idx ON sharing_share_request (employee_id, requested_at) WHERE kind = 'OWN_POST';

ALTER TABLE sharing_engagement DROP CONSTRAINT sharing_engagement_action_check;
ALTER TABLE sharing_engagement ADD CONSTRAINT sharing_engagement_action_check
    CHECK (action IN ('REPOST', 'REPOST_COMMENTARY', 'SHARE', 'SHARE_COMMENTARY', 'OWN_POST', 'REACTION', 'COMMENT'));
