-- Disposable DB only. Check the new DDL and exercise it without retaining changes.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
DO $$
DECLARE
  key_id uuid := '00000000-0000-7000-8000-000000000010';
  option_id uuid := '00000000-0000-7000-8000-000000000011';
BEGIN
  ASSERT NOT EXISTS (SELECT FROM properties);
  ASSERT NOT EXISTS (SELECT FROM labels);
  ASSERT NOT EXISTS (SELECT FROM information_schema.columns WHERE table_schema='public'
    AND table_name IN ('properties','labels') AND column_name IN ('archived_at','name_norm','value_norm'));
  ASSERT (SELECT attnotnull FROM pg_attribute WHERE attrelid='labels'::regclass AND attname='property_id');
  ASSERT to_regclass('labels_name_value_index') IS NULL;
  ASSERT to_regclass('labels_property_id_position_id_index') IS NOT NULL;
  ASSERT (SELECT condeferrable AND condeferred FROM pg_constraint
    WHERE conname='labels_property_id_value_unique' AND conrelid='labels'::regclass);
  ASSERT (SELECT count(*) FROM pg_constraint WHERE conname IN
    ('habit_labels_typed_target_fkey','fact_labels_typed_target_fkey') AND convalidated) = 2;
  ASSERT (SELECT count(*) FROM pg_constraint WHERE confrelid='labels'::regclass AND confdeltype='r') = 5;
  ASSERT (SELECT count(*) FROM mcp_credentials WHERE capability_keys::text[] =
    ARRAY['tool:label-cleanup','tool:label-list']) = 1;

  INSERT INTO properties(id,name) VALUES (key_id,'platform');
  INSERT INTO labels(id,property_id,name,value) VALUES (option_id,key_id,'platform','web');
  INSERT INTO requirement_labels SELECT id,option_id FROM requirements;
  INSERT INTO document_labels SELECT id,option_id FROM documents WHERE requirement_id IS NULL;
  INSERT INTO fact_labels(fact_id,label_id) SELECT id,option_id FROM facts WHERE type='fact';
  INSERT INTO habit_labels(habit_id,label_id) SELECT id,option_id FROM facts WHERE type='habit';
  INSERT INTO skill_labels SELECT id,option_id FROM skill_records;

  UPDATE requirements SET status='done', archived_at=now();
  UPDATE documents SET archived_at=now() WHERE requirement_id IS NULL;
  UPDATE properties SET name='channel' WHERE id=key_id;
  ASSERT (SELECT name='channel' AND property_id=key_id FROM labels WHERE id=option_id);
  ASSERT (SELECT count(*) FROM requirement_labels WHERE label_id=option_id) = 1;
  ASSERT (SELECT count(*) FROM document_labels WHERE label_id=option_id) = 1;
  ASSERT (SELECT count(*) FROM fact_labels WHERE label_id=option_id) = 1;
  ASSERT (SELECT count(*) FROM habit_labels WHERE label_id=option_id) = 1;
  ASSERT (SELECT count(*) FROM skill_labels WHERE label_id=option_id) = 1;

  BEGIN
    UPDATE properties SET name='Channel';
    RAISE EXCEPTION 'mixed case key accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE labels SET value='Web';
    RAISE EXCEPTION 'mixed case value accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE labels SET value=repeat('a',257);
    RAISE EXCEPTION 'oversized value accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    DELETE FROM labels WHERE id=option_id;
    RAISE EXCEPTION 'bound label was not protected';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
  BEGIN
    DELETE FROM properties WHERE id=key_id;
    RAISE EXCEPTION 'nonempty property was not protected';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
