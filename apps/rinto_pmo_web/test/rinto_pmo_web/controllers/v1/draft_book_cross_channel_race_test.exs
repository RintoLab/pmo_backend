defmodule RintoPMOWeb.V1.DraftBookCrossChannelRaceTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Phoenix.ConnTest
  import RintoPMO.Factory, only: [insert: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias FastestMCP.Tools.Result
  alias RintoPMO.Documents.{Document, DocumentRevision, RevisionEvent}
  alias RintoPMO.MCPCredentials.Credential
  alias RintoPMO.Repo
  alias RintoPMO.Reviews.Review
  alias RintoPMO.Reviews.ReviewDocument
  alias RintoPMOWeb.ConnCase
  alias RintoPMOWeb.MCP.Servers.All
  alias RintoPMOWeb.MCPHelpers

  @endpoint RintoPMOWeb.Endpoint

  test "REST and MCP editing one base version serialize without losing the winner or its author" do
    supervisor = start_supervised!(Task.Supervisor)
    {human, agent, credential, book, item, token} = unboxed(&seed/0)
    on_exit(fn -> unboxed(fn -> cleanup(human, agent, credential, book, item) end) end)
    parent = self()

    contender =
      unboxed(fn ->
        {:ok, task} =
          Repo.transact(fn ->
            Repo.one!(from(b in Review, where: b.id == ^book, lock: "FOR UPDATE"))
            holder = database_pid()

            task =
              Task.Supervisor.async_nolink(supervisor, fn ->
                unboxed(fn ->
                  send(parent, {:mcp_writer, database_pid()})

                  mcp(
                    "draft_book-document_update",
                    %{
                      draft_book_id: book,
                      document_id: item,
                      base_version: 1,
                      title: "MCP contender"
                    },
                    token
                  )
                end)
              end)

            assert_receive {:mcp_writer, waiting}, 3_000
            await_lock(holder, waiting, System.monotonic_time(:millisecond) + 3_000)
            conn = ConnCase.authenticate(build_conn())

            assert %{
                     "data" => %{
                       "version" => 2,
                       "title" => "REST winner",
                       "creator_id" => creator
                     }
                   } =
                     conn
                     |> patch(path(book, item), %{base_version: 1, title: "REST winner"})
                     |> json_response(200)

            assert creator == human.id
            {:ok, task}
          end)

        task
      end)

    assert {:ok, %Result{is_error: true, structured_content: %{code: :stale_review_document}}} =
             Task.await(contender, 5_000)

    unboxed(fn ->
      conn = ConnCase.authenticate(build_conn())

      assert %{"data" => %{"version" => 2, "creator_id" => author}} =
               conn |> get(path(book, item) <> "?page=content") |> json_response(200)

      assert author == human.id

      assert %{"data" => [%{"version" => 2}, %{"id" => initial, "version" => 1}]} =
               conn |> get(path(book, item) <> "/revisions") |> json_response(200)

      assert %{"data" => %{"creator_id" => original_creator}} =
               conn |> get(path(book, item) <> "/revisions/" <> initial) |> json_response(200)

      assert original_creator == agent.id
      d = Repo.get!(ReviewDocument, item).document_id
      assert Repo.aggregate(from(e in RevisionEvent, where: e.document_id == ^d), :count) == 2
    end)
  end

  defp seed do
    human = insert(:human_profile)
    agent = insert(:multica_agent)

    {:ok, credential, token} =
      MCPHelpers.issue(
        human,
        agent.id,
        ~w(tool:draft_book-create tool:draft_book-document_create tool:draft_book-document_update)
      )

    {:ok, %{"id" => book}} =
      mcp("draft_book-create", %{title: "Synthetic concurrent book"}, token)

    {:ok, %{"id" => item}} =
      mcp(
        "draft_book-document_create",
        %{draft_book_id: book, title: "Initial", markdown: "Body"},
        token
      )

    {human, agent, credential, book, item, token}
  end

  defp cleanup(human, agent, credential, book, id) do
    item = Repo.get!(ReviewDocument, id)
    d = item.document_id
    revisions = Repo.all(from(r in DocumentRevision, where: r.document_id == ^d, select: r.id))

    Repo.delete_all(
      from(j in Oban.Job, where: fragment("?->>'revision_id'", j.args) in ^revisions)
    )

    Repo.delete_all(from(e in RevisionEvent, where: e.document_id == ^d))
    Repo.delete_all(from(r in RintoPMO.Reviews.DocumentRevision, where: r.document_id == ^id))
    Repo.delete!(item)
    Repo.delete!(Repo.get!(Document, d))
    Repo.delete!(Repo.get!(Review, book))
    Repo.delete_all(from(c in Credential, where: c.id == ^credential.id))
    Repo.delete!(agent)
    Repo.delete!(human)
  end

  defp path(book, item), do: "/api/v1/worksets/#{book}/documents/#{item}"
  defp unboxed(operation), do: Sandbox.unboxed_run(Repo, operation)
  defp database_pid, do: Repo.query!("SELECT pg_backend_pid()").rows |> hd() |> hd()

  defp await_lock(holder, waiting, deadline) do
    if Repo.query!("SELECT $1::integer = ANY(pg_blocking_pids($2::integer))", [holder, waiting]).rows ==
         [[false]] do
      assert System.monotonic_time(:millisecond) < deadline,
             "MCP writer did not wait on the REST writer's connection"

      await_lock(holder, waiting, deadline)
    end
  end

  defp mcp(tool, arguments, token) do
    MCPHelpers.call(All, tool, Map.new(arguments, fn {k, v} -> {to_string(k), v} end), %{
      "authorization" => "Bearer " <> token
    })
  end
end
