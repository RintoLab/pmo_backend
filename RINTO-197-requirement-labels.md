# RINTO-197: requirement label integration

Use an isolated development database and apply the migrations (`mix ecto.migrate`
with the development environment loaded). All paths below start at `/api/v1`
and use the existing REST bearer. Do not use production to prepare these fixtures.

1. Create three open requirements in the isolated database: `Ref root` (root), `Ref child`
   (its child), and `Ref leaf` (child of `Ref child`). Keep the same priority
   and initial status. Create a newer `Ref unlabeled` root with the same
   priority and status to verify that pagination does not run before filters.
2. Create the fixture with `POST /properties` and
   `{"name":"area","options":[{"value":"API"},{"value":"UI"}]}`. Returned values are `api` and `ui`.
   Record the two `data.options[].id` values. Bind both
   to the root and leaf, and only API to the child, using
   `PUT /requirements/<requirement-id>/labels/<label-id>`. These are explicit
   writes, not part of the list filtering UI.
3. Read the choices from `GET /requirements/label-candidates`.
   Each item in `data` is `{id, property_id, name, value, position}` for one K/V pair bound to an
   unarchived requirement in scope. Search candidate values on the client;
   changing candidate text alone must not change the list query.
4. Query `GET /requirements` with `parent_id=all`, `name=ref`,
   the fixture `priority`, `status=backlog`, `label_ids=<API-ID>,<UI-ID>`,
   and `limit=1`. Using offsets 0, 1, … with the same query, `label_match=all`
   yields `leaf`, `root`, then an empty page; `label_match=any` yields `leaf`,
   `child`, `root`, then an empty page. With API alone, either mode yields the
   same three rows. Without label IDs, both modes impose no label condition.
   The list does not embed labels. Omitting
   `parent_id` on the list still selects roots; on candidates it selects all
   levels. Omitting `limit` keeps the existing unpaginated response (`{data: [...]}`).

The exact REST contract is in `openapi.yaml`. The executable fixtures and
assertions are in `apps/rinto_pmo_web/test/rinto_pmo_web/controllers/v1/requirement_label_controller_test.exs`.
## Direct document references

Call `GET /requirements/<id>/document-references` separately from requirement
details. The result is `{"data":[{"id":"…","title":"…","kind":"spec"}]}`, sorted
by title and ID. Open a returned ID using the normal `GET /documents/<id>`
route; do not create a requirement/document binding when opening a reference.

To prepare a fixture, create two target documents V and W with `POST /documents`
(V may be owned by another requirement or belong to another project). Create
two source documents directly owned by the fixture requirement, each with
`markdown: "[target](rinto://document/<V-ID>)"`. Add a link to W only in V's
body. The endpoint returns V exactly once and never expands it to W. Remove
the V links in successive committed source revisions: it remains after the
first removal and is absent after the last. An uncommitted working copy does
not change the list. Use the same REST bearer as document reads; omit it to
check the 401 response. The single-user model has no per-document deny case;
archived or dangling targets are omitted by the list's rules, not authorization.

Executable fixtures:
`apps/rinto_pmo_web/test/rinto_pmo_web/controllers/v1/requirement_document_references_test.exs`.
