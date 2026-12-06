defmodule RintoPMOWeb.V1.RequirementLabelController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Projects
  alias RintoPMO.Requirements
  alias RintoPMOWeb.V1.RequirementFilter

  def candidates(conn, params), do: render_candidates(conn, :all, params)

  def project_candidates(conn, %{"project_slug" => slug} = params),
    do: render_candidates(conn, Projects.get_project_by_slug!(slug), params)

  defp render_candidates(conn, project, params) do
    with {:ok, parent_id} <- RequirementFilter.parse_candidate_scope(project, params) do
      json(conn, %{data: Requirements.list_label_candidates(project, parent_id)})
    end
  end

  def index(conn, %{"id" => value}) do
    with {:ok, id} <- textual_uuid(value, :id),
         {:ok, labels} <- Requirements.list_labels(id) do
      json(conn, %{data: labels})
    end
  end

  def bind(conn, %{"id" => value, "label_id" => label_value}) do
    with {:ok, id} <- textual_uuid(value, :id),
         {:ok, label_id} <- textual_uuid(label_value, :label_id),
         {:ok, label} <- Requirements.bind_label(id, label_id) do
      json(conn, %{data: label})
    end
  end

  def unbind(conn, %{"id" => value, "label_id" => label_value}) do
    with {:ok, id} <- textual_uuid(value, :id),
         {:ok, label_id} <- textual_uuid(label_value, :label_id),
         {:ok, _result} <- Requirements.unbind_label(id, label_id) do
      send_resp(conn, :no_content, "")
    end
  end

  defp textual_uuid(value, field) do
    with true <- byte_size(value) == 36,
         {:ok, id} <- Ecto.UUID.cast(value) do
      {:ok, id}
    else
      _ -> {:error, :bad_request, %{field => ["is invalid"]}}
    end
  end
end
