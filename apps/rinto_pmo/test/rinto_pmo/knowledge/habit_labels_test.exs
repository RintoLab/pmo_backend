defmodule RintoPMO.Knowledge.HabitLabelsTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import RintoPMO.Factory

  alias Ecto.Adapters.SQL.Sandbox
  alias RintoPMO.Documents.Document
  alias RintoPMO.Knowledge.{Label, Labels}
  alias RintoPMO.Properties
  alias RintoPMO.Properties.Property
  alias RintoPMO.Repo
  alias RintoPMO.Requirements

  setup do
    Sandbox.unboxed_run(Repo, fn ->
      {:ok, label} = RintoPMO.PropertyFixture.label(UUIDv7.generate(), "Web")
      document = insert(:document)
      requirement = insert(:requirement)

      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.delete!(document)
          cleanup_requirements([requirement])
          Repo.delete_all(from l in Label, where: l.property_id == ^label.property_id)
          Repo.delete_all(from p in Property, where: p.id == ^label.property_id)
        end)
      end)

      %{label: label, document: document, requirement: requirement}
    end)
  end

  test "rename blocks a binder, then the binder sees the committed name", %{
    label: label,
    document: doc
  } do
    name = UUIDv7.generate()

    assert {:ok, %{name: ^name}} =
             race(fn -> rename(label, name) end, fn ->
               Labels.bind(:document, doc.id, {:id, label.id})
             end)
  end

  test "binder holds a share lock until commit and cascade preserves the edge", %{
    label: label,
    document: doc
  } do
    name = UUIDv7.generate()

    assert {:ok, %{lock_version: 2}} =
             race(fn -> Labels.bind(:document, doc.id, {:id, label.id}) end, fn ->
               rename(label, name)
             end)

    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, [%{name: ^name, id: id}]} = Labels.list_for(:document, doc.id)
      assert label.id == id
    end)
  end

  test "concurrent create cannot take the name claimed by a rename", %{label: label} do
    name = UUIDv7.generate()
    audit = %{actor_id: UUIDv7.generate(), channel: "test"}

    assert {:error, :property_name_conflict} =
             race(fn -> rename(label, name) end, fn ->
               Properties.create_property(%{"name" => String.upcase(name)}, audit)
             end)
  end

  test "only one concurrent editor can advance the version", %{label: label} do
    name = UUIDv7.generate()

    assert {:error, {:property_version_conflict, %{name: ^name, lock_version: 2}}} =
             race(fn -> rename(label, name) end, fn -> rename(label, UUIDv7.generate()) end)
  end

  test "archiving or closing under lock prevents a late binding", %{
    label: label,
    document: doc,
    requirement: req
  } do
    assert {:error, :not_found} =
             race(
               fn -> Repo.update(Ecto.Changeset.change(doc, archived_at: DateTime.utc_now())) end,
               fn -> Labels.bind(:document, doc.id, {:id, label.id}) end
             )

    assert {:error, %Ecto.Changeset{valid?: false}} =
             race(
               fn -> Repo.update(Ecto.Changeset.change(req, status: :cancelled)) end,
               fn -> Requirements.bind_label(req.id, label.id) end
             )

    Sandbox.unboxed_run(Repo, fn ->
      assert %Document{archived_at: %DateTime{}} = Repo.get!(Document, doc.id)
      assert {:ok, []} = Requirements.list_labels(req.id)
    end)
  end

  defp rename(label, name) do
    Properties.update_property(
      label.property_id,
      %{"name" => name, "expected_lock_version" => 1},
      %{actor_id: UUIDv7.generate(), channel: "test"}
    )
  end

  # Use different PostgreSQL sessions. Release the first transaction only when
  # PostgreSQL reports it is blocking the second one, not after an arbitrary sleep.
  defp race(first, second) do
    parent = self()

    {:ok, task} =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.transact(fn ->
          assert {:ok, _} = first.()

          task = contender(parent, second)

          assert_receive {:backend, pid}, 2_000
          assert blocked?(pid, System.monotonic_time(:millisecond) + 2_000)
          {:ok, task}
        end)
      end)

    Task.await(task)
  end

  defp contender(parent, second), do: Task.async(fn -> competing_transaction(parent, second) end)

  defp competing_transaction(parent, second) do
    Sandbox.unboxed_run(Repo, fn ->
      %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
      send(parent, {:backend, pid})
      second.()
    end)
  end

  defp blocked?(pid, deadline) do
    case Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid]) do
      %{rows: [[true]]} -> true
      _ -> System.monotonic_time(:millisecond) < deadline and blocked?(pid, deadline)
    end
  end
end
