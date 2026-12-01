alias RintoPMO.{Documents, Repo}
alias RintoPMO.Documents.{Document, BlockProposal}
:ok = Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)

Application.put_env(
  :rinto_pmo,
  :injectors,
  Keyword.put(Application.fetch_env!(:rinto_pmo, :injectors), :annotations, RintoPMO.Annotations)
)

doc = Repo.one!(Document)
{:ok, %{proposals: [%{proposal: candidate}]}} = Documents.review_proposals(doc, %{status: :live})

%{status: :live, staged: true, content: "Historical candidate", base_revision_id: base} =
  candidate

reviewer = RintoPMO.Factory.insert(:actor)
{:ok, _} = Documents.adopt_proposal(doc, candidate.id, base, reviewer.id)

{:ok, %{revision: revision}} =
  Documents.commit_proposals(doc, %{
    actor_id: reviewer.id,
    base_revision_id: base,
    proposal_ids: [candidate.id]
  })

[%{content: "Historical candidate"}] = Documents.get_revision!(doc, revision.id).blocks
%{status: :accepted} = Repo.get!(BlockProposal, candidate.id)
{:ok, [%{state: :ok}]} = RintoPMO.References.Resolver.resolve(["rinto://document/#{doc.id}"])
