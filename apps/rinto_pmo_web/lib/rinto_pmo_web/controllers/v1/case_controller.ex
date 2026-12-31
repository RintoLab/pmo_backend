defmodule RintoPMOWeb.V1.CaseController do
  use RintoPMOWeb, :controller

  alias RintoPMO.Cases.{Access, Content, Deletion, Input, Reads, Writes}

  def index(conn, _), do: list(conn, :list)
  def search(conn, _), do: list(conn, :search)

  def show(conn, %{"id" => id}) do
    params = conn.query_params

    respond(conn, fn access ->
      with :ok <- Input.keys(params, ["scope"]),
           :ok <- unique_query(conn, "scope") do
        Reads.show(access, id, params["scope"], include_content_ref: true)
      end
    end)
  end

  def create(conn, _), do: respond(conn, &Content.register(&1, conn.body_params), :created)
  def update(conn, %{"id" => id}), do: respond(conn, &Content.update(&1, id, conn.body_params))

  def revisions(conn, %{"id" => id}),
    do:
      respond(
        conn,
        &Reads.revisions(&1, id, numeric_limit(conn.query_params), include_content_ref: true)
      )

  def revision(conn, %{"id" => id, "revision_id" => rid}) do
    respond(conn, fn _ ->
      with :ok <- Input.keys(conn.query_params, []),
           do: Reads.revision(id, rid, include_content_ref: true)
    end)
  end

  def labels(conn, %{"id" => id}) do
    respond(conn, fn _ ->
      with {:ok, id} <- Input.id(id, :id),
           {:ok, data} <- Reads.labels(id),
           do: {:ok, %{data: data}}
    end)
  end

  def bind_label(conn, params), do: label(conn, params, true)
  def unbind_label(conn, params), do: label(conn, params, false)

  defp label(conn, %{"id" => id, "label_id" => target}, desired),
    do: respond(conn, &Writes.set_label(&1, id, target, desired))

  def link_fact(conn, params), do: relation(conn, params, :fact, true)
  def unlink_fact(conn, params), do: relation(conn, params, :fact, false)
  def link_habit(conn, params), do: relation(conn, params, :habit, true)
  def unlink_habit(conn, params), do: relation(conn, params, :habit, false)

  defp relation(conn, %{"id" => id, "target_id" => target}, type, desired),
    do: respond(conn, &Writes.set_knowledge(&1, id, type, target, desired))

  def void(conn, params), do: mark(conn, params, true)
  def unvoid(conn, params), do: mark(conn, params, false)

  defp mark(conn, %{"id" => id}, desired) do
    case get_req_header(conn, "idempotency-key") do
      [key] -> respond(conn, &Writes.mark(&1, id, desired, key))
      _ -> Input.invalid(:request_id, "one Idempotency-Key header is required")
    end
  end

  def impact(conn, %{"id" => id}) do
    respond(conn, fn access ->
      with :ok <- unique_query(conn, "include_document_labels"),
           :ok <- unique_query(conn, "group"),
           :ok <- unique_query(conn, "cursor"),
           :ok <- unique_query(conn, "expected_impact") do
        Deletion.impact(access, id, conn.query_params)
      end
    end)
  end

  def delete(conn, %{"id" => id}) do
    respond(
      conn,
      fn access ->
        with :ok <- Input.keys(conn.query_params, ["expected_impact", "include_document_labels"]),
             :ok <- unique_query(conn, "expected_impact"),
             :ok <- unique_query(conn, "include_document_labels"),
             {:ok, include_doc_labels} <-
               parse_include_document_labels(conn.query_params) do
          Deletion.delete(access, id, conn.query_params["expected_impact"],
            include_document_labels: include_doc_labels
          )
        end
      end,
      :no_content
    )
  end

  defp parse_include_document_labels(params) do
    case Map.fetch(params, "include_document_labels") do
      :error -> {:ok, false}
      {:ok, "true"} -> {:ok, true}
      {:ok, _} -> Input.invalid(:include_document_labels, "must be true when provided")
    end
  end

  defp list(conn, kind), do: respond(conn, &Reads.list(&1, list_input(conn.query_params), kind))

  defp list_input(params) do
    params
    |> numeric_limit()
    |> update_present("label_ids", fn
      csv when is_binary(csv) and byte_size(csv) <= 50 * 37 -> String.split(csv, ",")
      other -> other
    end)
    |> update_present("pending_delete", fn
      "true" -> true
      "false" -> false
      other -> other
    end)
  end

  defp numeric_limit(params) do
    update_present(params, "limit", fn
      raw when is_binary(raw) and byte_size(raw) <= 2 ->
        case Integer.parse(raw) do
          {n, ""} -> n
          _ -> raw
        end

      raw ->
        raw
    end)
  end

  defp update_present(params, name, fun) do
    if Map.has_key?(params, name), do: Map.update!(params, name, fun), else: params
  end

  defp unique_query(conn, key) do
    if Enum.count(URI.query_decoder(conn.query_string), fn {k, _} -> k == key end) <= 1,
      do: :ok,
      else: Input.invalid(key, "must not be repeated")
  end

  defp respond(conn, operation, status \\ :ok) do
    with %{kind: :human} = actor <- conn.assigns.current_actor,
         {:ok, result} <- operation.(Access.web(actor)) do
      if status == :no_content,
        do: send_resp(conn, 204, ""),
        else: conn |> put_status(status) |> json(result)
    else
      {:error, _} = error -> error
      {:error, _, _} = error -> error
      _ -> {:error, :forbidden}
    end
  end
end
