Code.require_file("pairing.exs", __DIR__)

try do
  evidence = IO.read(:stdio, :eof) |> JSON.decode!()
  env = System.get_env()

  for key <- ~w(DB_USER DB_PASSWORD RINTO_TOKEN RINTO_S3_ACCESS_KEY_ID RINTO_S3_SECRET_ACCESS_KEY) do
    true = String.trim(Map.fetch!(env, key)) != ""
  end

  false = Enum.any?(Map.keys(env), &String.starts_with?(&1, ["MINIO_ROOT_", "POSTGRES_"]))
  true = SandboxPairing.valid?(evidence, env)
  IO.puts("pairing: supplied identities, routes and retention agree")
catch
  _, _ ->
    IO.puts(:stderr, "pairing: stop before app.start; inspect ownership, routes and retention")
    System.halt(1)
end
