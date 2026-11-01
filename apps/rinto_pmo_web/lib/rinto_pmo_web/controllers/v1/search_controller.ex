defmodule RintoPMOWeb.V1.SearchController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Utils
  alias RintoPMOWeb.V1.SearchParams

  @doc """
  Searches one kind of thing by meaning.

  `type` is required. A caller that has not said what it is looking for has not
  decided yet, and defaulting would mean quietly searching one kind of thing
  while it believed it was searching everything -- a wrong answer that looks
  like a right one.

  Archived things are left out unless asked for. This differs from
  `GET /backlinks` on purpose -- that answers "who pointed at this", where
  leaving anything out would be wrong, while this answers "find me something to
  use", and archived means "not in use".
  """
  def index(conn, params) do
    with {:ok, opts} <- SearchParams.parse(params),
         {:ok, results} <- Utils.module(:search).search(params["q"], opts) do
      render(conn, :index, results: results)
    end
  end
end
