-- psql -X, privileged initializer, after migration. APP_DB_USER is a role
-- name, never its password. Apply again after each forward migration.
\set ON_ERROR_STOP on
\getenv app_role APP_DB_USER
BEGIN;
SELECT set_config('sandbox.app_role', :'app_role', true) AS target \gset
DO $$
DECLARE
  app pg_roles%ROWTYPE;
BEGIN
  SELECT * INTO STRICT app FROM pg_roles WHERE rolname = current_setting('sandbox.app_role');
  IF current_database() <> 'rinto_pmo_dev' OR current_user = app.rolname
     OR NOT app.rolcanlogin OR app.rolsuper OR app.rolcreatedb OR app.rolcreaterole
     OR app.rolreplication OR app.rolbypassrls
     OR EXISTS (SELECT FROM pg_auth_members WHERE member = app.oid)
     OR EXISTS (SELECT FROM pg_class WHERE relowner = app.oid)
     OR has_database_privilege(app.oid, current_database(), 'CREATE')
     OR has_schema_privilege(app.oid, 'public', 'CREATE') THEN
    RAISE EXCEPTION 'wrong database or privileged application role';
  END IF;
END $$;
GRANT CONNECT ON DATABASE rinto_pmo_dev TO :"app_role";
GRANT USAGE ON SCHEMA public TO :"app_role";
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO :"app_role";
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO :"app_role";
REVOKE ALL ON public.schema_migrations FROM :"app_role";
GRANT SELECT ON public.schema_migrations TO :"app_role";
COMMIT;
