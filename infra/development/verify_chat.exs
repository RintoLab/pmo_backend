# After a browser PUT, validate only that synthetic grant; never send a message.
alias RintoPMO.{Actors, Repo}
alias RintoPMO.Attachments.{Storage, Upload}

try do
  :dev = Mix.env()
  "db" = System.fetch_env!("DB_HOST")
  "http://minio:9000" = System.fetch_env!("RINTO_S3_ENDPOINT")
  [key, fixture] = System.argv()
  {:ok, ^key} = Ecto.UUID.cast(key)
  for app <- [:ecto_sql, :postgrex, :ex_oss], do: {:ok, _} = Application.ensure_all_started(app)
  {:ok, _} = Repo.start_link(log: false)
  %{id: human} = Actors.get_owner()
  %Upload{actor_id: ^human, purpose: :chat_image, extension: nil} = Repo.get!(Upload, key)
  expected = File.read!(fixture)
  true = byte_size(expected) > 0
  file = Path.join(System.tmp_dir!(), Ecto.UUID.generate())
  :ok = File.write(file, "", [:exclusive])

  try do
    :ok = File.chmod(file, 0o600)
    :ok = Storage.stage_chat_image(key, file)
    ^expected = File.read!(file)
    digest = Base.encode16(:crypto.hash(:sha256, expected), case: :lower)
    IO.puts("chat staging only: #{byte_size(expected)} bytes sha256=#{digest}")
  after
    File.rm!(file)
  end
catch
  _, _ ->
    IO.puts(:stderr, "chat staging: fixture, grant, actor or object mismatch")
    System.halt(1)
end
