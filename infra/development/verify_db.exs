# mix run --no-start: use the application's connection, never the migrator.
defmodule SandboxDB do
  def check do
    :dev = Mix.env()
    config = Application.fetch_env!(:rinto_pmo, RintoPMO.Repo)
    "rinto_pmo_dev" = config[:database]
    "db" = config[:hostname]
    user = System.fetch_env!("DB_USER")
    {:ok, _} = Application.ensure_all_started(:postgrex)
    opts = Keyword.take(config, [:hostname, :database, :username, :password])
    {:ok, db} = Postgrex.start_link(opts ++ [sync_connect: true, backoff_type: :stop])

    query = fn sql -> Postgrex.query!(db, sql, []).rows end
    query.("BEGIN READ ONLY")

    [["rinto_pmo_dev", ^user, 17, false]] =
      query.("""
      SELECT current_database(), current_user, current_setting('server_version_num')::int / 10000,
             rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls
             OR EXISTS (SELECT FROM pg_auth_members WHERE member = pg_roles.oid)
             OR EXISTS (SELECT FROM pg_class WHERE relowner = pg_roles.oid)
             OR has_database_privilege(current_database(), 'CREATE')
             OR has_schema_privilege('public', 'CREATE')
             OR has_table_privilege('public.schema_migrations', 'INSERT,UPDATE,DELETE,TRUNCATE')
      FROM pg_roles WHERE rolname = current_user
      """)

    versions =
      for file <- Path.wildcard("apps/rinto_pmo/priv/repo/migrations/*.exs") do
        {version, "_" <> _} = Integer.parse(Path.basename(file))
        [version]
      end

    [_ | _] = expected = Enum.sort(versions)
    ^expected = query.("SELECT version FROM public.schema_migrations ORDER BY version")

    [[ext, "vector(1024)", 5.0]] =
      query.("""
      SELECT extversion, format_type(atttypid, atttypmod), '[1,2]'::vector <-> '[4,6]'::vector
      FROM pg_extension, pg_attribute
      WHERE extname = 'vector' AND attrelid = 'public.document_blocks'::regclass
        AND attname = 'embedding' AND NOT attisdropped
      """)

    [[seconds]] =
      query.("""
      SELECT coalesce(ceil(max(extract(epoch FROM bind_expires_at - inserted_at))), 0)::bigint
      FROM public.attachment_uploads WHERE bind_expires_at > now() AT TIME ZONE 'UTC'
      """)

    query.("COMMIT")

    IO.puts(
      "db: expected application identity in rinto_pmo_dev, PG17, migrations OK, vector #{ext}, distance 5"
    )

    IO.puts("open_window_seconds=#{seconds}")
  end
end

try do
  SandboxDB.check()
catch
  _, _ ->
    IO.puts(:stderr, "db: identity, permissions, migrations or vector check failed")
    System.halt(1)
end
