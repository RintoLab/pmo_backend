defmodule RintoPMO.Documents.DocumentLabelLockRaceTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Actors.Actor
  alias RintoPMO.Documents.{Document, DocumentLabel, NativeDocuments, RevisionEvent}
  alias RintoPMO.Knowledge.Labels
  alias RintoPMO.{MCPCredentials, Properties, Repo, Requirements, Reviews}
  alias RintoPMO.MCPCredentials.{Credential, Grants}
  alias RintoPMO.Reviews.{DraftBook, Review}

  setup do
    Sandbox.mode(Repo, :auto)

    owner =
      Repo.insert!(%Actor{
        name: "RaceOwner-#{System.unique_integer([:positive])}",
        kind: :human,
        source: :human,
        enabled: true
      })

    agent =
      Repo.insert!(%Actor{
        name: "RaceAgent-#{System.unique_integer([:positive])}",
        kind: :agent,
        source: :multica,
        enabled: true
      })

    {:ok, %{id: prop_id, options: [label]}} =
      Properties.create_property(
        %{
          "name" => "LockRaceTag-#{System.unique_integer([:positive])}",
          "options" => [%{"value" => "race"}]
        },
        %{actor_id: owner.id, channel: "test"}
      )

    on_exit(fn ->
      Sandbox.mode(Repo, :auto)
      raw_agent = Ecto.UUID.dump!(agent.id)

      Repo.query!(
        "DELETE FROM mcp_grant_changes WHERE credential_id IN (SELECT id FROM mcp_credentials WHERE actor_id = $1)",
        [raw_agent]
      )

      Repo.delete_all(from c in Credential, where: c.actor_id == ^agent.id)
      raw_prop = Ecto.UUID.dump!(prop_id)
      Repo.query!("DELETE FROM labels WHERE property_id = $1", [raw_prop])
      Repo.query!("DELETE FROM properties WHERE id = $1", [raw_prop])
      Repo.delete_all(from a in Actor, where: a.id in [^owner.id, ^agent.id])
      Repo.query!("TRUNCATE oban_jobs, bus_receipts RESTART IDENTITY CASCADE")
      Sandbox.mode(Repo, :manual)
    end)

    %{owner: owner, agent: agent, label: label}
  end

  defp issue_cred!(owner, agent, keys) do
    entries =
      Enum.map(keys, fn k ->
        [kind, name] = String.split(k, ":", parts: 2)
        %{key: k, kind: kind, name: name, description: k, aliases: []}
      end)

    catalog = Grants.catalog(entries)

    {:ok, cred, _token} =
      MCPCredentials.issue(
        owner,
        %{
          intent: "issue",
          actor_id: agent.id,
          legacy: true,
          capability_keys: keys
        },
        catalog
      )

    {:mcp, agent.id, cred.id, MapSet.new(keys)}
  end

  defp cleanup_doc!(doc_id) do
    Repo.delete_all(from dl in DocumentLabel, where: dl.document_id == ^doc_id)
    Repo.delete_all(from re in RevisionEvent, where: re.document_id == ^doc_id)
    Repo.delete_all(from d in Document, where: d.id == ^doc_id)
  end

  test "transfer from native to requirement_document while writer waits on document lock re-evaluates policy and refuses bind",
       %{owner: owner, agent: agent, label: label} do
    {:ok, doc} =
      NativeDocuments.create(owner, %{
        "scope" => "native",
        "title" => "Transfer Race Doc",
        "markdown" => "Initial"
      })

    web = {:web, owner.id, RintoPMO.Actors.actor_token_generation()}
    {:ok, {req, _}} = Requirements.create_requirement(web, %{"title" => "Transfer Target Req"})

    on_exit(fn ->
      Sandbox.mode(Repo, :auto)
      cleanup_doc!(doc.id)
      raw_req = Ecto.UUID.dump!(req.id)
      Repo.query!("DELETE FROM requirement_status_entries WHERE requirement_id = $1", [raw_req])
      Repo.delete_all(from r in Requirements.Requirement, where: r.id == ^req.id)
      cleanup_doc!(req.document_id)
    end)

    caller = issue_cred!(owner, agent, ["tool:document-bind_label"])
    parent = self()

    holder =
      Task.async(fn ->
        Repo.transact(fn repo ->
          locked = repo.one!(from d in Document, where: d.id == ^doc.id, lock: "FOR UPDATE")
          send(parent, :doc_locked)

          receive do
            :commit_transfer -> :ok
          after
            5_000 -> raise "timed out waiting to commit transfer"
          end

          repo.update!(
            Ecto.Changeset.change(locked,
              requirement_id: req.id,
              status: :draft,
              kind: :general,
              locked: nil
            )
          )

          {:ok, :transferred}
        end)
      end)

    assert_receive :doc_locked, 5_000

    waiter =
      Task.async(fn ->
        Labels.bind_document(caller, doc.id, label.id, error_mode: :mcp)
      end)

    # Give waiter a moment to enter lock_owner_chain and block on FOR UPDATE
    Process.sleep(150)
    send(holder.pid, :commit_transfer)

    assert {:ok, :transferred} = Task.await(holder, 5_000)
    assert {:error, :not_found} = Task.await(waiter, 5_000)
    assert Labels.list_document_labels(Repo, doc.id) == []
  end

  test "archiving a DraftBook while writer waits on parent lock refuses bind with review_archived",
       %{owner: owner, agent: agent, label: label} do
    {:ok, book} = Reviews.create_review(%{title: "Archive Race Book"})
    web = {:web, owner.id, RintoPMO.Actors.actor_token_generation()}
    {:ok, item} = DraftBook.create(web, book.id, %{"title" => "Item", "markdown" => "Body"})

    on_exit(fn ->
      Sandbox.mode(Repo, :auto)
      raw_item = Ecto.UUID.dump!(item.id)
      raw_book = Ecto.UUID.dump!(book.id)
      Repo.delete_all(from dl in DocumentLabel, where: dl.document_id == ^item.document_id)
      Repo.query!("DELETE FROM review_document_revisions WHERE document_id = $1", [raw_item])
      Repo.query!("DELETE FROM review_documents WHERE id = $1", [raw_item])
      Repo.query!("DELETE FROM reviews WHERE id = $1", [raw_book])
      Repo.delete_all(from re in RevisionEvent, where: re.document_id == ^item.document_id)
      Repo.delete_all(from d in Document, where: d.id == ^item.document_id)
    end)

    caller =
      issue_cred!(owner, agent, [
        "tool:draft_book-show_document",
        "tool:document-bind_label",
        "permission:draft_book-document_label_bind"
      ])

    parent = self()

    holder =
      Task.async(fn ->
        Repo.transact(fn repo ->
          locked = repo.one!(from r in Review, where: r.id == ^book.id, lock: "FOR UPDATE")
          send(parent, :book_locked)

          receive do
            :commit_archive -> :ok
          after
            5_000 -> raise "timed out waiting to archive book"
          end

          repo.update!(Ecto.Changeset.change(locked, archived_at: DateTime.utc_now()))
          {:ok, :archived}
        end)
      end)

    assert_receive :book_locked, 5_000

    waiter =
      Task.async(fn ->
        Labels.bind_document(caller, item.document_id, label.id, error_mode: :mcp)
      end)

    Process.sleep(150)
    send(holder.pid, :commit_archive)

    assert {:ok, :archived} = Task.await(holder, 5_000)
    assert {:error, :review_archived} = Task.await(waiter, 5_000)
    assert Labels.list_document_labels(Repo, item.document_id) == []
  end
end
