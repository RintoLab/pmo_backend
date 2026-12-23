defmodule RintoPMO.Factory do
  @moduledoc false

  use ExMachina.Ecto, repo: RintoPMO.Repo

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

  def insert(:requirement), do: insert(build(:requirement))

  def insert(%Requirement{content_source: :legacy} = row) do
    # Historical fixtures predate the cutover. Only this test DB insert is
    # exempt from the trigger; application writes still use the public command.
    {:ok, inserted} =
      Repo.transact(fn repo ->
        repo.query!("SET LOCAL session_replication_role = replica")

        try do
          {:ok, repo.insert!(row, mode: :savepoint)}
        after
          repo.query!("SET LOCAL session_replication_role = origin")
        end
      end)

    inserted
  end

  def insert(record), do: super(record)

  def insert(:requirement, attrs), do: insert(build(:requirement, attrs))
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
        body_precondition(attrs, current)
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

  defp body_precondition(attrs, %{content_source: :legacy} = req),
    do:
      Map.put(attrs, "expected_legacy_body", %{
        "title" => req.title,
        "description" => req.description
      })

  defp body_precondition(attrs, req),
    do: Map.put(attrs, "base_body_revision_id", req.body_revision_id)

  def actor_factory do
    %Actor{
      kind: :human,
      name: sequence(:actor_name, &"Actor #{&1}")
    }
  end

  def human_profile_factory, do: %{actor_factory() | source: :human}

  def multica_agent_factory, do: %{actor_factory() | kind: :agent, source: :multica}

  def document_factory do
    %Document{}
  end

  def document_revision_factory do
    %DocumentRevision{
      document: build(:document),
      title: sequence(:document_revision_title, &"Document #{&1}")
    }
  end

  @doc """
  Inserts the revision that supersedes `parent`, demoting it on the way.

  A document has exactly one current revision, and
  `document_revisions_one_latest_per_document` enforces it, so a history built
  by hand has to be built the way `RintoPMO.Documents.insert_revision/4` builds
  one: the parent stops being the latest before its successor exists. Inserting
  a second revision with `insert(:document_revision, document: document)`
  raises, which is the constraint working rather than a test to route around.
  """
  def insert_revision_after(%DocumentRevision{} = parent, attrs \\ []) do
    parent
    |> Ecto.Changeset.change(is_latest: false)
    |> RintoPMO.Repo.update!()

    insert(:document_revision, Keyword.put_new(attrs, :parent_id, parent.id))
  end

  def document_block_factory do
    %DocumentBlock{
      block_id: UUIDv7.generate(),
      revision: build(:document_revision),
      actor: build(:actor),
      content: "## Section\n\nContent",
      position: 0
    }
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
      content_source: :legacy,
      title: sequence(:requirement_title, &"Requirement #{&1}")
    }
  end

  # Task fixtures of one priority share a leaf requirement by default.
  # Tests for ownership boundaries pass an explicit requirement instead.
  def task_requirement(priority \\ 3) do
    RintoPMO.Repo.get_by(Requirement,
      title: "Task fixture requirement",
      priority: priority
    ) ||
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
end
