defmodule RintoPMO.Factory do
  @moduledoc false

  use ExMachina.Ecto, repo: RintoPMO.Repo

  import Ecto.Query

  alias RintoPMO.{Actors, Repo, Requirements}
  alias RintoPMO.Actors.Actor
  alias RintoPMO.Annotations.Annotation
  alias RintoPMO.Annotations.AnnotationReply
  alias RintoPMO.Attachments.Attachment
  alias RintoPMO.Documents.ChangeSnapshot
  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.DocumentBlock
  alias RintoPMO.Documents.DocumentRevision
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Tasks.Task

  defoverridable insert: 1, insert: 2

  def insert(:requirement), do: insert(:requirement, %{})

  def insert(%Requirement{} = row) do
    if is_binary(row.document_id) do
      super(row)
    else
      insert(:requirement, Map.from_struct(row) |> Map.drop([:__meta__, :parent]))
    end
  end

  def insert(record), do: super(record)

  def insert(:requirement, attrs) when is_list(attrs), do: insert(:requirement, Map.new(attrs))

  def insert(:requirement, attrs) when is_map(attrs) do
    title = Map.get(attrs, :title) || sequence(:requirement_title, &"Requirement #{&1}")
    description = Map.get(attrs, :description) || ""

    actor =
      Actors.get_owner() ||
        Repo.one(from a in Actor, limit: 1) ||
        super(:multica_agent, %{})

    doc =
      Repo.insert!(%Document{
        is_native: false,
        content_format: :blocks_v2,
        status: nil,
        kind: nil
      })

    base =
      %Requirement{
        content_source: :dedicated,
        document_id: doc.id,
        title: nil,
        description: nil
      }
      |> merge_attributes(Map.drop(attrs, [:title, :description, :content_source, :document_id]))
      |> evaluate_lazy_attributes()

    req = Repo.insert!(base)

    rev =
      Repo.insert!(%DocumentRevision{
        document_id: doc.id,
        creator_id: actor.id,
        is_latest: true
      })

    Repo.insert!(%DocumentBlock{
      revision_id: rev.id,
      actor_id: actor.id,
      block_id: UUIDv7.generate(),
      role: :title,
      position: 0,
      content: title
    })

    if description != "" do
      Repo.insert!(%DocumentBlock{
        revision_id: rev.id,
        actor_id: actor.id,
        block_id: UUIDv7.generate(),
        role: :body,
        position: 1,
        content: description
      })
    end

    %{req | title: title, description: description, body_revision_id: rev.id}
  end

  def insert(record, attrs), do: super(record, attrs)

  def create_requirement_fixture(attrs, actor_id \\ nil, :rest = _channel \\ :rest) do
    actor =
      if actor_id,
        do: Repo.get!(Actor, actor_id),
        else: Actors.get_owner() || insert(:human_profile)

    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    case Requirements.create_requirement({:web, actor.id, Actors.actor_token_generation()}, attrs) do
      {:ok, {snapshot, _receipt}} -> {:ok, snapshot}
      error -> error
    end
  end

  def update_requirement(%Requirement{} = req, attrs) do
    actor = Actors.get_owner() || insert(:human_profile)
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    attrs =
      if Enum.any?(~w(title description), &Map.has_key?(attrs, &1)) do
        {:ok, current} = Requirements.read_requirement(req.id)
        Map.put(attrs, "base_body_revision_id", current.body_revision_id)
      else
        attrs
      end

    case Requirements.update_requirement(
           {:web, actor.id, Actors.actor_token_generation()},
           req.id,
           attrs
         ) do
      {:ok, {snapshot, _receipt}} -> {:ok, snapshot}
      error -> error
    end
  end

  def actor_factory do
    %Actor{
      kind: :human,
      name: sequence(:actor_name, &"Actor #{&1}")
    }
  end

  def human_profile_factory, do: %{actor_factory() | source: :human}

  def multica_agent_factory, do: %{actor_factory() | kind: :agent, source: :multica}

  def document_factory(attrs) do
    req_bound? = Map.has_key?(attrs, :requirement_id) or Map.has_key?(attrs, :requirement)
    is_native = Map.get(attrs, :is_native, true)

    base =
      cond do
        not is_native ->
          %Document{
            is_native: false,
            content_format: :blocks_v2,
            scope_binding_id: nil,
            locked: nil,
            status: nil,
            kind: nil
          }

        req_bound? ->
          %Document{
            is_native: true,
            content_format: :blocks_v2,
            scope_binding_id: UUIDv7.generate(),
            locked: nil,
            status: :draft,
            kind: :general
          }

        true ->
          %Document{
            is_native: true,
            content_format: :blocks_v2,
            scope_binding_id: UUIDv7.generate(),
            locked: false,
            status: nil,
            kind: nil
          }
      end

    base
    |> merge_attributes(attrs)
    |> evaluate_lazy_attributes()
  end

  def document_revision_factory(attrs) do
    creator_id =
      Map.get(attrs, :creator_id) ||
        case Repo.one(from a in Actor, limit: 1, select: a.id) do
          nil -> insert(:multica_agent).id
          id -> id
        end

    %DocumentRevision{
      document: build(:document),
      title: nil,
      creator_id: creator_id
    }
    |> merge_attributes(Map.drop(attrs, [:title]))
    |> evaluate_lazy_attributes()
  end

  @doc """
  Inserts the revision that supersedes `parent`, demoting it on the way.
  """
  def insert_revision_after(%DocumentRevision{} = parent, attrs \\ []) do
    parent
    |> Ecto.Changeset.change(is_latest: false)
    |> RintoPMO.Repo.update!()

    insert(:document_revision, Keyword.put_new(attrs, :parent_id, parent.id))
  end

  def document_block_factory(attrs) do
    role = Map.get(attrs, :role, :body)
    default_pos = if role == :title, do: 0, else: 1

    %DocumentBlock{
      block_id: UUIDv7.generate(),
      revision: build(:document_revision),
      actor: build(:actor),
      role: role,
      content: "## Section\n\nContent",
      position: default_pos
    }
    |> merge_attributes(attrs)
    |> evaluate_lazy_attributes()
  end

  def annotation_factory do
    %Annotation{
      document: build(:document),
      actor: build(:actor),
      content: sequence(:annotation_content, &"Annotation #{&1}")
    }
  end

  def attachment_factory do
    %Attachment{
      actor: build(:actor),
      filename: sequence(:attachment_filename, &"image-#{&1}.png"),
      mime_type: "image/png",
      byte_size: 70,
      width: 1,
      height: 1,
      checksum: String.duplicate("0", 64)
    }
  end

  def annotation_reply_factory do
    %AnnotationReply{
      annotation: build(:annotation),
      actor: build(:actor),
      content: sequence(:annotation_reply_content, &"Reply #{&1}"),
      position: 0
    }
  end

  def change_snapshot_factory do
    base = build(:document_revision)

    %ChangeSnapshot{
      document: base.document,
      base_revision: base,
      actor: build(:actor),
      computed_at: DateTime.utc_now(),
      change: %{
        "operation" => "update",
        "block_id" => UUIDv7.generate(),
        "before" => "Before",
        "after" => sequence(:proposal_text, &"Proposed text #{&1}")
      }
    }
  end

  def requirement_factory do
    %Requirement{
      content_source: :dedicated
    }
  end

  # Task fixtures of one priority share a leaf requirement by default.
  # Tests for ownership boundaries pass an explicit requirement instead.
  def task_requirement(priority \\ 3) do
    existing =
      Repo.one(
        from r in Requirement,
          join: v in DocumentRevision,
          on: v.document_id == r.document_id and v.is_latest,
          join: t in DocumentBlock,
          on: t.revision_id == v.id and t.role == :title and t.position == 0,
          where: t.content == "Task fixture requirement" and r.priority == ^priority,
          limit: 1
      )

    existing ||
      insert(:requirement,
        title: "Task fixture requirement",
        priority: priority
      )
  end

  def task_factory(attrs) do
    requirement = task_owner(attrs)

    %Task{
      requirement_id: requirement.id,
      priority: requirement.priority,
      title: sequence(:task_title, &"Task #{&1}"),
      status: :open
    }
    |> merge_attributes(Map.drop(attrs, [:requirement, :priority, :repo]))
    |> evaluate_lazy_attributes()
  end

  defp task_owner(attrs) do
    Map.get(attrs, :requirement) || fixture_row(Requirement, attrs[:requirement_id]) ||
      task_requirement(Map.get(attrs, :priority, 3))
  end

  defp fixture_row(_schema, nil), do: nil
  defp fixture_row(schema, id), do: RintoPMO.Repo.get!(schema, id)

  def cleanup_requirements(reqs) when is_list(reqs) do
    doc_ids = reqs |> Enum.map(& &1.document_id) |> Enum.reject(&is_nil/1)

    actor_ids =
      if doc_ids == [] do
        []
      else
        Repo.all(
          from r in DocumentRevision,
            where: r.document_id in ^doc_ids,
            select: r.creator_id,
            distinct: true
        )
      end

    Enum.each(reqs, &Repo.delete!/1)

    if doc_ids != [] do
      rev_ids =
        Repo.all(
          from r in DocumentRevision,
            where: r.document_id in ^doc_ids,
            select: r.id
        )

      Repo.delete_all(
        from j in Oban.Job,
          where: fragment("?->>'revision_id'", j.args) in ^rev_ids
      )

      Repo.delete_all(
        from e in RintoPMO.Documents.RevisionEvent, where: e.document_id in ^doc_ids
      )

      Repo.delete_all(from d in Document, where: d.id in ^doc_ids)
    end

    if actor_ids != [] do
      Repo.delete_all(from a in Actor, where: a.id in ^actor_ids and a.kind == :agent)
    end

    :ok
  end
end
