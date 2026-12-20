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

-- S025: the monthly Coins rule (ADR-048 amendment 2026-12-18, V043). Admins change them; their change survives a
-- re-seed.
--   coin.month_threshold_points  points a person must earn in a month for that month to convert (all of them do)
--   coin.conversion_day          day of the next month (1-28, 00:00 UTC) the month is decided and converted; the days
--                                after it, to the 28th, only retry what that run could not finish

INSERT INTO config_app_setting (key, value)
VALUES ('coin.month_threshold_points', '100'),
       ('coin.conversion_day', '5')
ON CONFLICT (key) DO NOTHING;
