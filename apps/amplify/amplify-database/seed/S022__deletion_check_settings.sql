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

-- S022: the deletion check (amplify-jobs `POST /engagement/recheck`, ADR-053). Points for a post deleted on LinkedIn
-- are reversed within minutes instead of at the next Coins run. Admins change these on Amplify Admin; a change
-- survives a re-seed.
--   engagement.recheck_enabled             the scheduler job fires (and amplify-jobs checks) only when true
--   engagement.recheck_schedule            how often it runs (scheduler format, at least every minute)
--   engagement.recheck_interval_minutes    a row is checked again at most this often
--   engagement.recheck_window_days         rows earned in the last N days are checked
--   engagement.recheck_max_per_run         most rows one run checks, newest first
--   engagement.recheck_daily_call_budget   LinkedIn calls per API per UTC day the check stops at, below each API's own

INSERT INTO config_app_setting (key, value)
VALUES ('engagement.recheck_enabled', 'true'),
       ('engagement.recheck_schedule', '"@every 15m"'),
       ('engagement.recheck_interval_minutes', '30'),
       ('engagement.recheck_window_days', '7'),
       ('engagement.recheck_max_per_run', '40'),
       ('engagement.recheck_daily_call_budget', '300')
ON CONFLICT (key) DO NOTHING;
