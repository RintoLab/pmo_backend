defmodule RintoPMO.Documents.RequirementContent do
  @moduledoc false

  alias RintoPMO.Documents.Scope

  @draft_keys ~w(working_copy_id working_copy_version resolve_pending_ids)

  # Only called after checking the actual requirement and binding under the
  # parent lock. Omitted intent is not a backdoor around either packet shape.
  def verify(document, head, attrs) do
    mode = Scope.effective_mode(document)

    with :ok <- writable(mode),
         :ok <- allowed_fields(mode, document.content_format, attrs),
         :ok <- verify_title(attrs) do
      intent(mode, document, head, attrs)
    end
  end

  defp writable(:read_only), do: {:error, {:document_read_only, %{}}}
  defp writable(_mode), do: :ok

  defp allowed_fields(:direct, _format, attrs) do
    if Enum.any?(@draft_keys, &Map.has_key?(attrs, &1)),
      do: invalid(:intent, "a direct requirement update forbids draft fields"),
      else: :ok
  end

  defp allowed_fields(:manual, :legacy, attrs) do
    if Map.has_key?(attrs, "working_copy_id"),
      do: invalid(:working_copy_id, "a legacy requirement draft does not use a copy ID"),
      else: :ok
  end

  defp allowed_fields(_mode, _format, _attrs), do: :ok

  defp verify_title(%{"title" => title}) when is_binary(title) do
    if String.trim(title) == "", do: invalid(:title, "must not be blank"), else: :ok
  end

  defp verify_title(%{"title" => _}), do: invalid(:title, "must be text")
  defp verify_title(_attrs), do: :ok

  defp intent(mode, document, head, attrs) do
    {intent, expected_mode} =
      if mode == :direct, do: {"publish_now", "direct"}, else: {"proposal_only", "manual"}

    case {Map.fetch(attrs, "intent"), Map.fetch(attrs, "expected_mode")} do
      {:error, :error} ->
        {:ok, Map.merge(attrs, %{"intent" => intent, "expected_mode" => expected_mode})}

      {{:ok, ^intent}, {:ok, ^expected_mode}} ->
        {:ok, attrs}

      {{:ok, _}, {:ok, _}} ->
        {:error,
         {:publish_mode_conflict,
          %{
            scope: "requirement",
            scope_binding_id: document.scope_binding_id,
            requirement_id: document.requirement_id,
            current_revision_id: head.id,
            publish_mode: expected_mode
          }}}

      _ ->
        invalid(:intent, "intent and expected_mode must be supplied together")
    end
  end

  defp invalid(field, reason), do: {:error, {:validation_error, %{field => [reason]}}}
end
