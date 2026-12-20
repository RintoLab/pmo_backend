defmodule RintoPMOWeb.V1.SearchController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Utils
  alias RintoPMOWeb.V1.SearchParams

  @doc "Searches one kind of thing by meaning, with a checked scope for documents and their children."
  def index(conn, params) do
    with {:ok, opts} <- SearchParams.parse(params) do
      search(conn, params["q"], opts)
    end
  end

  defp search(conn, query, opts) do
    if opts[:scope], do: documents(conn, query, opts), else: other(conn, query, opts)
  end

  defp documents(conn, query, opts) do
    with {:ok, result} <- Utils.module(:search).search_documents(query, opts) do
      json(conn, result)
    end
  end

  defp other(conn, query, opts) do
    with {:ok, results} <- Utils.module(:search).search(query, opts) do
      render(conn, :index, results: results)
    end
  end
end
