defmodule RintoPMOWeb.V1.DocumentCategoryController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Documents.{Categories, Scope}
  alias RintoPMOWeb.Plugs.ActorToken

  def index(conn, _params),
    do: json(conn, %{data: Enum.map(Categories.list(), &Categories.view/1)})

  def create(conn, attrs) do
    with :ok <- owner(conn), {:ok, category} <- Categories.create(attrs) do
      conn |> put_status(:created) |> json(%{data: Categories.view(category)})
    end
  end

  def update(conn, %{"id" => id} = attrs) do
    with :ok <- owner(conn), {:ok, category} <- Categories.update(id, attrs) do
      json(conn, %{data: Categories.view(category)})
    end
  end

  def delete(conn, %{"id" => id}) do
    with :ok <- owner(conn),
         {:ok, _} <- Categories.delete(id),
         do: send_resp(conn, :no_content, "")
  end

  defp owner(conn), do: Scope.require_owner(ActorToken.current_actor!(conn))
end
