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

-- V039: drop the "Google Chat announcement" answer (#2596). Amplify posts to no Google Chat space; Novera is its one
-- announcement channel and its cards arrive in Google Chat, so the answer overlapped "Novera notification". An
-- answer already given keeps what the person said: it becomes Other, "Google Chat".

-- Blocks new answers until the constraint is replaced, so one the old backend saves mid-run can't fail the ALTER.
LOCK TABLE identity_referral_answer IN SHARE ROW EXCLUSIVE MODE;

UPDATE identity_referral_answer
   SET channel = 'OTHER', other_text = coalesce(other_text, 'Google Chat')
 WHERE channel = 'GOOGLE_CHAT';

ALTER TABLE identity_referral_answer
    DROP CONSTRAINT identity_referral_answer_channel_check,
    ADD CONSTRAINT identity_referral_answer_channel_check
        CHECK (channel IN ('COLLEAGUE', 'NOVERA', 'MANAGER', 'OTHER', 'SKIPPED'));
