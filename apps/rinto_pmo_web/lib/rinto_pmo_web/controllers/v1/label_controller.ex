defmodule RintoPMOWeb.V1.LabelController do
  use RintoPMOWeb, :controller

  alias RintoPMOWeb.KnowledgeAPI

  def action(conn, _opts) do
    with {:ok, result} <- KnowledgeAPI.call(action_name(conn), conn.params, nil, :http) do
      json(conn, result)
    end
  end
end
