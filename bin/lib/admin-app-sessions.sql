-- Workforce issue 493: after ./bin/reset-admin.sh has recovered the emergency administrator at the sign-in server,
-- the administrator's own sessions inside Workforce end too. Run by psql inside the application's database container,
-- on stdin, with
--   -v issuer=<the Workforce sign-in's issuer> -v subject=<admin's address at the sign-in server> -v subject2=<the
--   recovery address, or the same> -v recovery=<the recovery's id>.
-- The same statements as the appliance controller's own copy (controller/sql/admin-app-sessions.sql in the Workforce
-- source), with this script's name as the audit's actor: a change to one belongs in the other.
--
-- The emergency administrator's login is the system account (is_system_account) whose subject is its address at the
-- sign-in server. Each of its sessions still going ends as RESET: the next request from any of its browsers or phones
-- is signed out on the spot. Nobody else's session is touched, and nothing is deleted. An audit line in the same
-- transaction says how many ended. Run again, nothing is left to end, and it says 0.
-- Prints one marker line: NO_APP_SCHEMA | NO_ACCOUNT | ENDED <n>.
\set ON_ERROR_STOP on
SELECT to_regclass('public.sign_in_session') IS NOT NULL AND to_regclass('public.app_user') IS NOT NULL AS has_app \gset
\if :has_app
  BEGIN;
  SELECT count(*) > 0 AS has_account FROM app_user u
   WHERE rtrim(u.oidc_issuer, '/') = rtrim(:'issuer', '/')
     AND lower(u.oidc_subject) IN (lower(:'subject'), lower(:'subject2'))
     AND u.is_system_account \gset
  \if :has_account
    WITH target AS (
        SELECT u.id FROM app_user u
         WHERE rtrim(u.oidc_issuer, '/') = rtrim(:'issuer', '/')
           AND lower(u.oidc_subject) IN (lower(:'subject'), lower(:'subject2'))
           AND u.is_system_account
    ), ended AS (
        UPDATE sign_in_session s SET ended_at = now(), end_reason = 'RESET'
          FROM target t
         WHERE s.app_user_id = t.id AND s.ended_at IS NULL
        RETURNING s.app_user_id
    )
    INSERT INTO audit_event (organisation_id, actor_subject, action, resource_type, resource_id, outcome, diff)
    SELECT (SELECT g.organisation_id FROM user_access_grant g WHERE g.app_user_id = t.id
             ORDER BY g.effective_from LIMIT 1),
           'system:reset-admin', 'EMERGENCY_ADMIN_RECOVERED', 'app_user', t.id::text, 'SUCCESS',
           jsonb_build_object('sessionsEnded', (SELECT count(*) FROM ended e WHERE e.app_user_id = t.id),
                              'recovery', :'recovery')
      FROM target t;
    SELECT coalesce(sum((a.diff->>'sessionsEnded')::int), 0) AS n FROM audit_event a
     WHERE a.action = 'EMERGENCY_ADMIN_RECOVERED' AND a.actor_subject = 'system:reset-admin'
       AND a.diff->>'recovery' = :'recovery' AND a.occurred_at >= now() \gset
    COMMIT;
    \echo ENDED :n
  \else
    ROLLBACK;
    \echo NO_ACCOUNT
  \endif
\else
  \echo NO_APP_SCHEMA
\endif
