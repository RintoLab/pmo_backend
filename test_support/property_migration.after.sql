-- Assertion-only rollback transaction on the disposable migrated fixture.
BEGIN;
DO $$
BEGIN
  ASSERT (SELECT count(*) FROM properties) = 2;
  ASSERT (SELECT count(*) FROM labels) = 3;
  ASSERT (SELECT array_agg(l.id ORDER BY l.position) FROM labels l JOIN properties p
          ON (p.id,p.name)=(l.property_id,l.name) WHERE p.name='Platform') =
         ARRAY['00000000-0000-7000-8000-000000000012','00000000-0000-7000-8000-000000000011']::uuid[];
  ASSERT (SELECT count(*) FROM requirement_labels) = 2;
  ASSERT (SELECT count(*) FROM document_labels) = 4;
  ASSERT (SELECT count(*) FROM fact_labels) = 1;
  ASSERT (SELECT count(*) FROM habit_labels) = 1;
  ASSERT (SELECT count(*) FROM skill_labels) = 1;
  ASSERT (SELECT count(*) FROM pg_constraint WHERE conname IN
          ('habit_labels_typed_target_fkey','fact_labels_typed_target_fkey') AND convalidated) = 2;
  ASSERT (SELECT count(*) FROM pg_constraint WHERE confrelid='labels'::regclass AND confdeltype='r') = 5;
  ASSERT (SELECT count(*) FROM mcp_credentials WHERE capability_keys::text[] =
          ARRAY['tool:label-cleanup','tool:label-list']) = 1;
  ASSERT to_regclass('labels_name_value_index') IS NULL;
  UPDATE properties SET name='Channel' WHERE name='Platform';
  ASSERT (SELECT count(*) FROM labels WHERE name='Channel') = 2;
  BEGIN
    DELETE FROM labels WHERE id='00000000-0000-7000-8000-000000000011';
    RAISE EXCEPTION 'bound label was not protected';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
  BEGIN
    DELETE FROM properties WHERE name='Channel';
    RAISE EXCEPTION 'nonempty property was not protected';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
END $$;
ROLLBACK;
