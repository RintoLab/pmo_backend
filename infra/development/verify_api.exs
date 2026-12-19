# Private network only. Inject the API token, not the full backend config.
try do
  Logger.configure(level: :none)
  {:ok, _} = Application.ensure_all_started(:req)
  token = System.fetch_env!("RINTO_TOKEN")
  true = String.trim(token) != ""

  me = fn value ->
    {:ok, response} =
      Req.get("http://api:4000/api/v1/actors/me",
        auth: {:bearer, value},
        retry: false,
        redirect: false,
        receive_timeout: 4000
      )

    response
  end

  %{status: 200, body: %{"data" => %{"kind" => "human", "source" => "human", "id" => id}}} =
    me.(token)

  {:ok, ^id} = Ecto.UUID.cast(id)
  %{status: 401} = me.("invalid-" <> Ecto.UUID.generate())
  IO.puts("api: authenticated human; invalid token rejected")
catch
  _, _ ->
    IO.puts(:stderr, "api: check readiness, instance human and token pairing")
    System.halt(1)
end
