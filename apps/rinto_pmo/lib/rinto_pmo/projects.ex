defmodule RintoPMO.Projects do
  @moduledoc """
  The context for projects.

  ## The default project

  One slug is reserved: `"personal"`. `mix rinto.actors.setup_human` creates it
  alongside the person who operates the system, and a document created without
  a project lands in it (see `RintoPMO.Documents.create_document/1`).

  It is an ordinary project in every other way -- it can be
  renamed, and be archived. Only its slug is load-bearing, and no project's slug
  can change after creation (`RintoPMO.Projects.Project` says why), so the way
  to lose the default project is to archive or delete it rather than to rename
  it out from under the documents that land in it.
  """

  use RintoPMO, :context

  alias RintoPMO.Projects.Project
  alias RintoPMO.References.{Guard, Web}

  @default_slug "personal"

  defmodule Behaviour do
    @moduledoc false

    alias RintoPMO.Projects.Project

    @callback list_projects() :: [Project.t()]
    @callback get_default_project() :: Project.t() | nil
    @callback get_project_by_slug!(String.t()) :: Project.t()
    @callback get_active_project_by_slug!(String.t()) :: Project.t()
    @callback create_project(map()) :: {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
    @callback update_project(Project.t(), map()) ::
                {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
    @callback archive_project(Project.t()) ::
                {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  end

  @behaviour Behaviour

  @doc """
  Lists active projects.
  """
  @impl true
  def list_projects do
    Project
    |> where([project], project.status == :active)
    |> order_by([project], asc: project.name)
    |> Repo.all()
  end

  @doc """
  The slug the default project is found by.
  """
  @spec default_slug() :: String.t()
  def default_slug, do: @default_slug

  @doc """
  The project a document with no project of its own belongs to, or `nil`.

  Archived counts. Archiving is about a project being finished rather than
  gone, and refusing to file a note in it would be a strange way to find that
  out -- the person archived it, and the alternative is a document belonging
  nowhere.
  """
  @impl true
  def get_default_project do
    Repo.get_by(Project, slug: @default_slug)
  end

  @doc """
  Fetches an active or archived project by slug.
  """
  @impl true
  def get_project_by_slug!(slug) do
    Project
    |> where([project], project.slug == ^slug)
    |> Repo.one!()
  end

  @doc """
  Fetches an active project by slug.
  """
  @impl true
  def get_active_project_by_slug!(slug) do
    Project
    |> where([project], project.slug == ^slug and project.status == :active)
    |> Repo.one!()
  end

  @doc """
  Creates an active project.
  """
  @impl true
  def create_project(attrs) do
    attrs = Web.normalize_fields(attrs, [:description])

    Guard.save([], Guard.prose(attrs, [:description]), fn repo ->
      attrs |> Project.create_changeset() |> repo.insert()
    end)
  end

  @doc """
  Updates project metadata.

  Neither status nor slug is accepted: status has `archive_project/1`, and the
  slug is fixed at creation because bodies address projects by it. See
  `RintoPMO.Projects.Project`.
  """
  @impl true
  def update_project(%Project{} = project, attrs) do
    attrs = Web.normalize_fields(attrs, [:description])

    Guard.save([], Guard.prose(attrs, [:description], project), fn repo ->
      project |> Project.update_changeset(attrs) |> repo.update()
    end)
  end

  @doc """
  Idempotently archives a project rather than deleting it.
  """
  @impl true
  def archive_project(%Project{} = project) do
    project
    |> Project.archive_changeset()
    |> Repo.update()
  end
end
