defmodule RintoPMOWeb.RepositoryRetirementTest do
  use ExUnit.Case, async: true

  alias RintoPMOWeb.Router

  test "the router exposes no repository or repository-credential operations" do
    refute Enum.any?(Phoenix.Router.routes(Router), fn route ->
             Enum.any?(String.split(route.path, "/"), &(&1 in ["repos", "repo_credentials"]))
           end)
  end
end
