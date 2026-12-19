defmodule RintoPMOWeb.V1.CaseController do
  @moduledoc false
  use RintoPMOWeb, :controller

  alias RintoPMO.Cases
  alias RintoPMOWeb.Plugs.ActorToken

  def index(conn, _params) do
    with {:ok, page} <- Cases.list(conn.query_params, http: true) do
      json(conn, page)
    end
  end

  def search(conn, _params) do
    with {:ok, page} <- Cases.search(conn.query_params, http: true) do
      json(conn, page)
    end
  end

  def create(conn, _params) do
    with {:ok, receipt} <- Cases.register(conn.body_params, web_audit(conn)) do
      conn
      |> put_status(:created)
      |> json(receipt)
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, id} <- path_uuid(id, :id),
         {:ok, detail} <- Cases.show(id) do
      json(conn, detail)
    end
  end

  def update(conn, %{"id" => id}) do
    with {:ok, id} <- path_uuid(id, :id),
         {:ok, receipt} <- Cases.update(id, conn.body_params, web_audit(conn)) do
      json(conn, receipt)
    end
  end

  def edits(conn, %{"id" => id}) do
    with {:ok, id} <- path_uuid(id, :id),
         {:ok, page} <- Cases.list_edits(id, conn.query_params, http: true) do
      json(conn, page)
    end
  end

  def void(conn, %{"id" => id}) do
    with {:ok, id} <- path_uuid(id, :id),
         :ok <- require_empty_body(conn.body_params),
         {:ok, receipt} <- Cases.void(id, web_audit(conn)) do
      json(conn, receipt)
    end
  end

  def unvoid(conn, %{"id" => id}) do
    with {:ok, id} <- path_uuid(id, :id),
         :ok <- check_only_query_keys(conn.query_params, ["expected_seq"]),
         {:ok, receipt} <-
           Cases.unvoid(id, Map.get(conn.query_params, "expected_seq"), web_audit(conn)) do
      json(conn, receipt)
    end
  end

  def links(conn, %{"id" => id}) do
    target_kind = Map.get(conn.query_params, "target_kind")
    params = Map.delete(conn.query_params, "target_kind")

    with {:ok, id} <- path_uuid(id, :id),
         {:ok, page} <- Cases.list_links(id, target_kind, params, http: true, surface: :web) do
      json(conn, page)
    end
  end

  def link_fact(conn, %{"id" => id, "target_id" => target_id}) do
    link_knowledge(conn, id, :fact, target_id)
  end

  def unlink_fact(conn, %{"id" => id, "target_id" => target_id}) do
    unlink_knowledge(conn, id, :fact, target_id)
  end

  def link_habit(conn, %{"id" => id, "target_id" => target_id}) do
    link_knowledge(conn, id, :habit, target_id)
  end

  def unlink_habit(conn, %{"id" => id, "target_id" => target_id}) do
    unlink_knowledge(conn, id, :habit, target_id)
  end

  def link_case(conn, %{"id" => id, "target_id" => target_id, "kind" => kind}) do
    with {:ok, id} <- path_uuid(id, :id),
         {:ok, target_id} <- path_uuid(target_id, :target_id),
         :ok <- require_empty_body(conn.body_params),
         {:ok, receipt} <- Cases.link_case(id, target_id, kind, web_audit(conn)) do
      json(conn, receipt)
    end
  end

  def unlink_case(conn, %{"id" => id, "target_id" => target_id, "kind" => kind}) do
    with {:ok, id} <- path_uuid(id, :id),
         {:ok, target_id} <- path_uuid(target_id, :target_id),
         {:ok, receipt} <- Cases.unlink_case(id, target_id, kind, web_audit(conn)) do
      json(conn, receipt)
    end
  end

  def fact_cases(conn, %{"id" => id}) do
    knowledge_cases(conn, :fact, id)
  end

  def habit_cases(conn, %{"id" => id}) do
    knowledge_cases(conn, :habit, id)
  end

  def deletion_impact(conn, %{"id" => id}) do
    with {:ok, id} <- path_uuid(id, :id),
         {:ok, payload} <- fetch_deletion_impact(id, conn.query_params) do
      json(conn, payload)
    end
  end

  defp fetch_deletion_impact(id, params) when map_size(params) == 0,
    do: Cases.deletion_impact(id)

  defp fetch_deletion_impact(id, params),
    do: Cases.deletion_impact_page(id, params, http: true)

  def delete(conn, %{"id" => id}) do
    with {:ok, id} <- path_uuid(id, :id),
         :ok <- check_only_query_keys(conn.query_params, ["expected_seq"]),
         :ok <-
           Cases.delete_permanently(
             id,
             Map.get(conn.query_params, "expected_seq"),
             web_audit(conn)
           ) do
      send_resp(conn, :no_content, "")
    end
  end

  defp link_knowledge(conn, id, type, target_id) do
    with {:ok, id} <- path_uuid(id, :id),
         {:ok, target_id} <- path_uuid(target_id, :target_id),
         :ok <- require_empty_body(conn.body_params),
         {:ok, receipt} <- Cases.link_knowledge(id, type, target_id, web_audit(conn)) do
      json(conn, receipt)
    end
  end

  defp unlink_knowledge(conn, id, type, target_id) do
    with {:ok, id} <- path_uuid(id, :id),
         {:ok, target_id} <- path_uuid(target_id, :target_id),
         {:ok, receipt} <- Cases.unlink_knowledge(id, type, target_id, web_audit(conn)) do
      json(conn, receipt)
    end
  end

  defp knowledge_cases(conn, type, id) do
    with {:ok, id} <- path_uuid(id, :id),
         {:ok, page} <-
           Cases.list_for_knowledge(type, id, conn.query_params,
             http: true,
             surface: :web,
             default_limit: 5
           ) do
      json(conn, page)
    end
  end

  defp web_audit(conn) do
    %{actor_id: ActorToken.current_actor!(conn).id, channel: "web"}
  end

  defp path_uuid(value, field) do
    with true <- is_binary(value) and byte_size(value) == 36,
         {:ok, id} <- Ecto.UUID.cast(value) do
      {:ok, String.downcase(id)}
    else
      _ -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end

  defp require_empty_body(body) when is_map(body) and map_size(body) == 0, do: :ok
  defp require_empty_body(%Plug.Conn.Unfetched{}), do: :ok

  defp require_empty_body(_body),
    do: {:error, :validation_error, %{"fields" => ["request body must be empty"]}}

  defp check_only_query_keys(params, allowed) do
    case Map.keys(params) -- allowed do
      [] ->
        :ok

      extra ->
        {:error, :validation_error,
         %{"fields" => ["unexpected query param(s): #{Enum.join(Enum.sort(extra), ", ")}"]}}
    end
  end
end
