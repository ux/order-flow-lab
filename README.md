# OrderFlow Lab

A small Rails API for learning AI agent workflows and subagent orchestration.

## Stack

- Ruby 3.4.11
- Rails 8.1.4.1 (API-only)
- PostgreSQL 18 in Docker Compose
- RSpec Rails 8.1.0

The application uses standard Rails controllers and Active Record models.
Sidekiq and Redis are deferred.

## Local setup

Use Ruby 3.4.11 and Bundler 2.6.9, with Docker Desktop running:

```sh
bundle install
docker compose up -d --wait
bin/setup --skip-server
bundle exec rspec
bin/rails server
```

`bin/setup` prepares both `order_flow_lab_development` and `order_flow_lab_test`.
Rails runs on the host; PostgreSQL runs in Docker and binds to `127.0.0.1:5432`.
Local database username/password default to `order_flow_lab` / `order_flow_lab`.
These credentials are for local development only.

Optional shell environment overrides: `POSTGRES_PORT`, `POSTGRES_USER`, and
`POSTGRES_PASSWORD` apply to both Compose and Rails. `POSTGRES_HOST` changes
Rails' database host. Export overrides before running the commands; `.env`
files are not loaded by Rails. PostgreSQL credentials initialize a new volume;
changing them later does not update the existing database role.

## Verification

```sh
bundle exec rspec
bin/rails zeitwerk:check
curl -i http://localhost:3000/up
```

`GET /up` is Rails' built-in application health endpoint and returns HTTP 200
when the application boots. It does not check database availability.
`bin/ci` prepares the databases and runs RSpec against an already-running
PostgreSQL service.

## Agent workflow

```sh
ruby script/agent_workflow.rb 'Task description'
ruby script/agent_workflow.rb --execute 'Task description'
```

The default command reports a read-only assessment. Assessment identifies the
required outcomes and explicit constraints, considers the proposed approach, and
checks whether edits are needed. With `--execute`, local low-risk work runs
verification only after any necessary implementation. Cross-component work or
medium-to-high risk also gets an independent review. The same routes apply when
the workspace already satisfies the task. Architectural decisions and requests
that need clarification are deferred to the user.

Each JSON attempt contains only the completed stages. When assessment establishes
that no edits are needed, the attempt begins with verification and has no
`modification` entry. A modification that ran can report `changed` or
`unchanged` with supporting evidence. On success, the top-level `outcome` is
`changed` if any modification reported edits during the run and `unchanged`
otherwise. Assessment-only runs and failures omit the top-level outcome.

Material new evidence from a modification or review can require independent
review or a user decision. An initial human route reports the assessment and
exits successfully. A user decision discovered during execution stops with exit
code 1 and retains the completed stages and the reason. Review blockers within
scope can trigger up to two corrections, each followed by verification and
independent review. Process failures, invalid responses, and failed tests stop
immediately. Reports go to stdout and diagnostics go to stderr.

## Order creation

`POST /orders` uses standard Rails JSON parsing and parameter normalization.
`Order::Operation::Create` validates with `Order::Contract::Create` and atomically
persists the order, price/name snapshots, and idempotent success response.
Both failure outcomes and exceptions roll back the transaction.

Clients send an `Idempotency-Key` header and an `items` array containing only
`product_id` and `quantity`. Prices come from the catalog. Replays return the
original response even after catalog changes. Rails removes null array entries
before validation; unknown fields and invalid normalized values are rejected.
Request-body size limits belong at the ingress/server layer; the application
does not enforce a raw-body byte limit.

## Order cancellation

`POST /orders/:id/cancel` permanently cancels any existing order. No request
body or idempotency key is required. First and repeated cancellations return
HTTP 200 with a JSON object containing the order `id` and the original
persisted `cancelled_at` timestamp in UTC ISO 8601 format with six fractional
digits. Missing or malformed order IDs return HTTP 404.
Order items, price/name snapshots, and the original creation response remain
unchanged, including when the creation request is replayed after cancellation.

## Database storage

The named `postgres_data` volume persists data across container recreation.
`docker compose down` stops the service and keeps the volume. Development and
test use separate databases in the same PostgreSQL instance. Production would
require its own `DATABASE_URL` and deployment configuration.
