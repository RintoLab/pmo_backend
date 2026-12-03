defmodule RintoPMOWeb.PrototypePreview.Grant do
  @moduledoc false

  alias RintoPMO.WorksetPrototypes.Prototype
  alias RintoPMOWeb.Endpoint

  @salt "workset-prototype-preview-v1"
  @ttl_seconds 900

  def issue(settings, %Prototype{ready: true} = prototype) do
    token = Phoenix.Token.sign(Endpoint, @salt, prototype.id)

    entry =
      prototype.entry_path
      |> String.split("/")
      |> Enum.map_join(
        "/",
        &URI.encode(&1, fn c ->
          URI.char_unreserved?(c)
        end)
      )

    {:ok, %{url: prefix(settings, token) <> entry, expires_in: @ttl_seconds}}
  end

  def issue(_settings, %Prototype{}), do: {:error, :prototype_not_ready}

  def verify(token), do: Phoenix.Token.verify(Endpoint, @salt, token, max_age: @ttl_seconds)

  def prefix(settings, token), do: settings.origin <> "/p/" <> token <> "/"
end
