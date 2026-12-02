defmodule RintoPMOWeb.RepositoryRetirementTest do
  use ExUnit.Case, async: true

  alias RintoPMOWeb.MCP.TaskTools
  alias RintoPMOWeb.Router

  test "the router exposes no repository or repository-credential operations" do
    refute Enum.any?(Phoenix.Router.routes(Router), fn route ->
             Enum.any?(String.split(route.path, "/"), &(&1 in ["repos", "repo_credentials"]))
           end)
  end

  test "task tools no longer advertise a repository field, including nested sync items" do
    for tool <- TaskTools.tools() do
      refute Jason.encode!(Keyword.fetch!(tool.opts, :input_schema)) =~ "repo_id"
    end
  end
end
