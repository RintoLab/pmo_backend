defmodule RintoPMO.Factory do
  @moduledoc false

  use ExMachina.Ecto, repo: RintoPMO.Repo

  alias RintoPMO.Actors.Actor
  alias RintoPMO.Annotations.Annotation
  alias RintoPMO.Annotations.AnnotationReply
  alias RintoPMO.Attachments.Attachment
  alias RintoPMO.Documents.ChangeSnapshot
  alias RintoPMO.Documents.Document
  alias RintoPMO.Documents.DocumentBlock
  alias RintoPMO.Documents.DocumentRevision
  alias RintoPMO.Projects.Project
  alias RintoPMO.Requirements.Requirement
  alias RintoPMO.Tasks.Task

  def actor_factory do
    %Actor{
      kind: :human,
      name: sequence(:actor_name, &"Actor #{&1}")
    }
  end

  def human_profile_factory, do: %{actor_factory() | source: :human}

  def multica_agent_factory, do: %{actor_factory() | kind: :agent, source: :multica}

  def project_factory do
    %Project{
      name: sequence(:project_name, &"Project #{&1}"),
      slug: sequence(:project_slug, &"project-#{&1}"),
      description: "A project"
    }
  end

  # The project a document with none of its own is filed in. Its slug is the
  # reserved one, so there can only ever be one of these per test.
  def default_project_factory do
    %Project{
      name: "Personal",
      slug: RintoPMO.Projects.default_slug(),
      description: "Notes and documents that belong to no particular project."
    }
  end

  def document_factory do
    %Document{project: build(:project)}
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
      project: build(:project),
      title: sequence(:requirement_title, &"Requirement #{&1}")
    }
  end

  # Task fixtures in one project/priority share a leaf requirement by default.
  # Tests for ownership boundaries pass an explicit requirement instead.
  def task_requirement(project, priority \\ 3) do
    RintoPMO.Repo.get_by(Requirement,
      project_id: project.id,
      title: "Task fixture requirement",
      priority: priority
    ) ||
      insert(:requirement,
        project: project,
        title: "Task fixture requirement",
        priority: priority
      )
  end

  def task_factory(attrs) do
    project = task_project(attrs)
    requirement = task_owner(attrs, project)

    %Task{
      project_id: project.id,
      requirement_id: requirement.id,
      priority: requirement.priority,
      title: sequence(:task_title, &"Task #{&1}"),
      status: :open
    }
    |> merge_attributes(Map.drop(attrs, [:project, :requirement, :priority, :repo]))
    |> evaluate_lazy_attributes()
  end

  defp task_project(attrs) do
    Map.get(attrs, :project) || fixture_row(Project, attrs[:project_id]) ||
      insert(:project)
  end

  defp task_owner(attrs, project) do
    Map.get(attrs, :requirement) || fixture_row(Requirement, attrs[:requirement_id]) ||
      task_requirement(project, Map.get(attrs, :priority, 3))
  end

  defp fixture_row(_schema, nil), do: nil
  defp fixture_row(schema, id), do: RintoPMO.Repo.get!(schema, id)
end
