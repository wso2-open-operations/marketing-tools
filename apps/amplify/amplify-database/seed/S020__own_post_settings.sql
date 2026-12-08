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

-- S020: the rules for own posts written in Amplify (V033, ADR-051). The PO team changes them; an admin's or the PO
-- team's change survives a re-seed.
--   own_post.weekly_limit   own posts one employee may publish through Amplify in any 7 days (0 = no limit)
--   own_post.min_length     fewest characters a post needs (0 = no minimum)
--   own_post.required_text  text every post must contain, for example #ChoreoLabs (empty = none)

INSERT INTO config_app_setting (key, value)
VALUES ('own_post.weekly_limit', '3'),
       ('own_post.min_length', '50'),
       ('own_post.required_text', '""')
ON CONFLICT (key) DO NOTHING;
