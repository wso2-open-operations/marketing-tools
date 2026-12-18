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

-- V041: reactions, comments and reshares on employees' own posts and reshares (#2673). The Reach refresh already reads
-- each measured post's impressions and members reached from LinkedIn member post analytics (V028); it now also reads
-- the post's REACTION, COMMENT and RESHARE totals with the same token, and measures own posts written in Amplify too.
-- Counts only: LinkedIn never says who reacted, commented or reshared, and no points depend on them. Readings taken
-- before this change keep 0.

ALTER TABLE sharing_engagement_metric
    ADD COLUMN reactions int NOT NULL DEFAULT 0 CHECK (reactions >= 0),
    ADD COLUMN comments  int NOT NULL DEFAULT 0 CHECK (comments >= 0),
    ADD COLUMN reshares  int NOT NULL DEFAULT 0 CHECK (reshares >= 0);
