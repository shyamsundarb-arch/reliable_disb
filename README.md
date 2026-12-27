# Reliable Disbursement Processing API (Phase 1 — Blood + PostgreSQL)

Phase 1 implementation of the **Reliable Disbursement Processing API**, translated idiomatically from the ASP.NET Core / C# / SQL Server specification to **Blood (`v0.0.23`)** and **PostgreSQL 16**.

| Original Spec | Blood / PostgreSQL Parallel |
|---|---|
| C# / ASP.NET Core Web API | Blood (`v0.0.23`) + `pkg/http` (RFC 9110 parser & writer) + multi-threaded worker pool |
| Dependency Injection (`IServiceCollection`) | Blood `service` / `layer` + `provide` (`DisbursementStore`) |
| EF Core + SQL Server | `pkg/pg` (extended query protocol, prepared statements) + `pkg/pool` + PostgreSQL 16 |
| EF Core Migrations | `migrations/001_create_disbursements.sql` + advisory-locked migration runner |
| `decimal(18,2)` | `pkg/decimal` (`NUMERIC(18,2)` in PostgreSQL; parsed directly from JSON bytes, never `f64`) |
| Structured Logging (`ILogger`) | `std.Log` + `pkg/log` (`log.Stderr`, JSONL / text formats) |
| `appsettings.{Env}.json` + env vars | `config.blood` loaded strictly from environment variables (zero hardcoded secrets) |
| xUnit + Integration Tests | `blood test` (`domain_tests.blood`, `api_tests.blood`, `integration_tests.blood`) |

> **Pre-alpha note:** Blood is pre-1.0 software. This project is a Phase 1 architectural/engineering deliverable and keeps all Phase 2+ concerns (payment providers, Redis, background workers, message brokers, reconciliation, Kubernetes, cloud deployment) intentionally out of scope.

## Project Structure

```text
reliable_disb/
├── package.blood                     # Manifest with least-privilege capability grants
├── package.lock                      # Pinned dependency hashes
├── docker-compose.yml                # Local PostgreSQL 16 (reads password from .env)
├── .env.example                      # Template environment variables (no real secrets)
├── migrations/
│   └── 001_create_disbursements.sql  # Authoritative schema, CHECK & UNIQUE constraints
├── config.blood                      # Environment-specific configuration loader
├── domain.blood                      # Entity, invariants, decimal validation, DTOs, DI service
├── db.blood                          # Bounded pg.Conn pool, advisory-locked migrator, PG layer
├── api.blood                         # Service-injected HTTP router, error mapping, and /ui simulator
├── server.blood                      # Multi-threaded HTTP/1.1 server & graceful shutdown
├── main.blood                        # Composition root (DI wiring, startup migrations, signals)
├── domain_tests.blood                # Pure unit tests (validation, precision, config, UUID)
├── api_tests.blood                   # Handler tests with in-memory FakeStore layer
├── integration_tests.blood           # Live HTTP + PostgreSQL 16 tests (20x HTTP concurrency, fault-injection, pool recovery)
├── README.md
└── ARCHITECTURE.md                   # Design walkthrough, ADR-001, ADR-002
```

## Phase 1 Improvements (TASK-001 to TASK-005)

For reviewers evaluating the Phase 1 hardening tasks, below is how each task is implemented and verified:

| Task | Implementation | Where | Tests |
|---|---|---|---|
| **TASK-001: End-to-End HTTP Concurrency** | Multi-threaded HTTP/1.1 worker pool (`serve_until`) dispatches 20 simultaneous `POST /api/disbursements` requests over real TCP sockets to PostgreSQL using `INSERT`-first + `uq_disbursements_loan_tranche` (no in-memory idempotency lock). | [server.blood](server.blood), [db.blood](db.blood) | `"http integration: 20 concurrent POSTs yield one operation across repeated runs"` in [integration_tests.blood](integration_tests.blood) (runs multiple iterations, asserts 1×`202`, 19×`200`, identical `id`, 1 DB row). |
| **TASK-002: Ambiguous `COMMIT` Handling** | `run_insert_transaction` separates `INSERT` failures, `COMMIT` failures, and row-decoding failures. Any connection that fails or is uncertain during `COMMIT` (or fails `ROLLBACK`) is marked `healthy = false` and discarded rather than returned to the pool. `pg_create_or_get` then calls `reconcile_by_business_key` on a fresh connection to recover an already-committed operation (`200` or `409`) without blindly re-inserting. | `run_insert_transaction`, `reconcile_by_business_key`, `pg_create_or_get` in [db.blood](db.blood) | `"fault injection: connection loss during COMMIT is reconciled with no duplicate"`, `"fault injection: COMMIT SQL failure is reconciled with no duplicate"`, and `"reconciliation: committed operations are recovered by business key"` in [integration_tests.blood](integration_tests.blood). |
| **TASK-003: Connection-Pool Recovery** | `acquire_conn` probes reused connections (`check_idle_conn` + `tx_status() == .Idle`), replaces broken/terminated connections outside the metadata mutex, and discards failed tickets on connect errors so pool capacity never leaks. Pool exhaustion returns `StoreError.Unavailable` (`503`) and recovers without restart once connectivity/capacity returns. | `acquire_conn`, `release_conn`, `check_idle_conn` in [db.blood](db.blood) | `"pool resilience: server-side terminated connection is replaced on acquire"`, `"pool resilience: bounded exhaustion yields controlled unavailability and recovers"`, and `"database temporarily unavailable returns controlled 503"` in [integration_tests.blood](integration_tests.blood). |
| **TASK-004: Duplicate JSON Property Validation** | `parse_create_request` tracks seen keys (`loanApplicationNumber`, `trancheId`, `amount`, `beneficiaryId`) with `contains_key` and rejects repeated properties with `400 Bad Request` (`code: "validation_failed"`), preventing silent last-wins overwrites while preserving exact `decimal.Decimal` parsing. | `parse_create_request`, `contains_key` in [domain.blood](domain.blood) | Unit tests in [domain_tests.blood](domain_tests.blood), API tests in [api_tests.blood](api_tests.blood), and `"http integration: duplicate JSON property returns 400 validation_failed"` in [integration_tests.blood](integration_tests.blood). |
| **TASK-005: HTTP Response Header Review** | `json_disbursement` emits `Location: /api/disbursements/{id}` and `Content-Type: application/json` on `202 Accepted` (new), `200 OK` (identical retry), and `GET /api/disbursements/{id}`. Error responses (`400`, `404`, `409`, `503`) omit `Location` and return `ErrorResponse`; `405` includes `Allow`. | `json_disbursement`, `json_error`, `handle_api_request` in [api.blood](api.blood) | Header assertions across [api_tests.blood](api_tests.blood) and [integration_tests.blood](integration_tests.blood). |

## Prerequisites

- **Blood toolchain** `0.0.23` (`blood --version`) with **LLVM Clang 16+**
  - On macOS, Apple's system Clang can fail linking with `Undefined symbol: _inline-asm`. Point `BLOOD_CC` at a full LLVM Clang (e.g. `export BLOOD_CC=/opt/homebrew/opt/llvm@21/bin/clang`) if that occurs.
- **Docker** (with Docker Compose v2) for local PostgreSQL 16

## Quick Start

### 1. Configure environment variables

Copy `.env.example` to `.env` and set a strong local password (`.env` is gitignored):

```sh
cp .env.example .env
# Edit .env and replace CHANGE_ME_LOCAL_DEV_PASSWORD
```

### 2. Start PostgreSQL 16

```sh
docker compose up -d --wait
```

Verify it is healthy:

```sh
docker compose ps
```

### 3. Load environment and run checks / tests

Load `.env` into your shell (no credentials are hardcoded in source code):

```sh
set -a && source .env && set +a
# On macOS with Apple's system Clang, use a full LLVM Clang if linking fails:
# export BLOOD_CC=/opt/homebrew/opt/llvm@21/bin/clang
```

Run static checks and lint:

```sh
blood check
blood lint
```

Run **unit & API tests** (no database required):

```sh
blood test --skip-tag integration
```

Run **PostgreSQL + HTTP integration tests**:

- Live HTTP endpoint matrix (`202`, identical `200`, amount/beneficiary `409`, validation `400`, unknown `404`, `Location` header contract, status `GET`, and `200` on DB-backed restart).
- 20 concurrent identical `POST /api/disbursements` HTTP requests over real sockets and PostgreSQL transactions across repeated runs → exactly one persisted row (`1 × 202`, `19 × 200`, identical operation ID, no in-memory lock).
- Ambiguous `COMMIT` fault-injection tests (connection loss during `COMMIT` and `COMMIT` SQL failure) → uncertain connection discarded, outcome reconciled by business key without creating duplicates.
- Connection-pool resilience tests (server-side terminated connections replaced, bounded pool exhaustion returns controlled `503` and recovers without restart).
- Duplicate JSON property validation (`400 validation_failed` over HTTP) and controlled database outage (`503 database_unavailable` with no leaked credentials).

```sh
blood test --tag integration
```

Run the **entire suite**:

```sh
blood test
```

### 4. Build and run the API server

```sh
blood build reliable_disbursement.main -o ./reliable_disbursement
set -a && source .env && set +a
./reliable_disbursement
```

Or run directly:

```sh
set -a && source .env && set +a
blood run
```

On startup in `development` / `test`, pending SQL migrations in `migrations/` are applied automatically under a PostgreSQL advisory lock (`MIGRATE_ON_STARTUP=true`). In `production`, `MIGRATE_ON_STARTUP` defaults to `false` so schema migrations are controlled by deployment tooling.

### 5. Verify the database schema

```sh
docker compose exec postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c '\d+ disbursements'
```

## API Usage

### `POST /api/disbursements`

Creates a new disbursement in `Queued` status (or returns the existing record for an identical retry).

```sh
curl -i -X POST http://127.0.0.1:8080/api/disbursements \
  -H 'Content-Type: application/json' \
  -d '{
    "loanApplicationNumber": "LN-2026-0001",
    "trancheId": "TR-01",
    "amount": 1250.50,
    "beneficiaryId": "BEN-42"
  }'
```

- **202 Accepted** (new operation): includes `Location: /api/disbursements/{id}`, `Content-Type: application/json`, and body:
  ```json
  {
    "id": "b6d9f13e-...",
    "statusUrl": "/api/disbursements/b6d9f13e-...",
    "loanApplicationNumber": "LN-2026-0001",
    "trancheId": "TR-01",
    "amount": 1250.50,
    "beneficiaryId": "BEN-42",
    "status": "Queued",
    "createdAt": "2026-12-26T17:00:00Z",
    "updatedAt": "2026-12-26T17:00:00Z"
  }
  ```
- **200 OK** (identical retry with same loan, tranche, amount, and beneficiary): includes `Location: /api/disbursements/{id}` and returns the exact same `id` and persisted operation.
- **409 Conflict** (same loan and tranche, different amount or beneficiary): returns structured `ErrorResponse` with `code: "idempotency_conflict"` (no `Location` header).
- **400 Bad Request** (missing/invalid fields, duplicate JSON properties, malformed JSON, non-positive or >2 decimal places amount): returns structured `ErrorResponse` with `code: "validation_failed"` (no `Location` header).
- **503 Service Unavailable** (PostgreSQL unreachable or pool exhausted — never leaks credentials or SQL details, no `Location` header).

Note: `amount` is accepted as either a JSON number (`1250.50`) or a decimal string (`"1250.50"`), and parsed directly from raw JSON bytes into exact fixed-point `decimal.Decimal` — never through binary `f64`.

### `GET /api/disbursements/{id}`

```sh
curl -i http://127.0.0.1:8080/api/disbursements/<id>
```

- **200 OK**: returns the persisted operation with `Location: /api/disbursements/{id}` and `Content-Type: application/json`.
- **404 Not Found**: unknown or non-UUID identifier (no `Location` header).

### `GET /health`

Lightweight liveness probe returning `200 OK` with `{"status":"ok"}`.

### `GET /` (Simulator UI)

A small built-in HTML simulator is served at `http://127.0.0.1:8080/` (also `/ui`). It exercises the real API with buttons for the Phase 1 checklist cases:

- **202** valid create, **200** identical duplicate (same ID)
- **409** same idempotency key with different amount / beneficiary
- **400** missing `loanApplicationNumber`, invalid amount (`0`, `12.345`)
- **404** unknown/non-existent ID; **200** get existing ID
- **20 concurrent identical POSTs** (real requests) showing status counts and distinct IDs (`1×202`, `19×200`, 1 ID)
- **503** controlled DB-unavailable response via `POST /api/simulate/db-unavailable` (safe simulation of the error contract; real DB-down is covered by `blood test --tag integration`)
- **Restart check**: create a record, note the ID, restart the server, then GET the same ID

> The simulator calls the live API. For a real database-outage `503` (not the simulation button), stop PostgreSQL (`docker compose stop postgres`), issue a POST, then start it again (`docker compose start postgres`).

## Environment Variables

| Variable | Default | Purpose |
|---|---|---|
| `APP_ENV` | `development` | `development`, `staging`, `production`, or `test` |
| `HOST` | `127.0.0.1` | IPv4 bind address (or `localhost`) |
| `PORT` | `8080` | HTTP listen port |
| `DATABASE_URL` | *(none)* | Optional `postgres://...` URI (overrides `PG*` vars) |
| `PGHOST` | *(required if no URL)* | PostgreSQL host |
| `PGPORT` | `5432` | PostgreSQL port |
| `PGDATABASE` | *(required if no URL)* | PostgreSQL database name |
| `PGUSER` | *(required if no URL)* | PostgreSQL user |
| `PGPASSWORD` | *(required if no URL)* | PostgreSQL password |
| `PG_SSLMODE` | `prefer` | `disable`, `prefer`, `require`, `verify-full` |
| `DB_POOL_MAX_SIZE` | `20` | Max concurrent PostgreSQL connections in pool |
| `DB_CONNECT_TIMEOUT_MS` | `5000` | Connect/pool checkout timeout |
| `HTTP_WORKERS` | `20` | Worker OS threads handling requests concurrently |
| `HTTP_QUEUE_CAPACITY` | `128` | Bounded socket queue depth before shedding with `503` |
| `HTTP_MAX_BODY_BYTES` | `65536` | Max request body size (`413` above limit) |
| `MIGRATE_ON_STARTUP` | `true` (dev/test), `false` (prod) | Auto-apply `migrations/*.sql` on startup |
| `MIGRATIONS_DIR` | `migrations` | Directory containing SQL migration files |
| `LOG_LEVEL` | `debug` (dev), `info` (prod) | `trace`, `debug`, `info`, `warn`, `error` |
| `LOG_FORMAT` | `text` (dev), `json` (prod) | `json`, `text`, `pretty`, `auto` |

## Packaging a Clean Submission ZIP

Exclude `.blood/`, `.env`, build binaries, and local caches:

```sh
zip -r reliable-disbursement-phase1.zip . \
  -x '.blood/*' '.env' '.env.local' 'reliable_disbursement' '*.zip' '.git/*'
```

## Stopping / Cleaning Up Docker

```sh
docker compose down          # Stop container, preserve data volume
docker compose down -v       # Stop container and remove data volume
```
