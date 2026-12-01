# Event bus (RINTO-53, design v3)

This is an in-process API for trusted producers/operators, not a public endpoint.
A receipt acknowledges one envelope and one Oban job. It says nothing about
which targets will match or whether any target has received it.

* The project creation controller calls `EventBus.project_created(project.id)`
  after the context returns success. A failure to reach the bus does not undo
  the project. Replay that call with the same ID, **not** the project creation.
  A crash before the first submission can lose the notification by design.
* A future ingress adapter authenticates the source, then calls
  `EventBus.submit_verified(source, %{"event_id" => id, "type" => type, "payload" => object})`.
  The normalized source is `external/<source>`; a body cannot choose the
  namespace. Configure the `:external_events` map on `RintoPMO.EventBus` with
  trusted `{source, type} => validator` entries; each implements
  `valid_payload?(object)`. No external types or channels ship enabled.
* Trusted setup registers a `RintoPMO.EventBus.Target` row with a channel name,
  then `Rule` rows with normalized source, type and target_id. Disable a rule
  to change future routing; disable a target to revoke it. A target ID denotes
  one destination: register another ID rather than repoint an existing one.
  No rule management UI or external registration endpoint is provided.
* The `:channels` map on `RintoPMO.EventBus` resolves a channel name to a
  `RintoPMO.EventBus.Channel` implementation. Use its stable delivery ID in
  every attempt. Oban owns retries; adapters must not start another sender.
  Timeout or lost confirmation is not proof of rejection. No cross-system
  exactly-once guarantee, even if a previous attempt may have been received.
* `EventBus.lookup(receipt_id)` or `EventBus.lookup({normalized_source, event_id})`
  reads committed processing and per-target results without scheduling work.
  Missing Oban history doesn't remove deduplication keys or imply success.

## Verification

Against an isolated test PostgreSQL instance with pgvector and the repository
test database environment, run from the umbrella root:

```sh
mix test apps/rinto_pmo/test/rinto_pmo/event_bus{,_concurrency}_test.exs \
  apps/rinto_pmo_web/test/rinto_pmo_web/controllers/v1/project_controller_test.exs
```

The tests execute ID-only Oban jobs manually and count sends to registered
targets. They do not require a running external channel or a service outage.
