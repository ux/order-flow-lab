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
