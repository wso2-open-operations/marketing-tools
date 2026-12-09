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

-- V034: fractional Coins. The PO team can set a rate such as 1 point = 0.01 Coins (coin.block_points = 1,
-- coin.block_coins = 0.01), so a conversion can send 0.37 Coins. Coin amounts get 2 decimal places (the Coins service
-- takes up to 9); points stay whole. Existing rows keep their values (an int fits numeric(14,2) exactly).

ALTER TABLE scoring_coin_issue DROP CONSTRAINT coin_issue_blocks_ck;

ALTER TABLE scoring_coin_issue
    ALTER COLUMN coins TYPE numeric(14, 2),
    ALTER COLUMN block_coins TYPE numeric(14, 2);

ALTER TABLE scoring_coin_run
    ALTER COLUMN coins_sent TYPE numeric(16, 2);

-- Whole blocks only, and the points add up: carry in + points in = blocks x block_points + carry out, and the Coins
-- are exactly blocks x block_coins.
ALTER TABLE scoring_coin_issue ADD CONSTRAINT coin_issue_blocks_ck CHECK (
    (carry_in + points_in - carry_out) % block_points = 0
    AND coins = ((carry_in + points_in - carry_out) / block_points) * block_coins);
