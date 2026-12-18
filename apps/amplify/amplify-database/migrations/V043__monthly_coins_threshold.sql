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

-- V043: Coins convert once a month, for the month just ended, with a threshold and no carry-over (ADR-048 amendment
-- 2026-12-18). Someone whose points earned in that month reach `coin.month_threshold_points` gets all of them as Coins
-- at the rate (100 points = 10 Coins: 150 points are 15 Coins); below it nothing converts. Either way the month is
-- closed: nothing carries to the next one.
--
-- scoring_coin_issue.rule says which rule an issue follows. BLOCKS (every issue before this) keeps V034's check: whole
-- blocks, the rest carried. MONTHLY_THRESHOLD carries nothing in or out, and its Coins are the month's points at the
-- rate, truncated to whole cents, or less when a cap held some back (a cap's remainder is not carried either).
--
-- Points of a closed month that did not convert (below the threshold, not eligible when the month was decided, or
-- left when a later run gave up) get `coin_reference = 'EXP-YYYY-MM'` (no new column: the
-- V021/V026 guard already lets coin_reference change on an unpaid row). Every conversion query takes only rows with no
-- coin_reference, so an expired row is never paid; the screens show it as "not converted".
ALTER TABLE scoring_coin_issue
    ADD COLUMN rule text NOT NULL DEFAULT 'BLOCKS' CHECK (rule IN ('BLOCKS', 'MONTHLY_THRESHOLD'));
ALTER TABLE scoring_coin_issue DROP CONSTRAINT coin_issue_blocks_ck;
ALTER TABLE scoring_coin_issue ADD CONSTRAINT coin_issue_blocks_ck CHECK (
    (rule = 'BLOCKS'
        AND (carry_in + points_in - carry_out) % block_points = 0
        AND coins = ((carry_in + points_in - carry_out) / block_points) * block_coins)
    OR (rule = 'MONTHLY_THRESHOLD'
        AND carry_in = 0 AND carry_out = 0 AND points_in > 0
        AND coins <= trunc(points_in::numeric * block_coins / block_points, 2)));

-- A closed month's leftover rows, as the screens and the expiry read them.
CREATE INDEX points_ledger_expired_idx ON scoring_points_ledger (employee_id)
    WHERE coin_reference LIKE 'EXP-%';
