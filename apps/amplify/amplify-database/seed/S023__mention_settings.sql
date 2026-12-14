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

-- S023: how many people or pages one post or one repost's thoughts may tag (ADR-052 amendment 2026-12-14). The PO
-- team changes it on Amplify Admin; an admin's or the PO team's change survives a re-seed.
--   mention.max_per_post  most tags in one post (1 to 20; amplify-api clamps a stored value outside that)

INSERT INTO config_app_setting (key, value)
VALUES ('mention.max_per_post', '5')
ON CONFLICT (key) DO NOTHING;
