# RINTO-197: requirement label integration

Use an isolated development database and apply the migrations (`mix ecto.migrate`
with the development environment loaded). All paths below start at `/api/v1`
and use the existing REST bearer. Do not use production to prepare these fixtures.

1. Create three open requirements in a test project: `Ref root` (root), `Ref child`
   (its child), and `Ref leaf` (child of `Ref child`). Keep the same priority
   and initial status. Create a newer `Ref unlabeled` root with the same
   priority and status to verify that pagination does not run before filters.
2. For fixture setup only, call `POST /labels` with `{"name":"area","value":"API"}`
   and `{"name":"area","value":"UI"}` and record the returned IDs. Bind both
   to the root and leaf, and only API to the child, using
   `PUT /requirements/<requirement-id>/labels/<label-id>`. These are explicit
   writes, not part of the list filtering UI.
3. Read the choices from `GET /projects/<slug>/requirements/label-candidates`.
   Each item in `data` is `{id, name, value}` for one K/V pair bound to an
   unarchived requirement in scope. Search candidate values on the client;
   changing candidate text alone must not change the list query.
4. Query `GET /projects/<slug>/requirements` with `parent_id=all`, `name=ref`,
   the fixture `priority`, `status=waiting_analysis`, `label_ids=<API-ID>,<UI-ID>`,
   and `limit=1`. Using offsets 0, 1, … with the same query, `label_match=all`
   yields `leaf`, `root`, then an empty page; `label_match=any` yields `leaf`,
   `child`, `root`, then an empty page. With API alone, either mode yields the
   same three rows. Without label IDs, both modes impose no label condition.
   `GET /requirements` supports the same filters across projects. Omitting
   `parent_id` on the list still selects roots; on candidates it selects all
   levels. Omitting `limit` keeps the existing unpaginated response (`{data: [...]}`).

The exact REST contract is in `openapi.yaml`. The executable fixtures and
assertions are in `apps/rinto_pmo_web/test/rinto_pmo_web/controllers/v1/requirement_label_controller_test.exs`.
This change does not add an outbound document-reference API.
