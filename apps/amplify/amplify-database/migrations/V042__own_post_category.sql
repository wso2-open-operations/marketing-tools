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

-- V042: what an own post is about (#2678). An employee who writes an own post picks one of the categories
-- the PO team uses for campaign posts (`campaign_category`: company event, product, ...). Campaign shares take their
-- category from their campaign, so only an own post carries one. No FK: `campaign_category` belongs to the campaign
-- context and contexts never reference each other's tables (ADR-005); amplify-api checks the code is active when the
-- post is written. Posts written before this, and by a portal that doesn't send one yet, have none (NULL).
ALTER TABLE sharing_share_request
    ADD COLUMN category_code text
        CONSTRAINT share_request_category_code_ck CHECK (category_code ~ '^[A-Z][A-Z0-9_]{0,49}$'),
    ADD CONSTRAINT share_request_category_own_post_ck CHECK (category_code IS NULL OR kind = 'OWN_POST');
