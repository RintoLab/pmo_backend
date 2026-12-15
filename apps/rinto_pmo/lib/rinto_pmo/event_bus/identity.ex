defmodule RintoPMO.EventBus.Identity do
  @moduledoc false

  @gitea_types RintoPMO.EventBus.Gitea.event_types()

  def original(%{source: "external/multica", type: "agent.notification", event_id: id}, _, _),
    do: id

  def original(%{source: "external/gitea", type: type}, run, attempt)
      when type in @gitea_types and is_integer(run) and run > 0 and is_integer(attempt) and
             attempt >= 0,
      do: "#{run}:#{attempt}:#{type}"

  def original(_, _, _), do: nil
end
