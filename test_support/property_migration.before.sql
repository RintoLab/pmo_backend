-- Disposable, freshly migrated through RINTO-266. Leave all six tables empty.
-- For failure cases also pass -v nonempty=1 or -v nonempty=1 -v bound=1.
\set ON_ERROR_STOP on
BEGIN;
INSERT INTO actors(id,kind,name,inserted_at,updated_at)
VALUES ('00000000-0000-7000-8000-000000000001','human','property test',now(),now());
INSERT INTO requirements(id,title,inserted_at,updated_at)
VALUES ('00000000-0000-7000-8000-000000000002','test',now(),now());
INSERT INTO documents(id,requirement_id,inserted_at,updated_at) VALUES
('00000000-0000-7000-8000-000000000003',null,now(),now()),
('00000000-0000-7000-8000-000000000004','00000000-0000-7000-8000-000000000002',now(),now());
INSERT INTO facts(id,actor_id,type,registered_at,registered_via,archived_at) VALUES
('00000000-0000-7000-8000-000000000005','00000000-0000-7000-8000-000000000001','fact',now(),'{}',null),
('00000000-0000-7000-8000-000000000006','00000000-0000-7000-8000-000000000001','habit',now(),'{}',null);
INSERT INTO skill_records(id,actor_id,recorded_at,recorded_via)
VALUES ('00000000-0000-7000-8000-000000000007','00000000-0000-7000-8000-000000000001',now(),'{}');
INSERT INTO mcp_credentials(id,actor_id,issued_by_id,digest,capability_keys,inserted_at)
VALUES (gen_random_uuid(),'00000000-0000-7000-8000-000000000001','00000000-0000-7000-8000-000000000001',
        decode(repeat('42',32),'hex'),ARRAY['tool:label-cleanup','tool:label-list'],now());
\if :{?nonempty}
INSERT INTO labels(id,name,value) VALUES ('00000000-0000-7000-8000-000000000011','Platform','Web');
\if :{?bound}
INSERT INTO requirement_labels VALUES ('00000000-0000-7000-8000-000000000002','00000000-0000-7000-8000-000000000011');
\endif
\endif
COMMIT;
