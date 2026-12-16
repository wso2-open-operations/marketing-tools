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

-- D4: is amplify-api's least-privilege login (AMP-R16, V040) set up and granted? Run as the owner login after the
-- migrate task has run with `apiLogin`, from the owner's schema:
--   psql ... -v api_login=amplify_api_stg_user -f d4_api_login.sql
-- Read-only. Every row should say OK.

WITH l AS (SELECT :'api_login'::text AS name)
SELECT 'API login exists' AS item, (SELECT name FROM l) AS value,
       CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = (SELECT name FROM l)) THEN 'OK'
            ELSE 'ask the DBA: CREATE ROLE ' || (SELECT name FROM l) || ' LOGIN PASSWORD ...' END AS result
UNION ALL
SELECT 'API login is not the owner', current_user::text,
       CASE WHEN (SELECT name FROM l) <> current_user THEN 'OK' ELSE 'run as the owner login, not the API login' END
UNION ALL
SELECT 'API login has nothing beyond LOGIN', 'superuser/createrole/createdb/bypassrls/replication',
       CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = (SELECT name FROM l)
                           AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolbypassrls OR rolreplication))
            THEN 'OK' ELSE 'ask the DBA to remove the extra attributes' END
UNION ALL
SELECT 'API login is not a member of the owner', current_user::text,
       CASE WHEN NOT pg_has_role((SELECT name FROM l), current_user, 'MEMBER') THEN 'OK'
            ELSE 'ask the DBA: REVOKE ' || current_user || ' FROM ' || (SELECT name FROM l) END
UNION ALL
SELECT 'API login can connect', current_database()::text,
       CASE WHEN has_database_privilege((SELECT name FROM l), current_database(), 'CONNECT') THEN 'OK'
            ELSE 'ask the DBA: GRANT CONNECT ON DATABASE ' || current_database() || ' TO ' || (SELECT name FROM l) END
UNION ALL
SELECT 'granted (reads and writes campaigns)', 'campaign',
       CASE WHEN has_table_privilege((SELECT name FROM l), 'campaign', 'SELECT, INSERT, UPDATE, DELETE') THEN 'OK'
            ELSE 'run the migrate task with BAL_CONFIG_VAR_APILOGIN set' END
UNION ALL
SELECT 'no CREATE in the schema', current_schema()::text,
       CASE WHEN NOT has_schema_privilege((SELECT name FROM l), current_schema(), 'CREATE') THEN 'OK' ELSE 'FAIL' END
UNION ALL
SELECT 'no TRUNCATE on the ledger', 'scoring_points_ledger',
       CASE WHEN NOT has_table_privilege((SELECT name FROM l), 'scoring_points_ledger', 'TRUNCATE') THEN 'OK' ELSE 'FAIL' END
UNION ALL
SELECT 'can''t mark points PAID', 'scoring_points_ledger.paid_at',
       CASE WHEN NOT has_column_privilege((SELECT name FROM l), 'scoring_points_ledger', 'paid_at', 'UPDATE') THEN 'OK' ELSE 'FAIL' END
UNION ALL
SELECT 'no UPDATE on tokens', 'connection_provider_token',
       CASE WHEN NOT has_table_privilege((SELECT name FROM l), 'connection_provider_token', 'UPDATE') THEN 'OK' ELSE 'FAIL' END
UNION ALL
SELECT 'audit log is insert-only', 'audit_log',
       CASE WHEN NOT has_table_privilege((SELECT name FROM l), 'audit_log', 'UPDATE')
                 AND NOT has_table_privilege((SELECT name FROM l), 'audit_log', 'DELETE') THEN 'OK' ELSE 'FAIL' END
UNION ALL
SELECT 'no erase or maintenance functions', 'identity_erase_employee, messaging_run_partition_maintenance',
       CASE WHEN NOT has_function_privilege((SELECT name FROM l), 'identity_erase_employee(text, text, text)', 'EXECUTE')
                 AND NOT has_function_privilege((SELECT name FROM l), 'messaging_run_partition_maintenance()', 'EXECUTE')
            THEN 'OK' ELSE 'FAIL' END;
