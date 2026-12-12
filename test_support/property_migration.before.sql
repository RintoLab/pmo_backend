-- Disposable N-1 database only. Run with psql -v ON_ERROR_STOP=1.
BEGIN;
INSERT INTO actors(id,kind,name,inserted_at,updated_at)
VALUES ('00000000-0000-7000-8000-000000000001','human','property test',now(),now());
INSERT INTO requirements(id,title,inserted_at,updated_at)
VALUES ('00000000-0000-7000-8000-000000000002','test',now(),now());
INSERT INTO documents(id,requirement_id,inserted_at,updated_at) VALUES
('00000000-0000-7000-8000-000000000003',null,now(),now()),
('00000000-0000-7000-8000-000000000004','00000000-0000-7000-8000-000000000002',now(),now());
INSERT INTO facts(id,actor_id,type,registered_at,registered_via,archived_at) VALUES
('00000000-0000-7000-8000-000000000005','00000000-0000-7000-8000-000000000001','fact',now(),'{}',now()),
('00000000-0000-7000-8000-000000000006','00000000-0000-7000-8000-000000000001','habit',now(),'{}',null);
INSERT INTO skill_records(id,actor_id,recorded_at,recorded_via)
VALUES ('00000000-0000-7000-8000-000000000007','00000000-0000-7000-8000-000000000001',now(),'{}');
INSERT INTO mcp_credentials(id,actor_id,issued_by_id,digest,capability_keys,inserted_at)
VALUES (gen_random_uuid(),'00000000-0000-7000-8000-000000000001','00000000-0000-7000-8000-000000000001',
        decode(repeat('42',32),'hex'),ARRAY['tool:label-cleanup','tool:label-list'],now());
INSERT INTO labels(id,name,value) VALUES
('00000000-0000-7000-8000-000000000011','Platform','Web'),
('00000000-0000-7000-8000-000000000012','Platform','App'),
('00000000-0000-7000-8000-000000000013','Unused','App');
INSERT INTO requirement_labels SELECT r.id,l.id FROM requirements r CROSS JOIN labels l WHERE l.name='Platform';
INSERT INTO document_labels SELECT d.id,l.id FROM documents d CROSS JOIN labels l WHERE l.name='Platform';
INSERT INTO fact_labels(fact_id,label_id) SELECT id,'00000000-0000-7000-8000-000000000011' FROM facts WHERE type='fact';
INSERT INTO habit_labels(habit_id,label_id) SELECT id,'00000000-0000-7000-8000-000000000011' FROM facts WHERE type='habit';
INSERT INTO skill_labels SELECT id,'00000000-0000-7000-8000-000000000011' FROM skill_records;
COMMIT;
